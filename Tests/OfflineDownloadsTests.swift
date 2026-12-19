import Foundation

@main
struct OfflineDownloadsTests {
    @MainActor
    static func main() async throws {
        let endpoint = URL(string: CommandLine.arguments[1])!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "mavlo-offline-fixture-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = OfflineDownloads(directory: directory, preferences: preferences)
        let serverID = UUID()
        func title(_ key: String) -> OfflineTitle {
            OfflineTitle(id: UUID(), serverID: serverID, itemID: key, mediaKey: String(repeating: "a", count: 64),
                         title: key, year: "2026", season: nil, episode: nil, tmdbID: nil, duration: nil,
                         certification: nil, sourceName: "Test", bytes: 0)
        }
        func request(_ path: String, token: String = "test-token-not-for-storage") -> URLRequest {
            let base = endpoint.appendingPathComponent(path)
            var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "token", value: token)]
            return URLRequest(url: components.url!)
        }
        func start(_ title: OfflineTitle, _ path: String) {
            store.enqueue(title, request: request(path))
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
        precondition(store.partialBytes(jellyfin.id) > 0)
        let partialArchive = try String(contentsOf: directory.appendingPathComponent(jellyfin.id.uuidString + ".transfer.json"), encoding: .utf8)
        precondition(!partialArchive.contains("test-token-not-for-storage") && !partialArchive.contains(endpoint.absoluteString))
        // A new instance represents relaunch. Only fresh credentials may resume the saved byte range.
        let relaunched = OfflineDownloads(directory: directory, preferences: preferences)
        precondition(relaunched.entry(serverID: serverID, itemID: "Jellyfin")?.phase == .paused)
        relaunched.retry(jellyfin.id, request: request("jellyfin", token: "rotated-token-not-for-storage"))
        try await wait { relaunched.entry(serverID: serverID, itemID: "Jellyfin")?.phase == .ready }
        let completed = relaunched.file(for: jellyfin)!
        let content = try Data(contentsOf: completed)
        let expected = Data(String(repeating: "mavlo-fixture-media", count: 560_000).utf8)
        precondition(content == expected)

        let changed = title("Changed")
        relaunched.enqueue(changed, request: request("changed"))
        try await wait {
            if case .downloading(let fraction) = relaunched.entry(serverID: serverID, itemID: "Changed")?.phase {
                return (fraction ?? 0) > 0 && (fraction ?? 0) < 1
            }
            return false
        }
        relaunched.pause(changed.id)
        try await Task.sleep(for: .milliseconds(600))
        let changedStore = OfflineDownloads(directory: directory, preferences: preferences)
        precondition(changedStore.partialBytes(changed.id) > 0)
        changedStore.retry(changed.id, request: request("changed", token: "rotated-token-not-for-storage"))
        try await wait { changedStore.entry(serverID: serverID, itemID: "Changed")?.phase == .ready }
        let replacement = try Data(contentsOf: changedStore.file(for: changed)!)
        precondition(replacement == Data(String(repeating: "new-fixture-content", count: 560_000).utf8))

        let invalid = title("Invalid")
        changedStore.enqueue(invalid, request: request("login"))
        try await wait {
            if case .failed = changedStore.entry(serverID: serverID, itemID: "Invalid")?.phase { return true }
            return false
        }
        let reopened = OfflineDownloads(directory: directory, preferences: preferences)
        precondition(reopened.entries.count == 5 && reopened.file(for: plex) != nil)
        precondition(reopened.entry(serverID: serverID, itemID: "Invalid")?.phase == .paused)
        let archive = try String(contentsOf: directory.appendingPathComponent("index.json"), encoding: .utf8)
        precondition(!archive.contains("test-token-not-for-storage") && !archive.contains("rotated-token-not-for-storage"))
        try reopened.remove(plex.id)
        precondition(reopened.file(for: plex) == nil)

        let subtitleJSON = Data(#"{"MediaSources":[{"Id":"source","MediaStreams":[{"Type":"Subtitle","Codec":"subrip","IsExternal":true,"Index":2,"Language":"eng"},{"Type":"Subtitle","Codec":"srt","IsExternal":false,"Index":3},{"Type":"Subtitle","Codec":"pgs","IsExternal":true,"Index":4}]}]}"#.utf8)
        let tracks = OfflineSubtitles.candidates(subtitleJSON, plex: false, itemID: "movie")
        precondition(tracks.count == 1 && tracks[0].1 == "/Videos/movie/source/Subtitles/2/Stream.srt")
        let plexJSON = Data(#"{"MediaContainer":{"Metadata":[{"Media":[{"Part":[{"Stream":[{"streamType":3,"codec":"vtt","key":"/library/streams/37"},{"streamType":3,"codec":"srt","key":"//other.host/file"}]}]}]}]}}"#.utf8)
        precondition(OfflineSubtitles.candidates(plexJSON, plex: true, itemID: "42").count == 1)

        let before = reopened.usedBytes
        reopened.setLimit(before + 1)
        let requestData = try await OfflineSubtitles.fetch(request("sidecar"), format: "srt", session: .shared)
        do {
            try reopened.saveSubtitle(tracks[0].0, data: requestData, for: jellyfin.id)
            preconditionFailure("Subtitle exceeded the storage limit")
        } catch { precondition(reopened.usedBytes == before) }
        reopened.setLimit(before + Int64(requestData.count))
        try reopened.saveSubtitle(tracks[0].0, data: requestData, for: jellyfin.id)
        precondition(reopened.usedBytes == before + Int64(requestData.count))
        let capped = title("Capped")
        reopened.enqueue(capped, request: request("plex"))
        try await wait {
            if case .failed(let reason) = reopened.entry(serverID: serverID, itemID: capped.itemID)?.phase {
                return reason.contains("storage limit")
            }
            return false
        }
        let restored = OfflineDownloads(directory: directory, preferences: preferences)

        precondition(restored.limit == reopened.limit && restored.usedBytes == reopened.usedBytes, "\(String(describing: restored.limit)) vs \(String(describing: reopened.limit)); \(restored.usedBytes) vs \(reopened.usedBytes)")
        precondition(restored.subtitleFiles(jellyfin.id).count == 1)
        try restored.remove(jellyfin.id)
        precondition(restored.usedBytes < reopened.usedBytes && restored.subtitleFiles(jellyfin.id).isEmpty)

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
