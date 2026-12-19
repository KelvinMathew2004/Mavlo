import Foundation

@main
struct TraktPlaybackPolicyTests {
    static func main() {
        precondition(TraktPlaybackPolicy.restoredClient(current: nil, legacy: [nil, "  legacy-id\n"]) == "legacy-id")
        precondition(TraktPlaybackPolicy.restoredClient(current: "", legacy: ["legacy-id"]) == nil)
        precondition(TraktPlaybackPolicy.restoredClient(current: "existing", legacy: ["legacy-id"]) == nil)
        precondition(TraktPlaybackPolicy.chapterStartsCredits("End Credits"))
        precondition(!TraktPlaybackPolicy.chapterStartsCredits("Opening Credits"))
        precondition(!TraktPlaybackPolicy.chapterStartsCredits("Post-credits scene"))
        precondition(!TraktPlaybackPolicy.chapterStartsCredits("The Ending"))
        func credits(_ time: Double, playing: Bool = true, afterSeek: Double = 3, starts: [Double] = [85]) -> Bool {
            TraktPlaybackPolicy.completedAtCredits(time: time, duration: 100, playing: playing,
                                                   secondsSinceSeek: afterSeek, starts: starts)
        }
        precondition(credits(85))
        precondition(!credits(84.9))
        precondition(!credits(98, starts: []))
        precondition(!credits(92, playing: false))
        precondition(!credits(92, afterSeek: 0.1))
        precondition(!credits(70, starts: [42]))
        precondition(TraktPlaybackPolicy.endpoint(event: "stop", progress: 99) == "scrobble/pause")
        precondition(TraktPlaybackPolicy.endpoint(event: "stop", progress: 100) == "scrobble/stop")
        precondition(TraktPlaybackPolicy.normalizedProgress(.nan) == 0)
        precondition(TraktPlaybackPolicy.normalizedProgress(Double.greatestFiniteMagnitude) == 100)
        precondition(TraktPlaybackPolicy.confirmedCompletion(action: "scrobble"))
        precondition(!TraktPlaybackPolicy.confirmedCompletion(action: "pause"))
        print("Trakt migration, credits detection, and completion policy checks passed")
    }
}
