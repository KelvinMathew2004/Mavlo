import Foundation

func bundledToolPath(_ name: String) -> String {
    "/opt/homebrew/bin/" + name
}

@main
struct MovieCropTimelineTests {
    static func main() throws {
        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let metadata = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let signature = MovieCropTimeline.signature(for: source)!
        let timeline = MovieCropTimeline.parse(metadata: metadata, signature: signature, source: source)!
        precondition(timeline.estimate(at: 5) == 46)
        precondition(timeline.estimate(at: 18) == 0)
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        timeline.save(to: cache)
        precondition(MovieCropTimeline.load(from: cache, source: source)?.estimate(at: 5) == 46)
        print("PASS: scene crop estimates and disk cache")
    }
}
