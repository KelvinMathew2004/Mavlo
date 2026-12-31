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

    // An invitation only. Never use this estimate to scrobble automatically.
    static func offerManualCompletion(time: Double, duration: Double, starts: [Double]) -> Bool {
        guard time.isFinite, duration.isFinite, duration >= 30, time < duration else { return false }
        let window = min(15 * 60, duration * 0.15)
        let marker = starts.filter { validCreditsStart($0, duration: duration) }.min() ?? duration
        let lead = min(180, duration * 0.03)
        return time >= min(duration - window, marker - lead)
    }

    static func completedAtCredits(time: Double, duration: Double, playing: Bool,
                                   secondsSinceSeek: Double, starts: [Double]) -> Bool {
        guard playing, secondsSinceSeek >= 2, time.isFinite, duration.isFinite, duration >= 30,
              time < duration else { return false }
        return starts.contains { validCreditsStart($0, duration: duration) && time >= $0 }
    }

    // A short rewind within the credits belongs to the same completed viewing.
    static func resumesAfterCredits(time: Double, duration: Double, boundary: Double) -> Bool {
        duration.isFinite && duration >= 30 && time >= 0 &&
            time < min(boundary, duration * 0.95) - min(30, duration * 0.05)
    }

    static func validCreditsStart(_ start: Double, duration: Double) -> Bool {
        start.isFinite && start >= duration * 0.65 && start < duration
    }

    /// Observe real playback near the end only when no credible credits marker exists.
    /// The caller commits the completion on exit, preserving normal queue behavior.
    static func nearEndFallback(time: Double, duration: Double, playing: Bool,
                                secondsSinceSeek: Double, starts: [Double]) -> Bool {
        guard playing, secondsSinceSeek >= 2, time.isFinite, duration.isFinite, duration >= 30,
              time >= duration * 0.95, time <= duration else { return false }
        return !starts.contains { validCreditsStart($0, duration: duration) }
    }

    static func isCompletedViewing(event: String, progress: Double) -> Bool {
        event == "credits" || event == "end" ||
            (event == "stop" && progress.isFinite && progress >= 100)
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

// A failed live start may be retried only by progress from the same playback.
struct TraktLiveRetry {
    private var key: String?
    private var due = Date.distantFuture
    private var delay: TimeInterval = 5
    private(set) var generation = UUID()

    mutating func reset() { self = Self() }

    mutating func failed(_ media: String, generation request: UUID, retryAfter: TimeInterval = 0, now: Date = Date()) {
        guard generation == request else { return }
        key = media
        due = now.addingTimeInterval(max(delay, retryAfter))
        delay = min(60, delay * 2)
    }

    mutating func take(_ media: String, now: Date = Date()) -> Bool {
        guard key == media, now >= due else { return false }
        key = nil
        return true
    }
}
