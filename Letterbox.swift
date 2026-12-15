import Foundation

/// One scan at a time. A movie that opens up even once stays uncropped.
actor Letterbox {
    static let shared = Letterbox()

    private struct Result: Codable {
        let size: Int
        let modified: Date
        let inset: Int
    }

    func inset(for url: URL, stream: Int, height: Int, duration: Double, cacheFile: URL) -> Int {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard height >= 120, height.isMultiple(of: 2), duration > 0, stream >= 0,
              let before = try? url.resourceValues(forKeys: keys), before.isRegularFile == true,
              let size = before.fileSize, let modified = before.contentModificationDate else { return 0 }
        if let data = try? Data(contentsOf: cacheFile),
           let cached = try? JSONDecoder().decode(Result.self, from: data),
           cached.size == size, cached.modified == modified { return cached.inset }

        guard let inset = scan(url, stream: stream, height: height, duration: duration),
              let after = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: keys),
              after.fileSize == size, after.contentModificationDate == modified else { return 0 }
        let result = Result(size: size, modified: modified, inset: inset)
        try? JSONEncoder().encode(result).write(to: cacheFile, options: .atomic)
        return inset
    }

    private func scan(_ url: URL, stream: Int, height: Int, duration: Double) -> Int? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .background
        // format=gray keeps 8-bit luma without chroma work. min_val=32 ignores faint compression
        // ringing near studio black (16) while still catching real detail or burned-in subtitles.
        let filters = "format=gray,bbox=min_val=32,metadata=mode=add:key=defuse:value=1,metadata=mode=print:file=-:direct=1"
        task.arguments = ["-nostdin","-v","error","-xerror","-threads","2","-noautorotate",
                          "-i",url.path,"-map","0:\(stream)","-filter_threads","1",
                          "-vf",filters,"-fps_mode","passthrough","-f","null","-"]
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

        let minimum = max(4, height / 50)
        var first: Double?
        var last = 0.0
        var count = 0
        var top: Int?
        var bottom: Int?
        var smallest = height
        var largest = 0
        let tolerance = max(4, height / 360)
        var visible = 0
        var matches = 0
        var buffer = [CChar](repeating: 0, count: 1024)
        while fgets(&buffer, Int32(buffer.count), input) != nil {
            let line = String(cString: buffer).dropLast()
            if line.hasPrefix("frame:") {
                guard line.hasPrefix("frame:\(count) "),
                      let stamp = line.components(separatedBy:"pts_time:").last,
                      let seconds = Double(stamp), seconds.isFinite else { return nil }
                if first == nil { first = seconds }
                last = seconds
                top = nil
                bottom = nil
            } else if line.hasPrefix("lavfi.bbox.y1=") {
                top = Int(line.dropFirst("lavfi.bbox.y1=".count))
            } else if line.hasPrefix("lavfi.bbox.y2=") {
                guard let y = Int(line.dropFirst("lavfi.bbox.y2=".count)) else { return nil }
                bottom = height - 1 - y
            } else if line == "defuse=1" {
                count += 1
                // Fully black frames have no bounding box and provide no boundary evidence.
                if top == nil && bottom == nil { continue }
                guard let top, let bottom else { return nil }
                let edge = min(top, bottom)
                if edge < minimum { return 0 }
                smallest = min(smallest, edge)
                visible += 1
                guard abs(top - bottom) <= tolerance, edge <= height / 4 else { continue }
                // Only remove the even rows that stayed black in every frame.
                largest = max(largest, edge)
                if largest - smallest > tolerance { return 0 }
                matches += 1
            }
        }
        task.waitUntilExit()
        // Allow up to 2.5 s container/audio tail slack while still requiring a clean full-file EOF.
        guard task.terminationStatus == 0, let first, last - first >= max(0, duration - 2.5),
              count >= 24, visible >= 12, matches * 10 >= visible * 9 else { return nil }
        guard largest - smallest <= tolerance else { return 0 }
        return smallest - smallest % 2
    }
}