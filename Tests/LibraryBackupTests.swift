import Foundation

@main
struct LibraryBackupTests {
    static func main() throws {
        let suite = "MavloBackupTests." + UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            store.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        store.set("eng,spa", forKey: "audioLanguage")
        store.set("native", forKey: "playbackHUDMode")
        store.set(false, forKey: "autoPiPOnBackground")
        store.set("secret", forKey: "apiKey")
        LibraryBackup.savePreferences(store: store, file: file)
        store.removePersistentDomain(forName: suite)
        LibraryBackup.recoverPreferences(store: store, file: file)
        precondition(store.string(forKey: "audioLanguage") == "eng,spa")
        precondition(store.string(forKey: "playbackHUDMode") == "native")
        precondition(store.object(forKey: "autoPiPOnBackground") as? Bool == false)
        precondition(store.object(forKey: "apiKey") == nil)
        store.set("auto", forKey: "audioLanguage")
        LibraryBackup.recoverPreferences(store: store, file: file)
        precondition(store.string(forKey: "audioLanguage") == "auto")

        let hash = String(repeating: "a", count: 64)
        let resume = "resume." + hash
        let time = "lastWatched." + hash
        let pin = "tmdbMatch." + hash
        let watch = "prof.a2345678.watched.tmdb.tv.123.S1E4"
        let backup = LibraryBackup(
            version: LibraryBackup.currentVersion, createdAt: Date(),
            folders: ["/Users/Test/Movies"], privateFolders: ["/Users/Test/Movies/Private"],
            sources: [.init(id: UUID(), kind: "Plex", name: "Test", endpoint: "https://example.org:32400")],
            profiles: [.init(id: "a2345678", name: "Viewer", avatarPreset: "fox", maturity: "pg")],
            values: [resume: .number(35), time: .number(200), pin: .number(1234), watch: .flag(true),
                     "autoPiPOnBackground": .flag(true), "playbackHUDLayout": .bytes(Data("example layout".utf8)),
                     "apiKey": .text("never restore")]
        )
        let roundTrip = try LibraryBackup.decode(backup.encoded())
        precondition(roundTrip.sources == backup.sources && roundTrip.privateFolders == backup.privateFolders)
        let newer = roundTrip.valuesToRestore(existing: [resume: 12.0, time: 150.0, pin: 9876], profileIDs: ["default", "a2345678"])
        precondition(newer[resume] == .number(35) && newer[pin] == nil && newer[watch] == .flag(true))
        precondition(newer["apiKey"] == nil && newer["autoPiPOnBackground"] == .flag(true))
        precondition(newer["playbackHUDLayout"] == .bytes(Data("example layout".utf8)))
        precondition(!LibraryBackup.accepts(.bytes(Data(repeating: 0, count: 4097)), for: "playbackHUDLayout"))
        let older = roundTrip.valuesToRestore(existing: [resume: 85.0, time: 250.0], profileIDs: ["default"])
        precondition(older[resume] == nil && older[time] == nil && older[watch] == nil)
        precondition(!LibraryBackup.accepts(.number(101), for: resume))
        precondition(!LibraryBackup.accepts(.text("remote token"), for: "hiddenServerTitles"))
        precondition(LibraryBackup.cleanEndpoint("https://host/?token=test", kind: "Plex") == nil)
        precondition(LibraryBackup.cleanEndpoint("https://user:password@host", kind: "Jellyfin") == nil)
        precondition(LibraryBackup.cleanEndpoint("smb://nas.local/Movies", kind: "SMB Share") != nil)
        precondition(!LibraryBackup.isLocalPath("https://user:password@host"))
        precondition((try? LibraryBackup.decode(Data("{}".utf8))) == nil)
        print("Library backup checks passed")
    }
}
