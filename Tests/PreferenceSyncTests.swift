import Foundation

@main
struct PreferenceSyncTests {
    static func main() throws {
        let suite = UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let file = directory.appendingPathComponent("LibrarySetup.plist")
        defer {
            store.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        store.set(["/Movies"], forKey: "roots")
        store.set(["/Movies"], forKey: "privateFolders")
        store.set(["/Movies": Data([1])], forKey: "libraryBookmarks")
        store.set(Data([2]), forKey: "viewerProfiles")
        store.set("abcd1234", forKey: "activeProfileID")
        store.set(Data([4]), forKey: "cinemaPresetsByDisplay")
        let original = LibrarySetup(store)
        LibrarySetup.restore(store, from: file)
        store.removePersistentDomain(forName: suite)
        LibrarySetup.restore(store, from: file)
        precondition(original == LibrarySetup(store))
        store.set([String](), forKey: "roots")
        store.set(Data([3]), forKey: "viewerProfiles")
        LibrarySetup.restore(store, from: file)
        precondition(LibrarySetup(store).roots.isEmpty && LibrarySetup(store).profiles == Data([3]))
        LibrarySetup.save(store, to: file)
        store.removePersistentDomain(forName: suite)
        LibrarySetup.restore(store, from: file)
        precondition(LibrarySetup(store).roots.isEmpty && LibrarySetup(store).profiles == Data([3]))

        store.set("pcm", forKey: "audioMode")
        store.set("receiver", forKey: "preferredAudioDevice")
        store.set(true, forKey: "enableNativeAppleHDR")
        store.set("secret", forKey: "token")
        store.set("blue", forKey: "mavloAccentChoice")
        store.set(false, forKey: "autoSkipIntro")
        let first = CloudPreferences.snapshot(store)
        precondition(first.count == 2)
        store.set(true, forKey: "autoSkipMovieCredits")
        store.set(false, forKey: "autoSkipCredits")
        let skip = CloudPreferences.snapshot(store)
        precondition(skip["autoSkipMovieCredits"] == .flag(true))
        precondition(skip["autoSkipCredits"] == .flag(false))
        let a = UUID().uuidString, b = UUID().uuidString
        let encoder = JSONEncoder()
        let a1 = try CloudPreferences.exchange(first, prior: nil, device: a, directory: directory, now: 1)
        let b1 = try CloudPreferences.exchange(["mavloAccentChoice": .text("amber"), "audioLanguage": .text("fra")],
                                                prior: nil, device: b, directory: directory, now: 2)
        precondition(b1["mavloAccentChoice"]?.value == .text("blue"))
        var bValues = b1.compactMapValues(\.value)
        bValues["audioLanguage"] = .text("eng")
        let b2 = try CloudPreferences.exchange(bValues, prior: encoder.encode(b1), device: b, directory: directory, now: 3)
        var aValues = first
        aValues["mavloAccentChoice"] = .text("mint")
        let a2 = try CloudPreferences.exchange(aValues, prior: encoder.encode(a1), device: a, directory: directory, now: 4)
        precondition(a2["audioLanguage"]?.value == .text("eng"))
        bValues.removeValue(forKey: "autoSkipIntro")
        let b3 = try CloudPreferences.exchange(bValues, prior: encoder.encode(b2), device: b, directory: directory, now: 5)
        precondition(b3["mavloAccentChoice"]?.value == .text("mint"))
        let a3 = try CloudPreferences.exchange(a2.compactMapValues(\.value), prior: encoder.encode(a2), device: a, directory: directory, now: 6)
        precondition(a3 == b3 && a3["autoSkipIntro"]?.value == nil)
        var safe = CloudPreferences.Journal()
        CloudPreferences.merge(["audioMode": .init(value: .text("pcm"), time: 2, device: a),
                                "size": .init(value: .number(999), time: 2, device: b)], into: &safe)
        precondition(safe.isEmpty)
        print("Library setup recovery, exclusions, first sync, independent edits and resets passed")
    }
}
