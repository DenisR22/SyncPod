import AirPlay
import AppKit
import Capture
import Foundation
import Observation

/// A row in the window: a HomePod, what you want it to do, and what it's really doing.
struct SpeakerRow: Identifiable {
    enum State: Equatable { case idle, connecting, playing, failed(String) }

    let found: FoundSpeaker
    var isPresent = true    // visible on the network
    var isSelected: Bool    // the checkbox
    var volume: Double      // what the slider shows
    var sentVolume: Double? // what the speaker received
    var sentAt: ContinuousClock.Instant?
    var state = State.idle
    var id: String { found.name }
    /// The mini advertises "AudioAccessory5,x"; the two generations of the large one, "1,x" and "6,x".
    var icon: String { found.model?.hasPrefix("AudioAccessory5,") == true ? "homepod.mini.fill" : "homepod.fill" }

    var hasFailed: Bool { if case .failed = state { true } else { false } }

    /// The speaker reports a volume we didn't give it: someone touched + or - (or asked Siri).
    /// During a change and just after, its answer may be out of date: we wait for the next one, a second later.
    func isManualChange(reported: Double, now: ContinuousClock.Instant = .now) -> Bool {
        guard state == .playing, sentVolume == volume, reported != volume else { return false }
        return sentAt.map { $0.duration(to: now) > .milliseconds(1500) } ?? true
    }
}

/// The app's conductor. The interface only changes what we *want* (selection, volumes);
/// `reconcile` then brings each speaker closer to that wish, one action at a time.
@MainActor @Observable
final class Streamer {
    enum State { case stopped, preparing, streaming, stopping }

    private(set) var state = State.stopped
    private(set) var speakers: [SpeakerRow] = []
    private(set) var errorMessage: String?
    /// Linked volume: one setting for all the speakers, shared with the Mac's volume keys.
    private(set) var isLinked = Preferences.isLinked
    private(set) var sharedVolume = Preferences.sharedVolume
    /// The speaker whose buttons unlinked the volumes.
    private(set) var unlinkedBy: String?

    private let source: Source
    private var macVolume: MacVolume?
    private var session: AirPlay2Stream?
    private var capture: AudioCapture?
    private var captureRequested = false
    private var actions: [String: Task<Void, Never>] = [:]
    private var stopInProgress: Task<Void, Never>?
    private var activity: NSObjectProtocol?

    /// - Parameter speakers: a ready-made list; nothing is searched for on the network then.
    init(source: Source = .wholeMac, speakers: [SpeakerRow]? = nil) {
        self.source = source
        if let speakers { self.speakers = speakers; return }
        // If we only capture one app, the rest of the Mac can still be heard, so we leave its volume alone.
        if case .wholeMac = source {
            let macVolume = MacVolume()
            macVolume.onChange = { [weak self] in self?.adjustAll(volume: $0, fromMac: true) }
            self.macVolume = macVolume
        }
        Task { [weak self] in
            while true {
                for await list in homePodsOnNetwork() { self?.refresh(list) }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: - What the interface asks for

    func start() {
        guard state == .stopped else { return }
        errorMessage = nil
        do { session = try AirPlay2Stream(verbose: true) } catch {
            errorMessage = error.localizedDescription
            return
        }
        state = .preparing
        // Without a window, macOS would slow down our timers, and the Mac could fall asleep mid-song.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Streaming audio")
        for i in speakers.indices { speakers[i].state = .idle }
        for row in speakers { reconcile(row.id) }
    }

    func stop() async {
        if let stopInProgress { return await stopInProgress.value }
        guard let session else { return }
        state = .stopping
        macVolume?.restore()  // before giving it back its sound
        capture?.stop()  // the Mac gets its own sound back right away
        let task = Task {
            for action in actions.values { await action.value }
            capture?.stop()  // in case it started in the meantime
            capture = nil
            captureRequested = false
            print(await session.close(lettingFinish: false).summary)
            self.session = nil
            for i in speakers.indices {
                speakers[i].sentVolume = nil
                if !speakers[i].hasFailed { speakers[i].state = .idle }
            }
            speakers.removeAll { !$0.isPresent }
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
            stopInProgress = nil
            state = .stopped
        }
        stopInProgress = task
        await task.value
    }

    /// Stop first, quit second. The other way around, the app hangs: `terminate` holds
    /// the main queue while waiting for a stop that needs that very queue.
    func quit() {
        Task {
            await stop()
            NSApp.terminate(nil)
        }
    }

    func select(_ id: String, _ isSelected: Bool) {
        update(id) {
            $0.isSelected = isSelected
            if $0.hasFailed { $0.state = .idle }  // selecting it again means trying again
        }
        Preferences.selected = Set(speakers.filter(\.isSelected).map(\.id))
        reconcile(id)
    }

    /// A single speaker. That always means leaving linked mode.
    func adjust(_ id: String, volume: Double) {
        if isLinked { unlink() }
        update(id) { $0.volume = volume }
        Preferences.volumes[id] = volume
        reconcile(id)
    }

    /// All the speakers, as long as they're linked.
    func adjustAll(volume: Double, fromMac: Bool = false) {
        guard isLinked else { return }
        sharedVolume = volume
        Preferences.sharedVolume = volume
        if !fromMac, state == .streaming { macVolume?.adjust(volume) }
        for id in speakers.map(\.id) {
            update(id) { $0.volume = volume }
            Preferences.volumes[id] = volume
            reconcile(id)
        }
    }

    /// Linking again aligns everyone with the quietest speaker: never a surprise increase.
    func setLinked(_ linked: Bool) {
        guard linked != isLinked else { return }
        guard linked else { return unlink() }
        isLinked = true
        Preferences.isLinked = true
        unlinkedBy = nil
        let selected = speakers.filter(\.isSelected)
        adjustAll(volume: (selected.isEmpty ? speakers : selected).map(\.volume).min() ?? sharedVolume)
    }

    private func unlink(by id: String? = nil) {
        isLinked = false
        Preferences.isLinked = false
        unlinkedBy = id
        macVolume?.restore()  // the Mac's keys only control the Mac again
    }

    // MARK: - Bringing reality closer to the wish

    private enum Action { case open, close, volume(Double) }

    private func nextAction(_ id: String) -> Action? {
        guard state == .preparing || state == .streaming, let row = row(id) else { return nil }
        switch (row.isSelected, row.state) {
        case (true, .idle): return .open
        case (false, .playing): return .close
        case (true, .playing) where row.sentVolume != row.volume: return .volume(row.volume)
        default: return nil
        }
    }

    /// A single task per speaker. While it works, you can select, deselect and move
    /// the slider: it reads the wish again after each action, and only keeps the last volume.
    private func reconcile(_ id: String) {
        guard actions[id] == nil else { return }
        actions[id] = Task {
            while let action = nextAction(id) { await run(action, on: id) }
            actions[id] = nil
            stopIfNobodyLeft()
        }
    }

    private func run(_ action: Action, on id: String) async {
        guard let session, let row = row(id) else { return }
        do {
            switch action {
            case .open:
                update(id) { $0.state = .connecting }
                try await session.addSpeaker(row.found, volume: row.volume) { [weak self] in
                    Task { @MainActor in self?.lost(id) }
                } onVolume: { [weak self] volume in
                    DispatchQueue.main.async { self?.followButtons(id, volume: volume) }
                } onTouch: { [weak self] in
                    DispatchQueue.main.async { self?.playPause() }
                }
                update(id) { $0.state = .playing; $0.sentVolume = row.volume; $0.sentAt = .now }
                try await startCapture(to: session)
            case .close:
                await session.removeSpeaker(id)
                update(id) { $0.state = .idle; $0.sentVolume = nil }
            case .volume(let volume):
                try await session.adjust(volume: volume, for: id)
                update(id) { $0.sentVolume = volume; $0.sentAt = .now }
            }
        } catch let captureError as CaptureError {
            self.errorMessage = captureError.localizedDescription
            Task { await stop() }
        } catch {
            update(id) { $0.state = .failed(error.localizedDescription) }
            await session.removeSpeaker(id)
        }
    }

    /// The capture starts as soon as one speaker is ready, and only once: it mutes the Mac.
    private func startCapture(to session: AirPlay2Stream) async throws {
        guard !captureRequested, state == .preparing else { return }
        captureRequested = true
        capture = try await Self.makeCapture(source, to: session)
        guard state == .preparing else { return }
        state = .streaming
        if isLinked { macVolume?.adjust(sharedVolume) }
    }

    private nonisolated static func makeCapture(_ source: Source, to session: AirPlay2Stream) async throws -> AudioCapture {
        let capture = try AudioCapture(source: source, muted: true)
        guard let converter = Converter(from: capture.format, sampleRate: Double(SendFormat.sampleRate)) else {
            throw CaptureError.unreadableFormat
        }
        try capture.start { block, time in session.add(converter.convert(block), capturedAt: time) }
        return capture
    }

    /// The speaker reports its volume every second. A change made on it takes priority: the slider follows, we
    /// send nothing back since it's already applied, and all the speakers are unlinked.
    func followButtons(_ id: String, volume: Double) {
        guard let row = row(id), row.isManualChange(reported: volume) else { return }
        if isLinked { unlink(by: id) }
        update(id) { $0.volume = volume; $0.sentVolume = volume }
        Preferences.volumes[id] = volume
    }

    /// Someone touched the top of a speaker: pause or resume the app that plays on the Mac.
    private func playPause() {
        guard state == .streaming, let session else { return }
        guard MediaRemote.togglePlayPause() else { return print("macOS refused the play/pause command") }
        session.playPauseToggled()
    }

    private func lost(_ id: String) {
        guard let session, row(id)?.state == .playing else { return }
        update(id) { $0.state = .failed(String(localized: "Not responding")) }
        Task {
            await session.removeSpeaker(id)
            stopIfNobodyLeft()
        }
    }

    /// With no speaker left, we stop: otherwise the Mac would stay muted for nothing.
    private func stopIfNobodyLeft() {
        guard state == .preparing || state == .streaming, actions.isEmpty else { return }
        if !speakers.contains(where: { $0.isSelected && !$0.hasFailed }) { Task { await stop() } }
    }

    // MARK: - The list

    private func refresh(_ allFound: [FoundSpeaker]) {
        var list = allFound.map { found in
            guard var known = row(found.name) else {
                return SpeakerRow(found: found, isSelected: Preferences.selected?.contains(found.name) ?? true,
                                  volume: isLinked ? sharedVolume : Preferences.volumes[found.name] ?? 15)
            }
            known.isPresent = true
            return known
        }
        // A speaker that is playing stays in the list even if Bonjour loses it for a moment.
        for var row in speakers where session != nil && row.state != .idle && !list.contains(where: { $0.id == row.id }) {
            row.isPresent = false
            list.append(row)
        }
        speakers = list
    }

    private func row(_ id: String) -> SpeakerRow? { speakers.first { $0.id == id } }

    private func update(_ id: String, _ change: (inout SpeakerRow) -> Void) {
        guard let index = speakers.firstIndex(where: { $0.id == id }) else { return }
        change(&speakers[index])
    }
}

/// What the app remembers from one time to the next.
enum Preferences {
    static var selected: Set<String>? {
        get { UserDefaults.standard.stringArray(forKey: "selected").map(Set.init) }
        set { UserDefaults.standard.set(newValue.map(Array.init), forKey: "selected") }
    }
    static var volumes: [String: Double] {
        get { UserDefaults.standard.dictionary(forKey: "volumes") as? [String: Double] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "volumes") }
    }
    static var isLinked: Bool {
        get { UserDefaults.standard.object(forKey: "linked") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "linked") }
    }
    /// The first time, we start from the quietest speaker.
    static var sharedVolume: Double {
        get { UserDefaults.standard.object(forKey: "sharedVolume") as? Double ?? volumes.values.min() ?? 15 }
        set { UserDefaults.standard.set(newValue, forKey: "sharedVolume") }
    }
}
