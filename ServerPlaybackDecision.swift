import Foundation

enum ServerPlaybackDecision: String, Equatable, Sendable {
    case directPlay = "Direct Play"
    case directStream = "Direct Stream"
    case transcode = "Transcode"

    private static func method(_ raw: String?) -> Self? {
        switch raw?.lowercased().replacingOccurrences(of: " ", with: "") {
        case "directplay", "direct": return .directPlay
        case "directstream", "copy", "remux": return .directStream
        case "transcode", "transcoding": return .transcode
        default: return nil
        }
    }

    private static func identifier(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private static func consensus(_ decisions: [Self?]) -> Self? {
        guard let first = decisions.first ?? nil, decisions.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    static func jellyfin(_ data: Data, deviceID: String, itemID: String) -> Self? {
        guard let sessions = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        return consensus(sessions.filter {
            identifier($0["DeviceId"]) == deviceID &&
                identifier(($0["NowPlayingItem"] as? [String: Any])?["Id"]) == itemID
        }.map { session in
            let state = (session["PlayState"] as? [String: Any])?["PlayMethod"] as? String
            if let info = session["TranscodingInfo"] as? [String: Any],
               let video = info["IsVideoDirect"] as? Bool, let audio = info["IsAudioDirect"] as? Bool {
                return video && audio ? .directStream : .transcode
            }
            return method(state)
        })
    }

    static func plex(_ data: Data, deviceID: String, itemID: String) -> Self? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let container = root["MediaContainer"] as? [String: Any],
              let sessions = container["Metadata"] as? [[String: Any]] else { return nil }
        return consensus(sessions.filter {
            identifier(($0["Player"] as? [String: Any])?["machineIdentifier"]) == deviceID &&
                identifier($0["ratingKey"]) == itemID
        }.map { session in
            var sources = [session]
            if let transcode = session["TranscodeSession"] as? [String: Any] { sources.append(transcode) }
            if let media = session["Media"] as? [[String: Any]] {
                let selected = media.filter { ($0["selected"] as? Bool) == true || identifier($0["selected"]) == "1" }
                for item in selected.isEmpty ? media : selected {
                    sources.append(item)
                    sources.append(contentsOf: item["Part"] as? [[String: Any]] ?? [])
                }
            }
            let decisions = sources.flatMap { source in
                ["decision", "videoDecision", "audioDecision"].compactMap { method(source[$0] as? String) }
            }
            if decisions.contains(.transcode) { return .transcode }
            if decisions.contains(.directStream) { return .directStream }
            if decisions.contains(.directPlay) { return .directPlay }
            return nil
        })
    }
}

enum ServerPlaybackIdentity {
    static let clientID: String = {
        let key = "mediaServerClientID"
        if let id = UserDefaults.standard.string(forKey: key), UUID(uuidString: id) != nil { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    static var embyAuthorization: String {
        "MediaBrowser Client=\"Mavlo\", Device=\"Mac\", DeviceId=\"\(clientID)\", Version=\"1.0\""
    }
}
