import CryptoKit
import Foundation

struct ServerWatchScope: Codable, Equatable, Hashable, Sendable {
    let serverID: UUID
    let endpoint: String
    let credential: String

    init(serverID: UUID, endpoint: String, token: String, account: String? = nil) {
        self.serverID = serverID
        self.endpoint = endpoint
        let identity = account.map { token + "\0" + $0 } ?? token
        credential = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct ServerWatchState: Codable, Equatable, Sendable {
    let progress: Double
    let watched: Bool
    let duration: Double
    let date: Date?

    func isNewer(than other: Self) -> Bool {
        guard let date, let otherDate = other.date else { return false }
        return date > otherDate
    }

    func agrees(with other: Self) -> Bool {
        watched == other.watched && abs(progress - other.progress) < 0.2
    }
}

struct ServerWatchChange: Codable, Equatable, Sendable {
    enum Event: String, Codable, Sendable { case start, pause, stop, watched, reset }
    let id: UUID
    let scope: ServerWatchScope
    let itemID: String
    let mediaKey: String
    let state: ServerWatchState
    let event: Event
    var needsMerge: Bool
}

struct ServerWatchQueue: Codable {
    private(set) var changes: [ServerWatchChange] = []

    func pending(in scope: ServerWatchScope) -> [ServerWatchChange] {
        changes.filter { $0.scope == scope }
    }

    mutating func put(_ change: ServerWatchChange) {
        guard change.itemID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              change.state.progress.isFinite, (0...100).contains(change.state.progress),
              change.state.duration.isFinite, change.state.duration >= 0 else { return }
        var change = change
        if let prior = changes.first(where: { $0.scope == change.scope && $0.itemID == change.itemID }) {
            guard !prior.state.isNewer(than: change.state) else { return }
            change.needsMerge = change.needsMerge || prior.needsMerge
            remove(prior)
        }
        changes.append(change)
    }

    func contains(_ change: ServerWatchChange) -> Bool { changes.contains { $0.id == change.id } }

    mutating func remove(_ change: ServerWatchChange) {
        changes.removeAll { $0.id == change.id }
    }

    mutating func requireMerge(scope: ServerWatchScope? = nil) {
        for index in changes.indices where scope == nil || scope == changes[index].scope {
            changes[index].needsMerge = true
        }
    }
}
