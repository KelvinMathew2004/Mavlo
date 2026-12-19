import Foundation

enum MediaExportFormat: String, CaseIterable, Identifiable {
    case matroska, audio
    var id: Self { self }
    var title: String {
        switch self {
        case .matroska: return "MKV · Preserve video, audio and subtitle tracks"
        case .audio: return "M4A · Extract the first audio track"
        }
    }
    var fileExtension: String { self == .matroska ? "mkv" : "m4a" }
    var arguments: [String] {
        switch self {
        case .matroska:
            return ["-map", "0:v?", "-map", "0:a?", "-map", "0:s?", "-c", "copy", "-f", "matroska"]
        case .audio:
            return ["-map", "0:a:0", "-vn", "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", "-f", "ipod"]
        }
    }
}

enum MediaExport {
    enum Failure: LocalizedError {
        case unavailable, sameFile, unsupported
        var errorDescription: String? {
            switch self {
            case .unavailable: return "The source file or media exporter is unavailable."
            case .sameFile: return "Choose a different filename for the export."
            case .unsupported: return "The exporter couldn’t write this format with the available tracks."
            }
        }
    }

    @MainActor
    static func run(source: URL, destination: URL, format: MediaExportFormat, executable: String) async throws {
        let files = FileManager.default
        guard source.isFileURL, destination.isFileURL, files.isReadableFile(atPath: source.path),
              (try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              files.isExecutableFile(atPath: executable) else { throw Failure.unavailable }
        guard source.standardizedFileURL.resolvingSymlinksInPath() != destination.standardizedFileURL.resolvingSymlinksInPath()
        else { throw Failure.sameFile }
        try Task.checkCancellation()

        let folder = destination.deletingLastPathComponent()
            .appendingPathComponent(".mavlo-export-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent("media." + format.fileExtension)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.qualityOfService = .utility
        process.arguments = ["-nostdin", "-v", "error", "-xerror", "-i", source.path]
            + format.arguments + [temporary.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let status = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { child in
                    continuation.resume(returning: child.terminationStatus)
                }
                do {
                    try Task.checkCancellation()
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { @MainActor in
                if process.isRunning { process.terminate() }
            }
        }
        try Task.checkCancellation()
        guard status == 0, (try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
            throw Failure.unsupported
        }
        // POSIX rename is atomic within the chosen folder. If the exporter
        // fails or is cancelled, an existing destination stays untouched.
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
