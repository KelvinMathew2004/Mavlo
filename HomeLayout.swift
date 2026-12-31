import Foundation

enum HomeSection: String, CaseIterable, Codable, Identifiable {
    case continueWatching, startWatching, recentlyAdded, collections, smartFilters
    var id: String { rawValue }

    var label: String {
        switch self {
        case .continueWatching: return "Continue Watching"
        case .startWatching: return "Start Watching"
        case .recentlyAdded: return "Recently Added"
        case .collections: return "Collections"
        case .smartFilters: return "Smart Filters"
        }
    }
}

struct HomeLayout: Codable, Equatable {
    var usesCustomSections = false
    var showsFeaturedTitle = true
    private(set) var order = HomeSection.allCases
    private(set) var hidden = Set<HomeSection>()

    var sections: [HomeSection] { order.filter { !hidden.contains($0) } }

    mutating func setVisible(_ section: HomeSection, _ visible: Bool) {
        if visible { hidden.remove(section) }
        else { hidden.insert(section) }
    }

    mutating func move(_ section: HomeSection, by offset: Int) {
        guard let from = order.firstIndex(of: section), offset == -1 || offset == 1 else { return }
        let to = from + offset
        guard order.indices.contains(to) else { return }
        order.swapAt(from, to)
    }

    static func preferenceKey(profileID: String) -> String { "libraryHomeLayout." + profileID }

    static func load(profileID: String, from defaults: UserDefaults) -> Self {
        guard profileID != "guest",
              let data = defaults.data(forKey: preferenceKey(profileID: profileID)),
              var layout = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        var seen = Set<HomeSection>()
        layout.order = (layout.order + HomeSection.allCases).filter { seen.insert($0).inserted }
        return layout
    }

    func save(profileID: String, to defaults: UserDefaults) {
        guard profileID != "guest" else { return }
        let key = Self.preferenceKey(profileID: profileID)
        if self == Self() {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: key)
        }
    }
}

struct HomeWatchHistory {
    var local: TimeInterval = 0
    var trakt: TimeInterval = 0

    var date: TimeInterval { local > 0 ? local : trakt }

    mutating func include(_ other: Self) {
        local = max(local, other.local)
        trakt = max(trakt, other.trakt)
    }
}

struct HomeInterests {
    private var genres = [String: Double]()
    private var directors = [String: Double]()
    private var relatedMovies = [Int: Double]()
    private var relatedShows = [Int: Double]()
    private var movieCollections = [Int: Double]()

    // Count a series or a movie with multiple editions once.
    mutating func record(genres names: [String], director: String?, related: [Int], collectionID: Int? = nil,
                         isShow: Bool, rating: Int, ageDays: Double) {
        let preference = rating == 0 ? 1 : Double(rating - 5) / 2
        let weight = preference * (1 + max(0, 1 - ageDays / 30))
        for name in names { genres[name, default: 0] += weight }
        if let director { directors[director, default: 0] += weight }
        if !isShow, let collectionID { movieCollections[collectionID, default: 0] += weight }
        for id in related {
            if isShow { relatedShows[id, default: 0] += weight }
            else { relatedMovies[id, default: 0] += weight }
        }
    }

    func score(genres names: [String], director: String?, id: Int?, collectionID: Int? = nil, isShow: Bool,
               watchlisted: Bool, votes: Double, ageDays: Double) -> Double {
        func affinity(_ weight: Double) -> Double { weight / (abs(weight) + 2) }
        let genre = names.reduce(0.0) { $0 + affinity(genres[$1] ?? 0) } / Double(max(1, names.count))
        let creator = director.flatMap { directors[$0] } ?? 0
        let related = id.flatMap { isShow ? relatedShows[$0] : relatedMovies[$0] } ?? 0
        let franchise = isShow ? 0 : collectionID.flatMap { movieCollections[$0] } ?? 0
        return (watchlisted ? 14 : 0) + genre * 10 + affinity(creator) * 9
            + affinity(related) * 12 + affinity(franchise) * 18 + votes + max(0, 6 - ageDays * 0.4)
    }
}

struct HomeStartRank {
    let finished: Bool
    let score: Double
    let added: Date
    let id: String

    func precedes(_ other: Self) -> Bool {
        if finished != other.finished { return !finished }
        if score != other.score { return score > other.score }
        if added != other.added { return added > other.added }
        return id < other.id
    }
}
