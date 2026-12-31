import AuthenticationServices
import CryptoKit
import Foundation
import LocalAuthentication
import Security
import SwiftUI

/// Keychain storage for TMDB, OMDb, and Trakt OAuth credentials.
enum Vault {
    private static let lock = NSLock()
    private static let service = "com.kelvinmathew.mavlo.vault"
    private static let legacyServices = ["local.Mavlo", "local.Defuse.signed", "local.Defuse"]
    private static var dataProtectionSupported: Bool?

    private static var legacyStoreURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("Mavlo", isDirectory: true)
            .appendingPathComponent("credentials.json")
    }

    private static func canUseDataProtectionLocked() -> Bool {
        if let cached = dataProtectionSupported { return cached }
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "__mavlo_dp_probe__",
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(probe as CFDictionary, &item)
        let ok = (status == errSecSuccess || status == errSecItemNotFound)
        dataProtectionSupported = ok
        return ok
    }

    private static func keychainRead(_ account: String, service svc: String, dataProtection: Bool) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: svc,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        let value = String(decoding: data, as: UTF8.self)
        return value.isEmpty ? nil : value
    }

    private static func keychainDelete(_ account: String, dataProtection: Bool) throws {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound && status != errSecMissingEntitlement {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private static func keychainWrite(_ account: String, _ value: String, dataProtection: Bool) throws {
        if value.isEmpty {
            try keychainDelete(account, dataProtection: dataProtection)
            return
        }
        let data = Data(value.utf8)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        var attrs: [String: Any] = [kSecValueData as String: data]
        if dataProtection {
            attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            if dataProtection {
                addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus))
            }
            return
        }
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(updateStatus))
    }

    private static func writeBestLocked(_ account: String, _ value: String) throws {
        if canUseDataProtectionLocked() {
            do {
                try keychainWrite(account, value, dataProtection: true)
                if value.isEmpty {
                    try? keychainDelete(account, dataProtection: false)
                }
                return
            } catch let err as NSError where err.code == Int(errSecMissingEntitlement) {
                dataProtectionSupported = false
            }
        }
        try keychainWrite(account, value, dataProtection: false)
    }

    private static func readBestLocked(_ account: String) -> String? {
        if canUseDataProtectionLocked() {
            if let dpVal = keychainRead(account, service: service, dataProtection: true) {
                return dpVal
            }
            // Auto-promote item from Login Keychain when upgrading to a provisioned build
            if let legacyVal = keychainRead(account, service: service, dataProtection: false) {
                try? keychainWrite(account, legacyVal, dataProtection: true)
                return legacyVal
            }
            return nil
        }
        return keychainRead(account, service: service, dataProtection: false)
    }

    private static func secureRemove(_ url: URL) {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 0 {
            try? Data(count: size).write(to: url, options: .atomic)
        }
        try? FileManager.default.removeItem(at: url)
    }

    private static func migratePlaintextJSONIfNeededLocked() {
        let url = legacyStoreURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        var allMigrated = true
        for (k, v) in dict where !v.isEmpty {
            if readBestLocked(k) == nil {
                do { try writeBestLocked(k, v) } catch { allMigrated = false }
            }
        }
        if allMigrated {
            secureRemove(url)
        }
    }

    static func read(_ name: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        migratePlaintextJSONIfNeededLocked()
        return readBestLocked(name) ?? ""
    }

    static func restore() throws {
        lock.lock()
        defer { lock.unlock() }
        migratePlaintextJSONIfNeededLocked()
        var keys = ["tmdb", "omdb", "oauth"]
        let activeProf = defaults.string(forKey: "activeProfileID") ?? "default"
        if activeProf != "default" && activeProf != "guest" {
            keys.append("oauth.\(activeProf)")
        }
        for name in keys {
            if readBestLocked(name) != nil { continue }
            for svc in legacyServices {
                if let val = keychainRead(name, service: svc, dataProtection: false) {
                    try writeBestLocked(name, val)
                    break
                }
            }
        }
    }

    static func save(_ name: String, _ value: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeBestLocked(name, value)
    }

    static func delete(_ name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeBestLocked(name, "")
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
    private var liveRetry = TraktLiveRetry()
    private var playbackStatusKey: String?
    @Published var status = "" {
        didSet { playbackStatusKey = nil }
    }
    @Published var connecting = false
    @Published var connected = false
    @Published private(set) var watchStatus = ""

    private var activeProfileID: String = defaults.string(forKey: "activeProfileID") ?? "default"
    private(set) var sessionID = UUID()
    private var refreshTask: Task<String, Error>?

    private func invalidateSession() {
        liveRetry.reset()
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
    var pendingAtQuit: Task<Void, Never>? { connected ? pending : nil }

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
        guard connected, !client.isEmpty, completionTask == nil, Date() >= nextCompletionRetry else { return }
        let batch = completions.pending(for: activeProfileID).filter { ($0.verifyAfter ?? .distantPast) <= Date() }
        guard !batch.isEmpty else { return }
        let session = sessionID
        let identifier = client
        let profile = activeProfileID
        let previous = pending
        let task = Task { [weak self] in
            await previous?.value
            guard let self, self.sessionID == session, self.activeProfileID == profile, !Task.isCancelled else { return }
            defer {
                if self.sessionID == session {
                    self.completionTask = nil
                    // A second title may have finished during this batch.
                    if !Task.isCancelled && self.client == identifier { self.flushCompletions() }
                }
            }
            for record in batch {
                guard self.sessionID == session, self.connected, self.client == identifier, !Task.isCancelled else { return }
                guard self.completions.pending(for: profile).contains(where: { $0.id == record.id }) else { continue }
                do {
                    var useHistory = record.submittedAt != nil || Date().timeIntervalSince(record.watchedAt) >= 45
                    if !useHistory {
                        do {
                            let response = try await self.postPlayback("scrobble/stop", body: record.scrobbleBody,
                                session: session, identifier: identifier, completion: true)
                            guard self.sessionID == session, self.client == identifier, !Task.isCancelled else { return }
                            guard TraktPlaybackPolicy.confirmedCompletion(action: response["action"] as? String) else {
                                throw APIError(message: "Trakt did not confirm the completed viewing.")
                            }
                            self.completions.submitted(record.id, history: false)
                            self.persistCompletions()
                        } catch let error as HTTPFailure where error.code == 409 {
                            useHistory = true
                        }
                    }

                    var verified = try await self.completionAlreadyRecorded(record, session: session, identifier: identifier)
                    guard self.sessionID == session, self.client == identifier, !Task.isCancelled else { return }
                    guard self.completions.pending(for: profile).contains(where: { $0.id == record.id }) else { continue }
                    // Allow a delayed scrobble to appear before attempting one dated history insert.
                    if !verified, useHistory, record.historySubmitted != true,
                       record.submittedAt.map({ Date().timeIntervalSince($0) >= 120 }) ?? true {
                        let response = try await self.postPlayback("sync/history", body: record.historyBody,
                            session: session, identifier: identifier, completion: false)
                        guard self.sessionID == session, self.client == identifier, !Task.isCancelled else { return }
                        let added = response["added"] as? JSON ?? [:]
                        let kind = record.episode == nil ? "movies" : "episodes"
                        guard (added[kind] as? Int ?? 0) > 0 else {
                            throw APIError(message: "Trakt did not accept the saved history entry.")
                        }
                        self.completions.submitted(record.id, history: true)
                        self.persistCompletions()
                        verified = try await self.completionAlreadyRecorded(record, session: session, identifier: identifier)
                    }
                    guard self.sessionID == session, self.client == identifier, !Task.isCancelled else { return }
                    guard self.completions.pending(for: profile).contains(where: { $0.id == record.id }) else { continue }
                    guard verified else {
                        self.completions.deferVerification(record.id)
                        self.persistCompletions()
                        self.watchStatus = "Watched in Mavlo. Waiting for a matching play in Trakt history · " + record.title
                        continue
                    }
                    self.recordConfirmedWatch(for: record.mediaKey, at: record.watchedAt.timeIntervalSinceReferenceDate)
                    if self.playbackStatusKey == record.mediaKey { self.status = "" }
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

    private var client: String { (defaults.string(forKey: "client") ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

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
        var request = URLRequest(url: URL(string: "https://" + host + "/" + path)!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Mavlo/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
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
            if sessionID == session { status = "Trakt sign-in failed. " + error.localizedDescription }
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
                URLQueryItem(name: "start_at", value: formatter.string(from: record.historyStart)),
                URLQueryItem(name: "end_at", value: formatter.string(from: record.watchedAt.addingTimeInterval(60))),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "limit", value: "100")
            ]
            var request = URLRequest(url: url.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.setValue("2", forHTTPHeaderField: "trakt-api-version")
            request.setValue(identifier, forHTTPHeaderField: "trakt-api-key")
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let entries = try? JSONSerialization.jsonObject(with: data) as? [JSON] else {
                throw APIError(message: "Could not verify Trakt history for the queued viewing.")
            }
            if entries.contains(where: record.matchesViewing) { return true }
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
            } catch let error as HTTPFailure where error.code == 401 && !refreshed {
                refreshed = true
                refresh = true
            } catch let error as HTTPFailure where (completion || path == "scrobble/pause") && !retried &&
                ((500...599).contains(error.code) || (error.code == 429 && (error.retryAfter ?? 3) <= 10)) {
                retried = true
                try await Task.sleep(for: .seconds(max(1, error.retryAfter ?? 3)))
            } catch let error as URLError where (completion || path == "scrobble/pause") && !retried &&
                [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost].contains(error.code) {
                retried = true
                try await Task.sleep(for: .seconds(3))
            }
        }
    }

    func removeWatchHistory(for film: Film, match: Match?, clearRating: Bool = false) {
        guard activeProfileID != "guest", connected, !client.isEmpty else { return }
        guard let tmdbID = match?.id ?? (film.episode == nil ? film.remoteTMDBID : nil), tmdbID > 0 else {
            watchStatus = "Unwatched in Mavlo. Trakt needs a metadata match."
            return
        }

        var item: JSON = ["ids": ["tmdb": tmdbID]]
        let body: JSON
        if let episode = film.episode {
            guard let season = film.season, season >= 0, episode > 0 else {
                watchStatus = "Unwatched in Mavlo. Trakt needs a season and episode number."
                return
            }
            item["seasons"] = [["number": season, "episodes": [["number": episode]]]]
            body = ["shows": [item]]
        } else {
            body = ["movies": [item]]
        }

        let session = sessionID
        let identifier = client
        let previous = pending
        watchStatus = "Unwatched in Mavlo. Updating Trakt…"
        pending = Task {
            await previous?.value
            guard sessionID == session, client == identifier, connected, !Task.isCancelled else { return }
            do {
                let response = try await postPlayback("sync/history/remove", body: body, session: session,
                                                      identifier: identifier, completion: false)
                guard sessionID == session, client == identifier, !Task.isCancelled else { return }
                if let missing = response["not_found"] as? JSON,
                   missing.values.contains(where: { ($0 as? [Any])?.isEmpty == false }) {
                    throw APIError(message: "Trakt couldn’t match this title.")
                }
                forgetConfirmedWatch(for: film.key)
                if clearRating {
                    _ = try await postPlayback("sync/ratings/remove", body: body, session: session,
                                               identifier: identifier, completion: false)
                    guard sessionID == session, client == identifier, !Task.isCancelled else { return }
                }
                watchStatus = "Unwatched on Trakt · " + film.label
            } catch {
                guard sessionID == session, client == identifier, !Task.isCancelled else { return }
                watchStatus = "Unwatched in Mavlo. Trakt update failed. " + error.localizedDescription
            }
        }
    }

    func sendSeriesRating(showID: Int, season: Int?, rating: Int) {
        guard activeProfileID != "guest", connected, !client.isEmpty, showID > 0, (season ?? 0) >= 0 else { return }
        let session = sessionID
        let identifier = client
        let previous = pending
        pending = Task {
            await previous?.value
            guard sessionID == session, client == identifier, connected, !Task.isCancelled else { return }
            var show: JSON = ["ids": ["tmdb": showID]]
            if let season {
                var seasonEntry: JSON = ["number": season]
                if rating > 0 { seasonEntry["rating"] = rating }
                show["seasons"] = [seasonEntry]
            } else if rating > 0 {
                show["rating"] = rating
            }
            do {
                let response = try await postPlayback(rating > 0 ? "sync/ratings" : "sync/ratings/remove",
                                                      body: ["shows": [show]], session: session,
                                                      identifier: identifier, completion: false)
                guard sessionID == session, client == identifier, !Task.isCancelled else { return }
                if let missing = response["not_found"] as? JSON,
                   missing.values.contains(where: { ($0 as? [Any])?.isEmpty == false }) {
                    throw APIError(message: "Trakt couldn’t match this rating to a show.")
                }
                status = rating > 0 ? "Rating synced to Trakt" : "Rating removed from Trakt"
            } catch {
                guard sessionID == session, client == identifier, !Task.isCancelled else { return }
                status = (season == nil ? "Show rating" : "Season rating") + " update failed. " + error.localizedDescription
            }
        }
    }

    static func ratingRequest(item: JSON, season: Int?, episode: Int?, rating: Int?) -> (path: String, body: JSON) {
        // nil records an undated play, zero removes only the rating.
        var fields: JSON = [:]
        if let rating {
            if rating > 0 { fields["rating"] = rating }
        } else {
            fields["watched_at"] = "1970-01-01T00:00:00.000Z"
        }
        var title = item
        let path = rating == nil ? "sync/history" : (rating == 0 ? "sync/ratings/remove" : "sync/ratings")
        if let episode {
            fields["number"] = episode
            title["seasons"] = [["number": season ?? 1, "episodes": [fields]]]
            return (path, ["shows": [title]])
        }
        title.merge(fields) { _, new in new }
        return (path, ["movies": [title]])
    }

    // Check once after an accepted start. Only an explicit "nothing playing"
    // warrants another start. A different active device must be left alone.
    private func verifyLiveStart(_ key: String, generation: UUID, session: UUID, identifier: String) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(7))
            guard let self, self.sessionID == session, self.liveRetry.generation == generation,
                  self.connected, self.client == identifier, let token = try? await self.access(),
                  self.sessionID == session, self.liveRetry.generation == generation else { return }
            var request = URLRequest(url: URL(string: "https://api.trakt.tv/users/me/watching")!,
                                     cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.setValue("2", forHTTPHeaderField: "trakt-api-version")
            request.setValue(identifier, forHTTPHeaderField: "trakt-api-key")
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            guard let (_, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 204,
                  self.sessionID == session, self.client == identifier else { return }
            self.liveRetry.failed(key, generation: generation)
        }
    }

    func retryLiveStart(_ film: Film, _ match: Match?, progress: Double) {
        guard connected, liveRetry.take(film.key) else { return }
        send(film, match, event: "start", progress: progress, retrying: true)
    }

    func send(_ film: Film, _ match: Match?, event: String, progress: Double = 0, rating: Int? = nil,
              retrying: Bool = false) {
        if !retrying && rating == nil && event != "unknownWatch" { liveRetry.reset() }
        let generation = liveRetry.generation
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
            if retrying && liveRetry.generation != generation { return }
            var item: JSON = ["title": match?.title ?? match?.name ?? film.title]
            let date = film.episode == nil ? match?.release_date : match?.first_air_date
            if let year = Int(String((date ?? film.year).prefix(4))) { item["year"] = year }
            if let id = match?.id ?? (film.episode == nil ? film.remoteTMDBID : nil), id > 0 {
                item["ids"] = ["tmdb": id]
            }
            let body: JSON
            let endpoint: String
            if rating != nil || event == "unknownWatch" {
                (endpoint, body) = Self.ratingRequest(item: item, season: film.season, episode: film.episode, rating: rating)
            } else {
                endpoint = TraktPlaybackPolicy.endpoint(event: event, progress: progress)
                if let season = film.season, let number = film.episode {
                    body = ["show": item, "episode": ["number": number, "season": season], "progress": clampedProgress]
                } else {
                    body = ["movie": item, "progress": clampedProgress]
                }
            }
            do {
                let response = try await postPlayback(endpoint, body: body, session: session,
                                                      identifier: identifier, completion: completion)
                guard sessionID == session, client == identifier, !Task.isCancelled else { return }
                if let missing = response["not_found"] as? JSON,
                   missing.values.contains(where: { ($0 as? [Any])?.isEmpty == false }) {
                    throw APIError(message: "Trakt couldn’t match this title. Check its metadata match.")
                }
                if event == "unknownWatch" {
                    watchStatus = "Watched on Trakt · Unknown date"
                } else if let rating {
                    status = rating == 0 ? "Rating removed from Trakt" : "Rating synced to Trakt"
                } else {
                    if event == "start" {
                        guard liveRetry.generation == generation else { return }
                        guard response["action"] as? String == "start" else {
                            throw APIError(message: "Trakt didn't confirm live playback.")
                        }
                        if !retrying { verifyLiveStart(film.key, generation: generation, session: session, identifier: identifier) }
                    }
                    status = "Trakt · " + (response["action"] as? String ?? event)
                    playbackStatusKey = film.key
                }
            } catch {
                guard sessionID == session, client == identifier, !Task.isCancelled else { return }
                let detail = film.label + " · " + error.localizedDescription
                if event == "unknownWatch" {
                    watchStatus = "Watch history update failed · " + detail
                } else if rating != nil {
                    status = "Rating update failed · " + detail
                } else {
                    let failure = error as? HTTPFailure
                    if event == "start", error is URLError || failure?.code == 429 ||
                        (500...599).contains(failure?.code ?? 0) {
                        guard liveRetry.generation == generation else { return }
                        liveRetry.failed(film.key, generation: generation, retryAfter: failure?.retryAfter ?? 0)
                        status = "Live tracking interrupted. Retrying during playback · " + detail
                    } else {
                        status = "Live playback update failed · " + detail
                    }
                    playbackStatusKey = film.key
                }
            }
        }
    }
}
