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
        print("Credits-aware end estimate and stinger fallbacks passed")
    }
}
