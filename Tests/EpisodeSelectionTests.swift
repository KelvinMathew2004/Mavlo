import Foundation

@main
struct EpisodeSelectionTests {
    static func main() {
        let announced = [0: 2, 1: 8, 2: 10]
        let firstSeason = EpisodeSelection.releasedCounts(announced, throughSeason: 1, episode: 8)
        precondition(firstSeason == [1: 8])
        precondition(EpisodeSelection.seriesPercent(firstSeason, items: []) { _, _ in 100 } == 100)
        precondition(EpisodeSelection.releasedCounts(announced, throughSeason: 2, episode: 3) == [1: 8, 2: 3])
        func episode(_ number: Int, season: Int = 1) -> SeriesRewatch.Episode {
            .init(season: season, number: number)
        }
        let second = episode(2), third = episode(3), fourth = episode(4)
        let fifth = episode(5), sixth = episode(6), newSeason = episode(1, season: 2)
        let available = [second, second, third, fourth, fifth, sixth, newSeason]
        var pass = SeriesRewatch(season: 1, now: 10)
        precondition(pass.scoped(available).count == 5 && pass.percent(for: available) == 0)
        precondition(pass.next(available: available) == second)
        pass.advanceCursor(to: 1, number: 2, available: available, at: 11)
        pass.record(40, for: second, at: 12)
        precondition(pass.next(available: available) == second && pass.progress(for: second) == 40)
        pass.record(100, for: second, at: 13)
        precondition(pass.next(available: available) == third)
        pass.advanceCursor(to: 1, number: 5, available: available, at: 14)
        precondition(pass.progress(for: third) == 100 && pass.progress(for: fourth) == 100)
        precondition(!pass.record(50, for: second, at: 15))
        precondition(!pass.record(50, for: newSeason, at: 15))
        pass.record(50, for: fifth, at: 16)
        precondition(pass.next(available: available) == fifth)
        let saved = try! JSONEncoder().encode(pass)
        var restored = try! JSONDecoder().decode(SeriesRewatch.self, from: saved)
        precondition(restored.id == pass.id && restored.updatedAt == 16)
        restored.record(0, for: fifth, at: 17)
        precondition(restored.next(available: available) == fifth)
        let withoutFifth = available.filter { $0 != fifth }
        precondition(restored.next(available: withoutFifth) == sixth)
        restored.advanceCursor(to: 1, number: 6, available: withoutFifth, at: 18)
        restored.record(100, for: sixth, at: 19)
        precondition(restored.isComplete(for: withoutFifth) && restored.percent(for: withoutFifth) == 100)
        precondition(restored.next(available: [newSeason]) == nil)
        precondition(!restored.isComplete(for: withoutFifth + [episode(7)]))
        precondition(!EpisodeSelection.commitsRewatch(time: 10, percent: 0.4))
        precondition(EpisodeSelection.commitsRewatch(time: 30, percent: 0.4))
        precondition(EpisodeSelection.commitsRewatch(time: 0, percent: 50))
        precondition(!EpisodeSelection.hasPausedResume(100))
        precondition(!EpisodeSelection.hasPausedResume(95))
        precondition(EpisodeSelection.hasPausedResume(50))
        let suite = "EpisodeSelectionTests." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let legacyKey = SeriesRewatch.legacyPreferenceKey(profileID: "viewer")
        let currentKey = SeriesRewatch.preferenceKey(profileID: "viewer")
        let legacy = """
        {"show":{"id":"00000000-0000-0000-0000-000000000001","episodes":["S1E2","S1E3"],
                 "positions":{"S1E2":100,"S1E3":25},"resumeEpisode":"S1E3","updatedAt":20}}
        """
        preferences.set(Data(legacy.utf8), forKey: legacyKey)
        let migrated = SeriesRewatch.load(profileID: "viewer", from: preferences)
        precondition(migrated["show"]?.next(available: available) == third)
        precondition(preferences.data(forKey: currentKey) != nil && preferences.data(forKey: legacyKey) == nil)
        typealias Item = EpisodeSelection.Item
        func item(_ number: Int, _ progress: Double = 0, season: Int = 1, at: Double = 0) -> Item {
            Item(season: season, number: number, watched: progress == 100, progress: progress, updated: at)
        }
        func select(_ items: [Item]) -> (index: Int, missing: Int?)? {
            EpisodeSelection.choose(items) { _, _ in false }
        }
        precondition(select([]) == nil)
        precondition(select([item(1,100),item(2)])?.index == 1)
        precondition(select([item(1),item(2,50.21)])?.index == 1)
        precondition(select([item(1,10,at:1),item(2,50,at:2)])?.index == 1)
        precondition(select([item(1,100),item(3)])?.missing == 2)
        precondition(select([item(1,100),item(3)])?.index == 1)
        precondition(select([item(2),item(3)])?.missing == 1)
        precondition(select([item(1,100),item(1,season:2)])?.missing == nil)
        precondition(select([item(1,season:0),item(1)])?.index == 1)
        precondition(EpisodeSelection.choose([item(3)]) { season, number in season == 1 && number <= 2 }?.missing == nil)
        let downloads = [item(2, 100), item(3), item(4)]
        precondition(select(downloads)?.index == 1)
        let counts = [0: 5, 1: 12, 2: 12]
        let percent = EpisodeSelection.seriesPercent(counts, items: downloads + [item(2,100)]) {
            season, episode in season == 1 && episode == 1 ? 100 : 0
        }
        precondition(abs(percent - 200.0 / 24) < 0.0001)
        let resumed = [item(3, 25), item(4)]
        precondition(select(resumed)?.index == 0)
        precondition(EpisodeSelection.seriesPercent(counts, items: resumed) {
            season, episode in season == 1 && episode <= 2 ? 100 : 0
        } == 225.0 / 24)
        precondition(EpisodeSelection.seriesPercent([:], items: downloads) { _, _ in 100 } == 0)
        precondition(select([item(1), item(2, 100, at: 20), item(3)])?.index == 2)
        precondition(select([item(1, 25, at: 10), item(2, 100, at: 20), item(3)])?.index == 2)
        precondition(select([item(1, 25, at: 30), item(2, 100, at: 20), item(3)])?.index == 0)
        let oneOff = Item(season: 1, number: 4, watched: true, progress: 50, updated: 40)
        let completed = [item(2, 100, at: 20), item(3, 100, at: 30), oneOff,
                         item(5, 100, at: 35), item(6, 100, at: 39)]
        precondition(select(completed)?.index == 2)
        precondition(select([oneOff])?.index == 0)
        precondition(select([item(2, 100, at: 20), item(4, 100, at: 41)])?.index == 0)
        precondition(EpisodeSelection.seriesPercent([1: 12, 2: 12], items: (1...12).map { item($0, 100) }) { _, _ in 0 } == 50)
        let removed = item(2, 100, at: 20)
        precondition(EpisodeSelection.choose([item(1), item(3)], lastCompleted: removed) { _, _ in false }?.index == 1)
        precondition(EpisodeSelection.remainingSeriesTime(counts: [0: 7, 1: 12, 2: 12], percent: 25, typicalRuntime: 2400) == 43_200)
        precondition(EpisodeSelection.remainingSeriesTime(counts: [1: 12], percent: 100, typicalRuntime: nil) == 0)
        precondition(EpisodeSelection.remainingSeriesTime(counts: [1: 12], percent: 20, typicalRuntime: nil) == nil)
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 2), to: (1, 3), seasonCounts: [:]) == "Skips S1 E2")
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 2), to: (1, 5), seasonCounts: [:]) == "Skips S1 E2–S1 E4")
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 10), to: (2, 1), seasonCounts: [1: 12]) == "Skips S1 E10–S1 E12")
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 5), to: (1, 2), seasonCounts: [:]) == nil)
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 2), to: (1, 5), seasonCounts: [:], rewatching: true) == nil)
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 2), to: (1, 5), seasonCounts: [:]) { _, number in number == 5 } == nil)
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 2), to: (1, 5), seasonCounts: [:]) { _, number in number == 3 } == "Skips S1 E2, S1 E4")
        print("Episode resume, next, gap, specials and Trakt history checks passed")
    }
}
