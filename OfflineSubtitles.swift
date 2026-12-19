import Foundation
import CryptoKit

struct OfflineSidecar: Codable, Identifiable {
    let id: String
    let format: String
    let language: String
    let title: String
    var filename: String { id + "." + format }
    var valid: Bool {
        id.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil &&
            ["srt", "ass", "ssa", "vtt"].contains(format)
    }
}

enum OfflineSubtitles {
    static let maxSize = 8 * 1024 * 1024

    static func candidates(_ data: Data, plex: Bool, itemID: String) -> [(OfflineSidecar, String)] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        let streams: [[String: Any]]
        let source: String
        if plex {
            guard let container = root["MediaContainer"] as? [String: Any],
                  let item = (container["Metadata"] as? [[String: Any]])?.first,
                  let media = (item["Media"] as? [[String: Any]])?.first,
                  let part = (media["Part"] as? [[String: Any]])?.first else { return [] }
            streams = part["Stream"] as? [[String: Any]] ?? []
            source = ""
        } else {
            guard let media = (root["MediaSources"] as? [[String: Any]])?.first,
                  let id = media["Id"] as? String,
                  id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { return [] }
            source = id
            streams = media["MediaStreams"] as? [[String: Any]] ?? []
        }
        return streams.prefix(64).compactMap { stream in
            let codec = ((stream[plex ? "codec" : "Codec"] as? String) ?? "").lowercased()
            let format = ["subrip": "srt", "webvtt": "vtt"][codec] ?? codec
            guard ["srt", "ass", "ssa", "vtt"].contains(format) else { return nil }
            let path: String
            if plex {
                guard (stream["streamType"] as? NSNumber)?.intValue == 3 || stream["streamType"] as? String == "3",
                      let key = stream["key"] as? String, key.hasPrefix("/library/streams/"),
                      !key.contains(".."), !key.contains("\\"), !key.contains("%") else { return nil }
                path = key
            } else {
                guard stream["IsExternal"] as? Bool == true,
                      (stream["Type"] as? String)?.lowercased() == "subtitle",
                      let index = stream["Index"] as? Int, index >= 0 else { return nil }
                path = "/Videos/\(itemID)/\(source)/Subtitles/\(index)/Stream.\(format)"
            }
            let language = String((stream[plex ? "languageCode" : "Language"] as? String ?? "").prefix(24))
            let title = String((stream[plex ? "displayTitle" : "DisplayTitle"] as? String ?? (language.isEmpty ? "External Subtitle" : language.uppercased())).prefix(120))
            let id = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
            return (OfflineSidecar(id: id, format: format, language: language, title: title), path)
        }
    }

    static func fetch(_ request: URLRequest, format: String, session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= maxSize,
              response.mimeType?.contains("html") != true else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxSize else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        guard valid(data, format: format) else { throw URLError(.cannotDecodeContentData) }
        return data
    }

    static func valid(_ data: Data, format: String) -> Bool {
        guard !data.isEmpty, data.count <= maxSize, let decoded = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16) ?? String(data: data, encoding: .isoLatin1) else { return false }
        let text = decoded.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        switch format {
        case "srt": return text.range(of: #"\d\d:\d\d:\d\d[,\.]\d{3}\s*-->"#, options: .regularExpression) != nil && !text.hasPrefix("<")
        case "vtt": return text.hasPrefix("WEBVTT")
        case "ass", "ssa": return text.lowercased().contains("[events]") && text.lowercased().contains("dialogue:")
        default: return false
        }
    }
}
