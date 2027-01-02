import Foundation

/// What happened during a stream.
public struct Report: Sendable {
    public var packets = 0, resent = 0, sendErrors = 0
    public var timeRequests = 0, events = 0
    /// Packets with something other than silence, and the largest amplitude (0 to 1).
    public var audible = 0, peak = 0.0
    /// Silence added to stay on time, in seconds.
    public var addedSilence = 0.0
    /// Samples added or removed one at a time to follow the clock.
    public var corrections = 0

    /// Details for each speaker (AirPlay 2).
    public var speakers: [Detail] = []

    public struct Detail: Sendable {
        public let name: String
        public var resent = 0, sendErrors = 0, timeRequests = 0
        /// Longest time without a time request, and time since the last one, in seconds.
        public var longestGap = 0.0, sinceLast = 0.0
    }

    mutating func count(_ block: ArraySlice<Int16>) {
        let maximum = block.reduce(0) { max($0, abs(Int($1))) }
        packets += 1
        if maximum > 0 { audible += 1 }
        peak = max(peak, Double(maximum) / 32768)
    }

    public var summary: String {
        var text = """
            Done: \(packets) packets sent, \(resent) resent, \(sendErrors) send errors, \(timeRequests) time requests, \(events) events
            Sound: \(audible) non-silent packets, peak \(String(format: "%.2f", peak)), \
            \(String(format: "%.2f", addedSilence)) s of silence added, \(corrections) micro-corrections
            """
        for e in speakers {
            text += "\n  \(e.name): \(e.timeRequests) time requests (never more than "
                + String(format: "%.2f s apart, the last one %.2f s ago", e.longestGap, e.sinceLast)
                + "), \(e.resent) packets resent, \(e.sendErrors) send errors"
        }
        if audible == 0 { text += "\nNothing but silence: no app was playing, or audio capture isn't allowed." }
        return text
    }
}

/// The other way around: reads "volume: -22.5" and returns 25%. Returns `nil` if it isn't a volume.
func parseVolume(_ body: Data) -> Double? {
    let text = String(decoding: body, as: UTF8.self)
    guard text.hasPrefix("volume:"),
          let decibels = Double(text.dropFirst("volume:".count).trimmingCharacters(in: .whitespacesAndNewlines)),
          (-144...0).contains(decibels) else { return nil }
    return max(0, 100 * (1 + decibels / 30))
}

/// Volume goes from -30 (quiet) to 0 (maximum); -144 mutes the sound.
func volumeBody(_ percent: Double) -> Data {
    let decibels = percent <= 0 ? -144 : -30 + 30 * min(percent, 100) / 100
    return Data(String(format: "volume: %.6f\r\n", decibels).utf8)
}
