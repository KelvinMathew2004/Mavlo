import Foundation

func bundledToolPath(_ name: String) -> String {
    "/opt/homebrew/bin/" + name
}

@main
struct MovieCropTimelineTests {
    static func main() async throws {
        if CommandLine.arguments[1] == "--sparse" {
            let source = URL(fileURLWithPath: CommandLine.arguments[2])
            let mapPath = source.appendingPathExtension("plist")
            let scanner = MovieSceneCropScanner()
            let partial = await scanner.scan(source: source, at: mapPath, position: 32, segmentBudget: 1)
            precondition(partial?.segments.keys.sorted() == [1] && partial?.isComplete == false)
            precondition(partial?.segments[1]?.changes.first?.time == 30)
            let complete = await scanner.scan(source: source, at: mapPath, position: 32)
            precondition(complete?.isComplete == true && complete?.segments[2]?.changes.first?.time == 60)
            let disk = try Data(contentsOf: mapPath)
            precondition(disk.count < 4_096)
            print("PASS: partial scan resumes at exact timestamps; 65-second cache uses \(disk.count) bytes")
            return
        }
        if CommandLine.arguments[1] == "--ramp" {
            let source = URL(fileURLWithPath: CommandLine.arguments[2])
            let mapPath = source.appendingPathExtension("json")
            let scanner = MovieSceneCropScanner()
            let scanned = await scanner.scan(source: source, at: mapPath)
            guard let cached = await scanner.cached(source: source, at: mapPath) else {
                preconditionFailure("Expected a persistent crop map")
            }
            precondition(cached.mpvValue == scanned?.mpvValue)
            print(cached.mpvValue)
            return
        }
        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let metadata = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let signature = MovieCropTimeline.signature(for: source)!
        let timeline = MovieCropTimeline.parse(metadata: metadata, signature: signature, source: source)!
        precondition(timeline.estimate(at: 5) == VideoInsets(horizontal: 0, vertical: 46))
        precondition(timeline.estimate(at: 18) == .zero)
        precondition(timeline.estimate(at: 22) == VideoInsets(horizontal: 80, vertical: 0))
        precondition(timeline.nearbyCrops(at: 17).contains(VideoInsets(horizontal: 80, vertical: 0)))
        precondition(timeline.nearbyCrops(at: 5) == [VideoInsets(horizontal: 0, vertical: 46)])
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        timeline.save(to: cache)
        let restored = MovieCropTimeline.load(from: cache, source: source)
        precondition(restored?.estimate(at: 5) == VideoInsets(horizontal: 0, vertical: 46))
        precondition(restored?.estimate(at: 22) == VideoInsets(horizontal: 80, vertical: 0))
        print("PASS: scene crop estimates and disk cache")

        let scanner = MovieSceneCropScanner()
        let mapPath = cache.appendingPathExtension("frame-map")
        defer { try? FileManager.default.removeItem(at: mapPath) }
        let map = await scanner.scan(source: source, at: mapPath)
        precondition(map?.isComplete == true)
        let changes = map!.segments[0]!.changes
        precondition(changes.count == 3)
        precondition(changes[0].crop == .init(left: 0, top: 46, right: 0, bottom: 46))
        precondition(changes[1].crop == .zero)
        precondition(changes[2].crop == .init(left: 80, top: 0, right: 80, bottom: 0))
        precondition(abs(changes[1].time - 12) < 0.001)
        precondition(abs(changes[2].time - 20) < 0.001)
        let cached = await scanner.cached(source: source, at: mapPath)
        precondition(cached != nil && map?.mpvValue == cached?.mpvValue)
        print("PASS: frame-timed scene crop scan and persistent cache")

        let order = MovieSceneCropMap.scanOrder(count: 11, position: 95)
        precondition(Array(order.prefix(4)) == [3, 0, 10, 2] && Set(order) == Set(0..<11))
        var partial = MovieSceneCropMap(signature: signature, width: 640, height: 360, segmentCount: 3)
        partial.segments[0] = .init(end: 30, changes: [.init(time: 0, crop: .zero)])
        partial.segments[2] = .init(end: 90, changes: [.init(time: 60, crop: .zero)])
        precondition(!partial.isComplete && partial.mpvValue.contains(";30.0,-1,-1,-1,-1;60.0,0,0,0,0"))

        partial.segments[1] = .init(end: 60, changes: [])
        precondition(partial.mpvValue == "640,360,90.0;0.0,0,0,0,0")
        partial.segments[2] = .init(end: 90, changes: [])
        precondition(partial.mpvValue == "640,360,90.0;0.0,0,0,0,0")
        for (x, black) in [(180, 20), (80, 88)] {
            let frame = MovieCropTimeline.Boundary(time: 0, left: x, top: 0, right: 639-x, bottom: 359, blackPercent: black)
            precondition(MovieSceneCropMap.Crop.measured(frame, width: 640, height: 360) == nil)
        }
        let box = MovieSceneCropMap.Crop(left: 80, top: 46, right: 80, bottom: 46)
        precondition(MovieSceneCropMap.segment(samples: [.init(time: 1, crop: box)], start: 0, end: 30) == nil)
        func keyframe(_ t: Double, _ x: Int, black: Int = 30) -> MovieCropTimeline.Boundary {
            .init(time: t, left: x, top: 0, right: 639 - x, bottom: 359, blackPercent: black)
        }
        func preview(_ frames: [MovieCropTimeline.Boundary]) -> Int? {
            MovieFadePreview.prediction(frames, width: 640, height: 360)?.left
        }
        precondition(preview([keyframe(0, 90, black: 94), keyframe(2, 50), keyframe(4, 50)]) == 50)
        precondition(preview([keyframe(0, 50), keyframe(2, 52), keyframe(4, 54)]) == nil)
        precondition(preview([keyframe(0, 50, black: 89), keyframe(2, 50, black: 89)]) == nil)
        precondition(preview([keyframe(0, 50)]) == nil)
        let testDirectory = cache.appendingPathExtension("retention")
        try FileManager.default.createDirectory(at: testDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: testDirectory) }
        let oldCrop = MovieSceneCropScanner.cachePath(in: testDirectory, key: "old")
        let newCrop = MovieSceneCropScanner.cachePath(in: testDirectory, key: "new")
        let history = testDirectory.appendingPathComponent("watch-history.json")
        for file in [oldCrop, newCrop, history] { try Data().write(to: file) }
        let oldDate = Date().addingTimeInterval(-31 * 24 * 60 * 60)
        for file in [oldCrop, history] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: file.path)
        }
        MovieCacheRetention.prune(in: testDirectory)
        precondition(!FileManager.default.fileExists(atPath: oldCrop.path))
        precondition(FileManager.default.fileExists(atPath: newCrop.path))
        precondition(FileManager.default.fileExists(atPath: history.path))
        print("PASS: sparse scan ordering, gap fallback markers, and cache retention")
    }
}
