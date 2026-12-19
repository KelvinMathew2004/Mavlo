import Foundation

@main
struct MediaIntegrityTests {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { exit(2) }
        let valid = URL(fileURLWithPath: args[1])
        let corrupt = URL(fileURLWithPath: args[2])
        let tool = args[3]
        let success = await MediaIntegrityCheck.run(url: valid, ffmpeg: tool, duration: 2) { _ in }
        precondition(success == .passed)
        let failure = await MediaIntegrityCheck.run(url: corrupt, ffmpeg: tool, duration: 2) { _ in }
        precondition(failure == .failed)
        let missing = await MediaIntegrityCheck.run(url: URL(fileURLWithPath: "/missing.mp4"), ffmpeg: tool, duration: nil) { _ in }
        precondition(missing == .unavailable)
        let task = Task { @MainActor in
            await MediaIntegrityCheck.run(url: valid, ffmpeg: tool, duration: 2) { _ in }
        }
        task.cancel()
        let cancelled = await task.value
        precondition(cancelled == .cancelled)
        print("Media integrity checks: valid, corrupt, unavailable and cancellation passed")
    }
}
