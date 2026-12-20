import Foundation

struct MovieStreamInvite: Equatable, Sendable {
    let host: String
    let port: UInt16
    let token: String
    let format: String

    static let formats: Set<String> = ["mkv", "mp4", "m4v", "mov", "webm", "avi", "ts", "mts",
                                       "m2ts", "mpg", "mpeg", "wmv", "asf", "flv", "ogv", "mxf"]

    init?(host: String, port: UInt16, token: String, format: String) {
        self.init(host: host, port: port, token: token, format: format, loopback: false)
    }

    static func directPlayer(port: UInt16, token: String, format: String) -> Self? {
        Self(host: "127.0.0.1", port: port, token: token, format: format, loopback: true)
    }

    private init?(host: String, port: UInt16, token: String, format: String, loopback: Bool) {
        let digits = CharacterSet(charactersIn: "0123456789abcdef")
        guard (loopback ? host == "127.0.0.1" : Self.supportsAddress(host)), port > 0,
              token.utf8.count == 64, token.unicodeScalars.allSatisfy(digits.contains),
              Self.formats.contains(format) else { return nil }
        self.host = host
        self.port = port
        self.token = token
        self.format = format
    }

    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "mavlo", parts.host == "movie-stream", parts.path.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count == 5 else { return nil }
        let fields = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        guard fields["v"] == "1", let host = fields["address"], let port = fields["port"].flatMap(UInt16.init),
              let token = fields["key"], let format = fields["format"] else { return nil }
        self.init(host: host, port: port, token: token, format: format)
    }

    var link: String {
        var parts = URLComponents()
        parts.scheme = "mavlo"
        parts.host = "movie-stream"
        parts.queryItems = [.init(name: "v", value: "1"), .init(name: "address", value: host),
                            .init(name: "port", value: String(port)), .init(name: "key", value: token),
                            .init(name: "format", value: format)]
        return parts.string ?? ""
    }

    var mediaPath: String { "/\(token)/movie.\(format)" }
    var statePath: String { "/\(token)/state" }
    var mediaURL: URL { endpoint(mediaPath) }
    var stateURL: URL { endpoint(statePath) }

    private func endpoint(_ path: String) -> URL {
        // The IPv4 address, port, and path components are validated at construction.
        URL(string: "http://\(host):\(port)\(path)")!
    }

    static func supportsAddress(_ address: String) -> Bool {
        guard let bytes = ipv4(address) else { return false }
        return bytes[0] == 10
            || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168)
            || isOverlay(address)
    }

    static func isOverlay(_ address: String) -> Bool {
        guard let bytes = ipv4(address) else { return false }
        return bytes[0] == 100 && (64...127).contains(bytes[1])
    }

    private static func ipv4(_ address: String) -> [UInt8]? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let bytes = parts.compactMap { part -> UInt8? in
            guard let value = UInt8(part), String(value) == part else { return nil }
            return value
        }
        return bytes.count == 4 ? bytes : nil
    }
}

struct MovieStreamState: Codable, Equatable, Sendable {
    let title: String
    let time: Double
    let paused: Bool
    let speed: Double

    var isValid: Bool { !title.isEmpty && title.count <= 200 && (0...1_000_000).contains(time) && (0.5...2.5).contains(speed) }

    func position(estimatedLatency: TimeInterval) -> Double {
        time + (paused ? 0 : max(0, min(estimatedLatency, 0.5)) * speed)
    }
}

struct MovieStreamRange: Equatable {
    let start: Int64
    let end: Int64
    var count: Int64 { end - start + 1 }

    init?(header: String?, size: Int64) {
        guard size > 0 else { return nil }
        guard let header else {
            start = 0
            end = size - 1
            return
        }
        guard header.hasPrefix("bytes=") else { return nil }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { return nil }
            start = max(0, size - suffix)
            end = size - 1
        } else {
            guard let offset = Int64(parts[0]), offset < size else { return nil }
            if parts[1].isEmpty {
                end = size - 1
            } else {
                guard let last = Int64(parts[1]), last >= offset else { return nil }
                end = min(last, size - 1)
            }
            start = offset
        }
    }
}
