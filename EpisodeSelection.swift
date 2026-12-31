import Foundation

struct SeriesRewatch: Codable {
    struct Episode: Hashable, Comparable {
        let season: Int
        let number: Int

        var key: String { "S\(season)E\(number)" }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.season, lhs.number) < (rhs.season, rhs.number)
        }
    }

    let id: UUID
    let season: Int?
    private var positions: [String: Double] = [:]
    private var cursorSeason: Int?
    private var cursorEpisode: Int?
    private var resumeEpisode: String?
    private(set) var updatedAt: TimeInterval

    init(season: Int? = nil, now: TimeInterval) {
        id = UUID()
        self.season = season
        updatedAt = now
    }

    private var cursor: Episode? {
        guard let cursorSeason, let cursorEpisode else { return nil }
        return Episode(season: cursorSeason, number: cursorEpisode)
    }

    func inScope(season: Int, number: Int) -> Bool {
        number > 0 && (self.season == nil || self.season == season)
    }

    func scoped(_ available: [Episode]) -> [Episode] {
        let ordered = Set(available).sorted().filter { inScope(season: $0.season, number: $0.number) }
        guard season == nil, ordered.contains(where: { $0.season > 0 }) else { return ordered }
        return ordered.filter { $0.season > 0 }
    }

    func progress(for episode: Episode) -> Double {
        positions[episode.key] ?? 0
    }

    func percent(for available: [Episode]) -> Double {
        let episodes = scoped(available)
        return episodes.reduce(0) { $0 + progress(for: $1) } / Double(max(1, episodes.count))
    }

    func isComplete(for available: [Episode]) -> Bool {
        next(available: available) == nil
    }

    func next(available: [Episode], excluding current: Episode? = nil) -> Episode? {
        let unfinished = scoped(available).filter { $0 != current && progress(for: $0) < 100 }
        if let resume = unfinished.first(where: { $0.key == resumeEpisode }) { return resume }
        guard let cursor else { return unfinished.first }
        // A cleared or restarted episode remains the target until completed or removed.
        if unfinished.contains(cursor) { return cursor }
        return unfinished.first { $0 > cursor } ?? unfinished.first
    }

    mutating func advanceCursor(to season: Int, number: Int, available: [Episode], at date: TimeInterval) {
        let target = Episode(season: season, number: number)
        let episodes = scoped(available)
        guard episodes.contains(target), progress(for: target) < 100,
              cursor.map({ $0 < target }) ?? true else { return }
        for episode in episodes where episode < target {
            positions[episode.key] = 100
            if resumeEpisode == episode.key { resumeEpisode = nil }
        }
        cursorSeason = season
        cursorEpisode = number
        updatedAt = date
    }

    @discardableResult
    mutating func record(_ percent: Double, for episode: Episode, at date: TimeInterval) -> Bool {
        let previous = progress(for: episode)
        guard inScope(season: episode.season, number: episode.number), previous < 100,
              percent == 100 || EpisodeSelection.hasPausedResume(percent) || percent == 0,
              previous != percent else { return false }
        positions[episode.key] = percent > 0 ? percent : nil
        if EpisodeSelection.hasPausedResume(percent) {
            resumeEpisode = episode.key
        } else if resumeEpisode == episode.key {
            resumeEpisode = nil
        }
        updatedAt = date
        return true
    }

    static func preferenceKey(profileID: String) -> String { "seriesRewatchesV2." + profileID }
    static func legacyPreferenceKey(profileID: String) -> String { "seriesRewatches." + profileID }

    static func load(profileID: String, from defaults: UserDefaults) -> [String: Self] {
        guard profileID != "guest" else { return [:] }
        let key = preferenceKey(profileID: profileID)
        let legacyKey = legacyPreferenceKey(profileID: profileID)
        let decoder = JSONDecoder()
        if let data = defaults.data(forKey: key) {
            return (try? decoder.decode([String: Self].self, from: data)) ?? [:]
        }
        // V1's frozen episode list can be ignored when decoding its progress.
        guard let legacy = defaults.data(forKey: legacyKey),
              let saved = try? decoder.decode([String: Self].self, from: legacy),
              let data = try? JSONEncoder().encode(saved) else { return [:] }
        defaults.set(data, forKey: key)
        defaults.removeObject(forKey: legacyKey)
        return saved
    }
}

enum EpisodeSelection {
    static func hasPausedResume(_ percent: Double) -> Bool { percent > 0 && percent < 95 }

    static func commitsRewatch(time: Double, percent: Double) -> Bool {
        time >= 30 || percent >= 2
    }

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
        let resume = order.filter { hasPausedResume(items[$0].progress) }
            .max { items[$0].updated < items[$1].updated }
        if let resume, latestFinish == nil || items[resume].updated >= (latestFinish?.updated ?? 0) {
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
                                    seasonCounts: [Int: Int],
                                    rewatching: Bool = false,
                                    watched: (Int, Int) -> Bool = { _, _ in false }) -> String? {
        guard !rewatching, next.season > 0, next.number > 0, selected.season > 0, selected.number > 0,
              (next.season, next.number) < (selected.season, selected.number),
              !watched(next.season, next.number), !watched(selected.season, selected.number) else { return nil }
        var ranges: [String] = []
        for season in next.season...selected.season {
            let first = season == next.season ? next.number : 1
            let last = season == selected.season ? selected.number - 1 : seasonCounts[season] ?? first
            guard last >= first else { continue }
            var start: Int?
            for number in first...last {
                if !watched(season, number), start == nil { start = number }
                if let lower = start, watched(season, number) || number == last {
                    let upper = watched(season, number) ? number - 1 : number
                    ranges.append(lower == upper ? "S\(season) E\(lower)" : "S\(season) E\(lower)–S\(season) E\(upper)")
                    start = nil
                }
            }
        }
        return ranges.isEmpty ? nil : "Skips " + ranges.joined(separator: ", ")
    }

    static func releasedCounts(_ counts: [Int: Int], throughSeason season: Int, episode: Int) -> [Int: Int] {
        guard season > 0, episode > 0 else { return [:] }
        var released = counts.filter { $0.key > 0 && $0.key < season && $0.value > 0 }
        released[season] = min(counts[season] ?? episode, episode)
        return released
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
