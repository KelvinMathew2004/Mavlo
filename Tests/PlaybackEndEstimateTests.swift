import Foundation

@main
struct PlaybackEndEstimateTests {
    static func main() {
        func credits(_ position: Double = 1_000, starts: [Double] = [6600],
                     chapters: [String] = [], mid: Bool? = false, post: Bool? = false) -> Double? {
            PlaybackEndEstimate.creditsStart(duration: 7200, position: position, starts: starts,
                                             chapters: chapters, midCredits: mid, postCredits: post)
        }
        precondition(credits() == 6600)
        precondition(credits(starts: [6400, .nan, 300, 6600]) == 6400)
        precondition(credits(6600) == nil)
        precondition(credits(starts: []) == nil)
        precondition(credits(mid: nil) == nil)
        precondition(credits(post: true) == nil)
        precondition(credits(chapters: ["Post-credits scene"]) == nil)
        precondition(credits(chapters: ["Midcredits Scene"]) == nil)
        precondition(credits(chapters: ["End Credits"]) == 6600)
        func local(_ position: Double = 7500, chapter: Double = 7975.45, visual: Double? = 7794,
                   mid: Bool? = nil, post: Bool? = nil, labels: [String] = ["Credits"]) -> Double? {
            PlaybackEndEstimate.creditsStart(duration: 8731.734, position: position, starts: [],
                chapters: labels, midCredits: mid, postCredits: post,
                chapterStarts: [chapter], detectedStart: visual)
        }
        precondition(local() == 7975.45)
        precondition(local(7800) == 7975.45)
        precondition(local(7976) == nil)
        precondition(local(chapter: .nan) == 7794)
        precondition(local(chapter: 50, visual: nil) == nil)
        precondition(local(mid: true) == nil)
        precondition(local(post: true) == nil)
        precondition(local(labels: ["End Credits", "Bonus Scene"]) == nil)
        precondition(local(labels: ["End Credits", "After the Credits"]) == nil)
        for enabled in [true, false] {
            for current in [nil, 1] {
                for next in [nil, 2] {
                    let allowed = EpisodeAutoplay.allows(enabled: enabled, currentEpisode: current, nextEpisode: next)
                    precondition(allowed == (enabled && current == 1 && next == 2))
                }
            }
        }
        print("Episode autoplay settings and movie queue checks passed")
        print("Credits-aware end estimate and stinger fallbacks passed")
    }
}
