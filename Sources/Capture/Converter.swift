import AVFAudio

/// Converts from the capture format (48,000 Hz, floating point) to the sending format
/// (44,100 Hz, 16-bit integers). Keeps some state between blocks to avoid clicks.
public final class Converter {
    private let converter: AVAudioConverter
    private let output: AVAudioFormat

    public init?(from input: AVAudioFormat, sampleRate: Double) {
        guard let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 2, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.output = output
        self.converter = converter
    }

    /// Returns alternating samples: left, right, left, right…
    public func convert(_ block: AVAudioPCMBuffer) -> [Int16] {
        let capacity = AVAudioFrameCount(Double(block.frameLength) * output.sampleRate / block.format.sampleRate) + 64
        guard let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return [] }
        var given = false
        converter.convert(to: result, error: nil) { _, state in
            if given { state.pointee = .noDataNow; return nil }
            given = true
            state.pointee = .haveData
            return block
        }
        return Array(UnsafeBufferPointer(start: result.int16ChannelData![0], count: Int(result.frameLength) * 2))
    }
}
