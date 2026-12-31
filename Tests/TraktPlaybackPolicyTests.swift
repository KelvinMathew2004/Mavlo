import Foundation

@main
struct TraktPlaybackPolicyTests {
    static func main() {
        var retry = TraktLiveRetry()
        let now = Date(), generation = retry.generation
        retry.failed("movie", generation: generation, now: now)
        precondition(!retry.take("movie", now: now.addingTimeInterval(4)))
        precondition(!retry.take("other", now: now.addingTimeInterval(5)))
        precondition(retry.take("movie", now: now.addingTimeInterval(5)))
        precondition(!retry.take("movie", now: now.addingTimeInterval(6)))
        retry.failed("movie", generation: generation, now: now.addingTimeInterval(6))
        precondition(!retry.take("movie", now: now.addingTimeInterval(15)))
        precondition(retry.take("movie", now: now.addingTimeInterval(16)))
        retry.reset()
        retry.failed("movie", generation: generation, now: now)
        precondition(!retry.take("movie", now: .distantFuture))
        retry.failed("movie", generation: retry.generation, retryAfter: 90, now: now)
        precondition(!retry.take("movie", now: now.addingTimeInterval(89)))
        precondition(retry.take("movie", now: now.addingTimeInterval(90)))
        precondition(TraktPlaybackPolicy.resumesAfterCredits(time: 100, duration: 7200, boundary: 6800))
        precondition(!TraktPlaybackPolicy.resumesAfterCredits(time: 6790, duration: 7200, boundary: 6800))
        precondition(!TraktPlaybackPolicy.resumesAfterCredits(time: 6850, duration: 7200, boundary: 6800))
        precondition(!TraktPlaybackPolicy.resumesAfterCredits(time: 50, duration: .nan, boundary: 80))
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
        precondition(TraktPlaybackPolicy.endpoint(event: "pause", progress: 48) == "scrobble/pause")
        precondition(TraktPlaybackPolicy.endpoint(event: "start", progress: 48) == "scrobble/start")
        let marker = [7975.45]
        precondition(!TraktPlaybackPolicy.offerManualCompletion(time: 7795, duration: 8731.734, starts: marker))
        precondition(TraktPlaybackPolicy.offerManualCompletion(time: 7796, duration: 8731.734, starts: marker))
        precondition(!TraktPlaybackPolicy.completedAtCredits(time: 7796, duration: 8731.734,
                                                            playing: true, secondsSinceSeek: 3, starts: marker))
        precondition(!TraktPlaybackPolicy.offerManualCompletion(time: 6299, duration: 7200, starts: []))
        precondition(TraktPlaybackPolicy.offerManualCompletion(time: 6300, duration: 7200, starts: []))
        precondition(!TraktPlaybackPolicy.offerManualCompletion(time: 500, duration: 600, starts: [3]))
        precondition(!TraktPlaybackPolicy.offerManualCompletion(time: 0, duration: .nan, starts: []))
        precondition(credits(85))
        precondition(!credits(84.9))
        precondition(!credits(98, starts: []))
        precondition(!credits(92, playing: false))
        precondition(!credits(92, afterSeek: 0.1))
        precondition(!credits(70, starts: [42]))
        func fallback(_ time: Double, playing: Bool = true, sinceSeek: Double = 3, starts: [Double] = []) -> Bool {
            TraktPlaybackPolicy.nearEndFallback(time: time, duration: 100, playing: playing,
                secondsSinceSeek: sinceSeek, starts: starts)
        }
        precondition(fallback(95.23))
        precondition(!fallback(94.99))
        // An inferred credits boundary can precede the percentage fallback.
        precondition(credits(94.4, starts: [94.4]))
        precondition(!credits(94.39, starts: [94.4]))
        precondition(!fallback(94.4, starts: [94.4]))
        precondition(!fallback(98, playing: false))
        precondition(!fallback(98, sinceSeek: 0.2))
        precondition(!fallback(95.23, starts: [98]))
        precondition(fallback(95.23, starts: [10, .nan]))
        precondition(TraktPlaybackPolicy.isCompletedViewing(event: "stop", progress: 100))
        precondition(TraktPlaybackPolicy.isCompletedViewing(event: "credits", progress: 100))
        precondition(TraktPlaybackPolicy.isCompletedViewing(event: "end", progress: 0))
        precondition(!TraktPlaybackPolicy.isCompletedViewing(event: "stop", progress: 95.23))
        precondition(!TraktPlaybackPolicy.isCompletedViewing(event: "error", progress: 100))
        precondition(!TraktPlaybackPolicy.isCompletedViewing(event: "stop", progress: .infinity))
        precondition(TraktPlaybackPolicy.endpoint(event: "stop", progress: 99) == "scrobble/pause")
        precondition(TraktPlaybackPolicy.endpoint(event: "stop", progress: 100) == "scrobble/stop")
        precondition(TraktPlaybackPolicy.normalizedProgress(.nan) == 0)
        precondition(TraktPlaybackPolicy.normalizedProgress(Double.greatestFiniteMagnitude) == 100)
        precondition(TraktPlaybackPolicy.confirmedCompletion(action: "scrobble"))
        precondition(!TraktPlaybackPolicy.confirmedCompletion(action: "pause"))
        print("Trakt migration, credits detection, and completion policy checks passed")
    }
}
