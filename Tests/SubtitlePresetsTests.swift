import Foundation

@main
struct SubtitlePresetsTests {
    static func main() throws {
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
