import Foundation
import Network
import Synchronization

public enum AirPlayError: LocalizedError {
    case notFound(String)
    case connection(String)
    case refused(message: String, code: Int, reason: String)
    case unreadableResponse
    case pairing(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let name): String(localized: "Speaker “\(name)” not found on the network")
        case .connection(let reason): String(localized: "Couldn't connect: \(reason)")
        case .refused(let message, let code, let reason): String(localized: "\(message) refused: \(String(code)) \(reason)")
        case .unreadableResponse: String(localized: "Unreadable response")
        case .pairing(let reason): String(localized: "Couldn't pair: \(reason)")
        }
    }
}

/// An RTSP response. Same shape as a web response:
///
///     RTSP/1.0 200 OK
///     CSeq: 1
///     Content-Length: 0
///
public struct RTSPResponse: Sendable {
    public let code: Int
    public let reason: String
    public let headers: [String: String]  // lowercase names
    public let body: Data

    /// Extracts a response from the start of `received`, or returns `nil` if part of it is missing.
    /// TCP delivers a stream of bytes, with no regard for where messages end.
    static func extract(from received: inout Data) throws -> RTSPResponse? {
        guard let end = received.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let text = String(data: received[received.startIndex..<end.lowerBound], encoding: .utf8) else {
            throw AirPlayError.unreadableResponse
        }
        let lines = text.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ", maxSplits: 2)
        guard status.count >= 2, status[0].hasPrefix("RTSP/"), let code = Int(status[1]) else {
            throw AirPlayError.unreadableResponse
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        let size = Int(headers["content-length"] ?? "0") ?? 0
        guard (0...1_000_000).contains(size) else { throw AirPlayError.unreadableResponse }
        guard received.distance(from: end.upperBound, to: received.endIndex) >= size else { return nil }
        let bodyEnd = received.index(end.upperBound, offsetBy: size)
        let body = Data(received[end.upperBound..<bodyEnd])
        received = Data(received[bodyEnd...])
        return RTSPResponse(code: code, reason: status.count > 2 ? String(status[2]) : "",
                            headers: headers, body: body)
    }

    /// Reads "server_port=123" from a Transport header.
    func port(_ name: String) -> UInt16? {
        for part in (headers["transport"] ?? "").split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2, pair[0] == name { return UInt16(pair[1]) }
        }
        return nil
    }
}

/// The conversation with the speaker: one request, one response, in order.
actor RTSPClient {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "syncpod.rtsp")
    private var received = Data(), raw = Data()
    private var cseq = 0
    private let verbose: Bool
    private let label: String  // to tell them apart when several speakers respond
    /// The last request in the queue.
    private var latest: Task<RTSPResponse, Error>?

    /// Added to every request. Without an "AirPlay/…" User-Agent, the HomePod answers 403.
    private var commonHeaders: [String: String] = ["User-Agent": "AirPlay/550.10"]

    /// Once set, the whole conversation is encrypted (AirPlay 2).
    private var channel: EncryptedChannel?

    init(to speaker: NWEndpoint, verbose: Bool, label: String = "") {
        self.label = label
        let parameters = NWParameters.tcp
        // IPv4 only: the audio packets will go to the same address.
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        connection = NWConnection(to: speaker, using: parameters)
        self.verbose = verbose
    }

    func addCommonHeaders(_ headers: [String: String]) { commonHeaders.merge(headers) { $1 } }

    func encrypt(with channel: EncryptedChannel) { self.channel = channel }

    /// Opens the connection and returns the addresses of both sides.
    func connect(timeout: Double = 30) async throws -> (local: String, remote: String) {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let pending = SingleResponse(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: pending.finish(.success(()))
                case .failed(let error): pending.finish(.failure(AirPlayError.connection("\(error)")))
                case .waiting(let error): print("Waiting for the network (\(error)). Allow “Local Network” if macOS asks.")
                default: break
                }
            }
            connection.start(queue: queue)
            // Until "Local Network" access is granted, nothing arrives, not even an error.
            queue.asyncAfter(deadline: .now() + 3) {
                if !pending.isFinished { print("Still waiting. If macOS asks for access to the local network, allow it.") }
            }
            queue.asyncAfter(deadline: .now() + timeout) { pending.finish(.failure(AirPlayError.connection(String(localized: "timed out")))) }
        }
        guard let local = Self.address(connection.currentPath?.localEndpoint),
              let remote = Self.address(connection.currentPath?.remoteEndpoint) else {
            throw AirPlayError.connection(String(localized: "unknown address"))
        }
        return (local, remote)
    }

    /// Each request waits for the previous one to finish. Otherwise, a volume change during
    /// a keep-alive would mix up the two responses.
    func request(_ method: String, _ uri: String, headers: [String: String] = [:],
                 type: String? = nil, body: Data = Data()) async throws -> RTSPResponse {
        let task = Task { [previous = latest] in
            _ = await previous?.result
            return try await exchange(method, uri, headers: headers, type: type, body: body)
        }
        latest = task
        return try await task.value
    }

    private func exchange(_ method: String, _ uri: String, headers: [String: String],
                          type: String?, body: Data) async throws -> RTSPResponse {
        cseq += 1
        var text = "\(method) \(uri) RTSP/1.0\r\nCSeq: \(cseq)\r\n"
        for (name, value) in commonHeaders.merging(headers, uniquingKeysWith: { $1 }).sorted(by: { $0.key < $1.key }) {
            text += "\(name): \(value)\r\n"
        }
        if let type { text += "Content-Type: \(type)\r\nContent-Length: \(body.count)\r\n" }
        text += "\r\n"
        let message = Data(text.utf8) + body
        try await write(try channel?.encrypt(message) ?? message)

        // With no response after 10 s, we cut the connection: the pending read then fails cleanly.
        let timeout = DispatchWorkItem { [connection] in connection.cancel() }
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)
        defer { timeout.cancel() }
        while true {
            if let response = try RTSPResponse.extract(from: &received) {
                if verbose, method != "GET_PARAMETER" { print("  \(label)\(method) → \(response.code) \(response.reason)") }
                guard response.code == 200 else {
                    throw AirPlayError.refused(message: method, code: response.code, reason: response.reason)
                }
                return response
            }
            raw.append(try await read())
            if channel == nil {
                received.append(raw)
                raw = Data()
            } else {
                received.append(try channel!.decrypt(&raw))
            }
        }
    }

    nonisolated func close() { connection.cancel() }

    private func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func read() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? AirPlayError.connection(String(localized: "closed by the speaker")))
                }
            }
        }
    }

    private static func address(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(.ipv4(let ip), _) = endpoint else { return nil }
        return "\(ip)".components(separatedBy: "%")[0]
    }
}

/// Bonjour: finds the speaker by its name.
/// AirPlay 1 advertises "AABBCCDDEEFF@Kitchen", AirPlay 2 just "Kitchen".
public func findSpeaker(_ name: String, version: Int = 1) async throws -> NWEndpoint {
    let browser = NWBrowser(for: .bonjour(type: version == 1 ? "_raop._tcp" : "_airplay._tcp", domain: "local."), using: .tcp)
    let queue = DispatchQueue(label: "syncpod.bonjour")
    defer { browser.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
        let pending = SingleResponse(continuation)
        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                guard case .service(let advertised, _, _, _) = result.endpoint else { continue }
                let shown = version == 1 ? advertised.split(separator: "@", maxSplits: 1).last.map(String.init) ?? "" : advertised
                if normalize(shown) == normalize(name) { pending.finish(.success(result.endpoint)) }
            }
        }
        browser.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 30) { pending.finish(.failure(AirPlayError.notFound(name))) }
    }
}

/// To accept "Kid's Room" with a straight or a curly apostrophe.
private func normalize(_ text: String) -> String {
    text.lowercased().replacingOccurrences(of: "’", with: "'").precomposedStringWithCanonicalMapping
}

/// Makes sure a wait gets only one response, even if the timeout and the result come together.
final class SingleResponse<T: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<T, Error>?>

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = Mutex(continuation) }

    var isFinished: Bool { continuation.withLock { $0 == nil } }

    func finish(_ result: Result<T, Error>) {
        let pending = continuation.withLock { value in
            defer { value = nil }
            return value
        }
        pending?.resume(with: result)
    }
}
