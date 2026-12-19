import AuthenticationServices
import CryptoKit
import Foundation
import LocalAuthentication
import Security
import SwiftUI

/// Keychain storage for TMDB, OMDb, and Trakt OAuth credentials.
enum Vault {
    private static let lock = NSLock()
    private static var cachedValues: [String: String]?

    private static var storeURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("Mavlo", isDirectory: true)
            .appendingPathComponent("credentials.json")
    }

    private static func loadStoreLocked() -> [String: String] {
        if let existing = cachedValues { return existing }
        if let data = try? Data(contentsOf: storeURL),
           let dict = try? JSONDecoder().decode([String: String].self, from: data) {
            cachedValues = dict
            return dict
        }
        cachedValues = [:]
        return [:]
    }

    private static func writeStoreLocked(_ dict: [String: String]) throws {
        let fm = FileManager.default
        let dir = storeURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let data = try JSONEncoder().encode(dict)
        try data.write(to: storeURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
        cachedValues = dict
    }

    private static func loadFromLegacyKeychain(_ name: String, service: String) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        let val = String(decoding: data, as: UTF8.self)
        return val.isEmpty ? nil : val
    }

    static func read(_ name: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        return loadStoreLocked()[name] ?? ""
    }

    static func restore() throws {
        for name in ["tmdb", "omdb", "oauth"] {
            guard read(name).isEmpty else { continue }
            if let value = loadFromLegacyKeychain(name, service: "local.Defuse.signed")
                ?? loadFromLegacyKeychain(name, service: "local.Defuse") {
                try save(name, value)
            }
        }
    }

    static func save(_ name: String, _ value: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var dict = loadStoreLocked()
        if value.isEmpty {
            dict.removeValue(forKey: name)
        } else {
            dict[name] = value
        }
        try writeStoreLocked(dict)
    }
}

typealias JSON = [String: Any]

struct APIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class Trakt: ObservableObject {
    private static let callbackScheme = "mavlo"
    static let redirectURI = "\(callbackScheme)://oauth/trakt"
    @Published var status = ""
    @Published var connecting = false
    @Published var connected = false
    @Published private(set) var watchStatus = ""

    private var activeProfileID: String = defaults.string(forKey: "activeProfileID") ?? "default"
    private(set) var sessionID = UUID()
    private var refreshTask: Task<String, Error>?

    private func invalidateSession() {
        sessionID = UUID()
        pending?.cancel()
        pending = nil
        watchStatus = ""
        completionTask?.cancel()
        completionTask = nil
        nextCompletionRetry = .distantPast
        refreshTask?.cancel()
        refreshTask = nil
    }

    private var pending: Task<Void, Never>?

    private struct HTTPFailure: LocalizedError {
        let code: Int
        let path: String
        let retryAfter: TimeInterval?
        var errorDescription: String? { "Trakt returned HTTP \(code) for \(path)." }
    }

    private static let completionKey = "traktPendingCompletions.v1"
    private var completions: TraktCompletionQueue = {
        guard let data = defaults.data(forKey: completionKey),
              let queue = try? JSONDecoder().decode(TraktCompletionQueue.self, from: data) else {
            return TraktCompletionQueue()
        }
        return queue
    }()
    private var completionTask: Task<Void, Never>?
    private var nextCompletionRetry = Date.distantPast

    private func persistCompletions() {
        if let data = try? JSONEncoder().encode(completions) {
            defaults.set(data, forKey: Self.completionKey)
        }
    }

    private var confirmedWatchKey: String { "traktConfirmedWatch." + activeProfileID }

    func confirmedWatch(for mediaKey: String) -> TimeInterval? {
        (defaults.dictionary(forKey: confirmedWatchKey) as? [String: Double])?[mediaKey]
    }

    func recordConfirmedWatch(for mediaKey: String, at date: TimeInterval) {
        guard date > 0 else { return }
        var receipts = defaults.dictionary(forKey: confirmedWatchKey) as? [String: Double] ?? [:]
        guard date > receipts[mediaKey, default: 0] else { return }
        receipts[mediaKey] = date
        defaults.set(receipts, forKey: confirmedWatchKey)
    }

    func forgetConfirmedWatch(for mediaKey: String) {
        var receipts = defaults.dictionary(forKey: confirmedWatchKey) as? [String: Double] ?? [:]
        receipts.removeValue(forKey: mediaKey)
        defaults.set(receipts, forKey: confirmedWatchKey)
    }

    func hasPendingCompletion(for film: Film) -> Bool {
        completions.pending(for: activeProfileID).contains { $0.mediaKey == film.key }
    }

    func cancelPendingCompletion(for film: Film) {
        completions.remove(profile: activeProfileID, mediaKey: film.key)
        persistCompletions()
    }

    private func enqueueCompletion(_ film: Film, _ match: Match?) {
        let date = film.episode == nil ? match?.release_date : match?.first_air_date
        completions.enqueue(TraktCompletion(profile: activeProfileID, mediaKey: film.key,
            title: match?.title ?? match?.name ?? film.title,
            year: Int(String((date ?? film.year).prefix(4))),
            tmdbID: match?.id ?? (film.episode == nil ? film.remoteTMDBID : nil),
            season: film.season, episode: film.episode))
        persistCompletions()
        watchStatus = connected ? "Watched in Mavlo. Syncing to Trakt…" : "Watched in Mavlo. Will sync when Trakt connects."
        flushCompletions()
    }

    func flushCompletions() {
        guard connected, !client.isEmpty, completionTask == nil, Date() >= nextCompletionRetry,
              !completions.pending(for: activeProfileID).isEmpty else { return }
        let session = sessionID
        let identifier = client
        let profile = activeProfileID
        let previous = pending
        let task = Task { [weak self] in
            await previous?.value
            guard let self, self.sessionID == session, self.activeProfileID == profile, !Task.isCancelled else { return }
            defer { if self.sessionID == session { self.completionTask = nil } }
            for record in self.completions.pending(for: profile) {
                guard self.sessionID == session, self.connected, self.client == identifier, !Task.isCancelled else { return }
                guard self.completions.pending(for: profile).contains(where: { $0.id == record.id }) else { continue }
                do {
                    // Recent completions end the current scrobble. Older offline viewings retain their date.
                    let deferred = Date().timeIntervalSince(record.watchedAt) > 600
                    let path = deferred ? "sync/history" : "scrobble/stop"
                    let alreadyRecorded = deferred
                        ? try await self.completionAlreadyRecorded(record, session: session, identifier: identifier)
                        : false
                    let response = alreadyRecorded ? [:] : try await self.postPlayback(path,
                        body: deferred ? record.historyBody : record.scrobbleBody,
                        session: session, identifier: identifier, completion: !deferred)
                    guard self.sessionID == session, self.client == identifier, !Task.isCancelled else { return }
                    if let missing = response["not_found"] as? JSON,
                       missing.values.contains(where: { ($0 as? [Any])?.isEmpty == false }) {
                        throw APIError(message: "Trakt couldn’t match this title.")
                    }
                    if deferred {
                        let added = response["added"] as? JSON ?? [:]
                        let kind = record.episode == nil ? "movies" : "episodes"
                        guard alreadyRecorded || (added[kind] as? Int ?? 0) > 0 else {
                            throw APIError(message: "Trakt did not confirm the saved history entry.")
                        }
                    } else if !TraktPlaybackPolicy.confirmedCompletion(action: response["action"] as? String) {
                        throw APIError(message: "Trakt did not confirm the completed viewing.")
                    }
                    self.recordConfirmedWatch(for: record.mediaKey, at: record.watchedAt.timeIntervalSinceReferenceDate)
                    self.completions.acknowledge(record.id)
                    self.persistCompletions()
                    let remaining = self.completions.pending(for: profile).count
                    self.watchStatus = remaining == 0
                        ? "Watched on Trakt · " + record.title
                        : "\(remaining) viewing(s) waiting to sync to Trakt."
                } catch {
                    guard self.sessionID == session, !Task.isCancelled else { return }
                    self.nextCompletionRetry = Date().addingTimeInterval(60)
                    self.watchStatus = "Watched in Mavlo. Trakt sync pending. " + error.localizedDescription
                    // A title with mismatched metadata should not hold up the next completed title.
                    if error is APIError { continue }
                    break
                }
            }
        }
        completionTask = task
        pending = task
    }

    private var client: String { defaults.string(forKey: "client") ?? "" }

    var oauthAccountKey: String {
        activeProfileID == "default" ? "oauth" : "oauth.\(activeProfileID)"
    }

    var currentOAuthRaw: String {
        activeProfileID == "guest" ? "" : Vault.read(oauthAccountKey)
    }

    init() {
        if Bundle.main.bundleIdentifier == "com.kelvinmathew.mavlo",
           let restored = TraktPlaybackPolicy.restoredClient(
               current: defaults.string(forKey: "client"),
               legacy: ["local.Mavlo", "local.Defuse.signed", "local.Defuse"].map { domain in
                   defaults.persistentDomain(forName: domain)?["client"] as? String
               }
           ) {
            defaults.set(restored, forKey: "client")
        }
        refreshConnectionState()
    }

    func setProfile(_ id: String) {
        invalidateSession()
        activeProfileID = id
        status = ""
        refreshConnectionState()
    }

    func refreshConnectionState() {
        connected = activeProfileID != "guest" && !Vault.read(oauthAccountKey).isEmpty
        if connected { flushCompletions() }
    }

    func disconnect() throws {
        guard activeProfileID != "guest" else { return }
        try Vault.save(oauthAccountKey, "")
        defaults.removeObject(forKey: confirmedWatchKey)
        invalidateSession()
        connected = false
        status = ""
    }

    private func post(_ path: String, _ body: JSON, token: String? = nil) async throws -> JSON {
        let host = path.hasPrefix("oauth/") ? "auth.trakt.tv" : "api.trakt.tv"
        var request = URLRequest(url: URL(string: "https://" + host + "/" + path)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2", forHTTPHeaderField: "trakt-api-version")
        request.setValue(client, forHTTPHeaderField: "trakt-api-key")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(http) else {
            let retryAfter = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
                .flatMap { TimeInterval($0) }
            throw HTTPFailure(code: http, path: path, retryAfter: retryAfter)
        }
        return try JSONSerialization.jsonObject(with: data) as? JSON ?? [:]
    }

    private func store(_ token: JSON) throws {
        guard token["access_token"] is String else {
            throw APIError(message: "Missing Trakt token")
        }
        let data = try JSONSerialization.data(withJSONObject: token)
        try Vault.save(oauthAccountKey, String(decoding: data, as: UTF8.self))
        connected = true
    }

    func connect(_ browser: WebAuthenticationSession) async {
        guard !connecting, !client.isEmpty, activeProfileID != "guest" else { return }
        connecting = true
        defer { connecting = false }
        status = ""
        let session = sessionID
        let identifier = client
        let state = UUID().uuidString
        let verifier = UUID().uuidString + UUID().uuidString
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var login = URLComponents(string: "https://auth.trakt.tv/oauth/authorize")!
        login.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: identifier),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        do {
            let url = try await browser.authenticate(using: login.url!, callback: .customScheme(Self.callbackScheme), additionalHeaderFields: [:])
            guard sessionID == session, client == identifier else { return }
            guard let callback = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  callback.scheme == Self.callbackScheme, callback.host == "oauth", callback.path == "/trakt",
                  callback.queryItems?.first(where: { $0.name == "state" })?.value == state,
                  let code = callback.queryItems?.first(where: { $0.name == "code" })?.value,
                  client == identifier else {
                throw APIError(message: "Trakt sign-in was not completed.")
            }
            let result = try await post("oauth/token", [
                "grant_type": "authorization_code",
                "code": code,
                "client_id": identifier,
                "redirect_uri": Self.redirectURI,
                "code_verifier": verifier
            ])
            guard sessionID == session, client == identifier else { return }
            try store(result)
            status = "Connected to Trakt"
            nextCompletionRetry = .distantPast
            flushCompletions()
        } catch {
            if sessionID == session { status = error.localizedDescription }
        }
    }

    func access(forceRefresh: Bool = false) async throws -> String {
        guard connected, !client.isEmpty else { throw APIError(message: "Reconnect Trakt") }
        if let refreshTask { return try await refreshTask.value }
        let token = try JSONSerialization.jsonObject(with: Data(Vault.read(oauthAccountKey).utf8)) as? JSON ?? [:]
        let expiry = (token["created_at"] as? Double ?? 0) + (token["expires_in"] as? Double ?? 0)
        if !forceRefresh, expiry >= Date().timeIntervalSince1970 + 90, let value = token["access_token"] as? String {
            return value
        }

        let session = sessionID
        let identifier = client
        let task = Task {
            let refreshed = try await post("oauth/token", [
                "grant_type": "refresh_token",
                "refresh_token": token["refresh_token"] as? String ?? "",
                "client_id": identifier,
                "redirect_uri": Self.redirectURI
            ])
            guard sessionID == session, client == identifier, !Task.isCancelled else { throw CancellationError() }
            try store(refreshed)
            guard let value = refreshed["access_token"] as? String else {
                throw APIError(message: "Reconnect Trakt")
            }
            return value
        }
        refreshTask = task
        defer { if sessionID == session { refreshTask = nil } }
        return try await task.value
    }

    struct WatchlistID: Hashable {
        let tmdb: Int
        let isMovie: Bool
    }

    func fetchWatchlistTMDBIDs(token: String) async -> Set<WatchlistID> {
        let session = sessionID
        let identifier = client
        var ids = Set<WatchlistID>()
        for kind in ["movies", "shows"] {
            var page = 1
            while sessionID == session, client == identifier, !Task.isCancelled {
                let url = URL(string: "https://api.trakt.tv/users/me/watchlist/\(kind)?page=\(page)&limit=100")!
                var req = URLRequest(url: url, timeoutInterval: 10)
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                req.setValue("Mavlo/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
                req.setValue("2", forHTTPHeaderField: "trakt-api-version")
                req.setValue(identifier, forHTTPHeaderField: "trakt-api-key")
                req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                guard let (data, resp) = try? await URLSession.shared.data(for: req),
                      let http = resp as? HTTPURLResponse, http.statusCode == 200,
                      let arr = try? JSONSerialization.jsonObject(with: data) as? [JSON] else { break }
                let key = kind == "movies" ? "movie" : "show"
                for entry in arr {
                    if let obj = entry[key] as? JSON,
                       let idMap = obj["ids"] as? JSON,
                       let tmdb = idMap["tmdb"] as? Int {
                        ids.insert(WatchlistID(tmdb: tmdb, isMovie: kind == "movies"))
                    }
                }
                guard !arr.isEmpty, page < (Int(http.value(forHTTPHeaderField: "X-Pagination-Page-Count") ?? "") ?? 1) else { break }
                page += 1
            }
        }
        return ids
    }

    private func completionAlreadyRecorded(_ record: TraktCompletion, session: UUID, identifier: String) async throws -> Bool {
        let formatter = ISO8601DateFormatter()
        for page in 1...100 {
            guard sessionID == session, client == identifier, !Task.isCancelled else { throw CancellationError() }
            let token = try await access()
            guard sessionID == session, client == identifier, !Task.isCancelled else { throw CancellationError() }
            let kind = record.episode == nil ? "movies" : "episodes"
            var url = URLComponents(string: "https://api.trakt.tv/sync/history/" + kind)!
            url.queryItems = [
                URLQueryItem(name: "start_at", value: formatter.string(from: record.watchedAt.addingTimeInterval(-2))),
                URLQueryItem(name: "end_at", value: formatter.string(from: record.watchedAt.addingTimeInterval(600))),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "limit", value: "100")
            ]
            var request = URLRequest(url: url.url!, timeoutInterval: 15)
            request.setValue("2", forHTTPHeaderField: "trakt-api-version")
            request.setValue(identifier, forHTTPHeaderField: "trakt-api-key")
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let entries = try? JSONSerialization.jsonObject(with: data) as? [JSON] else {
                throw APIError(message: "Could not verify Trakt history for the queued viewing.")
            }
            if entries.contains(where: record.matchesHistory) { return true }
            let pageCount = Int(http.value(forHTTPHeaderField: "X-Pagination-Page-Count") ?? "") ?? 1
            if entries.isEmpty || page >= pageCount { return false }
        }
        throw APIError(message: "Could not finish checking Trakt history.")
    }

    private func postPlayback(_ path: String, body: JSON, session: UUID, identifier: String,
                              completion: Bool) async throws -> JSON {
        var refresh = false
        var refreshed = false
        var retried = false
        while true {
            guard sessionID == session, client == identifier, connected, !Task.isCancelled else {
                throw CancellationError()
            }
            let token = try await access(forceRefresh: refresh)
            refresh = false
            guard sessionID == session, client == identifier, !Task.isCancelled else { throw CancellationError() }
            do {
                return try await post(path, body, token: token)
            } catch let error as HTTPFailure where completion && error.code == 409 {
                return ["action": "scrobble"]
            } catch let error as HTTPFailure where error.code == 401 && !refreshed {
                refreshed = true
                refresh = true
            } catch let error as HTTPFailure where completion && !retried &&
                ((500...599).contains(error.code) || (error.code == 429 && (error.retryAfter ?? 3) <= 10)) {
                retried = true
                try await Task.sleep(for: .seconds(max(1, error.retryAfter ?? 3)))
            } catch let error as URLError where completion && !retried &&
                [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost].contains(error.code) {
                retried = true
                try await Task.sleep(for: .seconds(3))
            }
        }
    }

    func send(_ film: Film, _ match: Match?, event: String, progress: Double = 0, rating: Int? = nil) {
        guard activeProfileID != "guest" else { return }
        let completion = rating == nil && event == "stop" && progress.isFinite && progress >= 100
        if completion {
            enqueueCompletion(film, match)
            return
        }
        guard connected, !client.isEmpty else { return }
        let clampedProgress = TraktPlaybackPolicy.normalizedProgress(progress)
        let session = sessionID
        let identifier = client
        let previous = pending
        pending = Task {
            await previous?.value
            guard sessionID == session, client == identifier, connected, !Task.isCancelled else { return }
            var item: JSON = ["title": match?.title ?? match?.name ?? film.title]
            let date = film.episode == nil ? match?.release_date : match?.first_air_date
            if let year = Int(String((date ?? film.year).prefix(4))) { item["year"] = year }
            if let id = match?.id ?? (film.episode == nil ? film.remoteTMDBID : nil), id > 0 {
                item["ids"] = ["tmdb": id]
            }
            var body: JSON = ["movie": item, "progress": clampedProgress]
            if let season = film.season, let number = film.episode {
                let episode: JSON = ["number": number, "season": season]
                body = ["show": item, "episode": episode, "progress": clampedProgress]
                if let rating {
                    item["seasons"] = [["number": season, "episodes": [["number": number, "rating": rating]]]]
                    body = ["shows": [item]]
                }
            } else if let rating {
                item["rating"] = rating
                body = ["movies": [item]]
            }
            do {
                let endpoint = rating == nil
                    ? TraktPlaybackPolicy.endpoint(event: event, progress: progress)
                    : "sync/ratings"
                let response = try await postPlayback(endpoint, body: body, session: session,
                                                      identifier: identifier, completion: completion)
                guard sessionID == session, client == identifier, !Task.isCancelled else { return }
                if let missing = response["not_found"] as? JSON,
                   missing.values.contains(where: { ($0 as? [Any])?.isEmpty == false }) {
                    throw APIError(message: "Trakt couldn’t match this title. Check its metadata match.")
                }
                status = rating == nil
                    ? "Trakt · " + (response["action"] as? String ?? event)
                    : "Rating synced to Trakt"
            } catch {
                guard sessionID == session, client == identifier, !Task.isCancelled else { return }
                status = error.localizedDescription
            }
        }
    }
}
