import Foundation

@main
struct OfflineDownloadsTests {
    @MainActor
    static func main() async throws {
        let endpoint = URL(string: CommandLine.arguments[1])!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineDownloads(directory: directory)
        let serverID = UUID()
        func title(_ key: String) -> OfflineTitle {
            OfflineTitle(id: UUID(), serverID: serverID, itemID: key, mediaKey: String(repeating: "a", count: 64),
                         title: key, year: "2026", season: nil, episode: nil, tmdbID: nil, duration: nil,
                         certification: nil, sourceName: "Test", bytes: 0)
        }
        func start(_ title: OfflineTitle, _ path: String) {
            let base = endpoint.appendingPathComponent(path)
            var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "token", value: "test-token-not-for-storage")]
            store.enqueue(title, request: URLRequest(url: components.url!))
        }
        func wait(_ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(15)
            while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
            precondition(predicate())
        }

        let plex = title("Plex")
        start(plex, "plex")
        start(title("Plex"), "plex")
        try await wait { store.entry(serverID: serverID, itemID: "Plex")?.phase == .ready }
        precondition(store.entries.filter { $0.title.itemID == "Plex" }.count == 1)

        let emby = title("Emby")
        start(emby, "emby")
        try await wait {
            if case .failed = store.entry(serverID: serverID, itemID: "Emby")?.phase { return true }
            return false
        }
        store.retry(emby.id)
        try await wait { store.entry(serverID: serverID, itemID: "Emby")?.phase == .ready }

        let jellyfin = title("Jellyfin")
        start(jellyfin, "jellyfin")
        try await wait {
            if case .downloading(let fraction) = store.entry(serverID: serverID, itemID: "Jellyfin")?.phase {
                return (fraction ?? 0) > 0 && (fraction ?? 0) < 1
            }
            return false
        }
        store.pause(jellyfin.id)
        precondition(store.entry(serverID: serverID, itemID: "Jellyfin")?.phase == .paused)
        try await Task.sleep(for: .milliseconds(600))
        store.retry(jellyfin.id)
        try await wait { store.entry(serverID: serverID, itemID: "Jellyfin")?.phase == .ready }

        let invalid = title("Invalid")
        start(invalid, "login")
        try await wait {
            if case .failed = store.entry(serverID: serverID, itemID: "Invalid")?.phase { return true }
            return false
        }
        let reopened = OfflineDownloads(directory: directory)
        precondition(reopened.entries.count == 3 && reopened.file(for: plex) != nil)
        let archive = try String(contentsOf: directory.appendingPathComponent("index.json"), encoding: .utf8)
        precondition(!archive.contains("test-token-not-for-storage"))
        try reopened.remove(plex.id)
        precondition(reopened.file(for: plex) == nil)

        var reconnect = ServerReconnect()
        precondition(reconnect.nextDelay() == .seconds(1))
        precondition(reconnect.nextDelay() == .seconds(3))
        precondition(reconnect.nextDelay() == .seconds(7))
        precondition(reconnect.nextDelay() == nil)
        reconnect.reset()
        precondition(reconnect.nextDelay() == .seconds(1))
        precondition(ServerReconnect.isPrematureEnd(position: 150, duration: 300))
        precondition(!ServerReconnect.isPrematureEnd(position: 294, duration: 300))
        precondition(ServerReconnect.loadArguments(path: "fixture", position: 91.5, paused: true).last == "start=91.500,pause=yes")
        print("Offline download and reconnect checks passed")
    }
}
