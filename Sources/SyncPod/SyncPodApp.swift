import SwiftUI

/// The app: an icon in the menu bar, and no main window.
@main
struct SyncPodApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra("SyncPod", systemImage: delegate.streamer.state == .streaming ? "hifispeaker.2.fill" : "hifispeaker.2") {
            WindowView(streamer: delegate.streamer)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let streamer = Streamer()
    private var signals: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        setvbuf(stdout, nil, _IONBF, 0)
        // Asleep, the Mac can no longer give the time or the sound: better to close cleanly.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [streamer] _ in
            Task { @MainActor in await streamer.stop() }
        }
        // Ctrl-C, or a stop requested from the Terminal, goes through the same exit as "Quit".
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [streamer] in streamer.quit() }
            source.resume()
            signals.append(source)
        }
    }

    /// When macOS is the one asking to quit (logging out, Dock), we first say
    /// goodbye to the speakers and give the Mac its sound back.
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard streamer.state != .stopped else { return .terminateNow }
        Task {
            await streamer.stop()
            app.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
