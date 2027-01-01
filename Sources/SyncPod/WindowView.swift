import SwiftUI

/// What opens under the menu bar icon, in the spirit of Control Center.
/// The glass comes from macOS: the window and the bottom buttons. The tiles on top aren't glass:
/// glass on glass becomes unreadable.
struct WindowView: View {
    let streamer: Streamer
    var loginItem = LoginItem()
    var version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    @State private var options = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                if streamer.speakers.isEmpty {
                    SearchingView()
                } else {
                    SpeakersView(streamer: streamer)
                    VolumeView(streamer: streamer)
                }
                ForEach(messages, id: \.self) { message in
                    Text(message).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6)
                }
                HStack(spacing: 10) {
                    StreamButton(streamer: streamer)
                    OptionsButton(isOpen: $options)
                }
            }
            // The options come out of the "…" button, and go back into it.
            Drawer(isOpen: options, pinnedTo: .top, origin: UnitPoint(x: 0.93, y: 0), scale: 0.7) {
                OptionsView(streamer: streamer, loginItem: loginItem, version: version)
            }
        }
        .padding(12)
        .frame(width: 300)
        .background { Button("Quit") { streamer.quit() }.keyboardShortcut("q").opacity(0).accessibilityHidden(true) }
        .onAppear { options = false; loginItem.refresh() }
    }

    private var messages: [String] {
        let speakers = streamer.speakers.compactMap { row in
            if case .failed(let message) = row.state { String(localized: "\(row.id): \(message)") } else { nil as String? }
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

/// One or two speakers: tiles side by side. From three on, one line each: a grid would leave a hole.
private struct SpeakersView: View {
    let streamer: Streamer

    var body: some View {
        let inLines = streamer.speakers.count > 2
        let layout = inLines ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            ForEach(streamer.speakers) { SpeakerTile(row: $0, streamer: streamer, isLine: inLines) }
        }
    }
}

/// A speaker: the whole tile is a button. When lit, it's part of the stream.
private struct SpeakerTile: View {
    let row: SpeakerRow
    let streamer: Streamer
    let isLine: Bool

    var body: some View {
        Button {
            streamer.select(row.id, row.hasFailed || !row.isSelected)  // after an error, touching it means trying again
        } label: {
            if isLine {
                HStack(spacing: 10) {
                    icon(size: 28)
                    name
                    Spacer(minLength: 0)
                    statusText.layoutPriority(1)  // a long name gives way, not the status
                }
                .padding(.trailing, 4)
                .tile(isLit: row.isSelected, padding: 8, cornerRadius: 18)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    icon(size: 34)
                    VStack(alignment: .leading, spacing: 1) { name; statusText }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .tile(isLit: row.isSelected)
            }
        }
        .buttonStyle(Pressable())
        .accessibilityLabel(row.id)
        .accessibilityValue(status)
        .accessibilityAddTraits(row.isSelected ? .isSelected : [])
    }

    private func icon(size: Double) -> some View {
        ZStack {
            Circle().fill(row.isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
            if row.state == .connecting {
                ProgressView().controlSize(.small).environment(\.colorScheme, .dark)
            } else {
                Image(systemName: row.hasFailed ? "exclamationmark" : row.icon)
                    .symbolRenderingMode(.monochrome).font(.system(size: size / 2))
                    .foregroundStyle(row.isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            }
        }
        .frame(width: size, height: size)
    }

    private var name: some View { Text(row.id).fontWeight(.semibold).lineLimit(1).truncationMode(.middle) }
    private var statusText: some View { Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1) }

    private var status: String {
        switch row.state {
        case .failed: String(localized: "Try Again")
        case _ where !row.isSelected: String(localized: "Off")
        case .idle: String(localized: "Ready")
        case .connecting: String(localized: "Connecting…")
        case .playing: String(localized: "Playing")
        }
    }
}

/// Linked, one slider for all the speakers. Unlinked, each has its own.
private struct VolumeView: View {
    let streamer: Streamer
    /// Kept so that the sentence stays readable while its drawer closes.
    @State private var unlinkedBy = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Volume").fontWeight(.semibold)
                Spacer()
                Toggle(isOn: Binding { streamer.isLinked } set: { streamer.setLinked($0) }) {
                    Label("Linked", systemImage: "link").font(.caption.weight(.medium))
                }
                .toggleStyle(Pill())
                .help("One volume for all speakers. While streaming, the Mac's volume keys control it too.")
            }
            .padding(.bottom, 10)
            // When linked, the first gauge controls everyone. The others are hidden right behind it:
            // they come out when unlinked, and go back the same way.
            ForEach(Array(streamer.speakers.enumerated()), id: \.element.id) { index, row in
                if index == 0 {
                    VStack(alignment: .leading, spacing: 0) {
                        Drawer(isOpen: !streamer.isLinked, gap: 0, pinnedTo: .top) { name(row) }
                        gauge(row, forAll: streamer.isLinked)
                    }
                } else {
                    Drawer(isOpen: !streamer.isLinked) {
                        VStack(alignment: .leading, spacing: 0) { name(row); gauge(row, forAll: false) }
                    }
                    .zIndex(-Double(index))
                }
            }
            Drawer(isOpen: !streamer.isLinked && streamer.unlinkedBy != nil) {
                Text("Unlinked: volume changed on “\(unlinkedBy)”.").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .zIndex(-Double(streamer.speakers.count))
        }
        .tile()
        .onChange(of: streamer.unlinkedBy, initial: true) { if let name = $1 { unlinkedBy = name } }
    }

    private func name(_ row: SpeakerRow) -> some View {
        Text(row.id).font(.caption).foregroundStyle(.secondary).padding(.bottom, 4)
            // The name arrives once there is room, and leaves first: it never crosses a gauge.
            .opacity(streamer.isLinked ? 0 : 1)
            .animation(streamer.isLinked ? .easeOut(duration: 0.08) : .easeOut(duration: 0.18).delay(0.12), value: streamer.isLinked)
    }

    private func gauge(_ row: SpeakerRow, forAll: Bool) -> some View {
        BigSlider(name: forAll ? String(localized: "Speaker volume") : String(localized: "\(row.id) volume"), volume: forAll ? streamer.sharedVolume : row.volume) {
            if forAll { streamer.adjustAll(volume: $0) } else { streamer.adjust(row.id, volume: $0) }
        }
        .disabled(!forAll && !row.isSelected)
        .animation(.window, value: streamer.isLinked)  // if the volumes differ, the white slides from one to the other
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
                Text(verbatim: "\(Int(volume))").font(.caption.weight(.medium)).monospacedDigit()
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
        case .stopped: String(localized: "Stream")
        case .preparing: String(localized: "Cancel")
        case .streaming: String(localized: "Stop")
        case .stopping: String(localized: "Stopping…")
        }
    }
}

/// "…" becomes a cross when the options are open.
private struct OptionsButton: View {
    @Binding var isOpen: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button { isOpen.toggle() } label: {
            ZStack {
                Image(systemName: "ellipsis").opacity(isOpen ? 0 : 1).scaleEffect(isOpen && !reduceMotion ? 0.5 : 1)
                Image(systemName: "xmark").opacity(isOpen ? 1 : 0).scaleEffect(isOpen || reduceMotion ? 1 : 0.5)
            }
            .rotationEffect(.degrees(isOpen && !reduceMotion ? 90 : 0))
            .animation(.smooth(duration: 0.25), value: isOpen)
            .font(.system(size: 14, weight: .semibold)).frame(width: 38, height: 38)
            .contentShape(.circle).glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isOpen ? "Close options" : "More options")
        .help(isOpen ? "Close options" : "More options")
    }
}

/// Rarely needed: login item, version, quit.
private struct OptionsView: View {
    let streamer: Streamer
    let loginItem: LoginItem
    let version: String?

    var body: some View {
        VStack(spacing: 10) {
            if loginItem.isAvailable {
                HStack {
                    Text("Open at login")
                    Spacer()
                    Toggle("Open at login", isOn: Binding { loginItem.isActive } set: { loginItem.setActive($0) })
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
            }
            HStack {
                if let version { Text("Version \(version)").foregroundStyle(.secondary) }
                Spacer()
                Button { streamer.quit() } label: {
                    Text("Quit").fontWeight(.medium).padding(.horizontal, 12).padding(.vertical, 5)
                        .background(.quaternary, in: .capsule)
                }
                .buttonStyle(Pressable())
            }
        }
        .tile()
    }
}

// MARK: - Motion

extension Animation {
    /// A spring without bounce that can be reversed mid-flight: clicking again starts from where it is.
    static let window = Animation.smooth(duration: 0.35)
}

/// Content that unfolds and folds back. It's always there: only its height changes, frame by frame,
/// and the macOS window follows. If it appeared all at once, the window would jump to its new size.
/// For people who asked for less motion, a simple fade.
private struct Drawer<Inner: View>: View {
    let isOpen: Bool
    var gap = 10.0
    /// Bottom: when closed, the content sits behind what comes before it. Top: behind what comes after it.
    var pinnedTo = VerticalEdge.bottom
    var origin = UnitPoint.bottom
    var scale = 1.0
    @ViewBuilder let content: Inner
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        DrawerHeight(openness: isOpen ? 1 : 0, gap: gap, pinnedTo: pinnedTo) {
            content
                .scaleEffect(isOpen || reduceMotion ? 1 : scale, anchor: origin)
                .opacity(isOpen ? 1 : 0)
                .animation(reduceMotion ? .easeOut(duration: 0.2) : .window, value: isOpen)
        }
        .animation(reduceMotion ? nil : .window, value: isOpen)
        .disabled(!isOpen)
        .accessibilityHidden(!isOpen)
    }
}

private struct DrawerHeight: Layout {
    var openness: Double
    let gap: Double
    let pinnedTo: VerticalEdge

    var animatableData: Double {
        get { openness }
        set { openness = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        return CGSize(width: size.width, height: max(0, (size.height + gap) * openness))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let point = CGPoint(x: bounds.minX, y: pinnedTo == .bottom ? bounds.maxY : bounds.minY + gap)
        subviews.first?.place(at: point, anchor: pinnedTo == .bottom ? .bottomLeading : .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

// MARK: - Styles

private extension View {
    func tile(isLit: Bool = false, padding: Double = 12, cornerRadius: Double = 20) -> some View {
        modifier(Tile(isLit: isLit, padding: padding, cornerRadius: cornerRadius))
    }
}

/// When lit, a tile is white with dark text, in both light and dark mode.
private struct Tile: ViewModifier {
    let isLit: Bool
    let padding: Double
    let cornerRadius: Double
    @Environment(\.colorScheme) private var mode

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, isLit ? .light : mode)
            .padding(padding)
            .background(isLit ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.quinary), in: .rect(cornerRadius: cornerRadius))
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
                .foregroundStyle(configuration.isOn ? Color.white : .primary)
                .background { Capsule().fill(.tint).opacity(configuration.isOn ? 1 : 0) }  // a fade, not a sudden swap
                .background(.quaternary, in: .capsule)
                .animation(.smooth(duration: 0.2), value: configuration.isOn)
        }
        .buttonStyle(Pressable())
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}
