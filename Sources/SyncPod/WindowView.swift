import SwiftUI

/// What opens under the menu bar icon.
struct WindowView: View {
    let streamer: Streamer
    var loginItem = LoginItem()
    var version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("SyncPod").font(.headline)
                Spacer()
                Text(status).font(.callout).foregroundStyle(.secondary)
            }
            if streamer.speakers.isEmpty {
                Text("Looking for HomePods… If they don't appear, allow SyncPod in System Settings > Privacy & Security > Local Network.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(streamer.speakers) { RowView(row: $0, streamer: streamer) }
            if !streamer.speakers.isEmpty {
                Divider()
                SharedVolumeView(streamer: streamer)
            }
            if let errorMessage = streamer.errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if loginItem.isAvailable {
                Divider()
                LoginItemView(loginItem: loginItem)
            }
            Divider()
            HStack {
                Button("Quit") { streamer.quit() }
                Spacer()
                Button(streamer.state == .stopped ? "Stream" : "Stop") {
                    if streamer.state == .stopped { streamer.start() } else { Task { await streamer.stop() } }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(streamer.state == .stopping || streamer.state == .stopped && !streamer.speakers.contains(where: \.isSelected))
            }
            if let version {
                Text("Version \(version)").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    private var status: String {
        switch streamer.state {
        case .stopped: "Stopped"
        case .preparing: "Connecting…"
        case .streaming: "Streaming"
        case .stopping: "Stopping…"
        }
    }
}

private struct RowView: View {
    let row: SpeakerRow
    let streamer: Streamer

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(row.id, isOn: Binding { row.isSelected } set: { streamer.select(row.id, $0) })
                Spacer()
                switch row.state {
                case .idle: EmptyView()
                case .connecting: ProgressView().controlSize(.small)
                case .playing: Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint).accessibilityLabel("Playing")
                case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Error")
                }
            }
            if !streamer.isLinked {
                VolumeSlider(name: "\(row.id) volume", volume: row.volume) { streamer.adjust(row.id, volume: $0) }
                    .disabled(!row.isSelected)
            }
            if case .failed(let message) = row.state {
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Linked: on, one slider for all the speakers. Off, each has its own.
private struct SharedVolumeView: View {
    let streamer: Streamer

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Same volume")
                Spacer()
                Toggle("Same volume", isOn: Binding { streamer.isLinked } set: { streamer.setLinked($0) })
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
            if streamer.isLinked {
                VolumeSlider(name: "Speaker volume", volume: streamer.sharedVolume) { streamer.adjustAll(volume: $0) }
                note("While streaming, the Mac's volume keys work too.")
            } else if let speaker = streamer.unlinkedBy {
                note("Off: volume changed on “\(speaker)”.")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct LoginItemView: View {
    let loginItem: LoginItem

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Open at login")
                Spacer()
                Toggle("Open at login", isOn: Binding { loginItem.isActive } set: { loginItem.setActive($0) })
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
            if let message = loginItem.message {
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { loginItem.refresh() }
    }
}

private struct VolumeSlider: View {
    let name: String
    let volume: Double
    let adjust: (Double) -> Void

    var body: some View {
        HStack {
            Slider(value: Binding { volume } set: { adjust($0.rounded()) }, in: 0...100).accessibilityLabel(name)
            Text("\(Int(volume))%").monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
        .controlSize(.small)
    }
}
