import Foundation

@main
struct PlaybackHUDLayoutTests {
    static func main() {
        let standard = PlaybackHUDLayout(data: Data())
        precondition(standard == .standard)
        precondition(standard.leading.count == 4 && standard.trailing.count == 4 && standard.tools.count == 5)
        precondition(standard.tools.contains(.screenshot) && standard.hidden.contains(.clip))

        var edited = standard
        precondition(!edited.place(.backTen, in: .trailing))
        precondition(!edited.place(.volume, in: .tools))
        precondition(!edited.place(.screenshot, in: .tools, before: .volume))
        precondition(edited == standard)

        precondition(edited.place(.backTen, in: .leading, before: .audio))
        precondition(edited.leading == [.volume, .backTen, .audio, .subtitles])
        edited.move(.subtitles, in: .leading, by: -1)
        precondition(edited.leading == [.volume, .backTen, .subtitles, .audio])
        edited.remove(.fullScreen)
        precondition(edited.place(.volume, in: .trailing, before: .forwardTen))
        precondition(edited.trailing.first == .volume && !edited.leading.contains(.volume))
        edited.remove(.pin)
        precondition(edited.place(.clip, in: .tools, before: .screenshot))
        precondition(PlaybackHUDLayout(data: edited.data) == edited)
        precondition(PlaybackHUDLayout(data: Data(repeating: 0, count: 4097)) == standard)
        let duplicate = Data(#"{"leading":["volume","volume"],"trailing":[],"tools":[]}"#.utf8)
        let invalidZone = Data(#"{"leading":["screenshot"],"trailing":[],"tools":[]}"#.utf8)
        precondition(PlaybackHUDLayout(data: duplicate) == standard)
        precondition(PlaybackHUDLayout(data: invalidZone) == standard)

        let narrow = PlaybackHUDLayout.sideWidth(for: 278)
        precondition(narrow == 112)
        precondition(standard.fitted(.leading, width: narrow, inlineVolume: false) == [.audio, .subtitles, .backTen])
        precondition(standard.fitted(.trailing, width: narrow, inlineVolume: false) == [.forwardTen, .picture, .pictureInPicture])
        let wide = PlaybackHUDLayout.sideWidth(for: 502)
        precondition(wide == PlaybackHUDLayout.inlineVolumeMinimumWidth)
        precondition(standard.fitted(.leading, width: wide, inlineVolume: true) == standard.leading)
        precondition(standard.fitted(.trailing, width: wide, inlineVolume: true) == standard.trailing)
        print("PASS: HUD defaults, drag ordering, capacity, persistence, and responsive control fitting")
    }
}
