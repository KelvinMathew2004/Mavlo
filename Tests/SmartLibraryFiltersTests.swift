import Foundation

@main
struct SmartLibraryFiltersTests {
    static func main() throws {
        func matches(_ rules: LibraryFilterCriteria, isTV: Bool = false, watched: Bool = false,
                     progress: Double = 0, genre: [String] = ["Drama"], format: Bool = true,
                     year: Int = 2024, rating: Double = 8, personal: Int = 0, duration: Double = 5_399) -> Bool {
            rules.includes(isTV: isTV, watched: watched, progress: progress, genres: genre, formatMatches: format,
                           year: year, rating: rating, personalRating: personal, duration: duration)
        }
        let rules = LibraryFilterCriteria(type: "movies", watch: "unwatched", genre: "Drama",
                                         format: "hdr", decade: "2020s", rating: "8plus", runtime: "short")
        precondition(matches(rules))
        precondition(!matches(rules, watched: true))
        precondition(!matches(rules, progress: 10))
        precondition(!matches(rules, isTV: true))
        precondition(!matches(rules, genre: []))
        precondition(!matches(rules, format: false))
        precondition(!matches(rules, year: 2019))
        precondition(!matches(rules, rating: 7.9))
        precondition(!matches(rules, duration: 5_400))
        precondition(matches(.init(watch: "inProgress"), progress: 18))
        precondition(matches(.init(runtime: "standard"), duration: 8_400))
        precondition(!matches(.init(runtime: "epic"), duration: 8_400))
        precondition(matches(.init(rating: "myRated"), personal: 9))
        precondition(!matches(.init(rating: "myRated")))

        let suite = "MavloSmartFilterTests." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var smart = SmartLibraryFilters()
        let snapshot = LibraryFilterSnapshot(criteria: rules, search: "space", person: "Director", sort: "rating")
        try smart.create(name: "Short Cinema", filters: snapshot)
        do {
            try smart.create(name: "SHORT CINEMA", filters: .init())
            preconditionFailure("Duplicate filter accepted")
        } catch LibraryCollections.NameError.duplicate {}
        let id = smart.items[0].id
        try smart.rename(id, to: "Film Night")
        smart.save(profileID: "default", to: prefs)
        let restored = SmartLibraryFilters.load(profileID: "default", from: prefs)
        precondition(restored == smart)
        precondition(restored.items.first?.filters == snapshot)
        precondition(SmartLibraryFilters.load(profileID: "a234abcd", from: prefs).items.isEmpty)
        smart.update(id, using: .init())
        precondition(smart.items.first?.filters == LibraryFilterSnapshot())
        smart.remove(id)
        precondition(smart.items.isEmpty)
        let backupKey = SmartLibraryFilters.preferenceKey(profileID: "default")
        let data = prefs.data(forKey: backupKey)!
        let backup = LibraryBackup(version: 1, createdAt: .now, folders: [], privateFolders: [], sources: [],
                                   profiles: [], values: [backupKey: .bytes(data)])
        precondition(backup.valuesToRestore(existing: [:], profileIDs: ["default"])[backupKey] == .bytes(data))
        print("Smart library filter checks passed")
    }
}
