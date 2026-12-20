import Foundation

enum PlaybackVolumeBoost {
    static let range = 0.0...6.0

    static func clamped(_ decibels: Double) -> Double {
        guard decibels.isFinite else { return 0 }
        return min(range.upperBound, max(range.lowerBound, decibels))
    }

    static func filters(decibels: Double) -> [String] {
        let gain = clamped(decibels)
        guard gain > 0 else { return [] }
        return [
            String(format: "volume=%.1fdB", locale: Locale(identifier: "en_US_POSIX"), gain),
            "alimiter=limit=0.95:attack=5:release=50:level=false:latency=true"
        ]
    }
}
