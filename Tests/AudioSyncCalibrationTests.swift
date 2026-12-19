import Foundation

@main
struct AudioSyncCalibrationTests {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 3 else { exit(2) }
        let root = URL(fileURLWithPath: args[1], isDirectory: true)
        let clip = try AudioSyncCalibration.generate(in: root, ffmpeg: args[2])
        let created = try clip.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        _ = try AudioSyncCalibration.generate(in: root, ffmpeg: "/missing/ffmpeg")
        let reused = try clip.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        precondition(created != nil && reused == created)
        print(clip.path)
    }
}
