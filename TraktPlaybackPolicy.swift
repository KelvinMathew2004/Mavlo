import Foundation

enum TraktPlaybackPolicy {
    static func restoredClient(current: String?, legacy: [String?]) -> String? {
        // An explicitly cleared setting must stay cleared.
        guard current == nil else { return nil }
        return legacy.lazy.compactMap { candidate in
            guard let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil as String? }
            return value
        }.first
    }

    static func completedAtCredits(time: Double, duration: Double, playing: Bool,
                                   secondsSinceSeek: Double, starts: [Double]) -> Bool {
        guard playing, secondsSinceSeek >= 2, time.isFinite, duration.isFinite, duration >= 30,
              time < duration else { return false }
        return starts.contains { start in
            start.isFinite && start >= duration * 0.65 && start < duration && time >= start
        }
    }

    static func chapterStartsCredits(_ title: String) -> Bool {
        let words = title.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard words.contains("credits") || words.contains("credit") || words == ["outro"] else { return false }
        return words.first != "post" && words.first != "mid" && words.first != "after" && words.first != "opening"
    }

    static func endpoint(event: String, progress: Double) -> String {
        if event == "stop" && (!progress.isFinite || progress < 100) { return "scrobble/pause" }
        return "scrobble/" + event
    }

    static func normalizedProgress(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (min(100, max(0, value)) * 100).rounded() / 100
    }

    static func confirmedCompletion(action: String?) -> Bool {
        action == "scrobble"
    }
}
