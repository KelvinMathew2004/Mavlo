import CryptoKit
import Foundation

struct MediaAddress: Hashable, Sendable {
    let url: URL

    init?(_ input: String) {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.utf8.count <= 8192,
              !address.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let parts = URLComponents(string: address), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.fragment == nil, let url = parts.url else { return nil }
        self.url = url
    }

    // Persist only a digest and position. Query tokens and media URLs stay in memory.
    var resumeKey: String {
        "companion.resume." + SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func resumePosition(_ position: Double, duration: Double) -> Double {
        guard position.isFinite, duration.isFinite, duration > 0, position >= 5,
              position < duration - min(15, duration * 0.05) else { return 0 }
        return position
    }
}
