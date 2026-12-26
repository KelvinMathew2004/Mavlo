import AppKit
import SwiftUI

struct PlaybackShortcutsSettings: View {
    @Environment(\.mavloAccent) private var accent
    @AppStorage(PlaybackHUDMode.storageKey) private var hudMode = PlaybackHUDMode.compact
    @AppStorage("keepPlaybackControlsVisible") private var keepPlaybackControlsVisible = false
    @AppStorage(PlaybackShortcuts.storageKey) private var saved = Data()
    @State private var recording: PlaybackAction?
    @State private var issue: String?
    @State private var customizeHUD = false

    var body: some View {
        let shortcuts = PlaybackShortcuts(data: saved)
        Form {
            Section("Playback HUD") {
                Picker("Layout", selection: $hudMode) {
                    ForEach(PlaybackHUDMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                Button("Customize Playback Controls…") { customizeHUD = true }
            }
            Section("Accessibility") {
                Toggle("Keep Playback Controls Visible", isOn: $keepPlaybackControlsVisible)
                Text("VoiceOver also keeps playback controls available. When system keyboard navigation is enabled, Tab moves through controls.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            PlaybackGestureSettings()
            Section {
                if let recording {
                    Text("Press the new shortcut for \(recording.label), or Esc to cancel.")
                        .font(.callout)
                }
                if let issue {
                    Text(issue).font(.callout).foregroundStyle(.secondary)
                }
                ForEach(PlaybackAction.allCases) { action in
                    PlaybackShortcutRow(
                        action: action,
                        key: shortcuts.key(for: action),
                        recording: action == recording,
                        record: {
                            issue = nil
                            recording = recording == action ? nil : action
                        },
                        clear: {
                            var updated = shortcuts
                            updated.clear(action)
                            saved = updated.data
                            recording = nil
                            issue = nil
                        }
                    )
                }
                if !saved.isEmpty {
                    Button("Reset Keyboard Shortcuts") {
                        saved = Data()
                        recording = nil
                        issue = nil
                    }
                }
            } header: {
                Text("Playback Shortcuts")
            } footer: {
                Text("Click a shortcut to change it. Holding Play or Pause plays at 2×. Esc and the disc navigation keys remain available.")
            }
        }
        .formStyle(.grouped)
        .background {
            ShortcutCapture(active: recording != nil) { event in
                guard let action = recording else { return }
                if event.keyCode == 53 {
                    recording = nil
                    issue = nil
                    return
                }
                guard let key = PlaybackKey(event: event) else {
                    issue = "Choose a letter, number, symbol, or navigation key."
                    return
                }
                var updated = PlaybackShortcuts(data: saved)
                do {
                    try updated.assign(key, to: action)
                    saved = updated.data
                    recording = nil
                    issue = nil
                } catch {
                    issue = error.localizedDescription
                }
            }
            .allowsHitTesting(false)
        }
        .sheet(isPresented: $customizeHUD) { PlaybackHUDSettings().tint(accent.color) }
        .onDisappear { recording = nil }
    }
}

private struct PlaybackShortcutRow: View {
    let action: PlaybackAction
    let key: PlaybackKey?
    let recording: Bool
    let record: () -> Void
    let clear: () -> Void

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                Button(action: record) {
                    if recording { Text("Press keys…") }
                    else if let key { Text(verbatim: key.displayName).monospaced() }
                    else { Text("Unassigned") }
                }
                .accessibilityLabel("Change \(action.label) shortcut")
                .accessibilityValue(key?.displayName ?? "Unassigned")

                Button(action: clear) {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .disabled(key == nil)
                .help("Clear shortcut")
                .accessibilityLabel("Clear \(action.label) shortcut")
            }
        } label: {
            Text(action.label)
        }
    }
}

private struct ShortcutCapture: NSViewRepresentable {
    let active: Bool
    let receive: (NSEvent) -> Void

    final class CaptureView: NSView {
        var monitor: Any?
        var receive: ((NSEvent) -> Void)?

        func configure(active: Bool, receive: @escaping (NSEvent) -> Void) {
            self.receive = receive
            guard active else { stop(); return }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let consumed = MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.isKeyWindow,
                          event.windowNumber == window.windowNumber else { return false }
                    if !event.isARepeat { self.receive?(event) }
                    return true
                }
                return consumed ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }

    func makeNSView(context: Context) -> CaptureView {
        CaptureView(frame: .zero)
    }

    func updateNSView(_ view: CaptureView, context: Context) {
        view.configure(active: active, receive: receive)
    }

    static func dismantleNSView(_ view: CaptureView, coordinator: Void) {
        view.stop()
    }
}

struct PlaybackGestureSettings: View {
    @AppStorage(HorizontalTrackpadAction.storageKey) private var horizontal = HorizontalTrackpadAction.scrub
    @AppStorage(VerticalTrackpadAction.storageKey) private var vertical = VerticalTrackpadAction.volume
    @AppStorage(TrackpadPinchAction.storageKey) private var pinch = TrackpadPinchAction.pictureZoom
    @AppStorage(PlaybackDoubleClickAction.storageKey) private var doubleClick = PlaybackDoubleClickAction.fullScreen
    @AppStorage(LibraryBackSwipe.storageKey) private var librarySwipe = LibraryBackSwipe.right

    var body: some View {
        Section {
            Picker("Horizontal Two-Finger Scroll", selection: $horizontal) {
                ForEach(HorizontalTrackpadAction.allCases) { Text($0.label).tag($0) }
            }
            Picker("Vertical Two-Finger Scroll", selection: $vertical) {
                ForEach(VerticalTrackpadAction.allCases) { Text($0.label).tag($0) }
            }
            Picker("Pinch on Video", selection: $pinch) {
                ForEach(TrackpadPinchAction.allCases) { Text($0.label).tag($0) }
            }
            Picker("Double-Click Video", selection: $doubleClick) {
                ForEach(PlaybackDoubleClickAction.allCases) { Text($0.label).tag($0) }
            }
            Picker("Go Back from Details", selection: $librarySwipe) {
                ForEach(LibraryBackSwipe.allCases) { Text($0.label).tag($0) }
            }
            if horizontal != .scrub || vertical != .volume || pinch != .pictureZoom
                || doubleClick != .fullScreen || librarySwipe != .right {
                Button("Reset Gestures") {
                    horizontal = .scrub
                    vertical = .volume
                    pinch = .pictureZoom
                    doubleClick = .fullScreen
                    librarySwipe = .right
                }
            }
        } header: {
            Text("Trackpad and Mouse")
        } footer: {
            Text("Two-finger actions apply over the video. A regular mouse wheel still adjusts volume.")
        }
    }
}
