import Foundation

// Run from the repository root with the commands in README.md.
@main struct LetterboxTests {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let video = directory.appendingPathComponent("test.mp4")
        let cache = directory.appendingPathComponent("result.json")

        func generate(_ filters: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
            process.arguments = ["-loglevel","error","-y","-f","lavfi","-i",filters,
                                 "-t","8","-c:v","libx264","-crf","0",video.path]
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
        }
        func scan(_ duration: Double = 8) async -> Int {
            await Letterbox.shared.inset(for: video, stream: 0, height: 360,
                                         duration: duration, cacheFile: cache)
        }

        let full = "testsrc2=size=640x360:rate=24"
        try generate("testsrc2=size=640x268:rate=24,pad=640:360:0:46:black")
        let incomplete = await scan(14)
        precondition(incomplete == 0)
        let fixed = await scan()
        precondition(fixed == 46)
        let cached = await scan()
        precondition(cached == fixed)

        let exceptOne = ":enable='not(eq(n,189))'"
        try generate(full + ",drawbox=y=0:w=iw:h=46:c=black:t=fill" + exceptOne
                          + ",drawbox=y=314:w=iw:h=46:c=black:t=fill" + exceptOne)
        let variable = await scan()
        precondition(variable == 0)
        try generate(full)
        let noBars = await scan()
        precondition(noBars == 0)
        print("Letterbox checks passed")
    }
}
