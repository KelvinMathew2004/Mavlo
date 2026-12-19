import Foundation

/// Platform-independent playhead rules. A receiving client resolves the media locally.
enum PlaybackResume {
    static func percentage(elapsed: Double, duration: Double) -> Double? {
        guard elapsed.isFinite, duration.isFinite, duration > 0 else { return nil }
        return min(1, max(0, elapsed / duration)) * 100
    }

    static func resumePosition(_ position: Double, duration: Double) -> Double {
        guard position.isFinite, duration.isFinite, duration > 0, position >= 5,
              position < duration - min(15, duration * 0.05) else { return 0 }
        return position
    }
}
