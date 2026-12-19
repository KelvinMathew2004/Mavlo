import Foundation

// Source and client stand-ins keep the HTTP regression independent of the AppKit player.
struct MediaServer {
    enum Kind { case plex, jellyfin, emby }
    let id = UUID()
    let kind: Kind = .jellyfin
    let apiKey: String
    var watchUserID: String? = nil

    let baseURL: String
    var catalogueEndpointKey: String { "fixture" }
}

actor MediaServerClient {
    static let shared = MediaServerClient()
    func normalizedBase(_ raw: String) -> String { raw }
}

@main
struct ServerWatchServiceTests {
    @MainActor
    static func main() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let server = MediaServer(apiKey: "watch-token", baseURL: CommandLine.arguments[1])
        let store = ServerWatchSync(file: file)
        for item in ["older", "newer"] {
            let state = ServerWatchState(progress: 20, watched: false, duration: 1200, date: .now)
            store.enqueue(.init(id: UUID(), scope: server.watchScope, itemID: item, mediaKey: item,
                                state: state, event: .stop, needsMerge: false))
        }
        let relaunched = ServerWatchSync(file: file)
        precondition(relaunched.hasPending(server: server, itemID: "older"))
        var remoteItems: [String] = []
        await relaunched.flush(server, current: { true }, playbackItem: { nil }, applyRemote: { change, remote in
            precondition(remote.progress == 50)
            remoteItems.append(change.itemID)
        })
        precondition(remoteItems == ["newer"])
        precondition(!relaunched.hasPending(server: server, itemID: "older"))
        precondition(!relaunched.hasPending(server: server, itemID: "newer"))
        print("Server watch HTTP reconciliation checks passed")
    }
}
