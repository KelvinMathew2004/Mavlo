import Foundation

struct MovieCropTimeline: Codable, Sendable {
    struct Signature: Codable, Equatable, Sendable {
        let size: Int
        let modified: Date
    }

    struct Sample: Codable, Sendable {
        let time: Double
        let inset: Int
    }

    let signature: Signature
    let samples: [Sample]

    static func signature(for source: URL) -> Signature? {
        guard let values = try? source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        return Signature(size: size, modified: modified)
    }

    static func load(from cache: URL, source: URL) -> Self? {
        guard let data = try? Data(contentsOf: cache), data.count <= 2_000_000,
              let timeline = try? JSONDecoder().decode(Self.self, from: data),
              timeline.signature == signature(for: source) else { return nil }
        return timeline
    }

    func save(to cache: URL) {
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: cache, options: .atomic) }
    }

    /// Use matching measurements on both sides of the target as a provisional
    /// estimate. The live detector always gets the final say.
    func estimate(at position: Double) -> Int? {
        guard position.isFinite else { return nil }
        let previous = samples.last { $0.time <= position }
        let next = samples.first { $0.time >= position }
        if let previous, let next, previous.inset == next.inset, next.time - previous.time <= 30 {
            return previous.inset
        }
        if let previous, position - previous.time <= 0.5 { return previous.inset }
        if let next, next.time - position <= 0.5 { return next.inset }
        return nil
    }

    static func parse(metadata: Data, signature: Signature, source: URL) -> Self? {
        guard signature == Self.signature(for: source), let text = String(data: metadata, encoding: .utf8) else { return nil }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: bundledToolPath("ffprobe"))
        probe.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=height", "-of", "csv=p=0", source.path]
        let pipe = Pipe()
        probe.standardOutput = pipe
        probe.standardError = FileHandle.nullDevice
        do { try probe.run() } catch { return nil }
        let info = pipe.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        guard probe.terminationStatus == 0, let height = Int(String(decoding: info, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)), height >= 120 else { return nil }
        var time: Double?
        var top: Int?
        var bottom: Int?
        var samples = [Sample]()
        func finish() {
            guard let time, time.isFinite, time >= 0, let top, let bottom, bottom >= top, bottom < height else { return }
            let pad = min(top, height - 1 - bottom)
            let inset = pad >= max(6, height / 90) && pad <= height / 4 && abs(top - (height - 1 - bottom)) <= max(4, height / 200) ? pad - pad % 2 : 0
            samples.append(Sample(time: time, inset: inset))
        }
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("frame:") {
                finish()
                time = line.range(of: "pts_time:").flatMap { Double(line[$0.upperBound...].trimmingCharacters(in: .whitespaces)) }
                top = nil
                bottom = nil
            } else if line.hasPrefix("lavfi.cropdetect.y1=") {
                top = Int(line.dropFirst("lavfi.cropdetect.y1=".count))
            } else if line.hasPrefix("lavfi.cropdetect.y2=") {
                bottom = Int(line.dropFirst("lavfi.cropdetect.y2=".count))
            }
        }
        finish()
        guard !samples.isEmpty else { return nil }
        return Self(signature: signature, samples: samples.sorted { $0.time < $1.time })
    }
}
