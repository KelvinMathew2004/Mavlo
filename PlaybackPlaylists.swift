import Foundation

struct SavedPlaybackPlaylist: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var keys: [String]
}

struct PlaybackPlaylists: Codable, Equatable {
    private(set) var items: [SavedPlaybackPlaylist] = []

    enum Invalid: LocalizedError {
        case name, duplicate, empty, capacity
        var errorDescription: String? {
            switch self {
            case .name: return "Enter a playlist name of up to 80 characters."
            case .duplicate: return "A playlist with this name already exists."
            case .empty: return "Add at least one library title to save the playlist."
            case .capacity: return "The saved playlist limit has been reached."
            }
        }
    }

    static func preferenceKey(_ profile: String) -> String { "playbackPlaylists." + profile }

    static func decode(_ data: Data) -> Self? {
        guard data.count <= 2 * 1024 * 1024,
              let saved = try? JSONDecoder().decode(Self.self, from: data),
              saved.items.count <= 100,
              Set(saved.items.map(\.id)).count == saved.items.count,
              saved.items.allSatisfy({ playlist in
                  !playlist.name.isEmpty && playlist.name.count <= 80 && !playlist.keys.isEmpty &&
                  playlist.keys.count <= 2500 && Set(playlist.keys).count == playlist.keys.count &&
                  playlist.keys.allSatisfy { $0.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil }
              }) else { return nil }
        return saved
    }

    static func load(_ profile: String, from defaults: UserDefaults) -> Self {
        guard profile != "guest", let data = defaults.data(forKey: preferenceKey(profile)) else { return Self() }
        return decode(data) ?? Self()
    }

    func save(_ profile: String, to defaults: UserDefaults) {
        guard profile != "guest", let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.preferenceKey(profile))
    }

    mutating func create(_ name: String, keys: [String]) throws {
        guard !keys.isEmpty else { throw Invalid.empty }
        let name = try uniqueName(name)
        let ordered = keys.prefix(2500).reduce(into: (list: [String](), seen: Set<String>())) {
            if $0.seen.insert($1).inserted { $0.list.append($1) }
        }.list
        let playlist = SavedPlaybackPlaylist(id: UUID(), name: name, keys: ordered)
        var updated = self
        updated.items.append(playlist)
        guard let data = try? JSONEncoder().encode(updated), Self.decode(data) != nil else {
            throw Invalid.capacity
        }
        self = updated
    }

    mutating func rename(_ id: UUID, to name: String) throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].name = try uniqueName(name, excluding: id)
    }

    mutating func remove(_ id: UUID) { items.removeAll { $0.id == id } }

    private func uniqueName(_ raw: String, excluding id: UUID? = nil) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(name.count) else { throw Invalid.name }
        guard !items.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw Invalid.duplicate
        }
        return name
    }
}

enum PlaylistFile {
    static let extensions: Set<String> = ["m3u", "m3u8", "pls"]

    static func load(_ url: URL) throws -> [URL] {
        guard url.isFileURL, (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 2 * 1024 * 1024 else {
            throw CocoaError(.fileReadTooLarge)
        }
        let data = try Data(contentsOf: url)
        guard data.count <= 2 * 1024 * 1024,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return parse(text, at: url)
    }

    static func parse(_ text: String, at playlist: URL) -> [URL] {
        let lines = text.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        }
        // An HLS manifest is a single playable stream, not a queue of segments.
        if lines.contains(where: { $0.hasPrefix("#EXT-X-") }) { return [playlist] }
        let rawEntries: [String]
        if playlist.pathExtension.lowercased() == "pls" {
            rawEntries = lines.compactMap { line -> (Int, String)? in
                guard let separator = line.firstIndex(of: "=") else { return nil }
                let field = line[..<separator].lowercased()
                guard field.hasPrefix("file"), let order = Int(field.dropFirst(4)), order > 0 else { return nil }
                return (order, String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces))
            }.sorted { $0.0 < $1.0 }.map(\.1)
        } else {
            rawEntries = lines.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        }
        var seen = Set<URL>()
        return rawEntries.prefix(2500).compactMap { entry in
            guard !entry.isEmpty, !entry.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            let target: URL
            if entry.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil {
                guard let url = URL(string: entry), let scheme = url.scheme?.lowercased(),
                      (scheme == "file" && (url.host == nil || url.host == "" || url.host == "localhost")) ||
                        (["https", "http", "rtsp", "rtsps"].contains(scheme) && url.host != nil) else { return nil }
                target = url
            } else {
                target = URL(fileURLWithPath: entry, relativeTo: playlist.deletingLastPathComponent()).absoluteURL
            }
            let normalized = target.isFileURL ? target.standardizedFileURL : target
            return seen.insert(normalized).inserted ? normalized : nil
        }
    }

    static func encode(_ urls: [URL]) -> Data {
        Data(("#EXTM3U\n" + urls.map(\.absoluteString).joined(separator: "\n") + "\n").utf8)
    }
}

enum QueueRepeat: String, CaseIterable, Identifiable {
    case off, one, all
    var id: Self { self }
    var title: String {
        switch self {
        case .off: return "Repeat Off"
        case .one: return "Repeat One"
        case .all: return "Repeat Queue"
        }
    }
}

enum PlaybackTimeEntry {
    static func seconds(_ text: String) -> Double? {
        let components = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(components.count) else { return nil }
        var result = 0.0
        for (index, part) in components.enumerated() {
            let isLast = index == components.count - 1
            let pattern = isLast ? #"^\d+(?:\.\d+)?$"# : #"^\d+$"#
            guard part.range(of: pattern, options: .regularExpression) != nil,
                  let number = Double(part), number.isFinite,
                  index == 0 || number < 60 else { return nil }
            result = result * 60 + number
        }
        return result.isFinite ? result : nil
    }
}
