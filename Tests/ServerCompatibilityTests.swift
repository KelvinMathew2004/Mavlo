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
        throw CompatibilityFailure("\(label) unexpectedly succeeded")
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
        try verifyLibraryProtection(root: root.appendingPathComponent("Protection"))
        print("Protected folder, disc, and central playback checks passed")
        try await verifyCloudPaths(endpoint: args[1], root: root.appendingPathComponent("Cloud"))
        print("Synced folder and WebDAV offline checks passed")
        try await verifyDirectCloudFolders()
    }

    @MainActor
    private static func verifyDirectCloudFolders() async throws {
        for kind in [MediaServer.Kind.googleDrive, .dropbox, .oneDrive] {
            let folder = kind == .dropbox ? "/Movies" : "root"
            let id = kind == .dropbox ? "id:movie" : "movie"
            let sid = kind == .dropbox ? "id:subtitle" : "subtitle"
            var server = MediaServer(kind: kind, name: "", baseURL: folder, apiKey: "fixture-token")
            let stub: (URLRequest) async throws -> (Data, URLResponse) = { request in
                let url = try require(request.url, "No provider URL")
                try expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token", "Provider request omitted its token")
                let payload: [String: Any]
                switch (kind, url.path) {
                case (.googleDrive, "/drive/v3/about"): payload = ["user": ["permissionId": "user"]]
                case (.googleDrive, "/drive/v3/files"):
                    let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pageToken" }
                    if page != nil { payload = ["files": [["id": sid, "name": "Movie.en.srt"]]] }
                    else { payload = ["files": [["id": id, "name": "Movie.mkv"]], "nextPageToken": "second"] }
                case (.dropbox, "/2/users/get_current_account"):
                    try expect(request.httpMethod == "POST", "Dropbox account route must be POST")
                    payload = ["account_id": "user"]
                case (.dropbox, "/2/files/list_folder"):
                    payload = ["entries": [[".tag": "file", "id": id, "name": "Movie.mkv"]], "has_more": true, "cursor": "second"]
                case (.dropbox, "/2/files/list_folder/continue"):
                    payload = ["entries": [[".tag": "file", "id": sid, "name": "Movie.en.srt"]], "has_more": false]
                case (.oneDrive, "/v1.0/me/drive"): payload = ["id": "user"]
                case (.oneDrive, "/v1.0/me/drive/root/children"):
                    if url.query?.contains("cursor") == true {
                        payload = ["value": [["file": [:], "id": sid, "name": "Movie.en.srt"]]]
                    } else {
                        payload = ["value": [["file": [:], "id": id, "name": "Movie.mkv"]],
                            "@odata.nextLink": "https://graph.microsoft.com/v1.0/me/drive/root/children?cursor=second"]
                    }
                case (.oneDrive, "/v1.0/me/drive/items/" + id), (.oneDrive, "/v1.0/me/drive/items/" + sid):
                    payload = ["id": url.lastPathComponent, "@microsoft.graph.downloadUrl": "https://download.example.test/file"]
                default: throw CompatibilityFailure("Unexpected provider path " + url.path)
                }
                return (try JSONSerialization.data(withJSONObject: payload),
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            server.cloudAccount = try await CloudFolderSource(server: server, load: stub).account()
            let client = try CloudFolderSource(server: server, load: stub)
            let films = try await client.films()
            try expect(films.count == 1 && films.first?.remoteItemID == id && films.first?.url.scheme == "mavlo-cloud", "Cloud catalogue has invalid identity")
            let tracks = try await client.subtitles(itemID: id)
            try expect(tracks.count == 1 && tracks[0].0.language == "en", "Paginated subtitle was not matched")
            let original = try await client.downloadRequest(itemID: id)
            switch kind {
            case .googleDrive:
                try expect(original.url?.query == "alt=media" && original.value(forHTTPHeaderField: "Authorization") != nil, "Drive did not request original bytes")
            case .dropbox:
                try expect(original.httpMethod == "POST" && original.value(forHTTPHeaderField: "Dropbox-API-Arg")?.contains(id) == true, "Dropbox content request lost its ID")
            case .oneDrive:
                try expect(original.url?.host == "download.example.test" && original.value(forHTTPHeaderField: "Authorization") == nil,
                           "OneDrive token must never accompany its download URL")
            default: break
            }
            server.cloudAccount = "other-account"
            let foreign = try CloudFolderSource(server: server, load: stub)
            try await denied("Cloud account change") { _ = try await foreign.list() }
            try await denied("Cloud download for another account") { _ = try await foreign.downloadRequest(itemID: id) }
            let expired = try CloudFolderSource(server: server) { request in
                (Data(), HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            }
            try await denied("Expired cloud token") { _ = try await expired.account() }
            if kind == .oneDrive {
                server.cloudAccount = ServerCatalogueTitle.hash("OneDrive|user")
                let invalidPagination = try CloudFolderSource(server: server) { request in
                    if request.url?.path == "/v1.0/me/drive" { return try await stub(request) }
                    try expect(request.url?.host == "graph.microsoft.com", "Pagination requested an untrusted host")
                    let payload: [String: Any] = ["value": [], "@odata.nextLink": "https://example.test/next"]
                    return (try JSONSerialization.data(withJSONObject: payload),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                try await denied("Off-provider continuation") { _ = try await invalidPagination.list() }
            }
        }
        print("Google Drive, Dropbox, and OneDrive catalogue and transfer fixtures passed")
    }

    @MainActor
    private static func verifyLibraryProtection(root: URL) throws {
        let privateFolder = root.appendingPathComponent("Private")
        let discRoot = root.appendingPathComponent("Disc")
        let videoTS = discRoot.appendingPathComponent("VIDEO_TS")
        let legacyFolder = videoTS.appendingPathComponent("Private")
        for folder in [privateFolder, legacyFolder] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let visible = root.appendingPathComponent("Public Movie.mkv")
        let hidden = privateFolder.appendingPathComponent("Private Movie.mkv")
        for file in [visible, hidden, videoTS.appendingPathComponent("VIDEO_TS.IFO")] {
            try Data().write(to: file)
        }
        let protected: Set<String> = [privateFolder.path, legacyFolder.path]
        let scanned = Film.scan([root.path], excluding: protected).map { $0.url.lastPathComponent }
        try expect(scanned == [visible.lastPathComponent], "Unexpected titles in protected scan: \(scanned)")
        try expect(Film.scan([discRoot.path], excluding: protected).isEmpty, "An explicit protected DVD root appeared in the library")
        try expect(Film(dvdRoot: discRoot).isProtected(from: protected), "Playback did not recognize the protected DVD")
        try expect(Film.scan([discRoot.path]).contains(where: \.isDVDDisc), "An unprotected DVD should remain discoverable")

        let library = Library()
        library.privateFolders = protected
        library.privateFoldersUnlocked = false
        library.profiles = [.primary]
        library.activeProfileID = ViewerProfile.primary.id
        library.play(Film(hidden))
        try expect(!library.playing && !library.message.isEmpty, "The central playback gate accepted a locked title")
        let playlist = root.appendingPathComponent("test.m3u")
        try PlaylistFile.encode([visible, hidden]).write(to: playlist)
        try library.importPlaylist(playlist)
        try expect(library.upNextQueue.map(\.url) == [visible], "Playlist import exposed a protected title")
        let exported = root.appendingPathComponent("export.m3u8")
        try library.exportQueue(to: exported)
        let exportedURLs = try PlaylistFile.load(exported)
        try expect(exportedURLs == [visible], "Playlist export did not preserve the permitted local file")
        library.clearQueue()

        library.profiles[0].maturityLimit = .kids
        library.message = ""
        library.play(Film(visible))
        try expect(!library.playing && !library.message.isEmpty, "The central playback gate accepted an unmatched title for a restricted viewer")
    }

    @MainActor
    private static func verifyCloudPaths(endpoint: String, root: URL) async throws {
        let folder = root.appendingPathComponent("Synced/Movies")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let localURL = folder.appendingPathComponent("Cloud Film 2026.mkv")
        let contents = Data("locally materialized file fixture".utf8)
        try contents.write(to: localURL)
        try Data().write(to: folder.appendingPathComponent("readme.txt"))
        let materialized = Film.scan([folder.deletingLastPathComponent().path])
        let local = try require(materialized.first, "The local folder scanner missed materialized cloud media")
        let localData = try Data(contentsOf: local.url)
        try expect(materialized.count == 1 && !local.isRemote && local.title == "Cloud Film" && localData == contents,
                   "Materialized cloud media did not behave like a regular library file")

        let source = MediaServer(kind: .webdav, name: "Cloud fixture", baseURL: endpoint + "/dav/Movies",
                                 apiKey: "fixture:app-password")
        let client = MediaServerClient.shared
        let films = try await client.fetchFilms(from: source)
        let film = try require(films.first, "The authenticated WebDAV listing found no movie")
        try expect(films.count == 1 && film.isRemote && film.title == "Cloud Film" && film.year == "2026",
                   "The WebDAV folder listing did not return its direct movie file")
        var invalid = source
        invalid.apiKey = "fixture:wrong-password"
        try await denied("WebDAV listing") { _ = try await client.fetchFilms(from: invalid) }
        try expect(source.supportsOfflineCatalogue && !source.supportsWatchSync, "DAV capability routing is incorrect")
        let item = try require(film.remoteItemID, "DAV media identity missing")
        let record = try require(film.catalogueTitle, "DAV catalogue record missing")
        let catalogue = ServerCatalogue(directory: root.appendingPathComponent("Catalogue"))
        try catalogue.save([record], serverID: source.id, endpointKey: source.catalogueEndpointKey)
        let saved = try require(catalogue.load(serverID: source.id, endpointKey: source.catalogueEndpointKey).first,
                                "DAV catalogue did not survive relaunch")
        let placeholder = Film(catalogue: saved, serverID: source.id)
        try expect(placeholder.isCataloguePlaceholder && placeholder.id == film.id && placeholder.key == film.key,
                   "Offline title lost its stable identity")
        let archive = try Data(contentsOf: root.appendingPathComponent("Catalogue/\(source.id.uuidString).json"))
        try expect(!String(decoding: archive, as: UTF8.self).contains("app-password"),
                   "Catalogue stored DAV credentials")

        var renewed = source
        renewed.apiKey = "fixture:renewed-password"
        let refreshed = try await client.fetchFilms(from: renewed)
        try expect(refreshed.first?.id == film.id && refreshed.first?.key == film.key &&
                   renewed.catalogueEndpointKey == source.catalogueEndpointKey,
                   "Credential renewal broke DAV identity")
        var otherUser = source
        otherUser.apiKey = "other-user:app-password"
        try expect(catalogue.load(serverID: source.id, endpointKey: otherUser.catalogueEndpointKey).isEmpty,
                   "Different DAV account inherited the old catalogue")
        try await denied("Different DAV account") {
            _ = try await client.originalDownloadRequest(itemID: item, server: otherUser)
        }
        try await denied("Invalid DAV identity") {
            _ = try await client.originalDownloadRequest(itemID: "fixture-item", server: source)
        }

        let request = try await client.originalDownloadRequest(itemID: item, server: source)
        try expect(request.url?.user == nil && request.url?.password == nil
                   && request.value(forHTTPHeaderField: "Authorization") != nil,
                   "DAV download should authenticate using a header")
        var range = request
        range.setValue("bytes=16-31", forHTTPHeaderField: "Range")
        let (sample, response) = try await ServerScopedHTTP.session.data(for: range)
        let http = response as? HTTPURLResponse
        try expect(http?.statusCode == 206 && http?.value(forHTTPHeaderField: "Content-Range") == "bytes 16-31/524288"
                   && sample == Data("0123456789abcdef".utf8), "WebDAV byte-range probe did not return the selected bytes")

        let subtitleRequests = try await client.offlineSubtitleRequests(renewed, itemID: item)
        try expect(subtitleRequests.count == 1, "DAV matched a similarly named movie's subtitle")
        let (track, subtitleRequest) = try require(subtitleRequests.first, "DAV sidecar not found")
        try expect(track.language == "eng" && track.format == "srt", "Wrong DAV subtitle language")
        let subtitle = try await OfflineSubtitles.fetch(subtitleRequest, format: track.format, session: ServerScopedHTTP.session)

        let suiteName = "Mavlo.DAVCompatibility." + UUID().uuidString
        let prefs = try require(UserDefaults(suiteName: suiteName), "Could not isolate preferences")
        defer { prefs.removePersistentDomain(forName: suiteName) }
        let directory = root.appendingPathComponent("Downloads")
        let store = OfflineDownloads(directory: directory, preferences: prefs)
        let title = OfflineTitle(id: UUID(), serverID: source.id, itemID: item, mediaKey: film.key,
                                 title: film.title, year: film.year, season: film.season, episode: film.episode,
                                 tmdbID: nil, duration: nil, certification: nil, sourceName: "DAV fixture", bytes: 0)
        store.enqueue(title, request: request)
        try await wait("DAV did not receive a partial file") {
            if case .downloading(let fraction) = store.entry(serverID: source.id, itemID: item)?.phase {
                return (fraction ?? 0) > 0 && (fraction ?? 0) < 1
            }
            return false
        }
        store.pause(title.id)
        try await Task.sleep(for: .milliseconds(650))
        let reopened = OfflineDownloads(directory: directory, preferences: prefs)
        try expect(reopened.entry(serverID: source.id, itemID: item)?.phase == .paused &&
                   reopened.partialBytes(title.id) > 0, "DAV partial file did not survive relaunch")
        let freshRequest = try await client.originalDownloadRequest(itemID: item, server: renewed)
        reopened.retry(title.id, request: freshRequest)
        try await wait("DAV resume did not complete") {
            reopened.entry(serverID: source.id, itemID: item)?.phase == .ready
        }
        let finished = try require(reopened.file(for: title), "DAV download missing")
        let bytes = try Data(contentsOf: finished)
        try expect(bytes == Data(String(repeating: "0123456789abcdef", count: 32768).utf8),
                   "Resumed DAV download differs from the original")
        try reopened.saveSubtitle(track, data: subtitle, for: title.id)
        let restored = OfflineDownloads(directory: directory, preferences: prefs)
        try expect(restored.subtitleFiles(title.id).count == 1, "DAV subtitle did not persist")
        let copy = Film(download: title, file: finished)
        try expect(!copy.isRemote && copy.id == film.id && copy.key == film.key, "Downloaded DAV media identity changed")

    }

    @MainActor
    private static func wait(_ failure: String, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(12)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try expect(condition(), failure)
    }

    @MainActor
    private static func verify(_ server: MediaServer, item: String, primary: String, slug: String, root: URL) async throws {
        let client = MediaServerClient.shared
        let plex = server.kind == .plex
        let account = plex ? nil : slug + "-user"
        let initial = try await client.fetchFilms(from: server)
        let check = await client.checkConnection(to: server)
        if case .connected(count: 1, milliseconds: _) = check {} else {
            throw CompatibilityFailure("Connection check did not validate the catalogue")
        }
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
        let expiredCheck = await client.checkConnection(to: expired)
        try expect(expiredCheck == .failed("Access denied. Check the source credentials."), "Connection check missed an expired token")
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
    private static func verifyDownload(_ request: URLRequest, film: Film, item: String, root: URL,
                                       unknownLength: Bool, serverID: UUID? = nil) async throws {
        let suiteName = "Mavlo.ServerCompatibility." + UUID().uuidString
        let prefs = try require(UserDefaults(suiteName: suiteName), "Could not isolate download preferences")
        defer { prefs.removePersistentDomain(forName: suiteName) }
        let serverID = try require(serverID ?? film.remoteServerID, "Download missing source identity")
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
