import Foundation

struct CustomCollection: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var members: Set<String>
}

struct LibraryCollections: Codable, Equatable {
    private(set) var items: [CustomCollection] = []

    static func preferenceKey(profileID: String) -> String {
        "libraryCollections." + profileID
    }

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

    enum NameError: LocalizedError {
        case empty, duplicate, tooLong
        var errorDescription: String? {
            switch self {
            case .empty: return "Enter a collection name."
            case .duplicate: return "A collection with this name already exists."
            case .tooLong: return "Keep the collection name under 81 characters."
            }
        }
    }

    @discardableResult
    mutating func create(name: String, members: Set<String> = []) throws -> UUID {
        let name = try validatedName(name, excluding: nil)
        let id = UUID()
        items.append(CustomCollection(id: id, name: name, members: members))
        return id
    }

    mutating func rename(_ id: UUID, to name: String) throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].name = try validatedName(name, excluding: id)
    }

    mutating func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
    }

    mutating func setMembership(_ members: Set<String>, included: Bool, in id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if included { items[index].members.formUnion(members) }
        else { items[index].members.subtract(members) }
    }

    func contains(members: Set<String>, inNamed name: String) -> Bool {
        guard !members.isEmpty,
              let collection = items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return false }
        return members.isSubset(of: collection.members)
    }

    mutating func toggleMembership(_ members: Set<String>, inNamed name: String) throws {
        guard !members.isEmpty else { return }
        if let collection = items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            setMembership(members, included: !members.isSubset(of: collection.members), in: collection.id)
        } else {
            try create(name: name, members: members)
        }
    }

    private func validatedName(_ input: String, excluding id: UUID?) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw NameError.empty }
        guard name.count <= 80 else { throw NameError.tooLong }
        guard !items.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw NameError.duplicate
        }
        return name
    }
}
