import Foundation

/// The same effect as the play/pause key: macOS passes the command to the app that is playing,
/// or to the last one that played.
///
/// This framework is private: Apple doesn't document it, and an update could break it.
/// The public alternatives need the Accessibility permission, or only control a few apps.
enum MediaRemote {
    private typealias SendCommand = @convention(c) (UInt32, CFDictionary?) -> Bool
    private static let togglePlayPauseCommand: UInt32 = 2

    private static let sendCommand: SendCommand? = {
        guard let framework = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW),
              let function = dlsym(framework, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(function, to: SendCommand.self)
    }()

    /// Returns false if macOS didn't accept the command.
    static func togglePlayPause() -> Bool { sendCommand?(togglePlayPauseCommand, nil) ?? false }
}
