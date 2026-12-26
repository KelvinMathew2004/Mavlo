import Foundation

@main
struct EpisodeSelectionTests {
    static func main() {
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
        let removed = item(2, 100, at: 20)
        precondition(EpisodeSelection.choose([item(1), item(3)], lastCompleted: removed) { _, _ in false }?.index == 1)
        precondition(EpisodeSelection.remainingSeriesTime(counts: [0: 7, 1: 12, 2: 12], percent: 25, typicalRuntime: 2400) == 43_200)
        precondition(EpisodeSelection.remainingSeriesTime(counts: [1: 12], percent: 100, typicalRuntime: nil) == 0)
        precondition(EpisodeSelection.remainingSeriesTime(counts: [1: 12], percent: 20, typicalRuntime: nil) == nil)
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 2), to: (1, 3), seasonCounts: [:]) == "Skips S1 E2")
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 2), to: (1, 5), seasonCounts: [:]) == "Skips S1 E2–S1 E4")
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 10), to: (2, 1), seasonCounts: [1: 12]) == "Skips S1 E10–S1 E12")
        precondition(EpisodeSelection.skippedEpisodeLabel(from: (1, 5), to: (1, 2), seasonCounts: [:]) == nil)
        print("Episode resume, next, gap, specials and Trakt history checks passed")
    }
}
