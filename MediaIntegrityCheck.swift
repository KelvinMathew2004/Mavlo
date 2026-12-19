import Foundation

enum MediaIntegrityCheck {
    enum Outcome: Equatable {
        case passed
        case failed
        case cancelled
        case unavailable
    }

    /// Decode every embedded video and audio stream without creating an output file.
    @MainActor
    static func run(url: URL, ffmpeg: String, duration: Double?,
                    report: @escaping (Double?) -> Void) async -> Outcome {
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: ffmpeg) else { return .unavailable }
        if Task.isCancelled { return .cancelled }

        let progressFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("mavlo-integrity-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: progressFile.path, contents: nil) else { return .unavailable }
        defer { try? FileManager.default.removeItem(at: progressFile) }
        guard let output = try? FileHandle(forWritingTo: progressFile),
              let input = try? FileHandle(forReadingFrom: progressFile) else { return .unavailable }
        defer { try? output.close(); try? input.close() }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: ffmpeg)
        task.qualityOfService = .utility
        task.arguments = [
            "-nostdin", "-v", "error", "-xerror", "-err_detect", "explode", "-threads", "2",
            "-i", url.path, "-map", "0:v?", "-map", "0:a?", "-sn", "-dn",
            "-progress", "pipe:1", "-stats_period", "1", "-f", "null", "-"
        ]
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return .unavailable }
        defer { if task.isRunning { task.terminate() } }

        var tail = ""
        while task.isRunning {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return .cancelled }
            if let chunk = try? input.read(upToCount: 32_768), !chunk.isEmpty {
                tail += String(decoding: chunk, as: UTF8.self)
                let parts = tail.components(separatedBy: "\n")
                tail = String(parts.last?.suffix(512) ?? "")
                if let duration, duration.isFinite, duration > 0,
                   let value = parts.dropLast().last(where: { $0.hasPrefix("out_time_us=") }),
                   let micros = Double(value.dropFirst("out_time_us=".count)), micros.isFinite {
                    report(min(1, max(0, micros / (duration * 1_000_000))))
                }
            }
        }
        if Task.isCancelled { return .cancelled }
        return task.terminationStatus == 0 ? .passed : .failed
    }
}
