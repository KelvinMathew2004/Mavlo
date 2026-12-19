import CryptoKit
import Foundation

struct ServerCatalogueTitle: Codable, Equatable, Sendable {
    let itemID: String
    let mediaKey: String
    let title: String
    let year: String
    let season: Int?
    let episode: Int?
    let tmdbID: Int?
    let duration: Double?
    let seriesID: String?
    let sourceName: String
    let addedDate: Date

    var isValid: Bool {
        itemID.count <= (itemID.hasPrefix("dav_") ? 6144 : 256) && itemID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil &&
            mediaKey.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
    }

    static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func identity(serverID: UUID, itemID: String) -> String {
        "server:\(serverID.uuidString):\(hash(itemID))"
    }
}

struct ServerCatalogue {
    private struct Snapshot: Codable {
        let endpointKey: String
        let titles: [ServerCatalogueTitle]
    }

    let directory: URL

    init(directory: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? support.appendingPathComponent("Mavlo/ServerCatalogue", isDirectory: true)
    }

    private func file(_ serverID: UUID) -> URL { directory.appendingPathComponent(serverID.uuidString + ".json") }

    static func endpointKey(kind: String, address: String) -> String {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        var url = URLComponents(string: value.contains("://") ? value : "http://" + value)
        url?.user = nil
        url?.password = nil
        url?.query = nil
        url?.fragment = nil
        let endpoint = (url?.string ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return ServerCatalogueTitle.hash(kind + "|" + endpoint)
    }

    func load(serverID: UUID, endpointKey: String) -> [ServerCatalogueTitle] {
        guard let data = try? Data(contentsOf: file(serverID)),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.endpointKey == endpointKey else { return [] }
        var seen = Set<String>()
        return snapshot.titles.filter { $0.isValid && seen.insert($0.itemID).inserted }
    }

    func save(_ titles: [ServerCatalogueTitle], serverID: UUID, endpointKey: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var seen = Set<String>()
        let safe = titles.filter { $0.isValid && seen.insert($0.itemID).inserted }
        try JSONEncoder().encode(Snapshot(endpointKey: endpointKey, titles: safe))
            .write(to: file(serverID), options: .atomic)
    }

    func remove(serverID: UUID) {
        try? FileManager.default.removeItem(at: file(serverID))
    }
}
