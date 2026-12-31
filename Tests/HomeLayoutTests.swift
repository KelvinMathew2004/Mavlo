import Foundation

@main
struct HomeLayoutTests {
    static func main() throws {
        var history = HomeWatchHistory(trakt: 300)
        history.include(HomeWatchHistory(trakt: 400))
        precondition(history.date == 400)
        history.include(HomeWatchHistory(local: 100))
        history.include(HomeWatchHistory(local: 200, trakt: 500))
        precondition(history.date == 200)

        var taste = HomeInterests()
        taste.record(genres: ["Mystery"], director: "A", related: [42], collectionID: 8,
                     isShow: false, rating: 9, ageDays: 2)
        taste.record(genres: ["Comedy"], director: nil, related: [], isShow: true, rating: 2, ageDays: 20)
        func score(_ genre: String, show: Bool = false, listed: Bool = false) -> Double {
            taste.score(genres: [genre], director: nil, id: 42, isShow: show, watchlisted: listed,
                        votes: 7, ageDays: 60)
        }
        precondition(score("Mystery") > score("Drama") && score("Drama") > score("Comedy"))
        precondition(score("Drama") > score("Drama", show: true))
        precondition(score("Drama", listed: true) > score("Drama"))
        let sequel = taste.score(genres: ["Drama"], director: nil, id: 99, collectionID: 8, isShow: false,
                                 watchlisted: false, votes: 7, ageDays: 60)
        let unrelated = taste.score(genres: ["Drama"], director: nil, id: 99, collectionID: 9, isShow: false,
                                     watchlisted: false, votes: 7, ageDays: 60)
        precondition(sequel > unrelated)
        let ranks = [
            HomeStartRank(finished: true, score: 100, added: .now, id: "seen"),
            HomeStartRank(finished: false, score: 1, added: .now, id: "other"),
            HomeStartRank(finished: false, score: 10, added: .distantPast, id: "pick")
        ]
        precondition(ranks.sorted { $0.precedes($1) }.map(\.id) == ["pick", "other", "seen"])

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
