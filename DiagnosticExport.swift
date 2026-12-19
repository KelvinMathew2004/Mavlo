import Foundation

/// Export a fixed schema of playback measurements instead of raw paths, device
/// names, command lines, or log messages. Unknown values are deliberately omitted.
enum DiagnosticExport {
    private static let maxLogBytes = 128 * 1024

    private static func readJSON(_ file: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: file), data.count <= 1024 * 1024,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return object
    }

    private static func measurements(_ source: [String: Any], numbers: [String], flags: [String],
                                     choices: [String: Set<String>] = [:]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in numbers {
            if let number = source[key] as? NSNumber, number.doubleValue.isFinite,
               abs(number.doubleValue) <= 10_000_000_000 {
                result[key] = number
            }
        }
        for key in flags {
            if let value = source[key] as? Bool { result[key] = value }
        }
        for (key, allowed) in choices {
            if let value = source[key] as? String, allowed.contains(value.lowercased()) {
                result[key] = value.lowercased()
            }
        }
        return result
    }

    static func redact(_ source: [String: Any]) -> [String: Any] {
        var result = measurements(source, numbers: ["updatedAt", "time", "duration"], flags: ["paused"],
                                  choices: ["serverDelivery": ["direct play", "direct stream", "transcode",
                                                "direct play requested", "transcode requested", "downloaded copy"]])
        if let display = source["display"] as? [String: Any] {
            result["display"] = measurements(display, numbers: ["width", "height", "refreshRate", "edrHeadroom", "potentialEDR"],
                flags: ["isExternal", "isMirrored", "supportsP3"],
                choices: ["class": ["projector", "oled", "laptop", "tv", "monitor", "external", "builtin", "unknown"]])
        }
        if let video = source["video"] as? [String: Any] {
            var safe = measurements(video, numbers: ["width", "height", "fps", "dvProfile", "droppedFrames"],
                flags: ["isHDR", "activePQEDR", "activeHLGEDR", "hasDVRPU", "hasHDR10Plus"],
                choices: [
                    "codec": ["h264", "hevc", "h265", "av1", "vp8", "vp9", "mpeg2video", "mpeg4", "vc1", "prores", "dvvideo"],
                    "hwdecCurrent": ["no", "videotoolbox", "videotoolbox-copy"],
                    "colorGamma": ["pq", "hlg", "bt.1886", "bt.709", "gamma2.2", "gamma2.4", "srgb", "linear"],
                    "colorMatrix": ["bt.601", "bt.709", "bt.2020-ncl", "bt.2020-cl", "dolbyvision", "rgb"],
                    "colorPrimaries": ["bt.601-525", "bt.601-625", "bt.709", "bt.2020", "display-p3", "dci-p3"],
                    "toneMapping": ["auto", "clip", "bt.2390", "bt.2446a", "spline", "reinhard", "hable", "mobius", "linear", "gamma"],
                    "pixelFormat": ["yuv420p", "yuv420p10le", "yuv422p", "yuv444p", "nv12", "p010", "p010le", "bgra"]
                ])
            if let engine = video["engine"] as? String {
                let known = ["libmpv-gpu-next", "libmpv-Metal-PQ-EDR", "libmpv-Metal-HLG-EDR", "libmpv-Metal-HDR-to-SDR", "libmpv-Metal-SDR"]
                if known.contains(engine) { safe["engine"] = engine }
                else if engine.hasPrefix("Apple VideoToolbox") { safe["engine"] = "Apple VideoToolbox" }
            }
            result["video"] = safe
        }
        if let audio = source["audio"] as? [String: Any] {
            result["audio"] = measurements(audio,
                numbers: ["sourceChannels", "midiChannels", "midiSampleRate", "mpvOutChannels", "mpvOutSampleRate"],
                flags: ["isAirPods", "supportsBitstream", "supportsTrueHDAtmos", "supportsEAC3Atmos", "bitstreamActive", "mpvMuted"],
                choices: [
                    "sourceCodec": ["aac", "ac3", "eac3", "truehd", "dts", "flac", "alac", "opus", "mp3", "pcm_s16le", "pcm_s24le"],
                    "mpvOutFormat": ["float", "floatp", "s16", "s32", "spdif-ac3", "spdif-eac3", "spdif-truehd", "spdif-dts", "spdif-dtshd"]
                ])
        }
        if let pip = source["pip"] as? [String: Any] {
            result["pip"] = measurements(pip, numbers: ["renderWidth", "renderHeight"], flags: ["active"])
        }
        return result
    }

    private static func logSignals(_ file: URL) -> [String: Int] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [:] }
        defer { try? handle.close() }
        guard let length = try? handle.seekToEnd(),
              (try? handle.seek(toOffset: length > UInt64(maxLogBytes) ? length - UInt64(maxLogBytes) : 0)) != nil,
              let data = try? handle.read(upToCount: maxLogBytes) else { return [:] }
        let categories = [
            "decoder": ["decoder failed", "decoding error", "failed to decode"],
            "audio": ["audio output failed", "failed to initialize audio", "coreaudio error", "audio underrun"],
            "network": ["connection refused", "connection reset", "timed out", "http error", "401 unauthorized", "403 forbidden"],
            "rendering": ["failed to create renderer", "failed to initialize video", "gpu context failed"],
            "media": ["failed to open", "invalid data found", "end of file", "file not found"]
        ]
        var counts: [String: Int] = [:]
        for line in String(decoding: data, as: UTF8.self).lowercased().split(separator: "\n") {
            for (category, signals) in categories where signals.contains(where: { line.contains($0) }) {
                counts[category, default: 0] += 1
            }
        }
        return counts
    }

    static func captureFailure(cache: URL) {
        let report: [String: Any] = [
            "failedAt": Date().timeIntervalSince1970,
            "playback": redact(readJSON(cache.appendingPathComponent("live_status.json"))),
            "signals": logSignals(cache.appendingPathComponent("playback.log"))
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
            try? data.write(to: cache.appendingPathComponent("last_failure.json"), options: .atomic)
        }
    }

    static func report(cache: URL, version: String?) throws -> Data {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var report: [String: Any] = [
            "schemaVersion": 1,
            "generatedAt": ISO8601DateFormatter().string(from: .now),
            "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "playback": redact(readJSON(cache.appendingPathComponent("live_status.json"))),
            "recentSignals": logSignals(cache.appendingPathComponent("playback.log"))
        ]
        if let version, version.range(of: #"^\d+(\.\d+){0,3}$"#, options: .regularExpression) != nil {
            report["appVersion"] = version
        }
        let failure = readJSON(cache.appendingPathComponent("last_failure.json"))
        if let date = failure["failedAt"] as? NSNumber, date.doubleValue.isFinite {
            let known = ["decoder", "audio", "network", "rendering", "media"]
            let counts = (failure["signals"] as? [String: Int] ?? [:]).filter { known.contains($0.key) && (0...100_000).contains($0.value) }
            report["lastFailure"] = ["failedAt": date, "playback": redact(failure["playback"] as? [String: Any] ?? [:]), "signals": counts]
        }
        return try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    }
}
