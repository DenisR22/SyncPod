import AudioToolbox
import AVFAudio
import CoreAudio
import Foundation

/// What we want to listen to.
public enum Source: Sendable {
    case wholeMac
    case process(pid_t)
}

public enum CaptureError: LocalizedError {
    case coreAudio(step: String, code: OSStatus)
    case processWithoutAudio(pid_t)
    case unreadableFormat

    public var errorDescription: String? {
        switch self {
        case .coreAudio(let step, let code): String(localized: "Core Audio failed: \(step) (code \(String(code)))")
        case .processWithoutAudio(let pid): String(localized: "Process \(String(pid)) has no open audio output")
        case .unreadableFormat: String(localized: "Unexpected audio format")
        }
    }
}

/// Captures the sound of one app, or of the whole Mac.
///
/// Three Core Audio objects fit together:
///   1. the "tap": a branch placed on the apps' output;
///   2. a private virtual device, which makes this tap readable like a microphone;
///   3. a callback, called for each small block of sound.
public final class AudioCapture {
    public let format: AVAudioFormat

    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var callback: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "syncpod.capture", qos: .userInteractive)

    /// - Parameter muted: turns off the normal output during the capture, so that
    ///   the sound isn't heard on both the Mac and the HomePods.
    public init(source: Source, muted: Bool) throws {
        // 1. The tap.
        let description: CATapDescription
        switch source {
        case .wholeMac:
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        case .process(let pid):
            description = CATapDescription(stereoMixdownOfProcesses: [try Self.audioObject(for: pid)])
        }
        description.name = "SyncPod"
        description.isPrivate = true
        description.muteBehavior = muted ? .mutedWhenTapped : .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check("creating the tap", AudioHardwareCreateProcessTap(description, &tap))

        // 2. The virtual device that contains this tap.
        var device = AudioObjectID(kAudioObjectUnknown)
        do {
            var streamDescription = try Self.tapFormat(tap)
            guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
                throw CaptureError.unreadableFormat
            }
            let settings: [String: Any] = [
                kAudioAggregateDeviceNameKey: "SyncPod capture",
                kAudioAggregateDeviceUIDKey: "syncpod.capture.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [kAudioSubTapUIDKey: description.uuid.uuidString,
                     kAudioSubTapDriftCompensationKey: true] as [String: Any]
                ],
            ]
            try check("creating the virtual device",
                      AudioHardwareCreateAggregateDevice(settings as CFDictionary, &device))
            self.format = format
        } catch {
            AudioHardwareDestroyProcessTap(tap)
            throw error
        }
        self.tap = tap
        self.device = device
    }

    deinit { stop() }

    /// 3. Starts the capture. `handler` is called dozens of times per second.
    /// The buffer is only valid during the call: copy it to keep it.
    /// The second argument is the capture time of the first sample, in seconds.
    public func start(_ handler: @escaping (AVAudioPCMBuffer, Double) -> Void) throws {
        let format = self.format
        try check("installing the callback",
                  AudioDeviceCreateIOProcIDWithBlock(&callback, device, queue) { _, input, time, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input) else { return }
            handler(buffer, AVAudioTime.seconds(forHostTime: time.pointee.mHostTime))
        })
        try check("starting", AudioDeviceStart(device, callback))
    }

    /// Undoes everything in reverse order. Can be called more than once.
    public func stop() {
        if let callback {
            AudioDeviceStop(device, callback)
            AudioDeviceDestroyIOProcID(device, callback)
            self.callback = nil
        }
        if device != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(device)
            device = AudioObjectID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: - Questions for Core Audio

    /// Core Audio doesn't use PIDs: it has its own number for each app that plays sound.
    private static func audioObject(for pid: pid_t) throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check("finding the process", AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object))
        guard object != kAudioObjectUnknown else { throw CaptureError.processWithoutAudio(pid) }
        return object
    }

    private static func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check("reading the format",
                  AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format))
        return format
    }
}

private func check(_ step: String.LocalizationValue, _ code: OSStatus) throws {
    guard code == noErr else { throw CaptureError.coreAudio(step: String(localized: step), code: code) }
}
