import AppKit

@main
struct PlaybackShortcutsTests {
    @MainActor
    static func main() throws {
        let stock = PlaybackShortcuts()
        let legacy: [(PlaybackKey, PlaybackAction)] = [
            (.init("space"), .playPause), (.init("space", shift: true), .playPause),
            (.init("tab"), .skipSegment), (.init("q"), .close),
            (.init("left"), .seekBack), (.init("right"), .seekForward),
            (.init("left", shift: true), .seekBackFine), (.init("right", shift: true), .seekForwardFine),
            (.init("up"), .volumeUp), (.init("down"), .volumeDown),
            (.init("."), .frameForward), (.init(","), .frameBack),
            (.init("f"), .fullScreen), (.init("p"), .pictureInPicture), (.init("t"), .floatOnTop),
            (.init("w"), .replayDialogue), (.init("e"), .fillFrame), (.init("l"), .repeatScene),
            (.init("k"), .chapters), (.init("c"), .screenshot), (.init("c", shift: true), .copyText),
            (.init("m"), .identifySong), (.init("b"), .ambient), (.init("a"), .cycleAudio),
            (.init("s"), .cycleSubtitles), (.init("s", shift: true), .exportClip), (.init("d", shift: true), .discMenu),
            (.init("v"), .toggleSubtitles), (.init("i"), .streamInfo), (.init("n"), .nextEpisode),
            (.init("["), .slowDown), (.init("]"), .speedUp), (.init("z"), .subtitleEarlier), (.init("x"), .subtitleLater),
            (.init("f", command: true), .searchDialogue), (.init("b", command: true), .bookmark)
        ]
        for (key, action) in legacy { precondition(stock.action(for: key) == action, action.label) }
        precondition(Set(legacy.map(\.1)) == Set(PlaybackAction.allCases))

        var edited = stock
        let custom = PlaybackKey("j", option: true)
        try edited.assign(custom, to: .pictureInPicture)
        precondition(edited.action(for: PlaybackKey("p")) == nil)
        precondition(PlaybackShortcuts(data: edited.data).action(for: custom) == .pictureInPicture)
        do {
            try edited.assign(custom, to: .ambient)
            preconditionFailure("Duplicate shortcut was accepted")
        } catch PlaybackShortcuts.ChangeError.conflict(.pictureInPicture) {}
        do {
            try edited.assign(PlaybackKey("o", command: true), to: .ambient)
            preconditionFailure("App command was accepted")
        } catch PlaybackShortcuts.ChangeError.reserved {}
        edited.clear(.pictureInPicture)
        precondition(PlaybackShortcuts(data: edited.data).action(for: custom) == nil)
        precondition(PlaybackShortcuts(data: Data("invalid".utf8)).action(for: PlaybackKey("p")) == .pictureInPicture)

        let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                                     modifierFlags: [.shift, .option], timestamp: 0, windowNumber: 1, context: nil,
                                     characters: "Ç", charactersIgnoringModifiers: "C", isARepeat: false, keyCode: 8)!
        precondition(PlaybackKey(event: event) == PlaybackKey("c", shift: true, option: true))
        let arrow = NSEvent.keyEvent(with: .keyDown, location: .zero,
                                     modifierFlags: [.shift], timestamp: 0, windowNumber: 1, context: nil,
                                     characters: "\u{F702}", charactersIgnoringModifiers: "\u{F702}", isARepeat: false, keyCode: 123)!
        precondition(PlaybackKey(event: arrow) == PlaybackKey("left", shift: true))
        print("Playback shortcut checks passed")
    }
}
