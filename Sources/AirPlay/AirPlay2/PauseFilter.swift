/// Makes a pause clean. The app that plays takes a moment to go quiet, often with a fade-out. Without
/// this, that leftover would come out of the speakers 2 s after the pause. So we replace it with silence.
///
/// It counts packets (8 ms each) rather than reading the time.
struct PauseFilter {
    private static let recent = 63  // 0.5 s
    private static let quiet = 13  // 0.1 s
    private static let longest = 250  // 2 s

    private var sinceSound = Int.max
    /// Not nil while we wait for the app to go quiet.
    private var waiting: (packets: Int, silent: Int)?

    /// Someone touched a speaker. Returns true if sound was playing, so this is a pause.
    mutating func touch() -> Bool {
        // Touched again right away: the music is coming back, so let it through.
        if waiting != nil {
            waiting = nil
            return false
        }
        guard sinceSound < Self.recent else { return false }
        waiting = (0, 0)
        sinceSound = .max
        return true
    }

    /// Call for every packet, in order.
    mutating func filter(_ block: ArraySlice<Int16>) -> ArraySlice<Int16> {
        let isSilent = block.allSatisfy { abs(Int($0)) < 16 }  // -66 dB: you can't hear it
        guard let (packets, silent) = waiting else {
            if !isSilent { sinceSound = 0 } else if sinceSound < .max { sinceSound += 1 }
            return block
        }
        let next = (packets: packets + 1, silent: isSilent ? silent + 1 : 0)
        // After 2 s, the sound comes from another app that is still playing: give it back.
        waiting = next.silent >= Self.quiet || next.packets >= Self.longest ? nil : next
        return ArraySlice(repeating: 0, count: block.count)
    }
}
