import AppKit
import Foundation

struct PlaybackKey: Codable, Hashable {
    let key: String
    var shift = false
    var control = false
    var option = false
    var command = false

    init(_ key: String, shift: Bool = false, control: Bool = false, option: Bool = false, command: Bool = false) {
        self.key = key.lowercased()
        self.shift = shift
        self.control = control
        self.option = option
        self.command = command
    }

    static let specialKeys: [UInt16: String] = [
        49: "space", 48: "tab", 53: "escape", 36: "return", 76: "return", 51: "delete", 117: "forward-delete",
        123: "left", 124: "right", 125: "down", 126: "up",
        115: "home", 119: "end", 116: "page-up", 121: "page-down"
    ]

    init?(event: NSEvent) {
        let key = Self.specialKeys[event.keyCode]
            ?? event.characters(byApplyingModifiers: [])?.precomposedStringWithCanonicalMapping
            ?? event.charactersIgnoringModifiers?.precomposedStringWithCanonicalMapping
        guard let key else { return nil }
        self.init(key, shift: event.modifierFlags.contains(.shift),
                  control: event.modifierFlags.contains(.control),
                  option: event.modifierFlags.contains(.option),
                  command: event.modifierFlags.contains(.command))
        guard isSupported else { return nil }
    }

    var isSupported: Bool {
        if Self.specialKeys.values.contains(key) { return true }
        return key.count == 1 && key.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || CharacterSet.punctuationCharacters.contains($0)
                || CharacterSet.symbols.contains($0)
        } && key.unicodeScalars.allSatisfy { !(0xF700...0xF8FF).contains($0.value) }
    }

    var isReserved: Bool {
        if key == "escape" || key == "return" { return true }
        guard command else { return false }
        if control && key == "f" { return true }
        // Keep macOS editing, app/window commands and Mavlo's File menu available.
        return ["space", "tab", "q", "w", "h", "m", ",", "o", "u", "r", "c", "v", "x", "a", "z", "j"].contains(key)
            || (["k", "l"].contains(key) && shift)
    }

    var displayName: String {
        let labels = ["space": "Space", "tab": "Tab", "escape": "Esc", "return": "Return",
                      "delete": "⌫", "forward-delete": "⌦", "left": "←", "right": "→",
                      "up": "↑", "down": "↓", "home": "Home", "end": "End",
                      "page-up": "Page Up", "page-down": "Page Down"]
        return (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "")
            + (command ? "⌘" : "") + (labels[key] ?? key.uppercased())
    }
}

enum PlaybackAction: String, CaseIterable, Identifiable {
    case playPause, seekBack, seekForward, seekBackFine, seekForwardFine, volumeUp, volumeDown
    case skipSegment, nextEpisode, frameForward, frameBack, slowDown, speedUp
    case fullScreen, pictureInPicture, floatOnTop, fillFrame, ambient, streamInfo
    case cycleAudio, cycleSubtitles, toggleSubtitles, subtitleEarlier, subtitleLater, replayDialogue
    case chapters, bookmark, searchDialogue, repeatScene, discMenu, screenshot, copyText, exportClip, identifySong, close

    var id: String { rawValue }

    var label: String {
        switch self {
        case .playPause: return "Play or Pause"
        case .seekBack: return "Back 10 Seconds"
        case .seekForward: return "Forward 10 Seconds"
        case .seekBackFine: return "Back 5 Seconds"
        case .seekForwardFine: return "Forward 5 Seconds"
        case .volumeUp: return "Volume Up"
        case .volumeDown: return "Volume Down"
        case .skipSegment: return "Skip Intro or Credits"
        case .nextEpisode: return "Next Episode"
        case .frameForward: return "Next Frame"
        case .frameBack: return "Previous Frame"
        case .slowDown: return "Decrease Speed"
        case .speedUp: return "Increase Speed"
        case .fullScreen: return "Full Screen"
        case .pictureInPicture: return "Picture in Picture"
        case .floatOnTop: return "Float Window on Top"
        case .fillFrame: return "Toggle Zoom to Fill"
        case .ambient: return "Ambient Glow"
        case .streamInfo: return "Playback Info"
        case .cycleAudio: return "Next Audio Track"
        case .cycleSubtitles: return "Next Subtitle Track"
        case .toggleSubtitles: return "Toggle Subtitles"
        case .subtitleEarlier: return "Subtitles 0.1 s Earlier"
        case .subtitleLater: return "Subtitles 0.1 s Later"
        case .replayDialogue: return "What Did They Say?"
        case .chapters: return "Chapters and Bookmarks"
        case .bookmark: return "Add Bookmark"
        case .searchDialogue: return "Find a Scene by Dialogue"
        case .repeatScene: return "A–B Scene Loop"
        case .discMenu: return "Disc Menu"
        case .screenshot: return "Take Screenshot"
        case .copyText: return "Copy On-Screen Text"
        case .exportClip: return "Export Clip"
        case .identifySong: return "Identify Song"
        case .close: return "Close Player"
        }
    }

    var defaultKey: PlaybackKey {
        switch self {
        case .playPause: return PlaybackKey("space")
        case .seekBack: return PlaybackKey("left")
        case .seekForward: return PlaybackKey("right")
        case .seekBackFine: return PlaybackKey("left", shift: true)
        case .seekForwardFine: return PlaybackKey("right", shift: true)
        case .volumeUp: return PlaybackKey("up")
        case .volumeDown: return PlaybackKey("down")
        case .skipSegment: return PlaybackKey("tab")
        case .nextEpisode: return PlaybackKey("n")
        case .frameForward: return PlaybackKey(".")
        case .frameBack: return PlaybackKey(",")
        case .slowDown: return PlaybackKey("[")
        case .speedUp: return PlaybackKey("]")
        case .fullScreen: return PlaybackKey("f")
        case .pictureInPicture: return PlaybackKey("p")
        case .floatOnTop: return PlaybackKey("t")
        case .fillFrame: return PlaybackKey("e")
        case .ambient: return PlaybackKey("b")
        case .streamInfo: return PlaybackKey("i")
        case .cycleAudio: return PlaybackKey("a")
        case .cycleSubtitles: return PlaybackKey("s")
        case .toggleSubtitles: return PlaybackKey("v")
        case .subtitleEarlier: return PlaybackKey("z")
        case .subtitleLater: return PlaybackKey("x")
        case .replayDialogue: return PlaybackKey("w")
        case .chapters: return PlaybackKey("k")
        case .bookmark: return PlaybackKey("b", command: true)
        case .searchDialogue: return PlaybackKey("f", command: true)
        case .repeatScene: return PlaybackKey("l")
        case .discMenu: return PlaybackKey("d", shift: true)
        case .screenshot: return PlaybackKey("c")
        case .copyText: return PlaybackKey("c", shift: true)
        case .exportClip: return PlaybackKey("s", shift: true)
        case .identifySong: return PlaybackKey("m")
        case .close: return PlaybackKey("q")
        }
    }

    var repeatsOnHold: Bool {
        switch self {
        case .seekBack, .seekForward, .seekBackFine, .seekForwardFine, .volumeUp, .volumeDown,
             .frameForward, .frameBack, .slowDown, .speedUp, .subtitleEarlier, .subtitleLater:
            return true
        default:
            return false
        }
    }
}

struct PlaybackShortcuts {
    static let storageKey = "playbackShortcutOverrides"

    enum Override: Codable {
        case key(PlaybackKey)
        case disabled
    }

    private var overrides: [String: Override]

    init(data: Data = Data()) {
        let saved = (try? JSONDecoder().decode([String: Override].self, from: data)) ?? [:]
        let candidates = saved.filter {
            guard PlaybackAction(rawValue: $0.key) != nil else { return false }
            if case .key(let key) = $0.value { return key.isSupported && !key.isReserved }
            return true
        }
        overrides = candidates
        // A damaged preferences file should never make one chord run two actions.
        for action in PlaybackAction.allCases {
            if let key = key(for: action), conflict(for: key, excluding: action) != nil {
                if case .key = overrides[action.rawValue] { overrides[action.rawValue] = .disabled }
            }
        }
    }

    var data: Data { (try? JSONEncoder().encode(overrides)) ?? Data() }

    func key(for action: PlaybackAction) -> PlaybackKey? {
        switch overrides[action.rawValue] {
        case .key(let key): return key
        case .disabled: return nil
        case nil: return action.defaultKey
        }
    }

    func action(for key: PlaybackKey) -> PlaybackAction? {
        if let exact = PlaybackAction.allCases.first(where: { self.key(for: $0) == key }) { return exact }
        if key == PlaybackKey("space", shift: true), self.key(for: .playPause) == PlaybackAction.playPause.defaultKey {
            return .playPause
        }
        return nil
    }

    private func conflict(for key: PlaybackKey, excluding action: PlaybackAction) -> PlaybackAction? {
        PlaybackAction.allCases.first { $0 != action && self.key(for: $0) == key }
    }

    enum ChangeError: LocalizedError {
        case reserved, conflict(PlaybackAction)

        var errorDescription: String? {
            switch self {
            case .reserved: return "This key combination is reserved for macOS or player navigation."
            case .conflict(let action): return "Already assigned to \(action.label). Clear that shortcut before reusing it."
            }
        }
    }

    mutating func assign(_ key: PlaybackKey, to action: PlaybackAction) throws {
        guard key.isSupported, !key.isReserved else { throw ChangeError.reserved }
        if let conflict = conflict(for: key, excluding: action) { throw ChangeError.conflict(conflict) }
        overrides[action.rawValue] = key == action.defaultKey ? nil : .key(key)
    }

    mutating func clear(_ action: PlaybackAction) {
        overrides[action.rawValue] = .disabled
    }
}
