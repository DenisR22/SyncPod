import Foundation

/// Places the captured sound on a timeline: sample number N matches
/// the time `start + N / 44,100`. This is what lets us tell the speaker
/// "play this sample at this time".
struct Timeline {
    private(set) var start: Double?
    private(set) var total = 0  // samples stored since the start
    private(set) var silences = 0  // including silence we added
    /// Samples added or removed one at a time to follow the clock.
    private(set) var corrections = 0
    private var averageGap = 0.0
    private var pending: [Int16] = []

    private static let sampleRate = Double(SendFormat.sampleRate)
    /// Beyond a 50 ms gap between the time and the count, we realign.
    private static let tolerance = 2205
    /// When the source goes quiet, we stay this far behind the current time (0.1 s).
    private static let margin = 0.1

    func position(at time: Double) -> Int? {
        start.map { Int(((time - $0) * Self.sampleRate).rounded()) }
    }

    mutating func add(_ samples: [Int16], capturedAt time: Double) {
        if start == nil { start = time }
        let gap = position(at: time)! - total
        if gap > Self.tolerance { silence(gap) }
        // Too far ahead: we skip this block and let time catch up.
        if gap < -Self.tolerance { return }
        pending += samples
        total += samples.count / 2
        if abs(gap) <= Self.tolerance { follow(gap) }
    }

    /// The audio clock and the Mac's clock don't tick at exactly the same rate. As soon as the average
    /// gap exceeds half a millisecond, we duplicate or remove one sample: you can't hear it,
    /// whereas waiting would force a 50 ms jump.
    private mutating func follow(_ gap: Int) {
        averageGap += (Double(gap) - averageGap) * 0.02
        guard abs(averageGap) > 22, pending.count >= 4 else { return }
        if averageGap > 0 {
            pending += Array(pending.suffix(2))
            total += 1
            averageGap -= 1
        } else {
            pending.removeLast(2)
            total -= 1
            averageGap += 1
        }
        corrections += 1
    }

    mutating func fill(until now: Double) {
        guard let end = position(at: now - Self.margin) else { return }
        if end > total { silence(end - total) }
    }

    mutating func nextPacket() -> ArraySlice<Int16>? {
        let size = SendFormat.samplesPerPacket * 2
        guard pending.count >= size else { return nil }
        let packet = pending.prefix(size)
        pending.removeFirst(size)
        return ArraySlice(Array(packet))
    }

    private mutating func silence(_ count: Int) {
        pending += [Int16](repeating: 0, count: count * 2)
        total += count
        silences += count
    }
}
