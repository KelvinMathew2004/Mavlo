import Foundation

struct CouchRemoteRequest {
    let method: String
    let path: String
    let query: [String: String]
    let range: String?

    static let maximumHeaderBytes = 16 * 1024

    init?(_ data: Data) {
        guard data.count <= Self.maximumHeaderBytes,
              let end = data.range(of: Data("\r\n\r\n".utf8)),
              let text = String(data: data[..<end.lowerBound], encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1."),
              parts[1].hasPrefix("/"), !parts[1].hasPrefix("//"),
              let components = URLComponents(string: "http://localhost" + parts[1]),
              components.host == "localhost", components.fragment == nil else { return nil }
        method = String(parts[0])
        path = components.path
        let items = components.queryItems ?? []
        let parsed = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        guard parsed.count == items.count else { return nil }
        query = parsed
        range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
    }

    var allowedMethod: Bool {
        if path == "/api/cmd" { return method == "POST" }
        if path == "/api/listen.wav" { return method == "GET" || method == "HEAD" }
        return method == "GET"
    }

    var clientID: String {
        guard let id = query["c"], id.count <= 80, !id.isEmpty,
              id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { return "legacy" }
        return id
    }

    var commandIsValid: Bool {
        guard let action = query["a"] else { return false }
        let value = query["v"]
        switch action {
        case "toggle", "play", "pause", "mute", "sub", "audio", "skip", "wdts": return value == nil
        case "listen": return ["0", "1", "true", "false"].contains(value ?? "")
        case "chap": return ["-1", "1"].contains(value ?? "")
        case "seek", "seekTo", "vol":
            guard let number = value.flatMap(Double.init), number.isFinite else { return false }
            switch action {
            case "seek": return (-3600...3600).contains(number)
            case "seekTo": return (0...31_536_000).contains(number)
            default: return (0...150).contains(number)
            }
        default: return false
        }
    }
}

struct CouchRemotePresence {
    private struct Client {
        var seen: Date
        var listening: Bool = false
    }
    private var clients: [String: Client] = [:]
    var count: Int { clients.count }
    var isListening: Bool { clients.values.contains { $0.listening } }

    mutating func touch(_ id: String, at date: Date = .now) {
        var client = clients[id] ?? Client(seen: date)
        client.seen = date
        clients[id] = client
    }

    mutating func listen(_ id: String, active: Bool, at date: Date = .now) {
        touch(id, at: date)
        clients[id]?.listening = active
    }

    mutating func prune(at date: Date = .now, retainListening: Bool = false) {
        clients = clients.filter { date.timeIntervalSince($0.value.seen) < 15 || (retainListening && $0.value.listening) }
    }

    mutating func reset() { clients.removeAll() }
}

/// Bounds failed pairing requests from one address during a remote session.
struct CouchRemotePairingLimit {
    private let window: TimeInterval = 30
    private let threshold = 8
    private let capacity = 256
    private var failures: [String: (since: TimeInterval, count: Int)] = [:]

    /// Returns whether the listener should still show its normal pairing response.
    mutating func recordFailure(from peer: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if let record = failures[peer], now - record.since < window {
            guard record.count < threshold else { return false }
            failures[peer] = (record.since, record.count + 1)
            return true
        }
        if failures.count >= capacity { failures = failures.filter { now - $0.value.since < window } }
        guard failures.count < capacity || failures[peer] != nil else { return false }
        failures[peer] = (now, 1)
        return true
    }

    mutating func reset() { failures.removeAll() }
}
