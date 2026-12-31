import Foundation

@main
struct SubtitlePresetsTests {
    static func main() throws {
        let letterbox = CGRect(x: 0, y: 70, width: 960, height: 400)
        func bottom(_ percent: Double, picture: Bool, hud: Bool = false) -> CGFloat {
            SubtitlePlacement.bottom(screenHeight: 540, picture: letterbox, height: 40,
                                     percent: percent, inPicture: picture, hudVisible: hud)
        }
        precondition(bottom(0, picture: false) == 8 && bottom(0, picture: true) == 78)
        precondition(bottom(50, picture: false) == bottom(50, picture: true))
        precondition(bottom(100, picture: false) == 492 && bottom(100, picture: true) == 422)
        precondition(bottom(0, picture: true, hud: true) == 126)
        for picture in [false, true] {
            for percent in [0.0, 5, 25, 50, 100] {
                precondition(SubtitlePlacement.top(screenHeight: 540, picture: letterbox, height: 40,
                                                    percent: percent, inPicture: picture) == bottom(percent, picture: picture))
            }
        }
        let top = EmbeddedSubCueStyle(alignment: 8, italic: true)
        precondition(top.pipPosition(percent: 5) == 0.95)
        for mode in ["picture", "screen"] {
            precondition(top.placed(mode: mode, alwaysBottom: false) == top)
            let forced = top.placed(mode: mode, alwaysBottom: true)
            precondition(!forced.hasCustomPosition && forced.italic && forced.pipPosition(percent: 5) == 0.05)
        }
        precondition(top.placed(mode: "speaker", alwaysBottom: true) == top)
        precondition(SubtitlePlacement.top(screenHeight: 540, picture: letterbox, height: 40,
                                           percent: 0, inPicture: false, secondaryVisible: true) == 158)
        precondition(LibraryBackup.accepts(.flag(true), for: "subAlwaysBottom"))
        let suite = "MavloSubtitleTests." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let style = SubtitleStylePreset(name: "Projector", placement: "picture", size: 34,
            screenPosition: 5, picturePosition: 8, backdrop: false, color: "ivory", font: "sans")
        var styles: [SubtitleStylePreset] = []
        precondition(SubtitlePresets.add(style, to: &styles))
        var duplicate = style
        duplicate.name = "projector"
        precondition(!SubtitlePresets.add(duplicate, to: &styles))
        var invalid = style
        invalid.size = 400
        precondition(!SubtitlePresets.add(invalid, to: &styles))
        SubtitlePresets.save(styles, viewer: "default", to: prefs)
        precondition(SubtitlePresets.load(viewer: "default", from: prefs) == styles)
        precondition(SubtitlePresets.load(viewer: "12345678", from: prefs).isEmpty)
        SubtitlePresets.save(styles, viewer: "guest", to: prefs)
        precondition(SubtitlePresets.load(viewer: "guest", from: prefs).isEmpty)
        let key = SubtitlePresets.key("default")
        let data = prefs.data(forKey: key)!
        precondition(LibraryBackup.accepts(.bytes(data), for: key))
        precondition(!LibraryBackup.accepts(.bytes(Data()), for: key))
        let backup = LibraryBackup(version: 1, createdAt: .now, folders: [], privateFolders: [],
                                   sources: [], profiles: [], values: [key: .bytes(data)])
        precondition(backup.valuesToRestore(existing: [:], profileIDs: ["default"]).count == 1)
        precondition(backup.valuesToRestore(existing: [key: data], profileIDs: ["default"]).isEmpty)
        print("Subtitle preset checks passed")
    }
}
