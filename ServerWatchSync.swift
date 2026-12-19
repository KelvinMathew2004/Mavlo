import Foundation

final class ServerScopedHTTP: NSObject, URLSessionTaskDelegate, Sendable {
    static let session = URLSession(configuration: .ephemeral, delegate: ServerScopedHTTP(), delegateQueue: nil)

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let origin = task.originalRequest?.url, let destination = request.url,
              origin.scheme == destination.scheme, origin.host == destination.host,
              (origin.port ?? (origin.scheme == "https" ? 443 : 80)) ==
                (destination.port ?? (destination.scheme == "https" ? 443 : 80)) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

@MainActor
final class ServerWatchSync {
    private var queue = ServerWatchQueue()
    private let file: URL
    private var running = Set<ServerWatchScope>()

    init(file: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.file = file ?? support.appendingPathComponent("Mavlo/ServerWatchQueue.json")
        if let data = try? Data(contentsOf: self.file), let saved = try? JSONDecoder().decode(ServerWatchQueue.self, from: data) {
            queue = saved
            queue.requireMerge()
        }
    }

    func hasPending(server: MediaServer, itemID: String) -> Bool {
        queue.pending(in: server.watchScope).contains { $0.itemID == itemID }
    }

    func enqueue(_ change: ServerWatchChange) {
        queue.put(change)
        save()
    }

    func flush(_ server: MediaServer, current: @escaping () -> Bool, playbackItem: @escaping () -> String?,
               applyRemote: @escaping (ServerWatchChange, ServerWatchState) -> Void) async {
        let scope = server.watchScope
        guard !queue.pending(in: scope).isEmpty, running.insert(scope).inserted else { return }
        defer { running.remove(scope) }
        do {
            let account = try await MediaServerClient.shared.watchAccount(server)
            while current(), let change = queue.pending(in: scope).first {
                var remote: ServerWatchState?
                if change.needsMerge || (change.state.duration <= 0 && change.state.progress > 0) {
                    remote = try await MediaServerClient.shared.watchState(server, account: account, change: change)
                    guard current() else { return }
                    guard queue.contains(change) else { continue }
                    if change.needsMerge, let remote, remote.isNewer(than: change.state) {
                        if playbackItem() == change.itemID { return }
                        queue.remove(change)
                        save()
                        applyRemote(change, remote)
                        continue
                    }
                }
                let live = playbackItem() == change.itemID && !change.needsMerge
                if live || remote?.agrees(with: change.state) != true {
                    try await MediaServerClient.shared.sendWatchState(server, account: account, change: change, remote: remote, live: live)
                }
                queue.remove(change)
                save()
            }
        } catch {
            queue.requireMerge(scope: scope)
            save()
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(queue).write(to: file, options: .atomic)
        } catch { /* The in-memory queue remains available for retry. */ }
    }
}

extension MediaServer {
    var watchScope: ServerWatchScope {
        ServerWatchScope(serverID: id, endpoint: catalogueEndpointKey, token: apiKey, account: watchUserID)
    }
}

extension MediaServerClient {
    private func serviceRequest(_ server: MediaServer, path: String, query: [URLQueryItem] = [], method: String = "GET") throws -> URLRequest {
        guard !server.apiKey.isEmpty, path.hasPrefix("/"), !path.hasPrefix("//"),
              var components = URLComponents(string: normalizedBase(server.baseURL) + path),
              components.host != nil, ["http", "https"].contains(components.scheme ?? "") else { throw URLError(.badURL) }
        if !query.isEmpty { components.queryItems = (components.queryItems ?? []) + query }
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(server.apiKey, forHTTPHeaderField: server.kind == .plex ? "X-Plex-Token" : "X-Emby-Token")
        request.setValue(ServerPlaybackIdentity.clientID, forHTTPHeaderField: "X-Plex-Client-Identifier")
        if server.kind != .plex {
            var authorization = ServerPlaybackIdentity.embyAuthorization
            if let account = server.watchUserID, account.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil {
                authorization += ", UserId=\"\(account)\""
            }
            request.setValue(authorization, forHTTPHeaderField: "X-Emby-Authorization")
        }
        return request
    }

    private func response(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await ServerScopedHTTP.session.data(for: request)
        guard let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode) else { throw URLError(.badServerResponse) }
        return data
    }

    private func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.cannotParseResponse) }
        return value
    }

    func watchAccount(_ server: MediaServer) async throws -> String? {
        if server.kind == .plex { return nil } // Plex metadata and timeline are scoped by the source token.
        let userPath: String
        if let configured = server.watchUserID {
            guard configured.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
                throw URLError(.userAuthenticationRequired)
            }
            userPath = "/Users/" + configured
        } else {
            userPath = "/Users/Me"
        }
        let user = try object(await response(serviceRequest(server, path: userPath)))
        guard let id = user["Id"] as? String, id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            throw URLError(.userAuthenticationRequired)
        }
        return id
    }

    func watchState(_ server: MediaServer, account: String?, change: ServerWatchChange) async throws -> ServerWatchState {
        func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init) ?? 0 }
        let duration: Double
        let position: Double
        let watched: Bool
        let date: Date?
        if server.kind == .plex {
            let root = try object(await response(serviceRequest(server, path: "/library/metadata/\(change.itemID)")))
            guard let container = root["MediaContainer"] as? [String: Any],
                  let item = (container["Metadata"] as? [[String: Any]])?.first else { throw URLError(.cannotParseResponse) }
            duration = number(item["duration"]) / 1000
            position = number(item["viewOffset"]) / 1000
            watched = number(item["viewCount"]) > 0
            let timestamp = number(item["lastViewedAt"])
            date = timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
        } else {
            guard let account else { throw URLError(.userAuthenticationRequired) }
            let item: [String: Any]
            if server.kind == .jellyfin {
                item = try object(await response(serviceRequest(server, path: "/Items/\(change.itemID)", query: [.init(name: "userId", value: account)])))
            } else {
                item = try object(await response(serviceRequest(server, path: "/Users/\(account)/Items/\(change.itemID)")))
            }
            guard let state = item["UserData"] as? [String: Any] else { throw URLError(.cannotParseResponse) }
            duration = number(item["RunTimeTicks"]) / 10_000_000
            position = number(state["PlaybackPositionTicks"]) / 10_000_000
            watched = state["Played"] as? Bool == true
            let formatter = ISO8601DateFormatter()
            let stamp = state["LastPlayedDate"] as? String ?? ""
            let whole = formatter.date(from: stamp)
            formatter.formatOptions.insert(.withFractionalSeconds)
            date = whole ?? formatter.date(from: stamp)
        }
        let runtime = duration > 0 ? duration : change.state.duration
        let progress = position > 0 && runtime > 0 ? min(100, position / runtime * 100) : (watched ? 100.0 : 0)
        return ServerWatchState(progress: progress, watched: watched, duration: runtime, date: date)
    }

    func sendWatchState(_ server: MediaServer, account: String?, change: ServerWatchChange,
                        remote: ServerWatchState?, live: Bool) async throws {
        let item = change.itemID
        let state = change.state
        let duration = state.duration > 0 ? state.duration : (remote?.duration ?? 0)
        guard duration.isFinite, (0...31_536_000).contains(duration), duration > 0 || state.progress == 0 || state.watched else {
            throw URLError(.cannotParseResponse)
        }
        let position = duration * state.progress / 100
        let complete = state.watched && state.progress >= 95
        if server.kind == .plex {
            let query: [URLQueryItem] = [.init(name: "identifier", value: "com.plexapp.plugins.library"), .init(name: "key", value: item)]
            if change.event == .reset || (!state.watched && remote?.watched == true) {
                _ = try await response(serviceRequest(server, path: "/:/unscrobble", query: query))
            }
            if complete || (state.watched && remote?.watched == false) {
                _ = try await response(serviceRequest(server, path: "/:/scrobble", query: query))
            }
            if !complete {
                let phase = live && change.event == .start ? "playing" : (live && change.event == .pause ? "paused" : "stopped")
                _ = try await response(serviceRequest(server, path: "/:/timeline", query: [
                    .init(name: "ratingKey", value: item), .init(name: "key", value: "/library/metadata/" + item),
                    .init(name: "state", value: phase), .init(name: "time", value: String(Int64(position * 1000))),
                    .init(name: "duration", value: String(Int64(duration * 1000)))
                ]))
            }
        } else {
            guard let account else { throw URLError(.userAuthenticationRequired) }
            let played = "/Users/\(account)/PlayedItems/\(item)"
            if server.kind == .jellyfin, !live {
                var request = try serviceRequest(server, path: "/UserItems/\(item)/UserData",
                                                 query: [.init(name: "userId", value: account)], method: "POST")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                var body: [String: Any] = ["Played": state.watched, "PlaybackPositionTicks": complete ? Int64(0) : Int64(position * 10_000_000)]
                if let date = state.date, change.event != .reset {
                    body["LastPlayedDate"] = ISO8601DateFormatter().string(from: date)
                }
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                _ = try await response(request)
                return
            }
            if change.event == .reset || (!state.watched && remote?.watched == true) {
                let emby = server.kind == .emby
                _ = try await response(serviceRequest(server, path: emby ? played + "/Delete" : played,
                                                       method: emby ? "POST" : "DELETE"))
            }
            if complete || (state.watched && remote?.watched == false) {
                _ = try await response(serviceRequest(server, path: played, method: "POST"))
            }
            if !complete, server.kind == .emby, !live {
                _ = try await response(serviceRequest(server, path: "/Users/\(account)/PlayingItems/\(item)/Delete",
                    query: [.init(name: "PositionTicks", value: String(Int64(position * 10_000_000)))], method: "POST"))
                return
            }
            if !complete {
                let endpoint = live && change.event != .stop ? "/Sessions/Playing/Progress" : "/Sessions/Playing/Stopped"
                var request = try serviceRequest(server, path: endpoint, method: "POST")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: [
                    "ItemId": item, "UserId": account, "PositionTicks": Int64(position * 10_000_000),
                    "IsPaused": live && change.event == .pause
                ])
                _ = try await response(request)
            }
        }
    }

    func mediaServerSubtitleRequests(_ server: MediaServer, itemID: String) async throws -> [(OfflineSidecar, URLRequest)] {
        guard itemID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { throw URLError(.badURL) }
        let plex = server.kind == .plex
        let path = plex ? "/library/metadata/\(itemID)" : "/Items/\(itemID)/PlaybackInfo"
        let data = try await response(serviceRequest(server, path: path))
        return try OfflineSubtitles.candidates(data, plex: plex, itemID: itemID).map {
            let candidate = try serviceRequest(server, path: $0.1)
            return ($0.0, candidate)
        }
    }
}
