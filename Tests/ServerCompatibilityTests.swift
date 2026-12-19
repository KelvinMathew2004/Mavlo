import Foundation

private struct CompatibilityFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@main
struct ServerCompatibilityTests {
    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw CompatibilityFailure(message) }
    }

    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw CompatibilityFailure(message) }
        return value
    }

    private static func denied(_ label: String, _ action: () async throws -> Void) async throws {
        do {
            try await action()
        } catch {
            return
        }
        throw CompatibilityFailure("\(label) accepted expired credentials")
    }

    @MainActor
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 3 else { throw CompatibilityFailure("Expected a loopback fixture and scratch directory") }
        let root = URL(fileURLWithPath: args[2], isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        UserDefaults.standard.register(defaults: ["mediaServerClientID": "CFC99E4A-6FB8-489A-A50D-0D6FDB4E0414"])

        for (kind, slug, item, primary) in [
            (MediaServer.Kind.plex, "plex", "501", "7001"),
            (.jellyfin, "jellyfin", "jelly-item", "jelly-primary"),
            (.emby, "emby", "emby-item", "emby-primary")
        ] {
            let source = MediaServer(kind: kind, name: kind.rawValue, baseURL: args[1] + "/" + slug,
                                     apiKey: slug + "-valid", watchUserID: kind == .emby ? "emby-user" : nil)
            do {
                try await verify(source, item: item, primary: primary, slug: slug, root: root.appendingPathComponent(slug))
            } catch {
                throw CompatibilityFailure("\(kind.rawValue): \(error.localizedDescription)")
            }
            print("\(kind.rawValue) compatibility checks passed")
        }
    }

    @MainActor
    private static func verify(_ server: MediaServer, item: String, primary: String, slug: String, root: URL) async throws {
        let client = MediaServerClient.shared
        let plex = server.kind == .plex
        let account = plex ? nil : slug + "-user"
        let initial = try await client.fetchFilms(from: server)
        try expect(initial.count == 1, "Authenticated catalogue should return one record")
        let film = try require(initial.first, "Catalogue entry missing")
        try expect(film.remoteItemID == item && film.remoteServerID == server.id, "Wrong catalogue identity")
        if !plex {
            try expect(film.remoteSeriesID == slug + "-series" && film.season == 2 && film.episode == 4,
                       "Series identity was confused with episode identity")
        }
        let resolvedAccount = try await client.watchAccount(server)
        try expect(resolvedAccount == account, "Watch updates resolved the wrong account")

        var expired = server
        expired.apiKey = slug + "-expired"
        try await denied("Catalogue") { _ = try await client.fetchFilms(from: expired) }
        try await denied("Subtitles") { _ = try await client.offlineSubtitleRequests(expired, itemID: item) }

        var renewed = server
        renewed.apiKey = slug + "-renewed"
        let refreshed = try await client.fetchFilms(from: renewed)
        try expect(refreshed.first?.id == film.id && refreshed.first?.url != film.url,
                   "Credential rotation changed the stable library identity or reused the old URL")

        let requests = try await client.offlineSubtitleRequests(renewed, itemID: item)
        try expect(requests.count == 1, "Expected only the downloadable text subtitle from the selected source")
        let (track, subtitle) = try require(requests.first, "External subtitle missing")
        let path = plex ? "/library/streams/18" : "/Videos/\(item)/\(primary)/Subtitles/3/Stream.srt"
        try expect(subtitle.url?.path == "/" + slug + path && track.language == "eng" && track.format == "srt",
                   "Subtitle used an alternate rendition or item ID in place of a media source or stream ID")
        let subtitleData = try await OfflineSubtitles.fetch(subtitle, format: track.format, session: ServerScopedHTTP.session)
        try expect(String(decoding: subtitleData, as: UTF8.self).contains("Fixture subtitle"), "Subtitle data was not decoded")

        let download = try await client.originalDownloadRequest(itemID: item, server: renewed)
        let expected = plex ? "/library/parts/\(primary)/file.mkv" : "/Videos/\(item)/stream"
        try expect(download.url?.path == "/" + slug + expected, "Original download resolved the wrong rendition or part key")
        try await verifyDownload(download, film: film, item: item, root: root, unknownLength: server.kind == .emby)
        try await verifyWatch(server, expired: expired, renewed: renewed, item: item, root: root)
    }

    @MainActor
    private static func verifyDownload(_ request: URLRequest, film: Film, item: String, root: URL, unknownLength: Bool) async throws {
        let suiteName = "Mavlo.ServerCompatibility." + UUID().uuidString
        let prefs = try require(UserDefaults(suiteName: suiteName), "Could not isolate download preferences")
        defer { prefs.removePersistentDomain(forName: suiteName) }
        let serverID = try require(film.remoteServerID, "Download missing source identity")
        let store = OfflineDownloads(directory: root.appendingPathComponent("Downloads"), preferences: prefs)
        let title = OfflineTitle(id: UUID(), serverID: serverID, itemID: item, mediaKey: film.key,
                                 title: film.title, year: film.year, season: film.season, episode: film.episode,
                                 tmdbID: film.remoteTMDBID, duration: film.remoteDuration, certification: nil,
                                 sourceName: "Compatibility fixture", bytes: 0)
        store.enqueue(title, request: request)
        let deadline = Date().addingTimeInterval(12)
        var sawEstimate = false
        var sawIndeterminateBytes = false
        while Date() < deadline, let entry = store.entry(serverID: serverID, itemID: item) {
            switch entry.phase {
            case .downloading(let fraction):
                if let fraction, fraction > 0, fraction < 1 { sawEstimate = true }
                if fraction == nil, store.partialBytes(title.id) > 0 { sawIndeterminateBytes = true }
            case .ready:
                let file = try require(store.file(for: title), "Completed download has no file")
                let data = try Data(contentsOf: file)
                try expect(data == Data(String(repeating: "0123456789abcdef", count: 32768).utf8),
                           "Media bytes differed from the original")
                try expect(entry.title.bytes == data.count, "Completed byte estimate is incorrect")
                try expect(unknownLength ? sawIndeterminateBytes && !sawEstimate : sawEstimate,
                           "Download did not report the correct estimated or indeterminate progress")
                return
            case .failed(let message):
                throw CompatibilityFailure(message)
            case .paused:
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw CompatibilityFailure("Original download timed out")
    }

    @MainActor
    private static func verifyWatch(_ server: MediaServer, expired: MediaServer, renewed: MediaServer, item: String, root: URL) async throws {
        let file = root.appendingPathComponent("Watch.json")
        let store = ServerWatchSync(file: file)
        let mediaKey = String(repeating: "f", count: 64)
        func change(_ source: MediaServer, _ event: ServerWatchChange.Event, progress: Double, date: Date = .now) -> ServerWatchChange {
            .init(id: UUID(), scope: source.watchScope, itemID: item, mediaKey: mediaKey,
                  state: .init(progress: progress, watched: event == .watched, duration: 1200, date: date),
                  event: event, needsMerge: true)
        }
        func flush(_ sync: ServerWatchSync, _ source: MediaServer) async -> ServerWatchState? {
            var winner: ServerWatchState?
            await sync.flush(source, current: { true }, playbackItem: { nil }, applyRemote: { _, remote in winner = remote })
            return winner
        }

        store.enqueue(change(expired, .stop, progress: 20))
        _ = await flush(store, expired)
        try expect(store.hasPending(server: expired, itemID: item), "Expired credentials discarded queued progress")
        let relaunched = ServerWatchSync(file: file)
        try expect(relaunched.hasPending(server: expired, itemID: item) && !relaunched.hasPending(server: renewed, itemID: item),
                   "Relaunch did not preserve the queue or sent it to a different sign-in")

        relaunched.enqueue(change(renewed, .stop, progress: 20, date: Date(timeIntervalSince1970: 1000)))
        let winning = await flush(relaunched, renewed)
        try expect(winning?.progress == 50 && !relaunched.hasPending(server: renewed, itemID: item),
                   "Newer server progress did not win the timestamp merge")
        for (event, progress) in [(ServerWatchChange.Event.stop, 20.0), (.watched, 100), (.reset, 0)] {
            relaunched.enqueue(change(renewed, event, progress: progress))
            let winner = await flush(relaunched, renewed)
            try expect(winner == nil && !relaunched.hasPending(server: renewed, itemID: item),
                       "Server did not acknowledge \(event.rawValue)")
        }
        let url = try require(URL(string: renewed.baseURL + "/_fixture/writes"), "Fixture request failed")
        var request = URLRequest(url: url)
        request.setValue(renewed.apiKey, forHTTPHeaderField: renewed.kind == .plex ? "X-Plex-Token" : "X-Emby-Token")
        let (data, _) = try await URLSession.shared.data(for: request)
        let writes = try JSONDecoder().decode([String].self, from: data)
        let expected = renewed.kind == .jellyfin ? ["progress:240000", "watched", "reset"] :
            ["progress:240000", "watched", "reset", "progress:0"]
        try expect(writes == expected, "Unexpected writes, watch units, or replay order: \(writes)")
    }
}
