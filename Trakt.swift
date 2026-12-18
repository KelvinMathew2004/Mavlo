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
    static let redirectURI = "defuse://oauth/trakt"
    @Published var status = ""
    @Published var connecting = false
    @Published var connected = false

    private var activeProfileID: String = defaults.string(forKey: "activeProfileID") ?? "default"
    private(set) var sessionID = UUID()
    private var refreshTask: Task<String, Error>?

    private func invalidateSession() {
        sessionID = UUID()
        pending?.cancel()
        pending = nil
        refreshTask?.cancel()
        refreshTask = nil
    }

    private var pending: Task<Void, Never>?
    private var client: String { defaults.string(forKey: "client") ?? "" }

    var oauthAccountKey: String {
        activeProfileID == "default" ? "oauth" : "oauth.\(activeProfileID)"
    }

    var currentOAuthRaw: String {
        activeProfileID == "guest" ? "" : Vault.read(oauthAccountKey)
    }

    init() {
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
    }

    func disconnect() throws {
        guard activeProfileID != "guest" else { return }
        try Vault.save(oauthAccountKey, "")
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
            throw APIError(message: "Trakt returned HTTP \(http) for \(path)")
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
            let url = try await browser.authenticate(using: login.url!, callback: .customScheme("defuse"), additionalHeaderFields: [:])
            guard sessionID == session, client == identifier else { return }
            guard let callback = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  callback.host == "oauth", callback.path == "/trakt",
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
        } catch {
            if sessionID == session { status = error.localizedDescription }
        }
    }

    func access() async throws -> String {
        guard connected, !client.isEmpty else { throw APIError(message: "Reconnect Trakt") }
        if let refreshTask { return try await refreshTask.value }
        let token = try JSONSerialization.jsonObject(with: Data(Vault.read(oauthAccountKey).utf8)) as? JSON ?? [:]
        let expiry = (token["created_at"] as? Double ?? 0) + (token["expires_in"] as? Double ?? 0)
        if expiry >= Date().timeIntervalSince1970 + 90, let value = token["access_token"] as? String {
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

    func send(_ film: Film, _ match: Match?, event: String, progress: Double = 0, rating: Int? = nil) {
        guard connected, !client.isEmpty else { return }
        let clampedProgress = progress.isFinite ? min(100.0, max(0.0, (progress * 100.0).rounded() / 100.0)) : 0.0
        let session = sessionID
        let identifier = client
        let previous = pending
        pending = Task {
            await previous?.value
            guard sessionID == session, client == identifier, connected, !Task.isCancelled else { return }
            var item: JSON = ["title": film.title]
            if let year = Int(film.year) { item["year"] = year }
            if let match { item["ids"] = ["tmdb": match.id] }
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
                let token = try await access()
                guard sessionID == session, client == identifier, !Task.isCancelled else { return }
                let endpoint = rating == nil ? "scrobble/" + event : "sync/ratings"
                let response = try await post(endpoint, body, token: token)
                if let missing = response["not_found"] as? JSON,
                   missing.values.contains(where: { ($0 as? [Any])?.isEmpty == false }) {
                    throw APIError(message: "Trakt couldn't match " + film.title)
                }
                let actionText = rating == nil
                    ? "Trakt · " + (response["action"] as? String ?? event)
                    : "Rating synced to Trakt"
                if sessionID == session { status = actionText }
            } catch {
                if sessionID == session { status = error.localizedDescription }
            }
        }
    }
}