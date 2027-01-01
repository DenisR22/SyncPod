import Foundation
import Network

/// A speaker found on the network.
public struct FoundSpeaker: Identifiable, Hashable, Sendable {
    public let name: String
    public let endpoint: NWEndpoint
    public var model: String? = nil  // "AudioAccessory5,1"
    public var id: String { name }
}

/// Bonjour, continuously: a new list each time a HomePod comes or goes.
/// The stream ends if the search fails; just start it again.
public func homePodsOnNetwork() -> AsyncStream<[FoundSpeaker]> {
    AsyncStream { continuation in
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_airplay._tcp", domain: "local."), using: .tcp)
        browser.browseResultsChangedHandler = { results, _ in
            var allFound: [String: FoundSpeaker] = [:]
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint,
                      case .bonjour(let record) = result.metadata, isHomePod(model: record["model"]) else { continue }
                allFound[name] = FoundSpeaker(name: name, endpoint: result.endpoint, model: record["model"])
            }
            continuation.yield(allFound.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        }
        browser.stateUpdateHandler = { if case .failed = $0 { continuation.finish() } }
        continuation.onTermination = { _ in browser.cancel() }
        browser.start(queue: DispatchQueue(label: "syncpod.browser"))
    }
}

/// HomePods advertise themselves as "AudioAccessory5,1". Apple TVs and Macs ask for an on-screen
/// code, which SyncPod can't handle.
func isHomePod(model: String?) -> Bool { model?.hasPrefix("AudioAccessory") == true }
