import Foundation
import Vision

/// Detects a sustained sequence of credit cards or rolls in the end of a local file.
/// A dark frame, a single title card, and ordinary subtitles are insufficient evidence.
enum CreditsDetection {
    private struct Sample {
        var isCardBackground = false
        var text = ""
    }

    static func start(in url: URL, duration: Double, ffmpeg: String) -> Double? {
        guard url.isFileURL, duration.isFinite, duration >= 120, !Task.isCancelled else { return nil }
        let first = max(duration * 0.80, floor(duration - 17 * 60))
        let end = duration - 2
        let step = 8.0
        var evidence: [(time: Double, text: String)] = []
        var previousScene = first

        for time in stride(from: first, through: end, by: step) {
            guard !Task.isCancelled else { return nil }
            let sample = frame(at: time, url: url, ffmpeg: ffmpeg)
            if !sample.isCardBackground {
                // A closing title sometimes leads into crew cards over a montage.
                // Require two distinct roles, never just a title or a dark cut.
                if let title = evidence.first?.time, time - title <= 24,
                   confirmsMontage(from: time, through: end, url: url, ffmpeg: ffmpeg) {
                    return refinedStart(title, after: previousScene, url: url, ffmpeg: ffmpeg)
                }
                previousScene = time
                evidence.removeAll()
                continue
            }
            evidence.removeAll { time - $0.time > 64 }
            if !sample.text.isEmpty {
                evidence.append((time, sample.text))
            }
            guard let earliest = evidence.first?.time, evidence.count >= 3,
                  Set(evidence.map(\.text)).count >= 2 else { continue }

            // Once the sequence is confirmed, seek back to the first readable card.
            // The confirmation samples can all be ahead of the viewer's playhead.
            return refinedStart(earliest, after: previousScene, url: url, ffmpeg: ffmpeg)
        }
        return nil
    }

    private static func refinedStart(_ earliest: Double, after scene: Double, url: URL, ffmpeg: String) -> Double? {
        for probe in stride(from: max(scene, earliest - 32), to: earliest, by: 1.0) {
            guard !Task.isCancelled else { return nil }
            if !frame(at: probe, url: url, ffmpeg: ffmpeg).text.isEmpty { return probe }
        }
        return earliest
    }

    private static func confirmsMontage(from start: Double, through end: Double, url: URL, ffmpeg: String) -> Bool {
        let roles = [
            ["directed by", "dirigida por", "dirigido por", "realise par", "regie", "regia di"],
            ["produced by", "producida por", "producido por", "produit par", "executive producer", "productor ejecutivo"],
            ["screenplay by", "written by", "guion de", "guion por", "scenario de", "drehbuch"],
            ["director of photography", "direccion de fotografia", "directeur de la photographie"],
            ["music by", "musica de", "original score", "musique de"],
            ["edited by", "montaje de", "casting by", "production designer"]
        ]
        var seen = Set<Int>()
        for time in stride(from: start, through: min(end, start + 40), by: 8.0) {
            guard !Task.isCancelled else { return false }
            guard let data = imageData(at: time, url: url, ffmpeg: ffmpeg, forText: true) else { continue }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.usesLanguageCorrection = false
            request.regionOfInterest = CGRect(x: 0, y: 0.20, width: 1, height: 0.70)
            do { try VNImageRequestHandler(data: data).perform([request]) } catch { continue }
            let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            guard lines.count >= 2 else { continue }
            let labels = lines.map {
                $0.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                    .split(whereSeparator: { !$0.isLetter }).joined(separator: " ")
            }
            if let role = roles.indices.first(where: { index in
                labels.contains { line in roles[index].contains { line == $0 || line.hasPrefix($0 + " ") } }
            }) {
                seen.insert(role)
                if seen.count >= 2 { return true }
            }
        }
        return false
    }

    private static func imageData(at time: Double, url: URL, ffmpeg: String, forText: Bool) -> Data? {
        let width = 960
        let height = 540
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = [
            "-nostdin", "-v", "error", "-threads", "2", "-ss", String(time), "-i", url.path,
            "-map", "0:v:0", "-an", "-sn", "-dn", "-frames:v", "1",
            "-filter_threads", "1"
        ] + (forText ? [
            "-vf", "scale=min(1920\\,iw):-2", "-pix_fmt", "gray", "-c:v", "png", "-f", "image2pipe", "pipe:1"
        ] : [
            "-vf",
            "scale=\(width):\(height):force_original_aspect_ratio=decrease,pad=\(width):\(height):(ow-iw)/2:(oh-ih)/2",
            "-pix_fmt", "gray", "-f", "rawvideo", "pipe:1"
        ])
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 && !data.isEmpty && !Task.isCancelled ? data : nil
    }

    private static func frame(at time: Double, url: URL, ffmpeg: String) -> Sample {
        let width = 960, height = 540
        guard let data = imageData(at: time, url: url, ffmpeg: ffmpeg, forText: false),
              data.count == width * height else { return Sample() }

        // Sample the interior to avoid mistaking hardcoded black bars for a flat card.
        // Allow colored cards, gradients and dim texture as well as white-on-black rolls.
        var histogram = [Int](repeating: 0, count: 256)
        var count = 0
        data.withUnsafeBytes { bytes in
            let pixels = bytes.bindMemory(to: UInt8.self)
            for y in stride(from: height / 4, to: height * 3 / 4, by: 5) {
                for x in stride(from: width / 5, to: width * 4 / 5, by: 5) {
                    histogram[Int(pixels[y * width + x])] += 1
                    count += 1
                }
            }
        }
        func luma(at fraction: Double) -> Int {
            var seen = 0
            for (value, frequency) in histogram.enumerated() {
                seen += frequency
                if seen >= Int(Double(count) * fraction) { return value }
            }
            return 255
        }
        guard luma(at: 0.90) - luma(at: 0.10) <= 36 else { return Sample() }
        let threshold = min(245, luma(at: 0.90) + 25)
        let text = textLayout(in: data, width: width, height: height, threshold: UInt8(threshold))
        return Sample(isCardBackground: true, text: text)
    }

    private struct Glyph {
        var minX: Int
        var maxX: Int
        var minY: Int
        var maxY: Int
    }

    /// Find small bright components arranged into lines. A fixed background and
    /// changing layouts across several frames distinguish cards from static text.
    private static func textLayout(in data: Data, width: Int, height: Int, threshold: UInt8) -> String {
        let left = width / 6
        let right = width * 5 / 6
        let top = height / 5
        let bottom = height * 3 / 4
        var mask = [Bool](repeating: false, count: width * height)
        data.withUnsafeBytes { bytes in
            let pixels = bytes.bindMemory(to: UInt8.self)
            for y in top..<bottom {
                for x in left..<right {
                    mask[y * width + x] = pixels[y * width + x] > threshold
                }
            }
        }
        var rows: [[Glyph]] = []
        for y in top..<bottom {
            for x in left..<right where mask[y * width + x] {
                let index = y * width + x
                var stack = [index]
                mask[index] = false
                var box = Glyph(minX: x, maxX: x, minY: y, maxY: y)
                var area = 0
                while let pixel = stack.popLast() {
                    let px = pixel % width
                    let py = pixel / width
                    box.minX = min(box.minX, px)
                    box.maxX = max(box.maxX, px)
                    box.minY = min(box.minY, py)
                    box.maxY = max(box.maxY, py)
                    area += 1
                    for neighbor in [pixel - 1, pixel + 1, pixel - width, pixel + width] where mask[neighbor] {
                        mask[neighbor] = false
                        stack.append(neighbor)
                    }
                }
                guard (5...1000).contains(area), (2...34).contains(box.maxY - box.minY),
                      (1...40).contains(box.maxX - box.minX) else { continue }
                if let row = rows.firstIndex(where: { abs($0[0].maxY - box.maxY) <= 4 }) {
                    rows[row].append(box)
                } else {
                    rows.append([box])
                }
            }
        }
        let textRows = rows.compactMap { row -> (minX: Int, maxX: Int, y: Int, count: Int)? in
            guard row.count >= 5, let minX = row.map(\.minX).min(), let maxX = row.map(\.maxX).max(),
                  (36...(width * 3 / 5)).contains(maxX - minX) else { return nil }
            return (minX, maxX, row[0].maxY, row.count)
        }
        let centered = textRows.filter {
            abs(($0.minX + $0.maxX) / 2 - width / 2) < width / 10 &&
              abs($0.y - height / 2) < height / 5
        }
        guard !centered.isEmpty || textRows.count >= 3 else { return "" }
        return textRows.map { "\($0.minX / 6),\($0.maxX / 6),\($0.y / 8),\($0.count / 2)" }.joined(separator: ";")
    }
}
