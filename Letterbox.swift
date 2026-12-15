import Foundation

/// Detects constant hardcoded top/bottom black bars.
/// Runs a fast multi-point keyframe probe first for immediate cropping, then verifies every
/// keyframe in the entire movie so titles that open up (e.g. IMAX / Deadpool) stay uncropped.
actor Letterbox {
    static let shared = Letterbox()

    private struct Result: Codable {
        let size: Int
        let modified: Date
        let inset: Int
    }

    private func fileSignature(_ url: URL) -> (size: Int, modified: Date)? {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isRegularFile == true,
              let size = values.fileSize,
              let modified = values.contentModificationDate else { return nil }
        return (size, modified)
    }

    private func saveCache(_ inset: Int, for url: URL, expected: (size: Int, modified: Date), cacheFile: URL) {
        guard let after = fileSignature(URL(fileURLWithPath: url.path)),
              after.size == expected.size, after.modified == expected.modified else { return }
        let result = Result(size: expected.size, modified: expected.modified, inset: inset)
        try? JSONEncoder().encode(result).write(to: cacheFile, options: .atomic)
    }

    func cachedInset(for url: URL, stream: Int?, height: Int, cacheFile: URL) -> Int? {
        guard height >= 120, height.isMultiple(of: 2),
              let sig = fileSignature(url),
              let data = try? Data(contentsOf: cacheFile),
              let cached = try? JSONDecoder().decode(Result.self, from: data),
              cached.size == sig.size, cached.modified == sig.modified else { return nil }
        return cached.inset
    }

    /// Fast ~1 s seek probe across 18 timestamps spanning the full movie.
    /// Returns 0 immediately (and caches it) if any probed frame opens up into the bars.
    func quickInset(for url: URL, stream: Int?, height: Int, duration: Double, cacheFile: URL) -> Int? {
        guard height >= 120, height.isMultiple(of: 2), duration > 10,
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
                saveCache(0, for: url, expected: sig, cacheFile: cacheFile)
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
        guard abs(topMin - bottomMin) <= max(14, height / 45) else { return 0 }
        return inset - inset % 2
    }

    /// Full-movie keyframe verification. Caches the verified result for instant reuse on future plays.
    func verifyInset(for url: URL, stream: Int?, height: Int, duration: Double, cacheFile: URL) -> Int {
        if let cached = cachedInset(for: url, stream: stream, height: height, cacheFile: cacheFile) {
            return cached
        }
        guard height >= 120, height.isMultiple(of: 2), duration > 0,
              let sig = fileSignature(url),
              let inset = scan(url, stream: stream, height: height, duration: duration) else { return 0 }
        saveCache(inset, for: url, expected: sig, cacheFile: cacheFile)
        return inset
    }

    private func probeFrame(_ url: URL, stream: Int?, height: Int, at timestamp: Double) -> (top: Int, bottom: Int)? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .utility
        let map = stream.map { "0:\($0)" } ?? "0:v:0"
        // skip=0 is required because ffmpeg's cropdetect skips the first 2 frames by default.
        let filters = "scale=160:ih:flags=fast_bilinear,format=yuv420p,cropdetect=limit=28:round=2:skip=0:reset=1,metadata=mode=print:file=-:direct=1"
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
        task.qualityOfService = .utility
        let map = stream.map { "0:\($0)" } ?? "0:v:0"
        let filters = "scale=160:ih:flags=fast_bilinear,format=yuv420p,cropdetect=limit=28:round=2:skip=0:reset=1,metadata=mode=add:key=defuse:value=1,metadata=mode=print:file=-:direct=1"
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
        guard abs(topMin - bottomMin) <= max(14, height / 45) else { return 0 }
        let tolerance = max(8, height / 120)
        let topHits = topValues.filter { $0 <= topMin + tolerance }.count
        let bottomHits = bottomValues.filter { $0 <= bottomMin + tolerance }.count
        guard topHits >= 3, bottomHits >= 3 else { return nil }
        return inset - inset % 2
    }
}