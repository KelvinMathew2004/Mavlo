import Foundation

enum AudioSyncCalibration {
    static let duration = 12

    enum GenerationError: LocalizedError {
        case unavailable, failed

        var errorDescription: String? {
            switch self {
            case .unavailable: return "FFmpeg is unavailable. Install the standalone Mavlo build to use the sync test."
            case .failed: return "Mavlo couldn’t generate the audio sync test."
            }
        }
    }

    static func generate(in cache: URL, ffmpeg: String) throws -> URL {
        let folder = cache.appendingPathComponent("AudioSyncTest", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent("Audio Sync Test.mkv")
        if let info = try? output.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
           info.isRegularFile == true, (info.fileSize ?? 0) > 4096 {
            return output
        }

        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else { throw GenerationError.unavailable }
        let partial = folder.appendingPathComponent(UUID().uuidString + ".mkv")
        defer { try? FileManager.default.removeItem(at: partial) }
        // Video and PCM use the same timestamp grid. The brief tone has short fades and a low peak.
        let video = "color=c=0x191919:s=960x540:r=24:d=\(duration),drawbox=x=(iw-200)/2:y=(ih-200)/2:w=200:h=200:color=white:t=fill:enable='gte(t,1)*lt(mod(t-1,2),0.125)'"
        let phase = "mod(t-1,2)"
        let envelope = "max(0,min(1,min(\(phase)/0.005,(0.125-\(phase))/0.005)))"
        let audio = "aevalsrc=exprs='0.08*sin(2*PI*1000*t)*gte(t,1)*\(envelope)':s=48000:d=\(duration)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", video, "-f", "lavfi", "-i", audio,
            "-c:v", "mpeg4", "-q:v", "3", "-pix_fmt", "yuv420p",
            "-c:a", "pcm_s16le", "-ac", "2", "-map_metadata", "-1", partial.path
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw GenerationError.failed }
        if FileManager.default.fileExists(atPath: output.path) {
            _ = try FileManager.default.replaceItemAt(output, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: output)
        }
        return output
    }
}
