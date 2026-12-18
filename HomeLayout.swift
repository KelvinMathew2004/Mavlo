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
