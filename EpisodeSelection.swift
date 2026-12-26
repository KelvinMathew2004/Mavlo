import Foundation

enum EpisodeSelection {
    struct Item {
        let season: Int
        let number: Int
        let watched: Bool
        let progress: Double
        let updated: Double
    }

    // Input is in season/episode order and contains only available copies.
    static func choose(_ items: [Item], lastCompleted: Item? = nil,
                       watchedRemotely: (Int, Int) -> Bool) -> (index: Int, missing: Int?)? {
        guard !items.isEmpty else { return nil }
        let regular = items.indices.filter { items[$0].season > 0 && items[$0].number > 0 }
        let order = regular.isEmpty ? Array(items.indices) : regular
        let localFinish = order.map { items[$0] }.filter(\.watched)
            .max { ($0.updated, $0.season, $0.number) < ($1.updated, $1.season, $1.number) }
        let latestFinish = [localFinish, lastCompleted].compactMap { $0 }
            .max { ($0.updated, $0.season, $0.number) < ($1.updated, $1.season, $1.number) }
        let resume = order.filter { !items[$0].watched && items[$0].progress > 0 && items[$0].progress < 95 }
            .max { items[$0].updated < items[$1].updated }
        if let resume, latestFinish == nil || items[resume].updated > (latestFinish?.updated ?? 0) {
            return (resume, nil)
        }
        let unwatched = order.filter { !items[$0].watched }
        guard let first = unwatched.first else { return (order[0], nil) }
        let next = latestFinish.flatMap { previous in
            unwatched.first { (items[$0].season, items[$0].number) > (previous.season, previous.number) }
        }
        let index = next ?? resume ?? first
        let target = items[index]
        if index == resume, target.progress > 0 { return (index, nil) }
        let previousLocal = items[..<index].last { $0.season == target.season }?.number ?? 0
        let previousCompletion = latestFinish.flatMap {
            $0.season == target.season && $0.number < target.number ? $0.number : nil
        } ?? 0
        let previous = max(previousLocal, previousCompletion)
        guard previous + 1 < target.number else { return (index, nil) }
        let gap = ((previous + 1)..<target.number).first { !watchedRemotely(target.season, $0) }
        return (index, gap)
    }

    static func skippedEpisodeLabel(from next: (season: Int, number: Int),
                                    to selected: (season: Int, number: Int),
                                    seasonCounts: [Int: Int]) -> String? {
        guard next.season > 0, next.number > 0, selected.season > 0, selected.number > 0,
              (next.season, next.number) < (selected.season, selected.number) else { return nil }
        let start = "S\(next.season) E\(next.number)"
        let end: (season: Int, number: Int)
        if selected.number > 1 {
            end = (selected.season, selected.number - 1)
        } else {
            let previous = selected.season - 1
            guard let count = seasonCounts[previous], count > 0 else {
                return "Skips from \(start) to before S\(selected.season) E\(selected.number)"
            }
            end = (previous, count)
        }
        if (next.season, next.number) == (end.season, end.number) { return "Skips \(start)" }
        return "Skips \(start)–S\(end.season) E\(end.number)"
    }

    static func seriesPercent(_ counts: [Int: Int], items: [Item], history: (Int, Int) -> Double) -> Double {
        var local: [Int: [Int: Double]] = [:]
        for item in items {
            let value = item.watched ? 100 : item.progress
            local[item.season, default: [:]][item.number] = max(value, local[item.season]?[item.number] ?? 0)
        }
        var total = 0
        var sum = 0.0
        for (season, count) in counts where season > 0 && count > 0 {
            total += count
            for episode in 1...count {
                let percent = local[season]?[episode] ?? history(season, episode)
                sum += min(100, max(0, percent))
            }
        }
        return total == 0 ? 0 : sum / Double(total)
    }

    static func remainingSeriesTime(counts: [Int: Int], percent: Double, typicalRuntime: Double?) -> Double? {
        let total = counts.filter { $0.key > 0 && $0.value > 0 }.values.reduce(0, +)
        guard total > 0 else { return nil }
        if percent >= 100 { return 0 }
        guard let typicalRuntime, typicalRuntime.isFinite, typicalRuntime > 0 else { return nil }
        return Double(total) * typicalRuntime * (1 - max(0, percent) / 100)
    }
}
