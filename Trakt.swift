import AuthenticationServices
import CryptoKit
import Foundation
import LocalAuthentication
import Security
import SwiftUI

/// Keychain storage for TMDB, OMDb, and Trakt OAuth credentials.
enum Vault {
    private static func query(_ name: String, legacy: Bool = false) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacy ? "local.Defuse" : "local.Defuse.signed",
            kSecAttrAccount as String: name
        ]
    }

    private static func load(_ name: String, legacy: Bool, interactive: Bool) -> String? {
        var q = query(name, legacy: legacy)
        q[kSecReturnData as String] = true
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            q[kSecUseAuthenticationContext as String] = context
        }
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func read(_ name: String) -> String {
        load(name, legacy: false, interactive: false) ?? ""
    }

    static func restore() throws {
        for name in ["tmdb", "omdb", "oauth"] {
            guard load(name, legacy: false, interactive: true) == nil,
                  let value = load(name, legacy: true, interactive: true), !value.isEmpty else { continue }
            try save(name, value)
        }
    }

    static func save(_ name: String, _ value: String) throws {
        var q = query(name)
        let attr = [kSecValueData as String: Data(value.utf8)]
        var status = SecItemUpdate(q as CFDictionary, attr as CFDictionary)
        if status == errSecItemNotFound {
            q.merge(attr) { _, new in new }
            status = SecItemAdd(q as CFDictionary, nil)
        }
        if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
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
        guard !connecting, !client.isEmpty else { return }
        connecting = true
        defer { connecting = false }
        status = ""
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
            guard client == identifier else { return }
            try store(result)
            status = "Connected to Trakt"
        } catch {
            status = error.localizedDescription
        }
    }

    private func access() async throws -> String {
        var token = try JSONSerialization.jsonObject(with: Data(Vault.read(oauthAccountKey).utf8)) as? JSON ?? [:]
        let expiry = (token["created_at"] as? Double ?? 0) + (token["expires_in"] as? Double ?? 0)
        if expiry < Date().timeIntervalSince1970 + 90 {
            token = try await post("oauth/token", [
                "grant_type": "refresh_token",
                "refresh_token": token["refresh_token"] as? String ?? "",
                "client_id": client,
                "redirect_uri": Self.redirectURI
            ])
            try store(token)
        }
        guard let value = token["access_token"] as? String else {
            throw APIError(message: "Reconnect Trakt")
        }
        return value
    }

    func fetchWatchlistTMDBIDs() async -> Set<Int> {
        guard connected, !client.isEmpty, activeProfileID != "guest" else { return [] }
        guard let token = try? await access() else { return [] }
        var ids = Set<Int>()
        for kind in ["movies", "shows"] {
            guard let url = URL(string: "https://api.trakt.tv/users/me/watchlist/\(kind)") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("2", forHTTPHeaderField: "trakt-api-version")
            req.setValue(client, forHTTPHeaderField: "trakt-api-key")
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [JSON] else { continue }
            let key = kind == "movies" ? "movie" : "show"
            for entry in arr {
                if let obj = entry[key] as? JSON,
                   let idMap = obj["ids"] as? JSON,
                   let tmdb = idMap["tmdb"] as? Int {
                    ids.insert(tmdb)
                }
            }
        }
        return ids
    }

    func send(_ film: Film, _ match: Match?, event: String, progress: Double = 0, rating: Int? = nil) {
        guard connected else { return }
        let previous = pending
        pending = Task {
            await previous?.value
            guard connected else { return }
            var item: JSON = ["title": film.title]
            if let year = Int(film.year) { item["year"] = year }
            if let match { item["ids"] = ["tmdb": match.id] }
            var body: JSON = ["movie": item, "progress": progress]
            if let season = film.season, let number = film.episode {
                let episode: JSON = ["number": number, "season": season]
                body = ["show": item, "episode": episode, "progress": progress]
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
                let response = try await post(rating == nil ? "scrobble/" + event : "sync/ratings", body, token: token)
                if let missing = response["not_found"] as? JSON,
                   missing.values.contains(where: { ($0 as? [Any])?.isEmpty == false }) {
                    throw APIError(message: "Trakt couldn't match " + film.title)
                }
                status = rating == nil
                    ? "Trakt · " + (response["action"] as? String ?? event)
                    : "Rating synced to Trakt"
            } catch {
                status = error.localizedDescription
            }
        }
    }
}