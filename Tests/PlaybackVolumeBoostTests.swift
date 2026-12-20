import Foundation

@main
struct PlaybackVolumeBoostTests {
    static func main() {
        precondition(PlaybackVolumeBoost.filters(decibels: 0).isEmpty)
        precondition(PlaybackVolumeBoost.filters(decibels: .infinity).isEmpty)
        precondition(PlaybackVolumeBoost.filters(decibels: -4).isEmpty)
        precondition(PlaybackVolumeBoost.clamped(100) == 6)
        print(PlaybackVolumeBoost.filters(decibels: 6).joined(separator: ","))
    }
}
