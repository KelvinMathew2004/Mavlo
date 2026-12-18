import Foundation

struct LibraryFilterCriteria: Codable, Equatable {
    var type = "all"
    var watch = "all"
    var genre = "all"
    var format = "all"
    var decade = "all"
    var rating = "all"
    var runtime = "all"

    func includes(isTV: Bool, watched: @autoclosure () -> Bool, progress: @autoclosure () -> Double,
                  genres: @autoclosure () -> [String], formatMatches: @autoclosure () -> Bool,
                  year: @autoclosure () -> Int, rating: @autoclosure () -> Double,
                  personalRating: @autoclosure () -> Int, duration: @autoclosure () -> Double) -> Bool {
        if type == "movies" && isTV || type == "tv" && !isTV { return false }
        if watch != "all" {
            let completed = watched()
            let position = progress()
            let inProgress = position > 0 && position < 95 && !completed
            switch watch {
            case "unwatched": if completed || inProgress { return false }
            case "inProgress": if !inProgress { return false }
            case "watched": if !completed { return false }
            default: break
            }
        }
        if genre != "all" && !genres().contains(genre) { return false }
        if format != "all" && !formatMatches() { return false }
        if decade != "all" {
            let year = year()
            guard year > 0 else { return false }
            switch decade {
            case "2020s": if !(2020...2029).contains(year) { return false }
            case "2010s": if !(2010...2019).contains(year) { return false }
            case "2000s": if !(2000...2009).contains(year) { return false }
            case "1990s": if !(1990...1999).contains(year) { return false }
            case "classic": if year >= 1990 { return false }
            default: break
            }
        }
        switch self.rating {
        case "8plus": if rating() < 8 { return false }
        case "7plus": if rating() < 7 { return false }
        case "myRated": if personalRating() <= 0 { return false }
        default: break
        }
        if runtime != "all" {
            let seconds = duration()
            guard seconds > 60 else { return false }
            switch runtime {
            case "short": if seconds >= 5_400 { return false }
            case "standard": if !(5_400...8_400).contains(seconds) { return false }
            case "epic": if seconds <= 8_400 { return false }
            default: break
            }
        }
        return true
    }
}

struct LibraryFilterSnapshot: Codable, Equatable {
    var criteria = LibraryFilterCriteria()
    var search = ""
    var person: String?
    var sort = "title"
}

struct SmartLibraryFilter: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var filters: LibraryFilterSnapshot
}

struct SmartLibraryFilters: Codable, Equatable {
    private(set) var items: [SmartLibraryFilter] = []

    static func preferenceKey(profileID: String) -> String { "librarySmartFilters." + profileID }

    static func load(profileID: String, from defaults: UserDefaults) -> Self {
        guard profileID != "guest",
              let data = defaults.data(forKey: preferenceKey(profileID: profileID)),
              let saved = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return saved
    }

    func save(profileID: String, to defaults: UserDefaults) {
        guard profileID != "guest", let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.preferenceKey(profileID: profileID))
    }

    mutating func create(name: String, filters: LibraryFilterSnapshot) throws {
        let name = try validName(name, excluding: nil)
        items.append(SmartLibraryFilter(id: UUID(), name: name, filters: filters))
    }

    mutating func rename(_ id: UUID, to name: String) throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].name = try validName(name, excluding: id)
    }

    mutating func update(_ id: UUID, using filters: LibraryFilterSnapshot) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].filters = filters
    }

    mutating func remove(_ id: UUID) { items.removeAll { $0.id == id } }

    private func validName(_ input: String, excluding id: UUID?) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw LibraryCollections.NameError.empty }
        guard name.count <= 80 else { throw LibraryCollections.NameError.tooLong }
        guard !items.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw LibraryCollections.NameError.duplicate
        }
        return name
    }
}
