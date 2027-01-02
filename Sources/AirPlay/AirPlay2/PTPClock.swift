import AVFAudio
import Foundation

/// Builds the messages of PTP, the shared clock protocol (IEEE 1588 standard).
struct PTPMessage {
    let clock: UInt64  // our clock's identity

    static let sync: UInt8 = 0x0, delayRequest: UInt8 = 0x1, followUp: UInt8 = 0x8
    static let delayResponse: UInt8 = 0x9, announce: UInt8 = 0xB, signal: UInt8 = 0xC
    private static let apple: [UInt8] = [0x00, 0x0D, 0x93], ieee: [UInt8] = [0x00, 0x80, 0xC2]

    private func message(_ type: UInt8, sequence: UInt16, options: UInt16, control: UInt8 = 0,
                         interval: Int8, body: [UInt8]) -> [UInt8] {
        var m: [UInt8] = [0x10 | type, 2]
        m += Packet.bytes(UInt16(34 + body.count)) + [0, 0] + Packet.bytes(options)
        m += [UInt8](repeating: 0, count: 12)
        m += Packet.bytes(clock) + [0x80, 0x05] + Packet.bytes(sequence)
        m += [control, UInt8(bitPattern: interval)]
        return m + body
    }

    static func time(_ seconds: Double) -> [UInt8] {
        let ns = UInt64(seconds * 1e9)
        return Packet.bytes(UInt16(0)) + Packet.bytes(UInt32(ns / 1_000_000_000)) + Packet.bytes(UInt32(ns % 1_000_000_000))
    }

    private static func extensionField(_ type: UInt16, _ value: [UInt8], size: Int) -> [UInt8] {
        Packet.bytes(type) + Packet.bytes(UInt16(size)) + value + [UInt8](repeating: 0, count: size - value.count)
    }

    /// "I'm a very accurate clock, use me as the reference."
    func announceMessage(_ sequence: UInt16) -> [UInt8] {
        message(Self.announce, sequence: sequence, options: 0x0408, interval: 0, body:
            [UInt8](repeating: 0, count: 10) + [0, 0, 0, 128] + Packet.bytes(UInt32(0x0621_436A)) + [128]
            + Packet.bytes(clock) + [0, 0, 0x20] + Self.extensionField(0x0008, Packet.bytes(clock), size: 8))
    }

    /// An Apple-specific message, sent as is.
    func signalMessage(_ sequence: UInt16) -> [UInt8] {
        message(Self.signal, sequence: sequence, options: 0x0408, control: 5, interval: -128, body:
            [UInt8](repeating: 0, count: 10)
            + Self.extensionField(3, Self.apple + [0, 0, 1, 0, 0, 3, 1], size: 22)
            + Self.extensionField(3, Self.apple + [0, 0, 5, 0, 0, 3, 1], size: 32))
    }

    /// "Tick!" The exact time of this tick follows in the next message.
    func syncMessage(_ sequence: UInt16) -> [UInt8] {
        message(Self.sync, sequence: sequence, options: 0x0608, interval: -3, body: [UInt8](repeating: 0, count: 10))
    }

    /// "Tick number N left at this time."
    func followUpMessage(_ sequence: UInt16, time: Double) -> [UInt8] {
        message(Self.followUp, sequence: sequence, options: 0x0408, interval: -3, body: Self.time(time)
            + Self.extensionField(3, Self.ieee + [0, 0, 1], size: 28)
            + Self.extensionField(3, Self.apple + [0, 0, 4] + Packet.bytes(clock), size: 16))
    }

    /// "I received your request at this time." The speaker works out the travel time from it.
    func delayResponseMessage(to request: [UInt8], receivedAt time: Double) -> [UInt8]? {
        guard request.count >= 44, request[0] & 0x0F == Self.delayRequest else { return nil }
        let sequence = UInt16(request[30]) << 8 | UInt16(request[31])
        return message(Self.delayResponse, sequence: sequence, options: 0x0608, interval: -3,
                       body: Self.time(time) + request[20..<30])
    }
}

/// What a speaker tells us about its clock.
struct ClockStats {
    private(set) var requests = 0
    private(set) var latest = 0.0        // Mac time of the last request
    private(set) var longestGap = 0.0    // longest time without a request

    mutating func record(receivedAt time: Double) {
        if requests > 0 { longestGap = max(longestGap, time - latest) }
        requests += 1
        latest = time
    }
}

/// The Mac's time, the same one for the capture, the PTP clock and the audio sync.
func now() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

/// Our PTP clock. It gives the time to all the speakers, 8 times a second.
///
/// An actor that runs on its own queue: the sockets and timers call us there too, and `assumeIsolated`
/// checks it.
actor PTPClock {
    let identity = UInt64.random(in: 1...UInt64.max) | 0xFFFF_0000_0000_0000
    private let events: UDPSocket, general: UDPSocket
    private let queue = DispatchSerialQueue(label: "syncpod.ptp", qos: .userInteractive)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let message: PTPMessage
    private var speakers: [String: ClockStats] = [:]  // by address
    private var timers: [DispatchSourceTimer] = []
    private var announceSequence: UInt16 = 0, signalSequence: UInt16 = 0, syncSequence: UInt16 = 0

    init() throws {
        do {
            events = try UDPSocket(port: 319)
            general = try UDPSocket(port: 320)
        } catch {
            throw AirPlayError.connection(String(localized: "clock ports 319 and 320 are already in use by another app"))
        }
        message = PTPMessage(clock: identity)
        queue.sync { assumeIsolated { $0.start() } }
    }

    private func start() {
        events.listen(on: queue) { [weak self] request, ip, _ in
            let received = now()
            self?.assumeIsolated { $0.answer(request, from: ip, receivedAt: received) }
        }
        general.listen(on: queue) { _, _, _ in }  // nothing to do with it: we're the reference
        every(1) { $0.announce() }
        every(0.125) { $0.sendSync() }
    }

    private func answer(_ request: [UInt8], from ip: String, receivedAt received: Double) {
        guard speakers[ip] != nil, let response = message.delayResponseMessage(to: request, receivedAt: received) else { return }
        general.send(response, to: ip, port: 320)
        speakers[ip]!.record(receivedAt: received)
    }

    nonisolated func add(_ ip: String) {
        queue.async {
            self.assumeIsolated {
                $0.speakers[ip] = ClockStats()
                $0.announce()
                $0.sendSync()
            }
        }
    }

    nonisolated func remove(_ ip: String) {
        queue.async { self.assumeIsolated { $0.speakers[ip] = nil } }
    }

    nonisolated func stats(of ip: String) -> ClockStats {
        queue.sync { assumeIsolated { $0.speakers[ip] ?? ClockStats() } }
    }

    func close() {
        timers.forEach { $0.cancel() }
        timers = []
        events.close()
        general.close()
    }

    private func announce() {
        for ip in speakers.keys {
            general.send(message.announceMessage(announceSequence), to: ip, port: 320)
            general.send(message.signalMessage(signalSequence), to: ip, port: 320)
        }
        announceSequence &+= 1
        signalSequence &+= 1
    }

    private func sendSync() {
        for ip in speakers.keys {
            let time = now()  // as close as possible to sending, for each speaker
            events.send(message.syncMessage(syncSequence), to: ip, port: 319)
            general.send(message.followUpMessage(syncSequence, time: time), to: ip, port: 320)
        }
        syncSequence &+= 1
    }

    private func every(_ seconds: Double, _ action: @escaping @Sendable (isolated PTPClock) -> Void) {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now() + seconds, repeating: seconds, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.assumeIsolated { action($0) } }
        timer.resume()
        timers.append(timer)
    }
}
