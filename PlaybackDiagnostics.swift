import Foundation

struct PlaybackDiagnostics: Equatable {
    struct Row: Equatable {
        let label: String
        let detail: String
    }

    let rows: [Row]
    let footnote: String?

    init(castRoute: String) {
        rows = [Row(label: "Casting", detail: castRoute)]
        footnote = "Playback and output are managed by the receiving device."
    }

    init(display: [String: Any], video: [String: Any], audio: [String: Any], serverDelivery: String? = nil) {
        func text(_ fields: [String: Any], _ key: String) -> String {
            (fields[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func number(_ fields: [String: Any], _ key: String) -> Int {
            fields[key] as? Int ?? 0
        }
        func frequency(_ value: Double, unit: String) -> String {
            guard value.isFinite, value > 0 else { return "" }
            let valueText = value.formatted(.number.precision(.fractionLength(0...3)))
            return "\(valueText) \(unit)"
        }
        func join(_ values: String...) -> String {
            values.filter { !$0.isEmpty }.joined(separator: " · ")
        }

        let codec = text(video, "codec").uppercased()
        let gamma = text(video, "colorGamma").lowercased()
        let profile = number(video, "dvProfile")
        let sourceRange: String
        if profile > 0 {
            sourceRange = "Dolby Vision P\(profile)"
        } else if video["hasDVRPU"] as? Bool == true || text(video, "colorMatrix").lowercased() == "dolbyvision" {
            sourceRange = "Dolby Vision"
        } else if video["hasHDR10Plus"] as? Bool == true {
            sourceRange = "HDR10+"
        } else if gamma == "pq" {
            sourceRange = "PQ HDR"
        } else if gamma == "hlg" {
            sourceRange = "HLG"
        } else {
            sourceRange = video["isHDR"] as? Bool == true ? "HDR" : (codec.isEmpty && gamma.isEmpty ? "" : "SDR")
        }

        let width = number(video, "width")
        let height = number(video, "height")
        let dimensions = width > 0 && height > 0 ? "\(width) × \(height)" : ""
        let sourceFPS = frequency(video["fps"] as? Double ?? 0, unit: "fps")
        let decoder = text(video, "hwdecCurrent")
        let decoderNote = decoder.isEmpty ? "" : (decoder == "no" ? "Software decode" : decoder)
        let engine = text(video, "engine")
        let toneMap = text(video, "toneMapping")
        let conversion = engine.hasSuffix("HDR-to-SDR") && !toneMap.isEmpty ? toneMap : ""

        let audioType = text(audio, "sourceCodec").uppercased()
        let sourceChannels = number(audio, "sourceChannels")
        let sourceAudio = join(audioType, sourceChannels > 0 ? "\(sourceChannels) ch" : "")
        let device = text(audio, "deviceName")
        let outputFormat = text(audio, "mpvOutFormat").lowercased()
        let sampleRate = frequency(Double(number(audio, "mpvOutSampleRate")) / 1_000, unit: "kHz")
        let channels = number(audio, "mpvOutChannels")
        let spatial = text(audio, "spatialAudioMode")
        let dac = text(audio, "dacStatus")
        let passthrough = outputFormat.hasPrefix("spdif")
        let output: String
        if passthrough {
            output = join("Encoded passthrough", outputFormat, sampleRate.isEmpty ? "" : "\(sampleRate) carrier")
        } else if !spatial.isEmpty && spatial.lowercased() != "none" {
            output = spatial
        } else if !dac.isEmpty {
            output = dac
        } else if !outputFormat.isEmpty {
            output = join("PCM", channels > 0 ? "\(channels) ch" : "", sampleRate)
        } else {
            output = sourceAudio.isEmpty ? "No active audio" : "Waiting for audio output"
        }

        let refresh = frequency(display["refreshRate"] as? Double ?? 0, unit: "Hz")
        let refreshDetail = join(text(display, "name"), text(display, "class"), refresh)
        let frameDrops = "\(max(0, number(video, "droppedFrames")))"
        let candidates = [
            Row(label: "Server stream", detail: serverDelivery ?? ""),
            Row(label: "Video source", detail: join(dimensions, codec, sourceRange, sourceFPS)),
            Row(label: "Rendering", detail: join(engine, decoderNote, conversion)),
            Row(label: "Display", detail: refreshDetail),
            Row(label: "Cinema preset", detail: text(display, "cinemaPreset")),
            Row(label: "Audio source", detail: sourceAudio),
            Row(label: "Audio output", detail: join(output, device)),
            Row(label: "Dropped frames", detail: frameDrops)
        ]
        rows = candidates.filter { !$0.detail.isEmpty }
        footnote = passthrough ? "Check your receiver for the decoded format." : nil
    }

    var report: String {
        (rows.map { "\($0.label) — \($0.detail)" } + [footnote].compactMap { $0 }).joined(separator: "\n")
    }
}
