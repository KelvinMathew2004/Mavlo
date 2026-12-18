import Foundation

// Minimal application dependencies for compiling the real scanner in isolation.
struct Film {
    let url: URL
    let key = UUID().uuidString
    let isRemote = false
}
let cache = FileManager.default.temporaryDirectory
let defaults = UserDefaults(suiteName: "MavloLetterboxTests")!
func bundledToolPath(_ name: String) -> String {
    let dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        + ["/opt/homebrew/bin", "/usr/local/bin"]
    return dirs.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) } ?? name
}

// Run from the repository root with the commands in README.md.
@main struct LetterboxTests {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let video = directory.appendingPathComponent("test.mp4")


        func generate(_ filters: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            process.arguments = ["-loglevel","error","-y","-f","lavfi","-i",filters,
                                 "-t","8","-c:v","libx264","-crf","0",video.path]
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
        }
        func scan(_ duration: Double = 8) async -> Int? {
            await Letterbox.shared.scan(video, stream: 0, height: 360, duration: duration)
        }

        let full = "testsrc2=size=640x360:rate=24"
        try generate("testsrc2=size=640x268:rate=24,pad=640:360:0:46:black")
        let incomplete = await scan(14)
        precondition(incomplete == nil)
        let fixed = await scan()
        precondition(fixed == 46)
        let film = Film(url: video)
        defer { try? FileManager.default.removeItem(at: Letterbox.cacheFile(for: film)) }
        let verified = await Letterbox.shared.verifyInset(for: film, stream: 0, width: 640, height: 360, duration: 8)
        let cached = await Letterbox.shared.cached(for: film)
        precondition(verified == fixed && cached?.inset == fixed)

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
