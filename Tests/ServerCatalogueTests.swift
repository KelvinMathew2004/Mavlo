import Foundation

@main
struct ServerCatalogueTests {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ServerCatalogue(directory: directory)
        let server = UUID()
        let key = ServerCatalogue.endpointKey(kind: "Plex", address: "https://user:password@server.test:32400/?token=secret")
        let rotated = ServerCatalogue.endpointKey(kind: "Plex", address: "https://server.test:32400/?token=rotated")
        precondition(key == rotated)
        let title = ServerCatalogueTitle(itemID: "123", mediaKey: String(repeating: "a", count: 64),
            title: "Example", year: "2026", season: nil, episode: nil, tmdbID: 42,
            duration: 6400, seriesID: nil, sourceName: "Plex", addedDate: .distantPast)
        try store.save([title, title], serverID: server, endpointKey: key)
        let reopened = ServerCatalogue(directory: directory)
        precondition(reopened.load(serverID: server, endpointKey: rotated) == [title])
        let file = directory.appendingPathComponent(server.uuidString + ".json")
        let json = try String(contentsOf: file, encoding: .utf8)
        precondition(!json.contains("password") && !json.contains("secret") && !json.contains("server.test"))
        precondition(ServerCatalogueTitle.identity(serverID: server, itemID: title.itemID)
            == ServerCatalogueTitle.identity(serverID: server, itemID: "123"))
        precondition(ServerCatalogueTitle.identity(serverID: server, itemID: "123")
            != ServerCatalogueTitle.identity(serverID: server, itemID: "124"))
        precondition(reopened.load(serverID: server, endpointKey: "changed endpoint").isEmpty)
        precondition(reopened.load(serverID: UUID(), endpointKey: rotated).isEmpty)
        reopened.remove(serverID: server)
        precondition(reopened.load(serverID: server, endpointKey: rotated).isEmpty)
        print("Server catalogue checks passed")
    }
}
