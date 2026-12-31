import Foundation

struct TraktCompletion: Codable, Equatable, Identifiable {
    let id: UUID
    let profile: String
    let mediaKey: String
    let title: String
    let year: Int?
    let tmdbID: Int?
    let season: Int?
    let episode: Int?
    let watchedAt: Date
    // Older queues decode with no submission. Never repeat a successful history
    // write just because Trakt's read model hasn't caught up.
    var submittedAt: Date?
    var historySubmitted: Bool?
    var verifyAfter: Date?

    var historyStart: Date {
        Date(timeIntervalSince1970: floor(watchedAt.timeIntervalSince1970 / 60) * 60)
    }

    func matchesViewing(_ entry: [String: Any]) -> Bool {
        guard matchesHistory(entry), let stamp = entry["watched_at"] as? String else { return false }
        let format = ISO8601DateFormatter()
        var date = format.date(from: stamp)
        if date == nil {
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            date = format.date(from: stamp)
        }
        // Trakt can store watch times at minute precision.
        guard let date else { return false }
        return date >= historyStart && date < watchedAt.addingTimeInterval(60)
    }

    init(profile: String, mediaKey: String, title: String, year: Int?, tmdbID: Int?,
         season: Int?, episode: Int?, watchedAt: Date = .now) {
        id = UUID()
        self.profile = profile
        self.mediaKey = mediaKey
        self.title = title
        self.year = year
        self.tmdbID = tmdbID
        self.season = season
        self.episode = episode
        self.watchedAt = watchedAt
    }

    var media: [String: Any] {
        var item: [String: Any] = ["title": title]
        if let year { item["year"] = year }
        if let tmdbID, tmdbID > 0 { item["ids"] = ["tmdb": tmdbID] }
        return item
    }

    var scrobbleBody: [String: Any] {
        if let season, let episode {
            return ["show": media, "episode": ["season": season, "number": episode], "progress": 100]
        }
        return ["movie": media, "progress": 100]
    }

    func matchesHistory(_ entry: [String: Any]) -> Bool {
        let candidate = (entry[episode == nil ? "movie" : "show"] as? [String: Any]) ?? [:]
        if let tmdbID, tmdbID > 0 {
            guard (candidate["ids"] as? [String: Any])?["tmdb"] as? Int == tmdbID else { return false }
        } else {
            guard let name = candidate["title"] as? String,
                  name.caseInsensitiveCompare(title) == .orderedSame else { return false }
            if let year, candidate["year"] as? Int != year { return false }
        }
        if let season, let episode {
            guard let item = entry["episode"] as? [String: Any],
                  item["season"] as? Int == season, item["number"] as? Int == episode else { return false }
        }
        return true
    }

    var historyBody: [String: Any] {
        let stamp = ISO8601DateFormatter().string(from: watchedAt)
        var item = media
        if let season, let episode {
            item["seasons"] = [["number": season, "episodes": [["number": episode, "watched_at": stamp]]]]
            return ["shows": [item]]
        }
        item["watched_at"] = stamp
        return ["movies": [item]]
    }
}

struct TraktCompletionQueue: Codable {
    private(set) var items: [TraktCompletion] = []

    mutating func enqueue(_ completion: TraktCompletion) {
        guard !items.contains(where: {
            $0.profile == completion.profile && $0.mediaKey == completion.mediaKey &&
                abs($0.watchedAt.timeIntervalSince(completion.watchedAt)) < 60
        }) else { return }
        items.append(completion)
    }

    func pending(for profile: String) -> [TraktCompletion] {
        items.filter { $0.profile == profile }
    }

    mutating func submitted(_ id: UUID, history: Bool, at date: Date = .now) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].submittedAt = date
        items[index].historySubmitted = history
    }

    mutating func deferVerification(_ id: UUID, now: Date = .now) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let age = now.timeIntervalSince(items[index].submittedAt ?? now)
        items[index].verifyAfter = now.addingTimeInterval(age < 300 ? 45 : (age < 3600 ? 900 : 86400))
    }

    mutating func acknowledge(_ id: UUID) {
        items.removeAll { $0.id == id }
    }

    mutating func remove(profile: String, mediaKey: String) {
        items.removeAll { $0.profile == profile && $0.mediaKey == mediaKey }
    }
}
