import Foundation

enum SpatialAudioSync {
    static func projectedTime(_ time: Double, sampledAt: Double, now: Double,
                              rate: Float, paused: Bool) -> Double {
        guard !paused else { return max(0, time) }
        return max(0, time + max(0, now - sampledAt) * Double(rate))
    }

    static func unreliableSince(drift: Double, now: Double, previous: Double?) -> Double? {
        // Only continuous drift beyond the limit counts toward fallback.
        guard drift.isFinite, abs(drift) >= 0.12 else { return nil }
        return previous ?? now
    }
}
