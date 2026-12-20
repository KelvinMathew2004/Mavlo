import Foundation

@main
struct PlaybackHUDLayoutTests {
    static func main() {
        let standard = PlaybackHUDLayout(data: Data())
        precondition(standard == .standard)
        precondition(standard.leading.count == 3 && standard.trailing.count == 3 && standard.tools.count == 5)

        var fullTopRow = standard
        for item: PlaybackHUDItem in [.clip, .loop, .bookmark, .copyText, .shazam] {
            precondition(fullTopRow.place(item, in: .tools))
        }
        precondition(fullTopRow.tools.count == 10)
        precondition(PlaybackHUDLayout(data: fullTopRow.data) == fullTopRow)
        precondition(!fullTopRow.place(.remote, in: .tools))
        precondition(standard.tools.contains(.screenshot) && standard.hidden.contains(.clip))
        precondition(!standard.hidden.contains(.backTen) && !standard.hidden.contains(.forwardTen))
        var legacy = PlaybackHUDLayout(data: Data(#"{"leading":["volume","backTen"],"trailing":["forwardTen","fullScreen"],"tools":[]}"#.utf8))
        precondition(legacy.leading == [.volume] && legacy.trailing == [.fullScreen])
        precondition(!legacy.place(.forwardTen, in: .trailing))

        var edited = standard
        precondition(!edited.place(.backTen, in: .trailing))
        precondition(!edited.place(.volume, in: .tools))
        precondition(!edited.place(.screenshot, in: .tools, before: .volume))
        precondition(edited == standard)

        precondition(edited.place(.previousChapter, in: .leading, before: .audio))
        precondition(edited.leading == [.volume, .previousChapter, .audio, .subtitles])
        edited.move(.subtitles, in: .leading, by: -1)
        precondition(edited.leading == [.volume, .previousChapter, .subtitles, .audio])
        edited.remove(.fullScreen)
        precondition(edited.place(.volume, in: .trailing, before: .picture))
        precondition(edited.trailing.first == .volume && !edited.leading.contains(.volume))
        edited.remove(.pin)
        precondition(edited.place(.clip, in: .tools, before: .screenshot))
        precondition(PlaybackHUDLayout(data: edited.data) == edited)
        precondition(PlaybackHUDLayout(data: Data(repeating: 0, count: 4097)) == standard)
        let duplicate = Data(#"{"leading":["volume","volume"],"trailing":[],"tools":[]}"#.utf8)
        let invalidZone = Data(#"{"leading":["screenshot"],"trailing":[],"tools":[]}"#.utf8)
        precondition(PlaybackHUDLayout(data: duplicate) == standard)
        precondition(PlaybackHUDLayout(data: invalidZone) == standard)

        let narrow = PlaybackHUDLayout.sideWidth(for: 354)
        precondition(narrow == 112)
        precondition(standard.fitted(.leading, width: narrow, inlineVolume: false) == [.volume, .audio, .subtitles])
        precondition(standard.fitted(.trailing, width: narrow, inlineVolume: false) == [.picture, .pictureInPicture, .fullScreen])
        let wide = PlaybackHUDLayout.sideWidth(for: 578)
        precondition(wide == PlaybackHUDLayout.inlineVolumeMinimumWidth)
        precondition(standard.fitted(.leading, width: wide, inlineVolume: true) == standard.leading)
        precondition(standard.fitted(.trailing, width: wide, inlineVolume: true) == standard.trailing)
        print("PASS: HUD defaults, drag ordering, capacity, persistence, and responsive control fitting")
    }
}
