import CryptoKit
import Foundation
import Network

/// A speaker whose AirPlay 2 conversation is open.
struct Speaker: Sendable {
    let name: String
    let ip: String
    let audioPort: UInt16, controlPort: UInt16
    /// Has it received a first packet yet? A speaker can join along the way.
    var started = false
    var receivedEventCount: Int { events.receivedCount }

    private let rtsp: RTSPClient
    private let uri: String
    private let events: EventChannel
    private let keepAlive: Task<Void, Never>

    /// Everything the speaker needs to know about our stream.
    struct Settings: Sendable {
        let stream: UInt32  // stream number
        let audioKey: SymmetricKey
        let controlPort: UInt16
        let clock: PTPClock
        let group: String
        let volume: Double
    }

    /// Runs away from the audio queue: the pairing math takes time.
    ///
    /// - Parameters:
    ///   - onLost: called if the speaker stops responding.
    ///   - onVolume: called every second with the speaker's real volume (0 to 100).
    ///   - onTouch: called when someone touches the top of the speaker.
    @concurrent
    static func open(_ found: FoundSpeaker, _ r: Settings, verbose: Bool, onLost: (@Sendable () -> Void)?,
                     onVolume: (@Sendable (Double) -> Void)?, onTouch: (@Sendable () -> Void)?) async throws -> Speaker {
        let name = found.name
        let rtsp = RTSPClient(to: found.endpoint, verbose: verbose, label: "\(name): ")
        // What we have to undo if the speaker refuses along the way.
        var opened: (uri: String, ip: String)?, events: EventChannel?
        do {
            let (local, remote) = try await rtsp.connect(timeout: 10)
            let uri = "rtsp://\(local)/\(r.stream)"
            opened = (uri, remote)
            let identity = String(format: "%016llX", UInt64.random(in: 1...UInt64.max))
            await rtsp.addCommonHeaders(["Client-Instance": identity, "DACP-ID": identity,
                                         "Active-Remote": "\(UInt32.random(in: 1...UInt32.max))"])

            // 1. Pair. From here on, the whole conversation is encrypted.
            let secret = try await rtsp.pair()
            await rtsp.encrypt(with: EncryptedChannel(
                output: deriveKey(secret, salt: "Control-Salt", usage: "Control-Write-Encryption-Key"),
                input: deriveKey(secret, salt: "Control-Salt", usage: "Control-Read-Encryption-Key")))

            // 2. Open the session: "here's who I am, and here's the clock to follow".
            let mac = (["02"] + (0..<5).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }).joined(separator: ":")
            let peer: [String: Any] = [
                "ID": UUID().uuidString, "DeviceType": 0, "ClockID": Int64(bitPattern: r.clock.identity),
                "SupportsClockPortMatchingOverride": false, "Addresses": [local],
            ]
            let session = try await rtsp.requestPlist("SETUP", uri, [
                "name": "SyncPod", "deviceID": mac, "macAddress": mac, "sessionUUID": UUID().uuidString,
                "timingProtocol": "PTP", "groupUUID": r.group, "groupContainsGroupLeader": false,
                "timingPeerInfo": peer, "timingPeerList": [peer],
            ])
            guard let eventPort = port(session["eventPort"]) else { throw AirPlayError.unreadableResponse }
            // The speaker wants an open return channel: this is how it tells us that someone touched it.
            let channel = EventChannel(ip: remote, port: eventPort, channel: EncryptedChannel(
                output: deriveKey(secret, salt: "Events-Salt", usage: "Events-Read-Encryption-Key"),
                input: deriveKey(secret, salt: "Events-Salt", usage: "Events-Write-Encryption-Key"))) { message in
                    if verbose { print("  \(name) reports: \(message.type) \(message.value)") }
                    if message.isTouch { onTouch?() }
                }
            events = channel
            r.clock.add(remote)

            _ = try await rtsp.request("RECORD", uri)
            let peers = try PropertyListSerialization.data(fromPropertyList: [remote, local], format: .binary, options: 0)
            _ = try await rtsp.request("SETPEERS", uri, type: "/peer-list-changed", body: peers)

            // 3. Describe the sound: ALAC, 44,100 Hz, and the key to decrypt the packets.
            let response = try await rtsp.requestPlist("SETUP", uri, ["streams": [[
                "type": 96, "ct": 2, "audioFormat": 0x40000, "audioMode": "default",
                "sr": SendFormat.sampleRate, "spf": SendFormat.samplesPerPacket,
                "latencyMin": 11025, "latencyMax": 88200, "isMedia": true,
                "controlPort": Int(r.controlPort), "shk": r.audioKey.withUnsafeBytes { Data($0) },
                "supportsDynamicStreamID": false, "streamConnectionID": Int(r.stream),
            ] as [String: Any]]])
            guard let stream = (response["streams"] as? [[String: Any]])?.first,
                  let audio = port(stream["dataPort"]), let control = port(stream["controlPort"]) else {
                throw AirPlayError.unreadableResponse
            }
            try await adjust(volume: r.volume, rtsp, uri)

            let keepAlive = Task {
                var tick = 0, latest = r.volume.rounded()
                while (try? await Task.sleep(for: .seconds(1))) != nil {
                    tick += 1
                    do {
                        if tick % 10 == 0 { _ = try await rtsp.request("POST", "/feedback") }  // keep-alive
                        // HomePods don't tell us when someone touches + or -, so we ask them for their volume.
                        let response = try await rtsp.request("GET_PARAMETER", uri, type: "text/parameters", body: Data("volume\r\n".utf8))
                        guard let volume = parseVolume(response.body)?.rounded() else { continue }
                        if verbose, volume != latest { print("  \(name): volume \(Int(volume))%") }
                        latest = volume
                        onVolume?(volume)
                    } catch AirPlayError.refused {
                        continue  // it responds, even if the answer is no: it's still there
                    } catch {
                        print("“\(name)” stopped responding: \(error.localizedDescription)")
                        onLost?()
                        return
                    }
                }
            }
            return Speaker(name: name, ip: remote, audioPort: audio, controlPort: control,
                           rtsp: rtsp, uri: uri, events: channel, keepAlive: keepAlive)
        } catch {
            if let opened { _ = try? await rtsp.request("TEARDOWN", opened.uri) }
            events?.close()
            rtsp.close()
            if let opened { r.clock.remove(opened.ip) }
            throw error
        }
    }

    func adjust(volume: Double) async throws { try await Self.adjust(volume: volume, rtsp, uri) }

    private static func adjust(volume: Double, _ rtsp: RTSPClient, _ uri: String) async throws {
        _ = try await rtsp.request("SET_PARAMETER", uri, type: "text/parameters", body: volumeBody(volume))
    }

    /// Empties the speaker's reserve: it forgets every packet before this one.
    func flush(before sequence: UInt16, position: UInt32) async throws {
        _ = try await rtsp.request("FLUSH", uri, headers: ["RTP-Info": Packet.flushInfo(sequence: sequence, position: position)])
    }

    func close() async {
        keepAlive.cancel()
        await keepAlive.value
        _ = try? await rtsp.request("TEARDOWN", uri)
        events.close()
        rtsp.close()
    }

    private static func port(_ value: Any?) -> UInt16? {
        (value as? NSNumber).flatMap { UInt16(exactly: $0.intValue) }.flatMap { $0 == 0 ? nil : $0 }
    }
}

extension RTSPClient {
    /// Returns the shared secret. `nonisolated`: the math doesn't block the conversation.
    fileprivate nonisolated func pair() async throws -> [UInt8] {
        func send(_ fields: [(UInt8, [UInt8])]) async throws -> [UInt8: [UInt8]] {
            let response = try await request("POST", "/pair-setup", headers: ["X-Apple-HKP": "4"],
                                             type: "application/octet-stream", body: TLV.encode(fields))
            let fields = try TLV.decode(response.body)
            if let error = fields[TLV.error] { throw AirPlayError.pairing(String(localized: "error \(error.map(String.init).joined(separator: " "))")) }
            return fields
        }
        // The first 0x10 asks for transient pairing, with no code to read on the speaker.
        let challenge = try await send([(TLV.state, [1]), (TLV.method, [0]), (TLV.options, [0x10])])
        guard let salt = challenge[TLV.salt], let key = challenge[TLV.publicKey] else { throw AirPlayError.unreadableResponse }
        var srp: SRPClient?
        for _ in 0..<20 where srp == nil {
            srp = SRPClient(salt: salt, speakerKey: key, a: (0..<32).map { _ in UInt8.random(in: 0...255) })
        }
        guard let srp else { throw AirPlayError.pairing(String(localized: "invalid speaker key")) }
        let reply = try await send([(TLV.state, [3]), (TLV.publicKey, srp.publicKey), (TLV.proof, srp.proof)])
        guard srp.verify(reply[TLV.proof] ?? []) else { throw AirPlayError.pairing(String(localized: "the speaker's proof is wrong")) }
        return srp.secret
    }

    fileprivate nonisolated func requestPlist(_ method: String, _ uri: String, _ content: [String: Any]) async throws -> [String: Any] {
        let body = try PropertyListSerialization.data(fromPropertyList: content, format: .binary, options: 0)
        let response = try await request(method, uri, type: "application/x-apple-binary-plist", body: body)
        let parsed = try PropertyListSerialization.propertyList(from: response.body, format: nil)
        guard let parsed = parsed as? [String: Any] else { throw AirPlayError.unreadableResponse }
        return parsed
    }
}

/// The return channel: here the speaker talks and we answer "200 OK".
///
/// An actor that runs on its own queue, where the connection calls us too.
actor EventChannel {
    private let connection: NWConnection
    private let queue = DispatchSerialQueue(label: "syncpod.events")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private var channel: EncryptedChannel
    private var raw = Data(), plain = Data()
    private let handler: @Sendable (SpeakerMessage) -> Void
    private var count = 0
    nonisolated var receivedCount: Int { queue.sync { assumeIsolated { $0.count } } }

    init(ip: String, port: UInt16, channel: EncryptedChannel, handler: @escaping @Sendable (SpeakerMessage) -> Void) {
        self.channel = channel
        self.handler = handler
        connection = NWConnection(host: .init(ip), port: .init(rawValue: port)!, using: .tcp)
        connection.start(queue: queue)
        read()
    }

    nonisolated func close() { connection.cancel() }

    private nonisolated func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data { assumeIsolated { $0.process(data) } }
            if !done, error == nil { read() }
        }
    }

    private func process(_ data: Data) {
        raw += data
        guard let fresh = try? channel.decrypt(&raw) else { return }
        plain += fresh
        while let message = SpeakerMessage.extract(from: &plain) {
            count += 1
            let cseq = message.cseq.map { "CSeq: \($0)\r\n" } ?? ""
            if let response = try? channel.encrypt(Data("RTSP/1.0 200 OK\r\n\(cseq)Content-Length: 0\r\n\r\n".utf8)) {
                connection.send(content: response, completion: .idempotent)
            }
            handler(message)
        }
    }
}

/// A message from the speaker. When its center is touched, the type is "sendMediaRemoteCommand"
/// and the value is "play" or "paus".
struct SpeakerMessage {
    var cseq: String?
    var type = "", value = ""
    /// The speaker picks "play" or "paus" from what it believes, which may be wrong: it doesn't know
    /// that the music was paused on the Mac. So both mean the same thing to us.
    var isTouch: Bool { type == "sendMediaRemoteCommand" && ["play", "paus"].contains(value) }

    /// Removes a complete message from the start of `received`, or returns `nil` if part of it is missing.
    static func extract(from received: inout Data) -> SpeakerMessage? {
        guard let end = received.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        var message = SpeakerMessage(), size = 0
        for line in String(decoding: received[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n") {
            let pair = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            switch pair[0].lowercased() {
            case "cseq": message.cseq = pair[1]
            case "content-length": size = max(Int(pair[1]) ?? 0, 0)
            default: break
            }
        }
        guard received[end.upperBound...].count >= size else { return nil }
        let body = Data(received[end.upperBound...].prefix(size))
        received = Data(received[end.upperBound...].dropFirst(size))
        if let content = try? PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any] {
            message.type = content["type"] as? String ?? ""
            message.value = content["value"] as? String ?? ""
        }
        return message
    }
}
