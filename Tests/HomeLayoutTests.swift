import Foundation

@main
struct HomeLayoutTests {
    static func main() throws {
        var layout = HomeLayout()
        precondition(!layout.usesCustomSections && layout.showsFeaturedTitle)
        precondition(layout.order == HomeSection.allCases)
        layout.usesCustomSections = true
        layout.showsFeaturedTitle = false
        layout.setVisible(.startWatching, false)
        layout.move(.recentlyAdded, by: -1)
        layout.move(.recentlyAdded, by: -1)
        layout.move(.recentlyAdded, by: -1)
        precondition(layout.sections == [.recentlyAdded, .continueWatching, .collections, .smartFilters])
        let originalOrder = layout.order
        layout.move(.smartFilters, by: 1)
        precondition(layout.order == originalOrder)
        layout.setVisible(.startWatching, true)
        precondition(layout.sections == originalOrder)

        let suite = "MavloHomeLayoutTests." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        layout.save(profileID: "default", to: prefs)
        precondition(HomeLayout.load(profileID: "default", from: prefs) == layout)
        precondition(HomeLayout.load(profileID: "a234abcd", from: prefs) == HomeLayout())
        layout.save(profileID: "guest", to: prefs)
        precondition(HomeLayout.load(profileID: "guest", from: prefs) == HomeLayout())

        let key = HomeLayout.preferenceKey(profileID: "default")
        let encoded = prefs.data(forKey: key)!
        let backup = LibraryBackup(version: 1, createdAt: .now, folders: [], privateFolders: [], sources: [],
                                   profiles: [], values: [key: .bytes(encoded)])
        precondition(backup.valuesToRestore(existing: [:], profileIDs: ["default"])[key] == .bytes(encoded))
        HomeLayout().save(profileID: "default", to: prefs)
        precondition(prefs.data(forKey: key) == nil)
        precondition(HomeLayout.load(profileID: "default", from: prefs) == HomeLayout())
        print("Home layout checks passed")
    }
}
