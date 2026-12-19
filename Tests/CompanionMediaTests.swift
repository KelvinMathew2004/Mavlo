import Foundation

@main
struct CompanionMediaTests {
    static func main() {
        let first = MediaAddress(" https://example.com/movie.mp4?signature=private-token ")!
        precondition(first.url.host == "example.com")
        precondition(!first.resumeKey.contains("private-token"))
        precondition(first.resumeKey == MediaAddress(first.url.absoluteString)?.resumeKey)
        precondition(MediaAddress("https://example.com/other.m3u8")?.resumeKey != first.resumeKey)
        for invalid in ["http://example.com/movie.mp4", "file:///movie.mp4", "https://user:password@example.com/movie.mp4", "https://example.com/#private", "https://", "https://example.com/\nvideo"] {
            precondition(MediaAddress(invalid) == nil, "accepted invalid URL")
        }
        precondition(PlaybackResume.resumePosition(42, duration: 120) == 42)
        precondition(PlaybackResume.resumePosition(119, duration: 120) == 0)
        precondition(PlaybackResume.resumePosition(.nan, duration: 120) == 0)
        precondition(PlaybackResume.resumePosition(80, duration: .infinity) == 0)
        precondition(PlaybackResume.percentage(elapsed: 50, duration: 100) == 50)
        precondition(PlaybackResume.percentage(elapsed: 105, duration: 100) == 100)
        precondition(PlaybackResume.percentage(elapsed: .nan, duration: 100) == nil)
        print("Companion media address and resume checks passed")
    }
}
