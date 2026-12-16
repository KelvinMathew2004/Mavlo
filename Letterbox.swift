import Foundation

/// Detects and caches constant hardcoded top/bottom black bars.
/// Supports background pre-calculation right after library scan so playback starts cropped
/// on frame 1, plus fast on-demand preparation when a brand-new movie is played immediately.
actor Letterbox {
    static let shared = Letterbox()

    struct CachedCrop: Codable, Sendable {
        let size: Int
        let modified: Date
        let width: Int
        let height: Int
        let inset: Int
    }

    struct VideoInfo: Sendable {
        let stream: Int?
        let width: Int
        let height: Int
        let duration: Double
    }

    struct QuickResult: Sendable {
        let inset: Int
        let width: Int
        let height: Int
        let verified: Bool
    }

    private var activeProbes = Set<String>()

    static func cacheFile(for film: Film) -> URL {
        cache.appendingPathComponent("bars8-\(film.key).json")
    }

    private func fileSignature(_ url: URL) -> (size: Int, modified: Date)? {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isRegularFile == true,
              let size = values.fileSize,
              let modified = values.contentModificationDate else { return nil }
        return (size, modified)
    }

    private func saveCache(_ inset: Int, width: Int, height: Int, for url: URL, expected: (size: Int, modified: Date), cacheFile: URL) {
        guard let after = fileSignature(URL(fileURLWithPath: url.path)),
              after.size == expected.size, after.modified == expected.modified else { return }
        let result = CachedCrop(size: expected.size, modified: expected.modified, width: width, height: height, inset: inset)
        try? JSONEncoder().encode(result).write(to: cacheFile, options: .atomic)
    }

    /// Synchronous-friendly cache lookup used before mpv starts so bars are cropped on frame 1.
    func cached(for film: Film) -> CachedCrop? {
        guard !film.isRemote else { return nil }
        let file = Self.cacheFile(for: film)
        guard let sig = fileSignature(film.url),
              let data = try? Data(contentsOf: file),
              let stored = try? JSONDecoder().decode(CachedCrop.self, from: data),
              stored.size == sig.size, stored.modified == sig.modified,
              stored.width >= 160, stored.height >= 120 else { return nil }
        return stored
    }

    /// Probes video stream index, width, height, and duration via ffprobe so scanning works before playback.
    func probeVideoInfo(_ url: URL) -> VideoInfo? {
        struct Probe: Decodable {
            struct Stream: Decodable { let index: Int?; let width: Int?; let height: Int? }
            struct Format: Decodable { let duration: String? }
            let streams: [Stream]?
            let format: Format?
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        task.qualityOfService = .utility
        task.arguments = ["-v", "error", "-select_streams", "v:0",
                          "-show_entries", "stream=index,width,height:format=duration",
                          "-of", "json", url.path]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0,
              let decoded = try? JSONDecoder().decode(Probe.self, from: data),
              let stream = decoded.streams?.first,
              let width = stream.width, width >= 160,
              let height = stream.height, height >= 120, height.isMultiple(of: 2),
              let durText = decoded.format?.duration,
              let duration = Double(durText), duration.isFinite, duration > 0 else { return nil }
        return VideoInfo(stream: stream.index, width: width, height: height, duration: duration)
    }

    /// Background full-movie pre-calculation invoked after library scans.
    func precompute(for film: Film) async {
        guard !film.isRemote else { return }
        if cached(for: film) != nil { return }
        guard !activeProbes.contains(film.key) else { return }
        activeProbes.insert(film.key)
        defer { activeProbes.remove(film.key) }

        guard !Task.isCancelled,
              let sig = fileSignature(film.url),
              let info = probeVideoInfo(film.url) else { return }

        if defaults.double(forKey: "duration." + film.key) <= 0 {
            defaults.set(info.duration, forKey: "duration." + film.key)
        }

        let file = Self.cacheFile(for: film)
        // Quick probe rejects unletterboxed movies in ~1 s without scanning the entire file.
        if let quick = quickInset(for: film.url, stream: info.stream, width: info.width, height: info.height,
                                  duration: info.duration, cacheFile: file), quick == 0 {
            return
        }
        guard !Task.isCancelled else { return }
        if let verified = scan(film.url, stream: info.stream, height: info.height, duration: info.duration) {
            saveCache(verified, width: info.width, height: info.height, for: film.url, expected: sig, cacheFile: file)
        }
    }

    /// Fast on-demand preparation when a brand-new movie is played before background scan finishes.
    func quickPrepare(for film: Film) async -> QuickResult? {
        guard !film.isRemote else { return nil }
        if let stored = cached(for: film) {
            return QuickResult(inset: stored.inset, width: stored.width, height: stored.height, verified: true)
        }
        guard !Task.isCancelled,
              let info = probeVideoInfo(film.url) else { return nil }
        let file = Self.cacheFile(for: film)
        guard let quick = quickInset(for: film.url, stream: info.stream, width: info.width, height: info.height,
                                     duration: info.duration, cacheFile: file) else { return nil }
        return QuickResult(inset: quick, width: info.width, height: info.height, verified: quick == 0)
    }

    /// Fast ~1 s seek probe across 18 timestamps spanning the full movie.
    /// Returns 0 immediately (and caches it) if any probed frame opens up into the bars.
    func quickInset(for url: URL, stream: Int?, width: Int, height: Int, duration: Double, cacheFile: URL) -> Int? {
        guard width >= 160, height >= 120, height.isMultiple(of: 2), duration > 10,
              let sig = fileSignature(url) else { return nil }

        let minimum = max(6, height / 90)
        let samples = min(18, max(6, Int(duration / 60)))
        var topValues = [Int]()
        var bottomValues = [Int]()

        for i in 0..<samples {
            guard !Task.isCancelled else { return nil }
            let fraction = 0.04 + 0.92 * (Double(i) / Double(max(1, samples - 1)))
            let timestamp = duration * fraction
            guard let edges = probeFrame(url, stream: stream, height: height, at: timestamp) else { continue }
            if min(edges.top, edges.bottom) < minimum {
                saveCache(0, width: width, height: height, for: url, expected: sig, cacheFile: cacheFile)
                return 0
            }
            topValues.append(edges.top)
            bottomValues.append(edges.bottom)
        }

        guard topValues.count >= 4,
              let topMin = topValues.min(),
              let bottomMin = bottomValues.min() else { return nil }
        let inset = min(topMin, bottomMin)
        guard inset >= minimum, inset <= height / 4 else { return 0 }
        guard abs(topMin - bottomMin) <= max(8, height / 90) else { return 0 }
        // Conservative even-pixel inset so real movie content is never clipped.
        return inset - inset % 2
    }

    /// Full-movie keyframe verification. Caches the verified result for instant reuse on future plays.
    func verifyInset(for film: Film, stream: Int?, width: Int, height: Int, duration: Double) -> Int {
        guard !film.isRemote else { return 0 }
        if let stored = cached(for: film), stored.height == height {
            return stored.inset
        }
        guard width >= 160, height >= 120, height.isMultiple(of: 2), duration > 0,
              let sig = fileSignature(film.url),
              let inset = scan(film.url, stream: stream, height: height, duration: duration) else { return 0 }
        saveCache(inset, width: width, height: height, for: film.url, expected: sig, cacheFile: Self.cacheFile(for: film))
        return inset
    }

    private func probeFrame(_ url: URL, stream: Int?, height: Int, at timestamp: Double) -> (top: Int, bottom: Int)? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .utility
        let map = stream.map { "0:\($0)" } ?? "0:v:0"
        // Strict luma limit=18 ensures dark scenes are never mistaken for black bars.
        let filters = "scale=160:ih:flags=fast_bilinear,format=yuv420p,cropdetect=limit=18:round=2:skip=0:reset=1,metadata=mode=print:file=-:direct=1"
        task.arguments = ["-nostdin", "-v", "error", "-an", "-sn", "-dn", "-noautorotate",
                          "-ss", String(format: "%.2f", timestamp),
                          "-i", url.path, "-map", map, "-frames:v", "1",
                          "-vf", filters, "-f", "null", "-"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { return nil }

        var y1: Int?
        var y2: Int?
        var cropH: Int?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("lavfi.cropdetect.y1=") {
                y1 = Int(line.dropFirst("lavfi.cropdetect.y1=".count))
            } else if line.hasPrefix("lavfi.cropdetect.y2=") {
                y2 = Int(line.dropFirst("lavfi.cropdetect.y2=".count))
            } else if line.hasPrefix("lavfi.cropdetect.h=") {
                cropH = Int(line.dropFirst("lavfi.cropdetect.h=".count))
            }
        }
        guard let y1, let y2, let cropH, cropH > 0, y2 >= y1 else { return nil }
        return (y1, height - 1 - y2)
    }

    private func scan(_ url: URL, stream: Int?, height: Int, duration: Double) -> Int? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .background
        let map = stream.map { "0:\($0)" } ?? "0:v:0"
        let filters = "scale=160:ih:flags=fast_bilinear,format=yuv420p,cropdetect=limit=18:round=2:skip=0:reset=1,metadata=mode=add:key=defuse:value=1,metadata=mode=print:file=-:direct=1"
        task.arguments = ["-nostdin", "-v", "error", "-an", "-sn", "-dn", "-threads", "4", "-noautorotate",
                          "-skip_frame", "nokey",
                          "-i", url.path, "-map", map, "-filter_threads", "2",
                          "-vf", filters, "-fps_mode", "passthrough", "-f", "null", "-"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        let fd = dup(pipe.fileHandleForReading.fileDescriptor)
        guard fd >= 0 else { return nil }
        guard let input = fdopen(fd, "r") else { close(fd); return nil }

        do { try task.run() } catch { fclose(input); return nil }
        defer {
            fclose(input)
            try? pipe.fileHandleForReading.close()
            if task.isRunning { task.terminate() }
            task.waitUntilExit()
        }

        let minimum = max(6, height / 90)
        var first: Double?
        var last = 0.0
        var y1: Int?
        var y2: Int?
        var cropH: Int?
        var topValues = [Int]()
        var bottomValues = [Int]()
        var buffer = [CChar](repeating: 0, count: 1024)
        while fgets(&buffer, Int32(buffer.count), input) != nil {
            if Task.isCancelled { return nil }
            let line = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("frame:") {
                if let stamp = line.components(separatedBy: "pts_time:").last?.split(whereSeparator: \.isWhitespace).first,
                   let seconds = Double(stamp), seconds.isFinite {
                    if first == nil { first = seconds }
                    last = seconds
                }
                y1 = nil
                y2 = nil
                cropH = nil
            } else if line.hasPrefix("lavfi.cropdetect.y1=") {
                y1 = Int(line.dropFirst("lavfi.cropdetect.y1=".count))
            } else if line.hasPrefix("lavfi.cropdetect.y2=") {
                y2 = Int(line.dropFirst("lavfi.cropdetect.y2=".count))
            } else if line.hasPrefix("lavfi.cropdetect.h=") {
                cropH = Int(line.dropFirst("lavfi.cropdetect.h=".count))
            } else if line == "defuse=1" {
                guard let y1, let y2, let cropH, cropH > 0, y2 >= y1 else { continue }
                let top = y1
                let bottom = height - 1 - y2
                if min(top, bottom) < minimum { return 0 }
                topValues.append(top)
                bottomValues.append(bottom)
            }
        }
        task.waitUntilExit()
        guard task.terminationStatus == 0, topValues.count >= 6 else { return nil }
        if let first, duration > 120, last - first < duration * 0.80 { return nil }
        guard let topMin = topValues.min(), let bottomMin = bottomValues.min() else { return 0 }
        let inset = min(topMin, bottomMin)
        guard inset >= minimum, inset <= height / 4 else { return 0 }
        guard abs(topMin - bottomMin) <= max(8, height / 90) else { return 0 }
        let tolerance = max(6, height / 150)
        let topHits = topValues.filter { $0 <= topMin + tolerance }.count
        let bottomHits = bottomValues.filter { $0 <= bottomMin + tolerance }.count
        guard topHits >= 3, bottomHits >= 3 else { return nil }
        // Never overshoot the minimum verified bar height so real picture is guaranteed untouched.
        return inset - inset % 2
    }
}