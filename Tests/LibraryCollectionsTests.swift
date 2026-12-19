import Foundation

@main
struct LibraryCollectionsTests {
    static func main() throws {
        let suite = "MavloCollectionTests." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var collections = LibraryCollections()
        precondition(collections.items.isEmpty)
        let night = try collections.create(name: "  Movie Night ", members: ["movie-a"])
        precondition(collections.items.first?.name == "Movie Night")
        do {
            try collections.create(name: "movie night")
            preconditionFailure("Duplicate name accepted")
        } catch LibraryCollections.NameError.duplicate {}
        let tv = try collections.create(name: "Series")
        collections.setMembership(["show-a", "show-b"], included: true, in: tv)
        collections.setMembership(["show-a"], included: false, in: tv)
        collections.setMembership(["movie-a", "movie-b"], included: true, in: night)
        try collections.rename(night, to: "Weekend")
        collections.save(profileID: "default", to: prefs)
        let restored = LibraryCollections.load(profileID: "default", from: prefs)
        precondition(restored == collections)
        precondition(restored.items.first?.members == ["movie-a", "movie-b"])
        precondition(restored.items.last?.members == ["show-b"])
        precondition(LibraryCollections.load(profileID: "a2345678", from: prefs).items.isEmpty)
        collections.save(profileID: "guest", to: prefs)
        precondition(LibraryCollections.load(profileID: "guest", from: prefs).items.isEmpty)
        collections.remove(night)
        precondition(collections.items.count == 1 && collections.items.first?.id == tv)

        let data = prefs.data(forKey: LibraryCollections.preferenceKey(profileID: "default"))!
        let backup = LibraryBackup(version: 1, createdAt: .now, folders: [], privateFolders: [], sources: [],
                                   profiles: [], values: ["libraryCollections.default": .bytes(data)])
        precondition(backup.valuesToRestore(existing: [:], profileIDs: ["default"]).count == 1)
        precondition(backup.valuesToRestore(existing: ["libraryCollections.default": data], profileIDs: ["default"]).isEmpty)
        try collections.toggleMembership(["one", "two"], inNamed: "Favorites")
        precondition(collections.contains(members: ["one"], inNamed: "favorites"))
        try collections.toggleMembership(["two", "three"], inNamed: "FAVORITES")
        precondition(collections.contains(members: ["one", "two", "three"], inNamed: "favorites"))
        try collections.toggleMembership(["one", "two", "three"], inNamed: "Favorites")
        precondition(!collections.contains(members: ["one"], inNamed: "Favorites"))
        precondition(collections.items.filter { $0.name == "Favorites" }.count == 1)
        print("Library collection checks passed")
    }
}
