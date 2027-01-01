import SwiftUI

/// What opens under the menu bar icon, in the spirit of Control Center.
/// The glass comes from macOS: the window and the bottom buttons. The tiles on top aren't glass:
/// glass on glass becomes unreadable.
struct WindowView: View {
    let streamer: Streamer
    var loginItem = LoginItem()
    var version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String

    var body: some View {
        VStack(spacing: 10) {
            if streamer.speakers.isEmpty {
                SearchingView()
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: min(2, streamer.speakers.count)), spacing: 10) {
                    ForEach(streamer.speakers) { SpeakerTile(row: $0, streamer: streamer) }
                }
                VolumeView(streamer: streamer)
            }
            ForEach(messages, id: \.self) { message in
                Text(message).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6)
            }
            HStack(spacing: 10) {
                StreamButton(streamer: streamer)
                MoreMenu(streamer: streamer, loginItem: loginItem, version: version)
            }
        }
        .padding(12)
        .frame(width: 300)
        .onAppear { loginItem.refresh() }
    }

    private var messages: [String] {
        let speakers = streamer.speakers.compactMap { row in
            if case .failed(let message) = row.state { "\(row.id): \(message)" } else { nil as String? }
        }
        return [streamer.errorMessage].compactMap { $0 } + speakers + [loginItem.message].compactMap { $0 }
    }
}

private struct SearchingView: View {
    var body: some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Looking for HomePods…").fontWeight(.medium)
            Text("If they don't appear, allow SyncPod in System Settings > Privacy & Security > Local Network.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .tile()
    }
}

/// A speaker: the whole tile is a button. When lit, it's part of the stream.
private struct SpeakerTile: View {
    let row: SpeakerRow
    let streamer: Streamer

    var body: some View {
        Button {
            streamer.select(row.id, row.hasFailed || !row.isSelected)  // after an error, touching it means trying again
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                ZStack {
                    Circle().fill(row.isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                    if row.state == .connecting {
                        ProgressView().controlSize(.small).environment(\.colorScheme, .dark)
                    } else {
                        Image(systemName: row.hasFailed ? "exclamationmark" : "homepod.mini.fill")
                            .symbolRenderingMode(.monochrome).font(.system(size: 17))
                            .foregroundStyle(row.isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    }
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.id).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .tile(isLit: row.isSelected)
        }
        .buttonStyle(Pressable())
        .accessibilityLabel(row.id)
        .accessibilityValue(status)
        .accessibilityAddTraits(row.isSelected ? .isSelected : [])
    }

    private var status: String {
        switch row.state {
        case .failed: "Try Again"
        case _ where !row.isSelected: "Off"
        case .idle: "Ready"
        case .connecting: "Connecting…"
        case .playing: "Playing"
        }
    }
}

/// Linked, one slider for all the speakers. Unlinked, each has its own.
private struct VolumeView: View {
    let streamer: Streamer

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Volume").fontWeight(.semibold)
                Spacer()
                Toggle(isOn: Binding { streamer.isLinked } set: { streamer.setLinked($0) }) {
                    Label("Linked", systemImage: "link").font(.caption.weight(.medium))
                }
                .toggleStyle(Pill())
                .help("One volume for all speakers. While streaming, the Mac's volume keys control it too.")
            }
            if streamer.isLinked {
                BigSlider(name: "Speaker volume", volume: streamer.sharedVolume) { streamer.adjustAll(volume: $0) }
            } else {
                ForEach(streamer.speakers) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.id).font(.caption).foregroundStyle(.secondary)
                        BigSlider(name: "\(row.id) volume", volume: row.volume) { streamer.adjust(row.id, volume: $0) }
                    }
                    .disabled(!row.isSelected)
                }
                if let speaker = streamer.unlinkedBy {
                    Text("Unlinked: volume changed on “\(speaker)”.").font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .tile()
    }
}

/// A thick slider you can grab anywhere. macOS doesn't offer one, so we draw it;
/// for VoiceOver, it's an ordinary slider. On the keyboard: the arrows, 5 points at a time.
struct BigSlider: View {
    let name: String
    let volume: Double
    let adjust: (Double) -> Void
    @Environment(\.isEnabled) private var isActive

    static let height = 34.0

    var body: some View {
        GeometryReader { bounds in
            let width = bounds.size.width
            ZStack(alignment: .leading) {
                Rectangle().fill(.quaternary)
                Capsule().fill(.white).frame(width: Self.fillWidth(volume, width: width))
                Image(systemName: "speaker.wave.3.fill", variableValue: volume / 100)
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(.black.opacity(0.65))
                    .frame(width: 20).padding(.leading, 9)
                Text("\(Int(volume))").font(.caption.weight(.medium)).monospacedDigit()
                    .foregroundStyle(volume > 88 ? AnyShapeStyle(.black.opacity(0.65)) : AnyShapeStyle(.secondary))
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 12)
            }
            .clipShape(.capsule)
            .contentShape(.capsule)
            .gesture(DragGesture(minimumDistance: 0).onChanged { adjust(Self.volume(x: $0.location.x, width: width)) })
        }
        .frame(height: Self.height)
        .opacity(isActive ? 1 : 0.4)
        .focusable(isActive)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .downArrow, .upArrow]) { press in
            let delta = press.key == .rightArrow || press.key == .upArrow ? 5.0 : -5
            adjust(min(100, max(0, volume + delta)))
            return .handled
        }
        .accessibilityRepresentation { Slider(value: Binding { volume } set: { adjust($0.rounded()) }, in: 0...100, step: 5) { Text(name) } }
    }

    /// At 0, a round end remains under the icon: the useful travel starts after it.
    static func fillWidth(_ volume: Double, width: Double) -> Double {
        height + (width - height) * volume / 100
    }
    /// The reverse: the edge of the white follows the mouse.
    static func volume(x: Double, width: Double) -> Double {
        min(100, max(0, (x - height / 2) / (width - height) * 100)).rounded()
    }
}

private struct StreamButton: View {
    let streamer: Streamer

    var body: some View {
        Button {
            if streamer.state == .stopped { streamer.start() } else { Task { await streamer.stop() } }
        } label: {
            Label(title, systemImage: streamer.state == .stopped ? "play.fill" : "stop.fill")
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(TintedGlass())
        .keyboardShortcut(.defaultAction)
        .disabled(streamer.state == .stopping || streamer.state == .stopped && !streamer.speakers.contains(where: \.isSelected))
    }

    private var title: String {
        switch streamer.state {
        case .stopped: "Stream"
        case .preparing: "Cancel"
        case .streaming: "Stop"
        case .stopping: "Stopping…"
        }
    }
}

/// Rarely needed: login item, version, quit.
private struct MoreMenu: View {
    let streamer: Streamer
    let loginItem: LoginItem
    let version: String?

    var body: some View {
        Menu {
            if loginItem.isAvailable {
                Toggle("Open at login", isOn: Binding { loginItem.isActive } set: { loginItem.setActive($0) })
                Divider()
            }
            if let version { Text("SyncPod \(version)") }
            Button("Quit SyncPod") { streamer.quit() }.keyboardShortcut("q")
        } label: {
            Label("More options", systemImage: "ellipsis").labelStyle(.iconOnly)
                .font(.system(size: 14, weight: .semibold)).frame(width: 38, height: 38)
                .contentShape(.circle).glassEffect(.regular.interactive(), in: .circle)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
    }
}

// MARK: - Styles

private extension View {
    func tile(isLit: Bool = false) -> some View { modifier(Tile(isLit: isLit)) }
}

/// When lit, a tile is white with dark text, in both light and dark mode.
private struct Tile: ViewModifier {
    let isLit: Bool
    @Environment(\.colorScheme) private var mode

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, isLit ? .light : mode)
            .padding(12)
            .background(isLit ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.quinary), in: .rect(cornerRadius: 20))
    }
}

/// Responds on press, not on release.
private struct Pressable: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(.rect(cornerRadius: 20))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.smooth(duration: 0.15), value: configuration.isPressed)
    }
}

/// The main button: clear glass over the accent color. Tinted by macOS (`.glassProminent`),
/// it would turn gray as soon as the window is no longer active.
private struct TintedGlass: ButtonStyle {
    @Environment(\.isEnabled) private var isActive
    @Environment(\.colorScheme) private var mode

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
            .frame(maxWidth: .infinity).frame(height: 38)
            .contentShape(.capsule)
            .glassEffect(.clear.interactive(isActive), in: .capsule)
            .background(Color.accentColor.mix(with: .black, by: mode == .light ? 0.12 : 0), in: .capsule)  // clear glass washes out the blue
            .opacity(isActive ? 1 : 0.5)
    }
}

private struct Pill: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            configuration.label
                .padding(.horizontal, 9).padding(.vertical, 4)
                .foregroundStyle(configuration.isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .background(configuration.isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: .capsule)
        }
        .buttonStyle(Pressable())
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}
