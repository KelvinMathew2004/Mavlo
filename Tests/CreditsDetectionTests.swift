import Foundation

/// Optional local fixture. Pass a movie, its duration, the expected visual start
/// and the path to FFmpeg. No movie files or account data are needed in Git.
@main
struct CreditsDetectionTests {
    static func main() {
        let args = CommandLine.arguments
        guard args.count == 5, let duration = Double(args[2]), let expected = Double(args[3]) else {
            fatalError("Usage: credits-test movie duration-seconds expected-seconds ffmpeg")
        }
        let detected = CreditsDetection.start(in: URL(fileURLWithPath: args[1]), duration: duration, ffmpeg: args[4])
        guard let detected, abs(detected - expected) <= 2 else {
            fatalError("Expected credits near \(expected), detected \(String(describing: detected))")
        }
        print("Visual credits begin at \(detected) seconds")
    }
}
