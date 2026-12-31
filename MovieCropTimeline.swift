import Foundation

struct MovieCropTimeline: Codable, Sendable {
    struct Signature: Codable, Equatable, Sendable {
        let size: Int
        let modified: Date
    }

    struct Sample: Codable, Sendable {
        let time: Double
        let inset: VideoInsets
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
    func estimate(at position: Double) -> VideoInsets? {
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

    /// Crops corroborated by neighboring keyframes close enough to describe
    /// the current scene or the scene on the other side of a nearby cut.
    func nearbyCrops(at position: Double) -> [VideoInsets] {
        guard position.isFinite else { return [] }
        var lower = 0
        var upper = samples.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if samples[middle].time < position - 4 { lower = middle + 1 }
            else { upper = middle }
        }
        var confirmed = [VideoInsets]()
        while lower + 1 < samples.count, samples[lower].time <= position + 4 {
            let candidate = samples[lower]
            let next = samples[lower + 1]
            if next.time > candidate.time, next.time - candidate.time <= 5,
               candidate.inset == next.inset, !confirmed.contains(candidate.inset) {
                confirmed.append(candidate.inset)
            }
            lower += 1
        }
        return confirmed
    }

    static func dimensions(of source: URL) -> (width: Int, height: Int)? {
        guard let media = mediaInfo(source) else { return nil }
        return (media.width, media.height)
    }

    static func mediaInfo(_ source: URL) -> (width: Int, height: Int, duration: Double?)? {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: bundledToolPath("ffprobe"))
        probe.arguments = ["-v", "error", "-select_streams", "V:0", "-show_entries",
                           "stream=width,height:format=duration", "-of", "csv=p=0", source.path]
        let pipe = Pipe()
        probe.standardOutput = pipe
        probe.standardError = FileHandle.nullDevice
        do { try probe.run() } catch { return nil }
        let info = pipe.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        let lines = String(decoding: info, as: UTF8.self).split(whereSeparator: \.isNewline)
        let dimensions = lines.first?.split(separator: ",") ?? []
        guard probe.terminationStatus == 0, dimensions.count >= 2, let width = Int(dimensions[0]),
              let height = Int(dimensions[1]), width >= 160, height >= 120 else { return nil }
        return (width, height, lines.last.flatMap { Double($0) })
    }

    static func parse(metadata: Data, signature: Signature, source: URL) -> Self? {
        guard signature == Self.signature(for: source), let size = dimensions(of: source) else { return nil }
        let samples = boundaries(metadata).compactMap { frame -> Sample? in
            guard let x = BarDetector.measuredInset(top: frame.left, bottom: size.width - 1 - frame.right, height: size.width),
                  let y = BarDetector.measuredInset(top: frame.top, bottom: size.height - 1 - frame.bottom, height: size.height)
            else { return nil }
            return Sample(time: frame.time, inset: VideoInsets(horizontal: x, vertical: y))
        }
        guard !samples.isEmpty else { return nil }
        return Self(signature: signature, samples: samples)
    }

    struct Boundary {
        let time: Double
        let left: Int
        let top: Int
        let right: Int
        let bottom: Int
        var blackPercent: Int? = nil
    }

    static func boundaries(_ metadata: Data, timeBase: Double? = nil) -> [Boundary] {
        guard let text = String(data: metadata, encoding: .utf8) else { return [] }
        var left: Int?
        var right: Int?
        var time: Double?
        var top: Int?
        var bottom: Int?
        var blackPercent: Int?
        var samples = [Boundary]()
        func finish() {
            guard let time, time.isFinite, time >= 0, let top, let bottom, let left, let right,
                  left >= 0, top >= 0, right >= left, bottom >= top else { return }
            samples.append(Boundary(time: time, left: left, top: top, right: right, bottom: bottom, blackPercent: blackPercent))
        }
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("frame:") {
                finish()
                if let timeBase, let marker = line.range(of: "pts:") {
                    let ticks = line[marker.upperBound...].split(whereSeparator: \.isWhitespace).first.flatMap { Double($0) }
                    time = ticks.map { $0 * timeBase }
                } else {
                    time = line.range(of: "pts_time:").flatMap { Double(line[$0.upperBound...].trimmingCharacters(in: .whitespaces)) }
                }
                blackPercent = nil
                top = nil
                bottom = nil
                left = nil
                right = nil
            } else if line.hasPrefix("lavfi.blackframe.pblack=") {
                blackPercent = Int(line.dropFirst("lavfi.blackframe.pblack=".count))
            } else if line.hasPrefix("lavfi.cropdetect.x1=") {
                left = Int(line.dropFirst("lavfi.cropdetect.x1=".count))
            } else if line.hasPrefix("lavfi.cropdetect.x2=") {
                right = Int(line.dropFirst("lavfi.cropdetect.x2=".count))
            } else if line.hasPrefix("lavfi.cropdetect.y1=") {
                top = Int(line.dropFirst("lavfi.cropdetect.y1=".count))
            } else if line.hasPrefix("lavfi.cropdetect.y2=") {
                bottom = Int(line.dropFirst("lavfi.cropdetect.y2=".count))
            }
        }
        finish()
        return samples.sorted { $0.time < $1.time }
    }
}
