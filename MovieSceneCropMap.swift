import Foundation

struct MovieSceneCropMap: Codable, Sendable {
    struct Crop: Codable, Equatable, Sendable {
        let left: Int
        let top: Int
        let right: Int
        let bottom: Int

        static let zero = Crop(left: 0, top: 0, right: 0, bottom: 0)

        static func measured(_ frame: MovieCropTimeline.Boundary, width: Int, height: Int) -> Crop? {
            let right = width - 1 - frame.right
            let bottom = height - 1 - frame.bottom
            guard frame.left >= 0, frame.top >= 0, right >= 0, bottom >= 0,
                  (frame.blackPercent ?? 0) <= 78,
                  abs(frame.left - right) <= max(4, width / 200),
                  abs(frame.top - bottom) <= max(4, height / 200),
                  min(frame.left, right) <= width / 4 && min(frame.top, bottom) <= height / 4 else { return nil }
            return Crop(left: frame.left, top: frame.top, right: right, bottom: bottom)
        }
    }

    struct Sample: Codable, Sendable {
        let time: Double
        let crop: Crop
    }

    struct Segment: Codable, Sendable {
        let end: Double
        let changes: [Sample]
    }

    static let segmentLength = 30.0
    let signature: MovieCropTimeline.Signature
    let width: Int
    let height: Int
    let segmentCount: Int
    var segments: [Int: Segment] = [:]

    var isComplete: Bool { segments.count == segmentCount }

    // Consecutive frames with identical rectangles share an entry. Gaps are
    // explicit, so the player can measure an unscanned frame on a cold seek.
    var mpvValue: String {
        var entries = [String]()
        var end = 0.0
        var previous: Crop?
        var lastIndex: Int?
        for index in segments.keys.sorted() {
            guard let segment = segments[index] else { continue }
            if previous != nil, let lastIndex, index > lastIndex + 1 {
                entries.append("\(end),-1,-1,-1,-1")
                previous = nil
            }
            for sample in segment.changes where sample.crop != previous {
                let crop = sample.crop
                entries.append("\(sample.time),\(crop.left),\(crop.top),\(crop.right),\(crop.bottom)")
                previous = crop
            }
            // The following section starts at the next 30-second boundary.
            // Leave the final measured frame valid through the end of the clip.
            lastIndex = index
            end = segment.end
        }
        return "\(width),\(height),\(end);" + entries.joined(separator: ";")
    }

    // Prioritize the current scene, then bisect the remaining movie. Every
    // selected section is decoded in order to capture even a one-frame matte.
    static func scanOrder(count: Int, position: Double) -> [Int] {
        guard count > 0 else { return [] }
        let current = position.isFinite ? Int(min(Double(count - 1), max(0, position / segmentLength))) : 0
        var order = [current]
        if current != 0 { order.append(0) }
        if count > 1, current != count - 1 { order.append(count - 1) }
        let anchors = order.sorted()
        var gaps = zip(anchors, anchors.dropFirst()).map { ($0 + 1)..<$1 }
        var index = 0
        while index < gaps.count {
            let gap = gaps[index]
            index += 1
            guard !gap.isEmpty else { continue }
            let middle = gap.lowerBound + gap.count / 2
            order.append(middle)
            gaps.append(gap.lowerBound..<middle)
            gaps.append((middle + 1)..<gap.upperBound)
        }
        return order
    }

    static func segment(samples: [Sample], start: Double, end: Double) -> Segment? {
        var changes = [Sample]()
        var lastTime = -Double.infinity
        var pendingBox: Sample?
        for sample in samples where sample.time < end && sample.time > lastTime {
            defer { lastTime = sample.time }
            let c = sample.crop
            if min(c.left, c.right, c.top, c.bottom) > 0 {
                if pendingBox?.crop != c || sample.time - lastTime > 0.25 { pendingBox = sample }
                guard let pendingBox, sample.time - pendingBox.time >= 3 else { continue }
            } else {
                pendingBox = nil
            }
            if sample.time >= start, changes.last?.crop != sample.crop {
                changes.append(sample)
            }
        }
        guard let first = changes.first else { return nil }
        // A VFR frame can straddle the segment boundary. Carry the measured
        // crop from preroll to that boundary until the first in-range frame.
        if first.time > start,
           let prior = samples.last(where: { $0.time < start }),
           min(prior.crop.left, prior.crop.right, prior.crop.top, prior.crop.bottom) == 0 {
            changes.insert(.init(time: start, crop: prior.crop), at: 0)
        }
        return Segment(end: end, changes: changes)
    }
}

actor MovieSceneCropScanner {
    static let shared = MovieSceneCropScanner()
    private struct Scan {
        let id: UUID
        let task: Task<MovieSceneCropMap?, Never>
    }
    private var scans = [URL: Scan]()

    nonisolated static func cachePath(in directory: URL, key: String) -> URL {
        directory.appendingPathComponent("scene-crop-v4-\(key).plist")
    }

    func cached(source: URL, at path: URL) -> MovieSceneCropMap? {
        guard let signature = MovieCropTimeline.signature(for: source),
              let values = try? path.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              values.fileSize ?? Int.max <= 32_000_000,
              let modified = values.contentModificationDate,
              !MovieCacheRetention.isExpired(modified),
              let data = try? Data(contentsOf: path),
              let map = try? PropertyListDecoder().decode(MovieSceneCropMap.self, from: data),
              map.signature == signature else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
        return map
    }

    func scan(source: URL, at path: URL, position: Double = 0, segmentBudget: Int? = nil,
              update: (@Sendable (String) -> Void)? = nil) async -> MovieSceneCropMap? {
        let cached = cached(source: source, at: path)
        if cached?.isComplete == true { return cached }
        if let active = scans[path] {
            let map = await active.task.value
            if scans[path]?.id == active.id { scans.removeValue(forKey: path) }
            guard let map, !Task.isCancelled else { return nil }
            update?(map.mpvValue)
            if !map.isComplete, segmentBudget == nil {
                return await scan(source: source, at: path, position: position, update: update)
            }
            return map
        }
        let id = UUID()
        let task = Task.detached(priority: .utility) {
            Self.analyze(source: source, at: path, startingFrom: cached, position: position,
                         segmentBudget: segmentBudget, update: update)
        }
        scans[path] = Scan(id: id, task: task)
        let map = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if scans[path]?.id == id { scans.removeValue(forKey: path) }
        return map
    }

    private static func analyze(source: URL, at path: URL, startingFrom cached: MovieSceneCropMap?, position: Double,
                                segmentBudget: Int?,
                                update: (@Sendable (String) -> Void)?) -> MovieSceneCropMap? {
        guard let signature = MovieCropTimeline.signature(for: source) else { return nil }
        var map: MovieSceneCropMap
        if let cached, cached.signature == signature {
            map = cached
        } else {
            guard let media = MovieCropTimeline.mediaInfo(source), let duration = media.duration,
                  duration.isFinite, duration > 0, duration < 7 * 24 * 3600 else { return nil }
            let segmentCount = Int(ceil(duration / MovieSceneCropMap.segmentLength))
            map = MovieSceneCropMap(signature: signature, width: media.width, height: media.height,
                                    segmentCount: segmentCount)
        }

        var useHardware = true
        func readMeasurements(start: Double, end: Double, hardware: Bool) -> Data? {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            task.qualityOfService = .background
            let decode = hardware ? ["-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld"] : []
            // Download the native-resolution luma. Format conversion does
            // not resize the picture or average away one-pixel borders.
            let download = hardware ? "hwdownload,format=nv12|p010le," : ""
            let filter = download + "format=yuv420p,settb=AVTB,blackframe=amount=0:threshold=24,cropdetect=limit=0.094:round=2:skip=0:reset=1,metadata=mode=print:file=-"
            task.arguments = ["-nostdin", "-v", "error", "-xerror", "-threads", "2"] + decode
                + ["-ss", String(start), "-to", String(end), "-copyts", "-start_at_zero",
                   "-noautorotate", "-i", source.path, "-map", "0:V:0", "-an", "-sn", "-dn", "-filter_threads", "1",
                   "-vf", filter, "-fps_mode", "passthrough", "-f", "null", "-"]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return task.terminationStatus == 0 ? data : nil
        }

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let missing = MovieSceneCropMap.scanOrder(count: map.segmentCount, position: position)
            .filter { map.segments[$0] == nil }
        let batch = missing.prefix(segmentBudget ?? missing.count)
        for (offset, index) in batch.enumerated() {
            guard !Task.isCancelled else { return nil }
            let start = Double(index) * MovieSceneCropMap.segmentLength
            let end = start + MovieSceneCropMap.segmentLength
            let preroll = max(0, start - 0.5)
            var data = useHardware ? readMeasurements(start: preroll, end: end, hardware: true) : nil
            guard !Task.isCancelled else { return nil }
            if data == nil {
                useHardware = false
                data = readMeasurements(start: preroll, end: end, hardware: false)
            }
            guard let data, signature == MovieCropTimeline.signature(for: source) else { return nil }
            let samples = MovieCropTimeline.boundaries(data, timeBase: 0.000001).compactMap { frame -> MovieSceneCropMap.Sample? in
                guard let crop = MovieSceneCropMap.Crop.measured(frame, width: map.width, height: map.height) else { return nil }
                return .init(time: frame.time, crop: crop)
            }
            let segment = MovieSceneCropMap.segment(samples: samples, start: start, end: end)
            map.segments[index] = segment ?? .init(end: end, changes: [])
            if let encoded = try? encoder.encode(map) {
                try? FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? encoded.write(to: path, options: .atomic)
            }
            if offset % 8 == 0 || index == batch.last { update?(map.mpvValue) }
        }
        return map.segments.isEmpty ? nil : map
    }
}

// During near-black frames, inspect only upcoming intra frames. Keep the
// probe off the playback decoder and never wait for it before presenting.
enum MovieFadePreview {
    static func prediction(_ frames: [MovieCropTimeline.Boundary], width: Int, height: Int) -> MovieSceneCropMap.Crop? {
        var first: MovieSceneCropMap.Sample?
        for frame in frames {
            guard let crop = MovieSceneCropMap.Crop.measured(frame, width: width, height: height) else {
                if first != nil { return nil }
                continue
            }
            guard crop.left == crop.right, crop.top == crop.bottom,
                  crop.left == 0 || crop.top == 0 else { return nil }
            if let first {
                guard first.crop == crop else { return nil }
                if frame.time - first.time >= 0.25 { return crop }
            } else {
                first = .init(time: frame.time, crop: crop)
            }
        }
        return nil
    }

    static func hint(source: URL, at pts: Double, width: Int, height: Int) -> String? {
        guard source.isFileURL, pts.isFinite, pts >= 0, width > 0, height > 0 else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
        task.qualityOfService = .utility
        task.arguments = ["-nostdin", "-v", "error", "-threads", "1", "-skip_frame", "nokey",
                          "-ss", String(pts), "-t", "14", "-noautorotate", "-i", source.path,
                          "-map", "0:V:0", "-an", "-sn", "-dn", "-filter_threads", "1",
                          "-vf", "format=yuv420p,blackframe=amount=0:threshold=24,cropdetect=limit=0.094:round=2:skip=0:reset=1,metadata=mode=print:file=-",
                          "-frames:v", "20", "-f", "null", "-"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0,
              let crop = prediction(MovieCropTimeline.boundaries(data), width: width, height: height) else { return nil }
        return "\(pts),\(width),\(height),\(crop.left),\(crop.top)"
    }
}
