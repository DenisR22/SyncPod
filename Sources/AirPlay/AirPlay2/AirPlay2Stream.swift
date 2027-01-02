import CryptoKit
import Foundation

/// An AirPlay 2 stream. The sound is timestamped and encrypted only once,
/// then the same packets go to every speaker.
///
/// An actor that runs on its own queue: the sockets and timers call us there too, and `assumeIsolated`
/// checks it.
public actor AirPlay2Stream {
    public static let delay = 88_200  // 2 s

    private let audio: UDPSocket, control: UDPSocket
    private let clock: PTPClock
    private let key = SymmetricKey(size: .bits256)
    private let group = UUID().uuidString
    private let verbose: Bool

    private let queue = DispatchSerialQueue(label: "syncpod.airplay2", qos: .userInteractive)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var speakers: [Speaker] = []
    private var sequence = UInt16.random(in: 0...UInt16.max)
    private let origin = UInt32.random(in: 0...UInt32.max)
    private let stream = UInt32.random(in: 1...UInt32.max)
    private var timeline = Timeline()
    private var pauseFilter = PauseFilter()
    private var sent = 0
    private var recents: [UInt16: [UInt8]] = [:]
    private var report = Report()
    private var resent: [String: Int] = [:], errors: [String: Int] = [:]  // by address
    private var timers: [DispatchSourceTimer] = []

    public init(verbose: Bool = false) throws {
        self.verbose = verbose
        audio = try UDPSocket()
        control = try UDPSocket()
        clock = try PTPClock()
        queue.sync { assumeIsolated { $0.start() } }
    }

    private func start() {
        control.listen(on: queue) { [weak self] request, ip, _ in
            self?.assumeIsolated { $0.resendLost(request, to: ip) }
        }
        every(1) { $0.sendSync(first: false, to: $0.speakers.filter(\.started)) }
        every(0.05) { stream in
            stream.timeline.fill(until: now())
            stream.sendPackets()
        }
    }

    /// Opens all the speakers at the same time. If one refuses, the others still play.
    /// Returns the refusals; only throws if no speaker accepted.
    @discardableResult
    public func addSpeakers(_ names: [String], volume: Double) async throws -> [(name: String, error: Error)] {
        let refusals: [(name: String, error: Error)] = await withTaskGroup(of: (name: String, error: Error)?.self) { group in
            for name in names {
                group.addTask {
                    do { try await self.addSpeaker(name, volume: volume) } catch { return (name, error) }
                    return nil
                }
            }
            var list: [(name: String, error: Error)] = []
            for await case let refusal? in group { list.append(refusal) }
            return list
        }
        if refusals.count == names.count, let first = refusals.first { throw first.error }
        return refusals
    }

    public func addSpeaker(_ name: String, volume: Double) async throws {
        try await addSpeaker(FoundSpeaker(name: name, endpoint: findSpeaker(name, version: 2)), volume: volume)
    }

    /// Adds a speaker already found on the network, even if streaming has started.
    public func addSpeaker(_ found: FoundSpeaker, volume: Double, onLost: (@Sendable () -> Void)? = nil,
                           onVolume: (@Sendable (Double) -> Void)? = nil, onTouch: (@Sendable () -> Void)? = nil) async throws {
        let speaker = try await Speaker.open(
            found, .init(stream: stream, audioKey: key, controlPort: control.port, clock: clock, group: group, volume: volume),
            verbose: verbose, onLost: onLost, onVolume: onVolume, onTouch: onTouch)
        speakers.append(speaker)
    }

    /// Removes a speaker. The others carry on without noticing.
    public func removeSpeaker(_ name: String) async {
        guard let index = speakers.firstIndex(where: { $0.name == name }) else { return }
        recordDetail(of: speakers[index])
        let removed = speakers.remove(at: index)
        await removed.close()
        clock.remove(removed.ip)
    }

    public func adjust(volume: Double, for name: String) async throws {
        try await speakers.first { $0.name == name }?.adjust(volume: volume)
    }

    /// Call when the Mac was just told to pause or resume. If sound was playing, the speakers go quiet
    /// right away instead of finishing the 2 s they already have.
    public nonisolated func playPauseToggled() {
        queue.async { self.assumeIsolated { $0.pauseOrResume() } }
    }

    private func pauseOrResume() {
        guard pauseFilter.touch() else { return }
        let next = sequence, position = origin &+ UInt32(truncatingIfNeeded: sent)
        for speaker in speakers where speaker.started {
            Task {
                do {
                    try await speaker.flush(before: next, position: position)
                    restart(speaker.name)
                } catch {
                    // Not serious: this speaker goes quiet 2 s later.
                    print("“\(speaker.name)” didn't empty its reserve: \(error.localizedDescription)")
                }
            }
        }
    }

    /// The speaker's reserve is empty: its next packet is a first one again.
    private func restart(_ name: String) {
        guard let index = speakers.firstIndex(where: { $0.name == name }) else { return }
        speakers[index].started = false
    }

    /// Provides sound to stream: 44,100 Hz, alternating left and right samples.
    public nonisolated func add(_ samples: [Int16], capturedAt time: Double) {
        queue.async {
            self.assumeIsolated {
                $0.timeline.add(samples, capturedAt: time)
                $0.sendPackets()
            }
        }
    }

    public func close(lettingFinish: Bool) async -> Report {
        if lettingFinish { try? await Task.sleep(for: .seconds(Double(Self.delay) / Double(SendFormat.sampleRate) + 0.5)) }
        let open = speakers
        open.forEach(recordDetail)
        // They all go quiet at the same time.
        await withTaskGroup(of: Void.self) { group in
            for speaker in open { group.addTask { await speaker.close() } }
        }
        await clock.close()
        timers.forEach { $0.cancel() }
        timers = []
        speakers = []
        audio.close()
        control.close()
        report.addedSilence = Double(timeline.silences) / Double(SendFormat.sampleRate)
        report.corrections = timeline.corrections
        return report
    }

    /// Call just before leaving a speaker.
    private func recordDetail(of speaker: Speaker) {
        let stats = clock.stats(of: speaker.ip)
        report.timeRequests += stats.requests
        report.events += speaker.receivedEventCount
        report.speakers.append(.init(
            name: speaker.name, resent: resent.removeValue(forKey: speaker.ip) ?? 0,
            sendErrors: errors.removeValue(forKey: speaker.ip) ?? 0, timeRequests: stats.requests,
            longestGap: stats.longestGap,
            sinceLast: stats.requests == 0 ? 0 : now() - stats.latest))
    }

    // MARK: - Sending

    private func sendPackets() {
        while let captured = timeline.nextPacket() {
            let block = pauseFilter.filter(captured)
            for speaker in speakers where !speaker.started { sendSync(first: true, to: [speaker]) }
            let header = Packet.audio(first: false, sequence: sequence,
                                      position: origin &+ UInt32(truncatingIfNeeded: sent), stream: stream, data: [])
            guard let packet = try? encryptAudio(header: header, data: ALAC.pack(block), sequence: sequence, key: key) else { continue }
            for index in speakers.indices {
                let speaker = speakers[index]
                let outgoing = speaker.started ? packet : Packet.markFirst(packet)
                speakers[index].started = true
                if !audio.send(outgoing, to: speaker.ip, port: speaker.audioPort) {
                    report.sendErrors += 1
                    errors[speaker.ip, default: 0] += 1
                }
            }
            recents[sequence] = packet
            recents[sequence &- 1000] = nil
            sequence &+= 1
            sent += SendFormat.samplesPerPacket
            report.count(block)
        }
    }

    /// "At this time on the shared clock, play this sample." The same instruction for everyone.
    private func sendSync(first: Bool, to recipients: [Speaker]) {
        let time = now()
        guard let current = timeline.position(at: time) else { return }
        let next = origin &+ UInt32(truncatingIfNeeded: current)
        let packet = Packet.syncPTP(first: first, playing: next &- UInt32(Self.delay),
                                    time: UInt64(time * 1e9), next: next &- 11025, clock: clock.identity)
        for speaker in recipients { control.send(packet, to: speaker.ip, port: speaker.controlPort) }
    }

    private func resendLost(_ request: [UInt8], to ip: String) {
        guard let speaker = speakers.first(where: { $0.ip == ip }) else { return }
        for number in Packet.lost(in: request) ?? [] {
            guard let packet = recents[number] else { continue }
            control.send(Packet.resend(of: packet), to: ip, port: speaker.controlPort)
            report.resent += 1
            resent[ip, default: 0] += 1
        }
    }

    private func every(_ seconds: Double, _ action: @escaping @Sendable (isolated AirPlay2Stream) -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds, repeating: seconds)
        timer.setEventHandler { [weak self] in self?.assumeIsolated { action($0) } }
        timer.resume()
        timers.append(timer)
    }
}
