import Foundation

@main
struct SpatialAudioSyncTests {
    static func main() {
        precondition(abs(SpatialAudioSync.projectedTime(120, sampledAt: 10, now: 10.3, rate: 1, paused: false) - 120.3) < 0.0001)
        precondition(SpatialAudioSync.projectedTime(120, sampledAt: 10, now: 13, rate: 2, paused: false) == 126)
        precondition(SpatialAudioSync.projectedTime(120, sampledAt: 10, now: 13, rate: 2, paused: true) == 120)
        for frame in 0..<240 {
            let elapsed = Double(frame) / 30
            let sampled = floor(elapsed * 24) / 24 - 0.04
            precondition(SpatialAudioSync.unreliableSince(drift: elapsed - sampled, now: elapsed, previous: nil) == nil)
        }
        precondition(SpatialAudioSync.unreliableSince(drift: -0.24, now: 10, previous: nil) == 10)
        precondition(SpatialAudioSync.unreliableSince(drift: -0.14, now: 12, previous: 10) == 10)
        precondition(SpatialAudioSync.unreliableSince(drift: -0.11, now: 13, previous: 10) == nil)
        precondition(SpatialAudioSync.unreliableSince(drift: 0.06, now: 14, previous: 10) == nil)
        print("Spatial audio clock projection, frame jitter tolerance, and fallback passed")
    }
}
