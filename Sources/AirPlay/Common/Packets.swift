import Foundation

/// The format we send: 44,100 Hz, 16-bit, stereo, in packets of 352 samples (8 ms).
public enum SendFormat {
    public static let sampleRate = 44_100
    public static let samplesPerPacket = 352
}

/// Builds the packets, byte by byte. On the network, the most significant byte goes first.
enum Packet {
    /// The sound: a 12-byte RTP header, then the data.
    static func audio(first: Bool, sequence: UInt16, position: UInt32, stream: UInt32, data: [UInt8]) -> [UInt8] {
        [0x80, first ? 0xE0 : 0x60] + bytes(sequence) + bytes(position) + bytes(stream) + data
    }

    /// Tells a speaker that the sound starts here. This byte is covered neither by the encryption
    /// nor by the tag, so we can change it for a single speaker without encrypting again.
    static func markFirst(_ packet: [UInt8]) -> [UInt8] {
        var packet = packet
        packet[1] |= 0x80
        return packet
    }

    /// Sync: "sample `playing` must come out at `time`".
    static func sync(first: Bool, playing: UInt32, time: UInt64, next: UInt32) -> [UInt8] {
        [first ? 0x90 : 0x80, 0xD4, 0x00, 0x07] + bytes(playing) + bytes(time) + bytes(next)
    }

    /// The same instruction in AirPlay 2: time in nanoseconds, and the identity of the clock to follow.
    static func syncPTP(first: Bool, playing: UInt32, time: UInt64, next: UInt32, clock: UInt64) -> [UInt8] {
        [first ? 0x90 : 0x80, 0xD7, 0x00, 0x06] + bytes(playing) + bytes(time) + bytes(next) + bytes(clock)
    }

    /// The clock: the speaker asks for the time to align with ours. We answer with
    /// its sending time, our receiving time and our answering time; it works out
    /// the travel time from them.
    static func clockResponse(to request: [UInt8], receivedAt: UInt64, sentAt: UInt64) -> [UInt8]? {
        guard request.count >= 32, request[0] == 0x80, request[1] == 0xD2 else { return nil }
        return [0x80, 0xD3] + request[2..<4] + [0, 0, 0, 0] + request[24..<32] + bytes(receivedAt) + bytes(sentAt)
    }

    /// The lost packets the speaker asks for.
    static func lost(in request: [UInt8]) -> [UInt16]? {
        guard request.count >= 8, request[0] == 0x80, request[1] == 0xD5 else { return nil }
        let start = UInt16(request[4]) << 8 | UInt16(request[5])
        let count = min(UInt16(request[6]) << 8 | UInt16(request[7]), 512)
        return (0..<count).map { start &+ $0 }
    }

    /// For FLUSH: "forget everything before this packet".
    static func flushInfo(sequence: UInt16, position: UInt32) -> String { "seq=\(sequence);rtptime=\(position)" }

    static func resend(of packet: [UInt8]) -> [UInt8] { [0x80, 0xD6, 0x00, 0x01] + packet }

    static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }
}

/// Time in 64 bits: seconds in the upper half, the fraction in the lower half.
func ntpTime(_ seconds: Double) -> UInt64 { UInt64(seconds * 4_294_967_296) }

/// ALAC is Apple's lossless format. It has an "uncompressed" mode: a few
/// header bits, then the raw samples. It's heavier, but we can write it ourselves.
enum ALAC {
    static func pack(_ samples: ArraySlice<Int16>) -> [UInt8] {
        precondition(samples.count == SendFormat.samplesPerPacket * 2)
        var bits = BitWriter(capacity: samples.count * 2 + 8)
        bits.add(1, width: 3)   // a stereo block
        bits.add(0, width: 4)   // block number
        bits.add(0, width: 12)  // reserved
        bits.add(0, width: 1)   // usual size, so not specified
        bits.add(0, width: 2)   // no bytes set aside
        bits.add(1, width: 1)   // uncompressed
        for sample in samples { bits.add(UInt32(UInt16(bitPattern: sample)), width: 16) }
        bits.add(7, width: 3)  // end
        return bits.finish()
    }
}

/// Writes numbers whose size isn't a multiple of 8 bits.
private struct BitWriter {
    private var output: [UInt8] = []
    private var pending: UInt32 = 0
    private var count = 0

    init(capacity: Int) { output.reserveCapacity(capacity) }

    mutating func add(_ value: UInt32, width bits: Int) {
        pending = pending << bits | value
        count += bits
        while count >= 8 {
            count -= 8
            output.append(UInt8(truncatingIfNeeded: pending >> count))
        }
    }

    mutating func finish() -> [UInt8] {
        if count > 0 { add(0, width: 8 - count) }
        return output
    }
}
