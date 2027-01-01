import CoreAudio
import AudioToolbox
import Foundation

/// The Mac's volume, the one the keyboard keys control. While streaming, the Mac is muted, and this
/// volume doesn't change the captured sound: we borrow it as a remote, then put it back as it was.
@MainActor
final class MacVolume {
    /// Called when someone other than us changes the volume (0 to 100, 0 if the Mac is muted).
    var onChange: ((Double) -> Void)?

    private var device = AudioObjectID(kAudioObjectUnknown)
    private var previous: (volume: Float32, muted: UInt32)?  // not nil: borrowed
    private var latest = 0.0
    private var writtenAt = ContinuousClock.now
    private var listened: Set<AudioObjectID> = []

    private static let volume = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    private static let muted = address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
    private static let output = address(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal)

    init() {
        // Headphones plugged in while streaming: we give back the old device and borrow the new one.
        listen(AudioObjectID(kAudioObjectSystemObject), Self.output) { macVolume in
            guard macVolume.previous != nil else { return }
            let volume = macVolume.latest
            macVolume.restore()
            macVolume.adjust(volume)
        }
    }

    /// Only call during the capture: the Mac is then muted, whatever its volume.
    func adjust(_ percent: Double) {
        if previous == nil {
            guard let output: AudioObjectID = read(AudioObjectID(kAudioObjectSystemObject), Self.output),
                  let volume: Float32 = read(output, Self.volume) else { return }  // some displays have no volume
            device = output
            previous = (volume, read(output, Self.muted) ?? 0)
            if listened.insert(output).inserted {
                for address in [Self.volume, Self.muted] { listen(output, address) { $0.check(output) } }
            }
        }
        latest = percent
        writtenAt = .now
        write(Float32(percent / 100), Self.volume)
        if percent > 0 { write(UInt32(0), Self.muted) }
    }

    /// Restores the previous volume. Do it before stopping the capture, or the Mac would briefly play too loud.
    func restore() {
        guard let previous else { return }
        self.previous = nil
        if previous.muted != 0 { write(previous.muted, Self.muted) }
        write(previous.volume, Self.volume)
        if previous.muted == 0 { write(previous.muted, Self.muted) }
    }

    private func check(_ source: AudioObjectID) {
        // Just after our own change, it's our echo.
        guard previous != nil, source == device, writtenAt.duration(to: .now) > .milliseconds(300),
              let volume: Float32 = read(device, Self.volume) else { return }
        let mute: UInt32 = read(device, Self.muted) ?? 0
        let reading = mute != 0 ? 0 : Double(volume * 100).rounded()
        guard reading != latest else { return }
        latest = reading
        onChange?(reading)
    }

    // MARK: - Core Audio

    private static func address(_ property: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: property, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private func read<T: BitwiseCopyable & Numeric>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> T? {
        var address = address, value = T.zero, size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private func write<T: BitwiseCopyable>(_ value: T, _ address: AudioObjectPropertyAddress) {
        var address = address, value = value
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value)
    }

    private func listen(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ action: @escaping @MainActor (MacVolume) -> Void) {
        var address = address
        AudioObjectAddPropertyListenerBlock(object, &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
    }
}
