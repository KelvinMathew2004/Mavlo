import Foundation

struct MovieEditionIdentity {
    let key: String
    let title: String
    let year: String
    let tmdbID: Int?

    private var filenameGroup: String {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "mv::\(title)|\(year)"
    }

    // A resolved title can unite copies with different filenames. Unmatched copies may
    // join a filename group only when its known TMDB identity is unambiguous.
    static func groups(for movies: [Self]) -> [String: String] {
        var known = [String: Set<Int>]()
        for movie in movies {
            if let id = movie.tmdbID, id > 0 {
                known[movie.filenameGroup, default: []].insert(id)
            }
        }
        return Dictionary(movies.map { movie in
            let candidates = known[movie.filenameGroup] ?? []
            let id = movie.tmdbID.flatMap { $0 > 0 ? $0 : nil }
                ?? (candidates.count == 1 ? candidates.first : nil)
            return (movie.key, id.map { "tmdb::\($0)" } ?? movie.filenameGroup)
        }, uniquingKeysWith: { first, _ in first })
    }
}

struct MovieEditionPreferences {
    let defaults: UserDefaults

    static func cleanedName(_ input: String) -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(name.filter { !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }.prefix(80))
    }

    func name(for key: String) -> String? {
        defaults.string(forKey: "movieEditionName." + key).map(Self.cleanedName).flatMap { $0.isEmpty ? nil : $0 }
    }

    func setName(_ input: String, for key: String) {
        let name = Self.cleanedName(input)
        if name.isEmpty { defaults.removeObject(forKey: "movieEditionName." + key) }
        else {
            defaults.set(name, forKey: "movieEditionName." + key)
            markIndependent([key])
        }
    }

    func isIndependent(_ key: String) -> Bool {
        defaults.bool(forKey: "movieEditionIndependent." + key)
    }

    // Keep this after other versions go offline, so their progress stays separate.
    func markIndependent(_ keys: [String]) {
        for key in keys where !isIndependent(key) {
            defaults.set(true, forKey: "movieEditionIndependent." + key)
        }
    }

    private func preferenceKey(_ key: String, profileID: String) -> String {
        "movieEditionPreferred.\(profileID).\(key)"
    }

    func preferredKey(in keys: [String], profileID: String) -> String? {
        if profileID == "guest" { return nil }
        return keys.compactMap { key -> (String, Double)? in
            let timestamp = defaults.double(forKey: preferenceKey(key, profileID: profileID))
            return timestamp > 0 ? (key, timestamp) : nil
        }.max { $0.1 < $1.1 }?.0
    }

    func setPreferred(_ key: String?, in keys: [String], profileID: String, now: Date = Date()) {
        guard profileID != "guest" else { return }
        if let key, !keys.contains(key) { return }
        for member in keys { defaults.removeObject(forKey: preferenceKey(member, profileID: profileID)) }
        if let key {
            defaults.set(now.timeIntervalSinceReferenceDate, forKey: preferenceKey(key, profileID: profileID))
        }
    }
}

struct TVMatchIdentity {
    let title: String
    let year: String
    let season: Int?
    let episode: Int?
    var serverID: UUID? = nil
    var seriesID: String? = nil

    func belongs(to show: Self) -> Bool {
        guard season != nil, episode != nil, show.season != nil, show.episode != nil else { return false }
        if let serverID, serverID == show.serverID, let seriesID, let otherID = show.seriesID {
            return seriesID == otherID
        }
        guard title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == show.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        // Server years refer to individual episodes and vary over a show's run.
        return serverID != nil || show.serverID != nil || year.isEmpty || show.year.isEmpty || year == show.year
    }
}

struct CopyQuality: Comparable {
    let available: Bool
    let width: Int
    let remux: Bool
    let bytes: Int
    let local: Bool

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.available != rhs.available { return !lhs.available }
        if lhs.width != rhs.width { return lhs.width < rhs.width }
        if lhs.remux != rhs.remux { return !lhs.remux }
        if lhs.local != rhs.local { return !lhs.local }
        return lhs.bytes < rhs.bytes
    }

    static func estimatedWidth(_ name: String) -> Int {
        let tokens = Set(name.lowercased().split { !$0.isLetter && !$0.isNumber })
        for (tags, width) in [(["4320p","8k"],7680), (["2160p","4k","uhd"],3840),
                              (["1080p","1080i"],1920), (["720p"],1280), (["480p","576p"],720)] {
            if tags.contains(where: { tokens.contains(Substring($0)) }) { return width }
        }
        return 0
    }
}
