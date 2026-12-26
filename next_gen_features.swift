import AppKit
import AVFoundation
import CoreMedia
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreServices
import Foundation
import IOKit.ps
import LocalAuthentication
import Network
import Security
import FoundationModels
import GameController
import Speech
import SwiftUI
import Translation

// MARK: - 1. Rich SwiftUI Subtitle Parser (Bold, Italic, Underline, Hex Color, ASS & Ruby Furigana)

enum RichSubtitleParser {
    private static func colorFromHex(_ raw: String) -> Color? {
        let hex = raw.trimmingCharacters(in: CharacterSet(charactersIn: "#&Hh "))
        guard hex.count == 6, let val = UInt32(hex, radix: 16) else { return nil }
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    private static func colorFromASSBGR(_ raw: String) -> Color? {
        let hex = raw.trimmingCharacters(in: CharacterSet(charactersIn: "&Hh "))
        guard hex.count == 6, let val = UInt32(hex, radix: 16) else { return nil }
        let b = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let r = Double(val & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    private static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    static func parse(plain: String, rawAss: String, baseSize: CGFloat, baseColor: Color, defaultItalic: Bool, fontDesign: Font.Design = .default) -> AttributedString {
        var source = rawAss.isEmpty ? plain : rawAss
        source = source
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
            .replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)<ruby>(.*?)<rt>(.*?)</rt></ruby>"#, with: "$1($2)", options: .regularExpression)

        var bold = false
        var italic = defaultItalic
        var underline = false
        var colorStack: [Color] = []
        var result = AttributedString()
        var buffer = ""

        func flush() {
            guard !buffer.isEmpty else { return }
            var seg = AttributedString(decodeEntities(buffer))
            let weight: Font.Weight = bold ? .bold : .semibold
            var font = Font.system(size: baseSize, weight: weight, design: fontDesign)
            if italic { font = font.italic() }
            seg.font = font
            seg.foregroundColor = colorStack.last ?? baseColor
            if underline { seg.underlineStyle = .single }
            result.append(seg)
            buffer.removeAll(keepingCapacity: true)
        }

        let chars = Array(source)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "{", let close = chars[(i + 1)...].firstIndex(of: "}") {
                flush()
                let tag = String(chars[(i + 1)..<close])
                if tag.contains("\\b1") || tag.contains("\\b700") || tag.contains("\\b800") { bold = true }
                if tag.contains("\\b0") { bold = false }
                if tag.contains("\\i1") { italic = true }
                if tag.contains("\\i0") { italic = false }
                if tag.contains("\\u1") { underline = true }
                if tag.contains("\\u0") { underline = false }
                if tag.contains("\\r") {
                    bold = false; italic = defaultItalic; underline = false; colorStack.removeAll()
                }
                if let m = tag.firstMatch(of: /\\(?:1c|c)&H([0-9A-Fa-f]{6})&?/),
                   let c = colorFromASSBGR(String(m.1)) {
                    colorStack.append(c)
                }
                i = close + 1
                continue
            }
            if ch == "<", let close = chars[(i + 1)...].firstIndex(of: ">") {
                let rawTag = String(chars[(i + 1)..<close]).trimmingCharacters(in: .whitespaces)
                let lower = rawTag.lowercased()
                if lower == "b" { flush(); bold = true; i = close + 1; continue }
                if lower == "/b" { flush(); bold = false; i = close + 1; continue }
                if lower == "i" { flush(); italic = true; i = close + 1; continue }
                if lower == "/i" { flush(); italic = false; i = close + 1; continue }
                if lower == "u" { flush(); underline = true; i = close + 1; continue }
                if lower == "/u" { flush(); underline = false; i = close + 1; continue }
                if lower == "/font" {
                    flush()
                    if !colorStack.isEmpty { colorStack.removeLast() }
                    i = close + 1
                    continue
                }
                if lower.hasPrefix("font") {
                    flush()
                    if let m = rawTag.firstMatch(of: /(?i)color\s*=\s*["']?(#[0-9A-Fa-f]{6})["']?/),
                       let c = colorFromHex(String(m.1)) {
                        colorStack.append(c)
                    }
                    i = close + 1
                    continue
                }
            }
            buffer.append(ch)
            i += 1
        }
        flush()

        if result.characters.isEmpty {
            var fallback = AttributedString(plain)
            var font = Font.system(size: baseSize, weight: .semibold, design: fontDesign)
            if defaultItalic { font = font.italic() }
            fallback.font = font
            fallback.foregroundColor = baseColor
            return fallback
        }
        return result
    }
}

// MARK: - 2. Subtitle Cue Reader / Writer (SRT / ASS / VTT)

struct SubtitleCueItem: Sendable {
    var start: Double
    var end: Double
    var text: String
}

enum SubtitleCueIO {
    static func formatSRTTime(_ sec: Double) -> String {
        let clamped = max(0, sec)
        let totalMs = Int((clamped * 1000.0).rounded())
        let ms = totalMs % 1000
        let totalSec = totalMs / 1000
        let s = totalSec % 60
        let m = (totalSec / 60) % 60
        let h = totalSec / 3600
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    static func writeSRT(_ cues: [SubtitleCueItem], to url: URL) throws {
        var out = ""
        out.reserveCapacity(cues.count * 64)
        for (idx, cue) in cues.enumerated() {
            let clean = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, cue.end > cue.start else { continue }
            out += "\(idx + 1)\n\(formatSRTTime(cue.start)) --> \(formatSRTTime(cue.end))\n\(clean)\n\n"
        }
        try out.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":")
        if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) {
            return h * 3600 + m * 60 + s
        }
        if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
            return m * 60 + s
        }
        return nil
    }

    static func loadCues(mediaPath: String, subPath: String?, subFFIndex: Int?) async -> [SubtitleCueItem] {
        await Task.detached(priority: .userInitiated) {
            var tempURL: URL?
            let fileURL: URL
            if let subPath, FileManager.default.fileExists(atPath: subPath) {
                let ext = URL(fileURLWithPath: subPath).pathExtension.lowercased()
                if ext == "srt" || ext == "vtt" {
                    fileURL = URL(fileURLWithPath: subPath)
                } else {
                    let dst = FileManager.default.temporaryDirectory.appendingPathComponent("mavlo-cues-\(UUID().uuidString).srt")
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
                    proc.arguments = ["-nostdin", "-v", "error", "-y", "-i", subPath, "-c:s", "srt", dst.path]
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    do { try proc.run(); proc.waitUntilExit() } catch { return [] }
                    guard proc.terminationStatus == 0 else { return [] }
                    tempURL = dst
                    fileURL = dst
                }
            } else if let idx = subFFIndex, FileManager.default.fileExists(atPath: mediaPath) {
                let dst = FileManager.default.temporaryDirectory.appendingPathComponent("mavlo-cues-\(UUID().uuidString).srt")
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
                proc.arguments = ["-nostdin", "-v", "error", "-y", "-i", mediaPath, "-map", "0:\(idx)", "-c:s", "srt", dst.path]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do { try proc.run(); proc.waitUntilExit() } catch { return [] }
                guard proc.terminationStatus == 0 else { return [] }
                tempURL = dst
                fileURL = dst
            } else {
                return []
            }
            defer { if let tempURL { try? FileManager.default.removeItem(at: tempURL) } }

            guard let data = try? Data(contentsOf: fileURL) else { return [] }
            let raw = (String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self))
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")

            var cues = [SubtitleCueItem]()
            for block in raw.components(separatedBy: "\n\n") {
                let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
                let timeParts = lines[arrowIdx].components(separatedBy: "-->")
                guard timeParts.count == 2,
                      let start = parseTimestamp(timeParts[0]),
                      let end = parseTimestamp(timeParts[1].split(separator: " ").first.map(String.init) ?? timeParts[1]),
                      end > start else { continue }
                let text = lines[(arrowIdx + 1)...].joined(separator: "\n")
                    .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"\{[^}]+\}"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    cues.append(SubtitleCueItem(start: start, end: end, text: text))
                }
            }
            return cues
        }.value
    }
}

// MARK: - 3. Offline On-Device AI Subtitle Generator (Apple SpeechAnalyzer / SpeechTranscriber)

actor OnDeviceSubtitleGenerator {
    static let shared = OnDeviceSubtitleGenerator()

    func generate(mediaPath: String,
                  filmKey: String,
                  audioFFIndex: Int?,
                  sourceChannels: Int,
                  localeIdentifier: String,
                  onStatus: @escaping @Sendable (String) -> Void) async -> URL? {
        guard #available(macOS 26.0, *) else {
            onStatus("AI subtitles require macOS 26 or newer")
            return nil
        }
        guard SpeechTranscriber.isAvailable else {
            onStatus("On-device SpeechTranscriber unavailable on this Mac")
            return nil
        }

        let requestedLocale = Locale(identifier: localeIdentifier.isEmpty ? "en-US" : localeIdentifier)
        var resolved = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale)
        if resolved == nil {
            resolved = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
        }
        guard let resolvedLocale = resolved else {
            onStatus("Speech model not supported for selected language")
            return nil
        }

        let safeLocale = resolvedLocale.identifier.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let destSRT = cache.appendingPathComponent("ai-sub-\(filmKey)-\(safeLocale).srt")
        if FileManager.default.fileExists(atPath: destSRT.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: destSRT.path),
           ((attrs[.size] as? NSNumber)?.intValue ?? 0) > 64 {
            onStatus("Loaded cached AI subtitles")
            return destSRT
        }

        onStatus("Extracting dialogue track…")
        let tempWAV = FileManager.default.temporaryDirectory.appendingPathComponent("mavlo-ai-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempWAV) }

        let extractedOK = await Task.detached(priority: .userInitiated) { () -> Bool in
            let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"
            let af = sourceChannels >= 6
                ? "pan=mono|c0=0.72*FC+0.14*FL+0.14*FR,highpass=f=120"
                : "highpass=f=120"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            proc.qualityOfService = .userInitiated
            proc.arguments = [
                "-nostdin", "-v", "error", "-y", "-drc_scale", "0",
                "-i", mediaPath, "-map", map, "-vn", "-sn", "-dn",
                "-af", af, "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", tempWAV.path
            ]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do { try proc.run(); proc.waitUntilExit() } catch { return false }
            return proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: tempWAV.path)
        }.value

        guard extractedOK, !Task.isCancelled else {
            onStatus("Could not extract audio for transcription")
            return nil
        }

        var reserved = false
        do {
            reserved = try await AssetInventory.reserve(locale: resolvedLocale)
        } catch {}
        defer {
            if reserved {
                Task { await AssetInventory.release(reservedLocale: resolvedLocale) }
            }
        }

        do {
            let transcriber = SpeechTranscriber(
                locale: resolvedLocale,
                transcriptionOptions: [],
                reportingOptions: [],
                attributeOptions: [.audioTimeRange]
            )
            if let installReq = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                onStatus("Downloading Apple Speech model…")
                try await installReq.downloadAndInstall()
            }
            guard !Task.isCancelled else { return nil }

            onStatus("Transcribing on Apple Neural Engine…")
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let audioFile = try AVAudioFile(forReading: tempWAV)

            let collector = Task<[SubtitleCueItem], Error> {
                var cues = [SubtitleCueItem]()
                for try await result in transcriber.results where result.isFinal {
                    let fullText = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !fullText.isEmpty else { continue }
                    let startSec = result.range.start.seconds
                    let endSec = CMTimeRangeGetEnd(result.range).seconds
                    guard startSec.isFinite, endSec.isFinite, endSec > startSec else { continue }

                    let words = fullText.split(whereSeparator: \.isWhitespace).map(String.init)
                    if words.count <= 14 {
                        cues.append(SubtitleCueItem(start: startSec, end: endSec, text: Self.wrapTwoLines(fullText)))
                    } else {
                        let chunkSize = 11
                        let totalChars = max(1, fullText.count)
                        var cursor = 0
                        var tCursor = startSec
                        while cursor < words.count {
                            let endIdx = min(words.count, cursor + chunkSize)
                            let slice = words[cursor..<endIdx].joined(separator: " ")
                            let frac = Double(slice.count) / Double(totalChars)
                            let nextT = endIdx == words.count ? endSec : min(endSec, tCursor + max(0.8, (endSec - startSec) * frac))
                            cues.append(SubtitleCueItem(start: tCursor, end: max(tCursor + 0.4, nextT), text: Self.wrapTwoLines(slice)))
                            tCursor = nextT
                            cursor = endIdx
                        }
                    }
                }
                return cues
            }

            if let lastTime = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalize(through: lastTime)
            } else {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            }

            let cues = try await collector.value
            guard !cues.isEmpty else {
                onStatus("No speech detected in audio track")
                return nil
            }
            try SubtitleCueIO.writeSRT(cues, to: destSRT)
            onStatus("Generated \(cues.count) AI subtitle cues")
            return destSRT
        } catch {
            onStatus("AI transcription failed: \(error.localizedDescription)")
            return nil
        }
    }

    private static func wrapTwoLines(_ text: String) -> String {
        guard text.count > 44 else { return text }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 4 else { return text }
        let mid = text.count / 2
        var line1 = [String]()
        var len = 0
        var splitAt = words.count / 2
        for (idx, w) in words.enumerated() {
            len += w.count + 1
            line1.append(w)
            if len >= mid {
                splitAt = idx + 1
                break
            }
        }
        guard splitAt > 0, splitAt < words.count else { return text }
        return words[..<splitAt].joined(separator: " ") + "\n" + words[splitAt...].joined(separator: " ")
    }
}

// MARK: - 4. Spoiler-Free "Catch Me Up" & AI Chapter Naming (Apple FoundationModels)

actor OnDeviceCinemaAI {
    static let shared = OnDeviceCinemaAI()

    private static func sanitizeTranscriptForSummary(_ text: String) -> String {
        let pattern = #"(?i)\b(fuck\w*|shit\w*|bitch\w*|asshole\w*|bastard\w*|motherfuck\w*|cunt\w*|dick\w*|kill\w*|murder\w*|shoot\w*|shot|gun\w*|bomb\w*|drug\w*|cocaine|heroin|suicide|rape\w*|whore\w*|slut\w*)\b"#
        return text
            .replacingOccurrences(of: pattern, with: "[redacted]", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func catchMeUp(title: String,
                   mediaPath: String,
                   subPath: String?,
                   subFFIndex: Int?,
                   upToSeconds: Double) async -> String {
        guard #available(macOS 26.0, *) else {
            return "Catch Me Up requires macOS 26 or newer."
        }
        guard SystemLanguageModel.default.isAvailable else {
            return "Apple Intelligence is not enabled on this Mac."
        }
        let cues = await SubtitleCueIO.loadCues(mediaPath: mediaPath, subPath: subPath, subFFIndex: subFFIndex)
        let prior = cues.filter { $0.end <= upToSeconds + 1.0 }
        guard prior.count >= 6 else {
            return "Not enough earlier subtitle dialogue yet to build a recap."
        }

        let joinedAll = Self.sanitizeTranscriptForSummary(prior.map(\.text).joined(separator: " "))
        let excerpt: String
        if joinedAll.count <= 5800 {
            excerpt = joinedAll
        } else {
            let early = String(joinedAll.prefix(1800))
            let recent = String(joinedAll.suffix(3600))
            excerpt = early + "\n[...]\n" + recent
        }

        let instructions = "You are a family-friendly film critic writing neutral, spoiler-free plot recaps from fictional movie subtitles. Summarize only story beats, character goals, and relationships strictly from the provided lines in 3 short sentences, one per line, with no markdown bullets."

        func runPrompt(_ body: String) async throws -> String {
            let session = LanguageModelSession(instructions: instructions)
            let prompt = "Fictional film title: \(title)\nDialogue excerpt watched so far:\n\(body)\n\nWrite 3 short, neutral, spoiler-free plot summary sentences (one per line)."
            let response = try await session.respond(to: prompt)
            return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        do {
            return try await runPrompt(excerpt)
        } catch {
            // Automatic fallback retry with a shorter, high-level sanitized slice if guardrails fired on gritty dialogue
            let calmLines = prior
                .map(\.text)
                .filter { line in
                    let l = line.lowercased()
                    return !l.contains("fuck") && !l.contains("shit") && !l.contains("kill") && !l.contains("gun") && !l.contains("rob") && !l.contains("dead")
                }
            let retryExcerpt = String(Self.sanitizeTranscriptForSummary(calmLines.suffix(45).joined(separator: " ")).prefix(2200))
            if retryExcerpt.count >= 80, let second = try? await runPrompt(retryExcerpt), !second.isEmpty {
                return second
            }
            return "Apple Intelligence paused this recap due to mature themes in the scene dialogue. Try again after a quieter dialogue scene."
        }
    }

    func nameGenericChapters(chapters: [ChapterMark],
                             mediaPath: String,
                             subPath: String?,
                             subFFIndex: Int?) async -> [ChapterMark]? {
        guard #available(macOS 26.0, *),
              SystemLanguageModel.default.isAvailable,
              !chapters.isEmpty else { return nil }
        let cues = await SubtitleCueIO.loadCues(mediaPath: mediaPath, subPath: subPath, subFFIndex: subFFIndex)
        guard cues.count >= 10 else { return nil }

        var snippets = [String]()
        for (idx, ch) in chapters.prefix(24).enumerated() {
            let nextT = idx + 1 < chapters.count ? chapters[idx + 1].time : (ch.time + 300)
            let windowEnd = min(nextT, ch.time + 180)
            let sample = cues
                .filter { $0.start >= ch.time && $0.start <= windowEnd }
                .prefix(12)
                .map(\.text)
                .joined(separator: " ")
            let trimmed = String(sample.prefix(220))
            snippets.append("\(idx + 1): \(trimmed.isEmpty ? "(quiet scene)" : trimmed)")
        }

        do {
            let session = LanguageModelSession(
                instructions: "You name movie chapters from brief dialogue snippets. Output strictly one line per chapter formatted as `N: Short 2-4 Word Title` with no extra commentary."
            )
            let prompt = "Generate short spoiler-free chapter titles:\n" + snippets.joined(separator: "\n")
            let response = try await session.respond(to: prompt)
            var titleByIndex = [Int: String]()
            for rawLine in response.content.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                let parts = line.split(separator: ":", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                if parts.count == 2,
                   let num = Int(parts[0].filter(\.isNumber)),
                   !parts[1].isEmpty {
                    titleByIndex[num - 1] = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'*"))
                }
            }
            guard !titleByIndex.isEmpty else { return nil }
            return chapters.enumerated().map { idx, mark in
                if let better = titleByIndex[idx], !better.isEmpty {
                    return ChapterMark(id: mark.id, title: better, time: mark.time)
                }
                return mark
            }
        } catch {
            return nil
        }
    }
}

// MARK: - 5. Local Sidecar Metadata (.nfo) & Local Artwork Discovery

enum LocalSidecarLoader {
    private final class NFOParserDelegate: NSObject, XMLParserDelegate {
        var title: String?
        var overview: String?
        var year: String?
        var rating: Double?
        var director: String?
        var collection: String?
        var genres = [String]()
        var cast = [String]()

        private var elementStack = [String]()
        private var currentText = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            elementStack.append(elementName.lowercased())
            currentText = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            currentText += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = elementName.lowercased()
            let parent = elementStack.count >= 2 ? elementStack[elementStack.count - 2] : ""
            if !trimmed.isEmpty {
                switch name {
                case "title":
                    if parent == "movie" || parent == "tvshow" || parent == "episodedetails" || parent.isEmpty {
                        if title == nil { title = trimmed }
                    }
                case "plot", "outline":
                    if overview == nil || name == "plot" { overview = trimmed }
                case "year", "premiered":
                    if year == nil { year = String(trimmed.prefix(4)) }
                case "rating", "value":
                    if rating == nil, let v = Double(trimmed), v > 0, v <= 10 { rating = v }
                case "director":
                    if director == nil { director = trimmed }
                case "genre":
                    if !genres.contains(trimmed) { genres.append(trimmed) }
                case "name":
                    if parent == "actor" && cast.count < 6 { cast.append(trimmed) }
                    else if parent == "set" && collection == nil { collection = trimmed }
                case "set":
                    if collection == nil && !trimmed.contains("\n") { collection = trimmed }
                default:
                    break
                }
            }
            if !elementStack.isEmpty { elementStack.removeLast() }
            currentText = ""
        }
    }

    private static func findFile(in dir: URL, names: [String]) -> URL? {
        let fm = FileManager.default
        for name in names {
            let u = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    static func load(for film: Film) -> Match? {
        guard film.url.isFileURL else { return nil }
        let baseURL = film.bdmvRoot ?? film.url
        let dir = film.bdmvRoot != nil ? baseURL : baseURL.deletingLastPathComponent()
        let stem = baseURL.deletingPathExtension().lastPathComponent

        let poster = findFile(in: dir, names: ["\(stem)-poster.jpg", "\(stem)-poster.png", "poster.jpg", "poster.png", "folder.jpg", "cover.jpg"])
        let backdrop = findFile(in: dir, names: ["\(stem)-fanart.jpg", "\(stem)-backdrop.jpg", "fanart.jpg", "backdrop.jpg", "fanart.png"])
        let logo = findFile(in: dir, names: ["\(stem)-clearlogo.png", "clearlogo.png", "logo.png"])
        let nfo = findFile(in: dir, names: ["\(stem).nfo", "movie.nfo", "tvshow.nfo"])

        guard poster != nil || backdrop != nil || logo != nil || nfo != nil else { return nil }

        let parsed = NFOParserDelegate()
        if let nfo, let data = try? Data(contentsOf: nfo) {
            let xml = XMLParser(data: data)
            xml.delegate = parsed
            xml.parse()
        }

        let syntheticID = -abs(film.key.hashValue)
        var match = Match(id: syntheticID)
        match.title = parsed.title ?? film.title
        match.overview = parsed.overview
        match.vote_average = parsed.rating
        match.release_date = parsed.year
        match.genres = parsed.genres.isEmpty ? nil : parsed.genres
        match.director = parsed.director
        match.cast = parsed.cast.isEmpty ? nil : parsed.cast
        match.collection_name = parsed.collection
        match.poster_path = poster?.absoluteString
        match.backdrop_path = backdrop?.absoluteString
        match.logo_path = logo?.absoluteString
        return match
    }
}

// MARK: - 6. Live FSEvents Folder Watcher

final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.mavlo.fsevents", qos: .utility)
    private var debounceWork: DispatchWorkItem?
    private var settleWork: DispatchWorkItem?
    private var onChange: (() -> Void)?
    private var watchedPaths: [String] = []

    func watch(paths: [String], onChange: @escaping () -> Void) {
        let fm = FileManager.default
        var dirs = Set<String>()
        for raw in paths {
            var isDir: ObjCBool = false
            let std = URL(fileURLWithPath: raw).standardizedFileURL.resolvingSymlinksInPath().path
            guard fm.fileExists(atPath: std, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                dirs.insert(std)
            } else {
                dirs.insert(URL(fileURLWithPath: std).deletingLastPathComponent().path)
            }
        }
        let sorted = dirs.sorted()
        guard sorted != watchedPaths || stream == nil else {
            self.onChange = onChange
            return
        }
        stop()
        self.onChange = onChange
        self.watchedPaths = sorted
        guard !sorted.isEmpty else { return }

        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            watcher.scheduleDebounce()
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagNoDefer
        )
        guard let ref = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &ctx,
            sorted as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.8,
            flags
        ) else { return }

        FSEventStreamSetDispatchQueue(ref, queue)
        FSEventStreamStart(ref)
        stream = ref
    }

    private func scheduleDebounce() {
        debounceWork?.cancel()
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async { self?.onChange?() }
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + 1.0, execute: work)

        // Secondary settle scan catches large Finder copies that finish a few seconds after file creation.
        let followUp = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async { self?.onChange?() }
        }
        settleWork = followUp
        queue.asyncAfter(deadline: .now() + 4.0, execute: followUp)
    }

    func stop() {
        debounceWork?.cancel()
        debounceWork = nil
        settleWork?.cancel()
        settleWork = nil
        if let ref = stream {
            FSEventStreamStop(ref)
            FSEventStreamInvalidate(ref)
            FSEventStreamRelease(ref)
            stream = nil
        }
        watchedPaths = []
    }

    deinit {
        stop()
    }
}

// MARK: - 7. Zero-Battery Static Liquid-Fill Dock Icon

@MainActor
enum DockLiquidIcon {
    private static var lastPercent = -1
    private static var lastDarkAppearance: Bool?
    private static var lastUpdate = Date.distantPast
    private static var displayedFraction: Double = 1.0
    private static var animTask: Task<Void, Never>?
    private static var cachedBasePixels: [UInt8]?
    private static var cachedMinY = 0
    private static var cachedMaxY = 255
    private static var cachedIsDarkIcon = true
    private static let dim = 256

    static func update(percent: Double) {
        let clamped = max(0, min(100, Int(percent.rounded())))
        let targetFrac = Double(clamped) / 100.0
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let now = Date()

        // First update of a playback session: smoothly drain liquid from 100% down to current watch %
        if lastPercent < 0 {
            lastPercent = clamped
            lastDarkAppearance = isDark
            lastUpdate = now
            animate(from: displayedFraction, to: targetFrac, steps: 10, stepMs: 48, isDark: isDark, clearOnEnd: clamped >= 100)
            return
        }

        guard clamped != lastPercent || isDark != lastDarkAppearance else { return }
        guard isDark != lastDarkAppearance || now.timeIntervalSince(lastUpdate) >= 5.0 || clamped == 100 else {
            return
        }
        animTask?.cancel()
        animTask = nil
        lastPercent = clamped
        lastDarkAppearance = isDark
        lastUpdate = now
        displayedFraction = targetFrac
        if clamped >= 100 {
            NSApp.applicationIconImage = nil
            return
        }
        NSApp.applicationIconImage = renderFromBundleIcon(fraction: targetFrac, isDark: isDark)
    }

    static func clear() {
        guard lastPercent != -1 || animTask != nil else { return }
        let startFrac = displayedFraction
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        lastPercent = -1
        lastDarkAppearance = nil
        lastUpdate = .distantPast
        if startFrac < 0.98 {
            animate(from: startFrac, to: 1.0, steps: 8, stepMs: 38, isDark: isDark, clearOnEnd: true)
        } else {
            animTask?.cancel()
            animTask = nil
            displayedFraction = 1.0
            NSApp.applicationIconImage = nil
        }
    }

    private static func animate(from start: Double, to end: Double, steps: Int, stepMs: Int, isDark: Bool, clearOnEnd: Bool) {
        animTask?.cancel()
        animTask = Task { @MainActor in
            for step in 1...steps {
                if Task.isCancelled { return }
                let t = Double(step) / Double(steps)
                let eased = 1.0 - pow(1.0 - t, 2.2)
                let frac = start + (end - start) * eased
                displayedFraction = frac
                if let img = renderFromBundleIcon(fraction: frac, isDark: isDark) {
                    NSApp.applicationIconImage = img
                }
                if step < steps {
                    try? await Task.sleep(for: .milliseconds(stepMs))
                }
            }
            if !Task.isCancelled {
                displayedFraction = end
                if clearOnEnd { NSApp.applicationIconImage = nil }
                animTask = nil
            }
        }
    }

    private static func loadBaseBitmapIfNeeded(isDark: Bool) -> [UInt8]? {
        if let cached = cachedBasePixels, cachedIsDarkIcon == isDark {
            return cached
        }
        let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        icon.size = NSSize(width: dim, height: dim)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: dim,
            pixelsHigh: dim,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: dim * 4,
            bitsPerPixel: 32
        ) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            icon.draw(in: NSRect(x: 0, y: 0, width: dim, height: dim), from: .zero, operation: .copy, fraction: 1.0)
        }
        NSGraphicsContext.restoreGraphicsState()

        guard let ptr = rep.bitmapData else { return nil }
        let pixels = Array(UnsafeBufferPointer(start: ptr, count: dim * dim * 4))

        var minY = dim
        var maxY = 0
        for y in 0..<dim {
            let row = y * dim * 4
            for x in 0..<dim {
                let i = row + x * 4
                guard pixels[i + 3] > 30 else { continue }
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                if chroma > 40 && r > b + 35 {
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxY > minY + 20 else { return nil }
        cachedBasePixels = pixels
        cachedMinY = minY
        cachedMaxY = maxY
        cachedIsDarkIcon = isDark
        return pixels
    }

    private static func renderFromBundleIcon(fraction: Double, isDark: Bool) -> NSImage? {
        guard var pixels = loadBaseBitmapIfNeeded(isDark: isDark) else { return nil }
        let span = Double(cachedMaxY - cachedMinY)
        let fillTopY = Double(cachedMaxY) - span * max(0.0, min(1.0, fraction))

        for y in cachedMinY...cachedMaxY {
            let row = y * dim * 4
            let dy = fillTopY - Double(y)
            guard dy > -1.5 else { continue }
            let emptyWeight = min(1.0, max(0.0, (dy + 1.5) / 3.0))
            for x in 0..<dim {
                let i = row + x * 4
                guard pixels[i + 3] > 12 else { continue }
                let r = Double(pixels[i]), g = Double(pixels[i + 1]), b = Double(pixels[i + 2])
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                let orangeStrength = min(1.0, max(0.0, (chroma - 14.0) / 36.0)) * (r > b + 10 ? 1.0 : 0.0)
                let blend = orangeStrength * emptyWeight
                guard blend > 0.01 else { continue }

                let luma = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0
                let targetGray: Double = isDark ? (30.0 + luma * 32.0) : (216.0 + luma * 20.0)
                pixels[i]     = UInt8(max(0, min(255, (r * (1.0 - blend) + targetGray * blend).rounded())))
                pixels[i + 1] = UInt8(max(0, min(255, (g * (1.0 - blend) + targetGray * blend).rounded())))
                pixels[i + 2] = UInt8(max(0, min(255, (b * (1.0 - blend) + targetGray * blend).rounded())))
            }
        }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: dim,
            pixelsHigh: dim,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: dim * 4,
            bitsPerPixel: 32
        ), let dst = rep.bitmapData else { return nil }
        pixels.withUnsafeBufferPointer { src in
            dst.update(from: src.baseAddress!, count: pixels.count)
        }
        let img = NSImage(size: NSSize(width: dim, height: dim))
        img.addRepresentation(rep)
        return img
    }
}

// MARK: - 8. Automatic ColorSync / ICC Display Gamut Extraction

enum DisplayGamutProbe {
    enum DetectedGamut: String, Sendable {
        case bt709 = "bt.709"
        case dciP3 = "dci-p3"
        case displayP3 = "display-p3"
        case bt2020 = "bt.2020"
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readS15Fixed16(_ data: Data, at offset: Int) -> Double {
        Double(Int32(bitPattern: readBE32(data, at: offset))) / 65536.0
    }

    private static func parseXYZTag(_ data: Data, tagOffset: Int) -> (x: Double, y: Double)? {
        guard tagOffset >= 0, tagOffset + 20 <= data.count else { return nil }
        guard String(data: data[tagOffset..<(tagOffset + 4)], encoding: .ascii) == "XYZ " else { return nil }
        let X = readS15Fixed16(data, at: tagOffset + 8)
        let Y = readS15Fixed16(data, at: tagOffset + 12)
        let Z = readS15Fixed16(data, at: tagOffset + 16)
        let sum = X + Y + Z
        guard sum > 0.001, X >= 0, Y >= 0, Z >= 0 else { return nil }
        return (X / sum, Y / sum)
    }

    private static func triangleArea(_ a: (Double, Double), _ b: (Double, Double), _ c: (Double, Double)) -> Double {
        abs((a.0 * (b.1 - c.1) + b.0 * (c.1 - a.1) + c.0 * (a.1 - b.1)) * 0.5)
    }

    @MainActor
    static func targetPrimaries(for screen: NSScreen?, isExternal: Bool, fallbackWideGamut: Bool) -> String {
        guard let cg = screen?.colorSpace?.cgColorSpace,
              let icc = cg.copyICCData() as Data?,
              icc.count >= 132 else {
            if isExternal { return fallbackWideGamut ? "dci-p3" : "bt.709" }
            return fallbackWideGamut ? "display-p3" : "bt.709"
        }

        let tagCount = min(256, Int(readBE32(icc, at: 128)))
        var rXY: (Double, Double)?
        var gXY: (Double, Double)?
        var bXY: (Double, Double)?

        for i in 0..<tagCount {
            let entryOff = 132 + i * 12
            guard entryOff + 12 <= icc.count else { break }
            let sig = String(data: icc[entryOff..<(entryOff + 4)], encoding: .ascii) ?? ""
            let off = Int(readBE32(icc, at: entryOff + 4))
            switch sig {
            case "rXYZ": rXY = parseXYZTag(icc, tagOffset: off)
            case "gXYZ": gXY = parseXYZTag(icc, tagOffset: off)
            case "bXYZ": bXY = parseXYZTag(icc, tagOffset: off)
            default: break
            }
        }

        guard let r = rXY, let g = gXY, let b = bXY else {
            if isExternal { return fallbackWideGamut ? "dci-p3" : "bt.709" }
            return fallbackWideGamut ? "display-p3" : "bt.709"
        }

        let area = triangleArea(r, g, b)
        let srgbArea = 0.1121
        let p3Area = 0.1510
        let bt2020Area = 0.2119

        if area >= bt2020Area * 0.88 {
            return DetectedGamut.bt2020.rawValue
        }
        if area >= p3Area * 0.90 && g.1 >= 0.65 && r.0 >= 0.65 {
            return isExternal ? DetectedGamut.dciP3.rawValue : DetectedGamut.displayP3.rawValue
        }
        if area <= srgbArea * 1.12 {
            return DetectedGamut.bt709.rawValue
        }
        return isExternal ? DetectedGamut.dciP3.rawValue : DetectedGamut.displayP3.rawValue
    }
}

// MARK: - 9. Zero-Idle LAN Media Server & NAS Auto-Discovery (Bonjour / NWBrowser)

struct DiscoveredLANServer: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let kind: MediaServer.Kind
    let suggestedURL: String
}

@MainActor
final class LANDiscoveryBrowser: ObservableObject {
    @Published var devices: [DiscoveredLANServer] = []
    private var browsers: [NWBrowser] = []
    private var foundMap = [String: DiscoveredLANServer]()
    private let queue = DispatchQueue(label: "com.mavlo.lan.discovery", qos: .utility)

    func start() {
        stop()
        let serviceTypes: [(type: String, kind: MediaServer.Kind, scheme: String, defaultPort: Int)] = [
            ("_smb._tcp", .smb, "smb", 445),
            ("_plexmediasvr._tcp", .plex, "http", 32400),
            ("_jellyfin._tcp", .jellyfin, "http", 8096),
            ("_emby._tcp", .emby, "http", 8096),
            ("_webdav._tcp", .webdav, "http", 80)
        ]

        for entry in serviceTypes {
            let params = NWParameters.tcp
            params.includePeerToPeer = false
            let browser = NWBrowser(for: .bonjour(type: entry.type, domain: nil), using: params)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                var discovered = [DiscoveredLANServer]()
                for res in results {
                    if case .service(let name, _, _, _) = res.endpoint {
                        let safeHost = name
                            .replacingOccurrences(of: " ", with: "-")
                            .replacingOccurrences(of: "[^A-Za-z0-9-]", with: "", options: .regularExpression)
                        let host = safeHost.isEmpty ? name : "\(safeHost).local"
                        let urlStr: String
                        switch entry.kind {
                        case .smb: urlStr = "smb://\(host)"
                        case .webdav: urlStr = "http://\(host)"
                        default: urlStr = "\(entry.scheme)://\(host):\(entry.defaultPort)"
                        }
                        let id = "\(entry.kind.rawValue)::\(name)"
                        discovered.append(DiscoveredLANServer(id: id, name: name, kind: entry.kind, suggestedURL: urlStr))
                    }
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.foundMap = self.foundMap.filter { !$0.key.hasPrefix("\(entry.kind.rawValue)::") }
                    for item in discovered { self.foundMap[item.id] = item }
                    self.devices = self.foundMap.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                }
            }
            browser.start(queue: queue)
            browsers.append(browser)
        }
    }

    func stop() {
        for b in browsers { b.cancel() }
        browsers.removeAll()
    }
}

// MARK: - 10. Multi-User & Guest Viewer Profiles

struct ProfileAvatarPreset: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let emoji: String
    let topR: Double, topG: Double, topB: Double
    let botR: Double, botG: Double, botB: Double
}

@MainActor
enum ProfileAvatarRenderer {
    private static var cacheImages = [String: NSImage]()

    static func image(for preset: ProfileAvatarPreset, size: CGFloat = 64) -> NSImage {
        let key = "\(preset.id)-\(Int(size))"
        if let hit = cacheImages[key] { return hit }

        // 1. Prefer bundled CC0 1.0 unisex avatar pack in Mavlo.app/Contents/Resources/Avatars/
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent("Avatars/\(preset.id).png"),
           let bundled = NSImage(contentsOf: resURL) {
            bundled.isTemplate = false
            cacheImages[key] = bundled
            return bundled
        }

        // 2. Offline MIT-style geometric unisex character fallback (zero emojis)
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let circle = CGPath(ellipseIn: rect.insetBy(dx: 0.5, dy: 0.5), transform: nil)

            ctx.saveGState()
            ctx.addPath(circle)
            ctx.clip()

            let top = NSColor(red: preset.topR, green: preset.topG, blue: preset.topB, alpha: 1).cgColor
            let bot = NSColor(red: preset.botR, green: preset.botG, blue: preset.botB, alpha: 1).cgColor
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [top, bot] as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
            }

            let hVal = preset.id.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
            let tilt = CGFloat((hVal % 5) - 2) * 0.05
            let shiftX = CGFloat(((hVal / 5) % 5) - 2) * rect.width * 0.03
            let shiftY = CGFloat(((hVal / 25) % 3) - 1) * rect.height * 0.03

            // Soft geometric face disc (Boring Avatars Beam-inspired)
            ctx.saveGState()
            ctx.translateBy(x: rect.midX + shiftX, y: rect.midY + shiftY)
            ctx.rotate(by: tilt)
            let bodyRect = CGRect(x: -rect.width * 0.34, y: -rect.height * 0.34, width: rect.width * 0.68, height: rect.height * 0.68)
            let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: rect.width * 0.24, cornerHeight: rect.height * 0.24, transform: nil)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            ctx.addPath(bodyPath)
            ctx.fillPath()

            // Minimalist unisex eyes & smile
            let eyeCol = NSColor(red: preset.botR * 0.45, green: preset.botG * 0.45, blue: preset.botB * 0.45, alpha: 1).cgColor
            ctx.setFillColor(eyeCol)
            let eyeR = rect.width * 0.048
            let eyeY = rect.height * 0.055
            let eyeSpread = rect.width * 0.13
            ctx.fillEllipse(in: CGRect(x: -eyeSpread - eyeR, y: eyeY - eyeR, width: eyeR * 2, height: eyeR * 2))
            ctx.fillEllipse(in: CGRect(x: eyeSpread - eyeR, y: eyeY - eyeR, width: eyeR * 2, height: eyeR * 2))

            ctx.setStrokeColor(eyeCol)
            ctx.setLineWidth(max(1.6, rect.width * 0.045))
            ctx.setLineCap(.round)
            let mouthW = rect.width * 0.14
            let mouthY = -rect.height * 0.06
            ctx.move(to: CGPoint(x: -mouthW, y: mouthY))
            ctx.addQuadCurve(to: CGPoint(x: mouthW, y: mouthY), control: CGPoint(x: 0, y: mouthY - rect.height * 0.09))
            ctx.strokePath()
            ctx.restoreGState()

            ctx.restoreGState()
            return true
        }
        img.isTemplate = false
        cacheImages[key] = img
        return img
    }
}

enum MaturityLimit: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "all"
    case teen = "pg13"
    case family = "pg"
    case kids = "g"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "All Ages (Unrestricted)"
        case .teen: return "Teen (Up to PG-13 / TV-14)"
        case .family: return "Family (Up to PG / TV-PG)"
        case .kids: return "Kids (G / TV-Y Only)"
        }
    }

    var shortBadge: String {
        switch self {
        case .all: return "All"
        case .teen: return "13+"
        case .family: return "PG"
        case .kids: return "Kids"
        }
    }

    private var maxTier: Int {
        switch self {
        case .all: return 99
        case .teen: return 3
        case .family: return 2
        case .kids: return 1
        }
    }

    static func tier(for certification: String?) -> Int? {
        guard let raw = certification?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), !raw.isEmpty else {
            return nil
        }
        switch raw {
        case "G", "TV-Y", "TV-G", "U", "AL": return 1
        case "PG", "TV-Y7", "TV-Y7-FV", "TV-PG", "6", "7", "8": return 2
        case "PG-13", "TV-14", "12", "12A", "13", "14", "14A": return 3
        case "R", "TV-MA", "NC-17", "15", "16", "18", "18A", "X": return 4
        default:
            if let num = Int(raw.filter(\.isNumber)) {
                if num <= 6 { return 1 }
                if num <= 10 { return 2 }
                if num <= 14 { return 3 }
                return 4
            }
            return nil
        }
    }

    func allows(certification: String?, isUnmatched: Bool) -> Bool {
        if self == .all { return true }
        if isUnmatched { return false }
        guard let t = Self.tier(for: certification) else { return false }
        return t <= maxTier
    }
}

struct ViewerProfile: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var name: String
    var isGuest: Bool
    var avatarSymbol: String?
    var avatarPresetID: String?
    var avatarImagePath: String?
    var maturityLimit: MaturityLimit? = nil

    var effectiveMaturity: MaturityLimit { maturityLimit ?? .all }

    static let presets: [ProfileAvatarPreset] = [
        ProfileAvatarPreset(id: "fox",       name: "Cinema Fox",  emoji: "🦊", topR: 1.00, topG: 0.58, topB: 0.14, botR: 0.86, botG: 0.24, botB: 0.04),
        ProfileAvatarPreset(id: "popcorn",   name: "Popcorn",     emoji: "🍿", topR: 0.99, topG: 0.36, topB: 0.36, botR: 0.74, botG: 0.10, botB: 0.22),
        ProfileAvatarPreset(id: "astronaut", name: "Astronaut",   emoji: "🧑‍🚀", topR: 0.22, topG: 0.56, topB: 0.98, botR: 0.12, botG: 0.22, botB: 0.68),
        ProfileAvatarPreset(id: "alien",     name: "Sci-Fi",      emoji: "👽", topR: 0.20, topG: 0.84, topB: 0.58, botR: 0.06, botG: 0.48, botB: 0.42),
        ProfileAvatarPreset(id: "cat",       name: "Cool Cat",    emoji: "🐱", topR: 1.00, topG: 0.76, topB: 0.24, botR: 0.92, botG: 0.44, botB: 0.08),
        ProfileAvatarPreset(id: "robot",     name: "Cinebot",     emoji: "🤖", topR: 0.42, topG: 0.48, topB: 0.98, botR: 0.24, botG: 0.18, botB: 0.66),
        ProfileAvatarPreset(id: "ghost",     name: "Midnight",    emoji: "👻", topR: 0.72, topG: 0.36, topB: 0.96, botR: 0.36, botG: 0.12, botB: 0.62),
        ProfileAvatarPreset(id: "panda",     name: "Panda",       emoji: "🐼", topR: 0.30, topG: 0.78, topB: 0.86, botR: 0.12, botG: 0.44, botB: 0.64),
        ProfileAvatarPreset(id: "dragon",    name: "Dragon",      emoji: "🐉", topR: 0.18, topG: 0.76, topB: 0.42, botR: 0.08, botG: 0.40, botB: 0.22),
        ProfileAvatarPreset(id: "bear",      name: "Cozy Bear",   emoji: "🐻", topR: 0.82, topG: 0.54, topB: 0.32, botR: 0.46, botG: 0.24, botB: 0.12),
        ProfileAvatarPreset(id: "ninja",     name: "Shadow",      emoji: "🥷", topR: 0.32, topG: 0.36, topB: 0.44, botR: 0.12, botG: 0.14, botB: 0.18),
        ProfileAvatarPreset(id: "octopus",   name: "Octo",        emoji: "🐙", topR: 0.98, topG: 0.38, topB: 0.68, botR: 0.68, botG: 0.14, botB: 0.44)
    ]

    static let guestPreset = ProfileAvatarPreset(
        id: "guest", name: "Guest", emoji: "🕶️",
        topR: 0.42, topG: 0.46, topB: 0.54, botR: 0.18, botG: 0.20, botB: 0.26
    )

    var effectivePreset: ProfileAvatarPreset {
        if let pid = avatarPresetID, let match = Self.presets.first(where: { $0.id == pid }) {
            return match
        }
        return isGuest ? Self.guestPreset : Self.presets[0]
    }

    static var avatarsDirectory: URL {
        let dir = cache.appendingPathComponent("Avatars", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var avatarImage: NSImage? {
        guard let path = avatarImagePath, !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else { return nil }
        let img = NSImage(contentsOfFile: path)
        img?.isTemplate = false
        return img
    }

    static let primary = ViewerProfile(id: "default", name: "Primary", isGuest: false, avatarSymbol: nil, avatarPresetID: "fox", avatarImagePath: nil)
    static let guest = ViewerProfile(id: "guest", name: "Guest (No Tracking)", isGuest: true, avatarSymbol: nil, avatarPresetID: "guest", avatarImagePath: nil)

    static func loadAll() -> [ViewerProfile] {
        var list: [ViewerProfile]
        if let data = defaults.data(forKey: "viewerProfiles"),
           let decoded = try? JSONDecoder().decode([ViewerProfile].self, from: data),
           !decoded.isEmpty {
            list = decoded
        } else {
            list = [.primary, .guest]
        }
        if !list.contains(where: { $0.id == "default" }) { list.insert(.primary, at: 0) }
        if !list.contains(where: { $0.id == "guest" }) { list.append(.guest) }
        return list
    }

    static func saveAll(_ profiles: [ViewerProfile]) {
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: "viewerProfiles")
        }
    }
}

// MARK: - 24. Per-Device 10-Band Manual Graphic Equalizer

enum GraphicEQStore {
    static let frequencies: [Int] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let labels: [String] = ["32", "64", "125", "250", "500", "1K", "2K", "4K", "8K", "16K"]

    static let presets: [(name: String, bands: [Double])] = [
        ("Flat", [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        ("Cinema Warm", [2.5, 2.0, 1.0, 0, -0.5, 0, 0.5, 1.0, 1.0, 0.5]),
        ("Vocal Clarity", [-1.5, -1.0, 0, 1.0, 2.0, 3.0, 3.5, 2.0, 0.5, 0]),
        ("Bass Punch", [4.5, 3.5, 2.0, 0.5, 0, 0, 0.5, 1.0, 1.5, 1.0]),
        ("Late Night", [-3.0, -2.0, 0, 1.0, 1.5, 2.0, 2.0, 1.0, 0, -1.0])
    ]

    private static func key(for uid: String) -> String {
        "geq." + (uid.isEmpty ? "default" : uid)
    }

    static func load(forDeviceUID uid: String) -> [Double] {
        if let saved = defaults.array(forKey: key(for: uid)) as? [Double], saved.count == 10 {
            return saved
        }
        return Array(repeating: 0.0, count: 10)
    }

    static func save(_ bands: [Double], forDeviceUID uid: String) {
        let clamped = (bands.count == 10 ? bands : Array(repeating: 0.0, count: 10)).map { min(12.0, max(-12.0, $0)) }
        if clamped.allSatisfy({ abs($0) < 0.05 }) {
            defaults.removeObject(forKey: key(for: uid))
        } else {
            defaults.set(clamped, forKey: key(for: uid))
        }
    }

    static func filterString(for bands: [Double]) -> String? {
        guard bands.count == 10 else { return nil }
        var parts = [String]()
        var maxBoost = 0.0
        for (idx, gain) in bands.enumerated() where abs(gain) >= 0.1 {
            let g = min(12.0, max(-12.0, gain))
            if g > maxBoost { maxBoost = g }
            parts.append(String(format: "equalizer=f=%d:t=o:w=1.0:g=%.1f", frequencies[idx], g))
        }
        guard !parts.isEmpty else { return nil }
        if maxBoost > 1.0 {
            // Gentle automatic headroom preamp so boosted bands never clip
            parts.insert(String(format: "volume=-%.1fdB", min(9.0, maxBoost * 0.75)), at: 0)
        }
        return parts.joined(separator: ",")
    }
}

// MARK: - 11. On-the-Fly SDH Caption Cleaner (Edge-Case Safe)

enum SDHSubtitleCleaner {
    private static let musicSymbols = CharacterSet(charactersIn: "♪♫♬♩♭♯🎵🎶")

    private static func stripMarkup(_ s: String) -> String {
        s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
         .replacingOccurrences(of: #"\{[^}]+\}"#, with: "", options: .regularExpression)
         .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isPureMusicCue(_ plain: String) -> Bool {
        let t = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if t.rangeOfCharacter(from: musicSymbols) != nil { return true }
        // European / Netflix SDH lyrics wrapped in # ... # or * ... *
        if (t.hasPrefix("#") && t.hasSuffix("#") && t.count >= 2)
            || (t.hasPrefix("# ") || t.hasSuffix(" #")) {
            return true
        }
        // Standalone descriptive music cues (e.g. "Upbeat music playing", "Instrumental", "Theme song")
        let lower = t.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " -–—•·.,:;!\"'"))
        let exactMusicCue = #"^((soft|slow|upbeat|dramatic|ominous|tense|gentle|lively|rock|pop|classical|piano|guitar|orchestral|instrumental|background|theme|opening|closing|ending|sad|happy|suspenseful|eerie|mysterious|romantic|cheery|jazzy|electronic|folk|country|hip[- ]hop|rap|metal|choral|vocal|synth|ambient|somber|melancholy|emotional|energetic|faint|distant|muffled|loud|triumphant|heroic|dark|light|playful|whimsical|haunting|soothing|rhythmic|funky|groovy|acoustic|blues|jazz|opera|chimes?|bells?|singing|humming|whistling)\s+){0,3}(music|song|melody|tune|singing|lyrics|score|instrumental|theme|choir|chorus|vocals?|humming|whistling|ballad|lullaby|jingle|beat|rhythm)(\s+(plays?|playing|continues?|fades?|swells?|builds?|stops?|ends?|resumes?|in\s+background|over\s+\w+|on\s+\w+)){0,3}$"#
        return lower.range(of: exactMusicCue, options: .regularExpression) != nil
    }

    static func clean(_ raw: String, isAss: Bool = false) -> String {
        guard !raw.isEmpty else { return "" }

        var normalized = raw
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")

        // If the entire multi-line cue opens and closes with musical notes (e.g. ♪ line1\nline2 ♪), drop it completely.
        let wholePlain = stripMarkup(normalized)
        if let first = wholePlain.unicodeScalars.first, let last = wholePlain.unicodeScalars.last,
           musicSymbols.contains(first) && musicSymbols.contains(last) {
            return ""
        }

        // Strip multi-line and single-line [sound cues] and (sound cues) before splitting lines (sparing years like (2024))
        normalized = normalized.replacingOccurrences(of: #"(?s)\[[^\]]{1,160}\]"#, with: "", options: .regularExpression)
        normalized = normalized.replacingOccurrences(of: #"(?si)\((?!\s*\d{4}\s*\))(?:[^\)]{1,140})\)"#, with: "", options: .regularExpression)

        let lines = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var cleanedLines = [String]()
        for rawLine in lines {
            var line = rawLine
            // Preserve leading ASS override tag blocks like {\an8} or {\i1}
            var leadingTags = ""
            while line.hasPrefix("{"), let close = line.firstIndex(of: "}") {
                leadingTags += String(line[...close])
                line = String(line[line.index(after: close)...])
            }

            let plainLine = stripMarkup(line)
            if isPureMusicCue(plainLine) {
                continue
            }

            // Strip any inline music-note fragments (e.g. "♪ ... ♪" sharing a line with speech)
            line = line.replacingOccurrences(of: #"[♪♫♬♩🎵🎶][^\n♪♫♬♩🎵🎶]*[♪♫♬♩🎵🎶]?"#, with: "", options: .regularExpression)
            // Strip leading ALL-CAPS speaker prefixes like "JOHN:" or "- SARAH:"
            line = line.replacingOccurrences(of: #"^(\s*[-–—]\s*)?[A-Z][A-Z0-9 .'\-]{1,20}:\s+"#, with: "$1", options: .regularExpression)
            // Remove empty HTML/ASS formatting pairs left behind after stripping cues
            line = line.replacingOccurrences(of: #"(?i)<(i|b|u)>\s*</\1>"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
            line = line.trimmingCharacters(in: .whitespacesAndNewlines)

            let strippedCheck = stripMarkup(line)
                .trimmingCharacters(in: CharacterSet(charactersIn: " -–—♪♫♬♩🎵🎶#*•·.,:;!()[]"))
            if !strippedCheck.isEmpty && !isPureMusicCue(strippedCheck) {
                cleanedLines.append(leadingTags + line)
            }
        }

        // If only a single line remains and it has a dangling leading dialogue dash from a stripped second speaker cue, tidy it.
        if cleanedLines.count == 1 {
            let only = cleanedLines[0]
            if stripMarkup(only).hasPrefix("- ") && raw.contains("\n") {
                cleanedLines[0] = only.replacingOccurrences(of: #"^((?:\{[^}]+\}|<[^>]+>)*)\s*[-–—]\s+"#, with: "$1", options: .regularExpression)
            }
        }

        return cleanedLines.joined(separator: isAss ? "\\N" : "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 12. Persistent Scene Bookmarks

struct SceneBookmark: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let time: Double
    let note: String
    let createdAt: Date

    init(time: Double, note: String = "") {
        self.id = UUID()
        self.time = max(0, time)
        self.note = note
        self.createdAt = Date()
    }
}

enum SceneBookmarkStore {
    static func load(for filmKey: String) -> [SceneBookmark] {
        guard let data = defaults.data(forKey: "bookmarks." + filmKey),
              let decoded = try? JSONDecoder().decode([SceneBookmark].self, from: data) else { return [] }
        return decoded.sorted { $0.time < $1.time }
    }

    static func save(_ list: [SceneBookmark], for filmKey: String) {
        if list.isEmpty {
            defaults.removeObject(forKey: "bookmarks." + filmKey)
        } else if let data = try? JSONEncoder().encode(list.sorted { $0.time < $1.time }) {
            defaults.set(data, forKey: "bookmarks." + filmKey)
        }
    }

    @discardableResult
    static func add(time: Double, note: String = "", for filmKey: String) -> [SceneBookmark] {
        var list = load(for: filmKey)
        if !list.contains(where: { abs($0.time - time) < 2.5 }) {
            list.append(SceneBookmark(time: time, note: note))
            list.sort { $0.time < $1.time }
            save(list, for: filmKey)
        }
        return list
    }

    @discardableResult
    static func remove(id: UUID, for filmKey: String) -> [SceneBookmark] {
        var list = load(for: filmKey)
        list.removeAll { $0.id == id }
        save(list, for: filmKey)
        return list
    }
}

// MARK: - 13. Zero-Entitlement Synchronized Watch Party (LAN / Wi-Fi / Tailscale)

struct DiscoveredWatchParty: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
}

@MainActor
final class WatchPartySession: ObservableObject {
    enum Role: Equatable {
        case off
        case host
        case guest
    }

    private struct SyncMessage: Codable {
        let kind: String      // "state", "heartbeat"
        let time: Double
        let paused: Bool
        let speed: Double
        let sentAt: TimeInterval
    }

    @Published private(set) var role: Role = .off
    @Published private(set) var peerCount: Int = 0
    @Published private(set) var statusLabel: String = ""
    @Published private(set) var hostAddress: String = ""
    @Published private(set) var discoveredRooms: [DiscoveredWatchParty] = []

    var onRemoteSync: ((Double, Bool, Double, Bool) -> Void)?
    var onStatusToast: ((String) -> Void)?
    var onRoomsChanged: (() -> Void)?

    private let queue = DispatchQueue(label: "com.mavlo.watchparty", qos: .userInitiated)
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var clientConnections: [ObjectIdentifier: NWConnection] = [:]
    private var hostConnection: NWConnection?
    private var recvBuffers: [ObjectIdentifier: Data] = [:]
    private var suppressBroadcastUntil: Date = .distantPast
    private var heartbeatTask: Task<Void, Never>?
    private var currentStateProvider: (() -> (time: Double, paused: Bool, speed: Double))?

    var isActive: Bool { role != .off }
    var isSuppressingEcho: Bool { Date() < suppressBroadcastUntil }

    private static func lanIPv4() -> String? {
        var addrList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrList) == 0, let first = addrList else { return nil }
        defer { freeifaddrs(addrList) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        var fallback: String?
        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0,
                  let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let ok = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                var a = $0.pointee.sin_addr
                return inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN)) != nil
            }
            guard ok else { continue }
            let ip = String(cString: buf)
            guard !ip.hasPrefix("169.254.") else { continue }
            let iface = String(cString: ptr.pointee.ifa_name)
            if iface == "en0" || iface == "en1" { return ip }
            if fallback == nil { fallback = ip }
        }
        return fallback
    }

    func startDiscovery() {
        stopDiscovery()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_mavloparty._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var rooms = [DiscoveredWatchParty]()
            for r in results {
                if case .service(let name, _, _, _) = r.endpoint {
                    rooms.append(DiscoveredWatchParty(id: name, name: name, endpoint: r.endpoint))
                }
            }
            Task { @MainActor [weak self] in
                self?.discoveredRooms = rooms.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                self?.onRoomsChanged?()
            }
        }
        b.start(queue: queue)
        browser = b
    }

    func stopDiscovery() {
        browser?.cancel()
        browser = nil
    }

    func host(title: String, stateProvider: @escaping () -> (time: Double, paused: Bool, speed: Double)) {
        leave()
        currentStateProvider = stateProvider
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true
        guard let l = try? NWListener(using: params, on: .any) else {
            onStatusToast?("Could not start Watch Party listener")
            return
        }
        let hostName = Host.current().localizedName ?? "Mac"
        let roomName = "\(title.prefix(24)) · \(hostName)"
        l.service = NWListener.Service(name: roomName, type: "_mavloparty._tcp")
        l.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .ready = state, let port = l.port?.rawValue {
                    let ip = Self.lanIPv4() ?? "127.0.0.1"
                    self.role = .host
                    self.hostAddress = "\(ip):\(port)"
                    self.statusLabel = "Party Host (\(self.hostAddress))"
                    self.onStatusToast?("Watch Party live · \(self.hostAddress)")
                } else if case .failed = state {
                    self.leave()
                }
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            Task { @MainActor [weak self] in
                self?.acceptGuest(conn)
            }
        }
        l.start(queue: queue)
        listener = l

        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled, self.role == .host, let state = self.currentStateProvider?() else { continue }
                self.sendState(time: state.time, paused: state.paused, speed: state.speed, kind: "heartbeat")
            }
        }
    }

    private func acceptGuest(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        clientConnections[id] = conn
        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.peerCount = self.clientConnections.count
                    self.statusLabel = "Party · \(self.peerCount + 1) watching"
                    self.onStatusToast?("Guest joined Watch Party")
                    if let st = self.currentStateProvider?() {
                        self.send(SyncMessage(kind: "state", time: st.time, paused: st.paused, speed: st.speed, sentAt: Date().timeIntervalSince1970), over: conn)
                    }
                case .failed, .cancelled:
                    self.clientConnections.removeValue(forKey: id)
                    self.recvBuffers.removeValue(forKey: id)
                    self.peerCount = self.clientConnections.count
                    if self.role == .host {
                        self.statusLabel = self.peerCount > 0 ? "Party · \(self.peerCount + 1) watching" : "Party Host (\(self.hostAddress))"
                    }
                default:
                    break
                }
            }
        }
        conn.start(queue: queue)
        receiveLoop(on: conn)
    }

    func join(endpoint: NWEndpoint, label: String) {
        leave()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let conn = NWConnection(to: endpoint, using: params)
        connectAsGuest(conn, label: label)
    }

    func join(address: String) {
        let clean = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = clean.split(separator: ":")
        guard parts.count == 2, let portNum = UInt16(parts[1]), let nwPort = NWEndpoint.Port(rawValue: portNum) else {
            onStatusToast?("Enter Host IP:Port (e.g. 192.168.1.5:54321)")
            return
        }
        let host = NWEndpoint.Host(String(parts[0]))
        join(endpoint: .hostPort(host: host, port: nwPort), label: clean)
    }

    private func connectAsGuest(_ conn: NWConnection, label: String) {
        hostConnection = conn
        role = .guest
        statusLabel = "Joining \(label)…"
        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.peerCount = 1
                    self.statusLabel = "Party · Synced"
                    self.onStatusToast?("Joined Watch Party")
                case .failed, .cancelled:
                    if self.role == .guest {
                        self.onStatusToast?("Watch Party disconnected")
                        self.leave()
                    }
                default:
                    break
                }
            }
        }
        conn.start(queue: queue)
        receiveLoop(on: conn)
    }

    func broadcastLocalAction(time: Double, paused: Bool, speed: Double) {
        guard isActive, !isSuppressingEcho else { return }
        sendState(time: time, paused: paused, speed: speed, kind: "state")
    }

    private func sendState(time: Double, paused: Bool, speed: Double, kind: String) {
        let msg = SyncMessage(kind: kind, time: time, paused: paused, speed: speed, sentAt: Date().timeIntervalSince1970)
        if role == .host {
            for conn in clientConnections.values { send(msg, over: conn) }
        } else if role == .guest, let conn = hostConnection {
            send(msg, over: conn)
        }
    }

    private func send(_ msg: SyncMessage, over conn: NWConnection) {
        guard var data = try? JSONEncoder().encode(msg) else { return }
        data.append(0x0A) // newline-delimited JSON
        conn.send(content: data, completion: .idempotent)
    }

    private func receiveLoop(on conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let data, !data.isEmpty {
                    var buf = self.recvBuffers[id] ?? Data()
                    buf.append(data)
                    while let nl = buf.firstIndex(of: 0x0A) {
                        let line = buf[..<nl]
                        buf.removeSubrange(...nl)
                        if let msg = try? JSONDecoder().decode(SyncMessage.self, from: line) {
                            self.handleIncoming(msg, from: id)
                        }
                    }
                    self.recvBuffers[id] = buf
                }
                if error == nil && !isComplete && self.isActive {
                    self.receiveLoop(on: conn)
                }
            }
        }
    }

    private func handleIncoming(_ msg: SyncMessage, from senderID: ObjectIdentifier) {
        // Relay guest actions to any other connected guests if we are the host
        if role == .host && msg.kind == "state" {
            for (id, conn) in clientConnections where id != senderID {
                send(msg, over: conn)
            }
        }
        // Compensate one-way network transit time when playing
        let rawTransit = Date().timeIntervalSince1970 - msg.sentAt
        let clampedTransit = (rawTransit > 0 && rawTransit < 0.6) ? rawTransit : 0.03
        let adjustedTime = msg.paused ? msg.time : (msg.time + clampedTransit * msg.speed)
        suppressBroadcastUntil = Date().addingTimeInterval(0.65)
        onRemoteSync?(max(0, adjustedTime), msg.paused, msg.speed, msg.kind == "heartbeat")
    }

    func leave() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        listener?.cancel()
        listener = nil
        for conn in clientConnections.values { conn.cancel() }
        clientConnections.removeAll()
        hostConnection?.cancel()
        hostConnection = nil
        recvBuffers.removeAll()
        currentStateProvider = nil
        role = .off
        peerCount = 0
        statusLabel = ""
        hostAddress = ""
    }
}

// MARK: - 15. Zero-App iPhone Couch Remote (Token-Protected Local Web Remote + QR Code)

@MainActor
final class CouchRemoteServer: ObservableObject {
    struct StateSnapshot: Encodable {
        let title: String
        var subtitle: String = ""
        let time: Double
        let duration: Double
        let paused: Bool
        let volume: Double
        let muted: Bool
        let speed: Double
        let subsVisible: Bool
        let bitstream: Bool
        let skipLabel: String
        var audioTrackID: String = ""
        var canListen: Bool = false
        var hasArtwork: Bool = false
        var artworkVersion: Int = 0
        var bgColor: String = "#0c0e13"
        var accentColor: String = "#f2f3f5"
    }

    struct AudioStreamInfo: Sendable {
        let mediaPath: String
        let audioFFIndex: Int?
        let duration: Double
        let trackID: String
    }

    private final class ActiveProcessRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var processes = [ObjectIdentifier: Process]()

        func add(_ proc: Process) {
            lock.lock()
            processes[ObjectIdentifier(proc)] = proc
            lock.unlock()
        }

        func remove(_ proc: Process) {
            lock.lock()
            processes.removeValue(forKey: ObjectIdentifier(proc))
            lock.unlock()
        }

        var hasActiveProcesses: Bool {
            lock.lock()
            defer { lock.unlock() }
            return processes.values.contains { $0.isRunning }
        }

        func terminateAll() {
            lock.lock()
            let active = Array(processes.values)
            processes.removeAll()
            lock.unlock()
            for proc in active where proc.isRunning {
                proc.terminate()
            }
        }
    }

    private final class StreamCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var proc: Process?

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func attach(_ process: Process) {
            lock.lock()
            proc = process
            let already = cancelled
            lock.unlock()
            if already && process.isRunning { process.terminate() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let p = proc
            lock.unlock()
            if let p, p.isRunning { p.terminate() }
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var urlString = ""
    @Published private(set) var qrImage: NSImage?
    @Published private(set) var connectedClients = 0
    @Published private(set) var sessionStatus = "Remote stopped"
    private var presence = CouchRemotePresence()
    private var pairingLimit = CouchRemotePairingLimit()
    private var presenceTask: Task<Void, Never>?

    var stateProvider: (() -> StateSnapshot)?
    var audioStreamProvider: (() -> AudioStreamInfo?)?
    var onCommand: ((String, String?) -> Void)?
    var onPrivateListeningChanged: ((Bool) -> Void)?

    private let queue = DispatchQueue(label: "com.mavlo.couchremote", qos: .userInitiated)
    private let streamRegistry = ActiveProcessRegistry()
    private var listener: NWListener?
    private var token = ""
    private var appIconPNG: Data?
    private var artworkData: Data?
    private var artworkContentType = "image/jpeg"
    private(set) var artworkVersion = 0
    private(set) var paletteBgHex = "#0c0e13"
    private(set) var paletteAccentHex = "#f2f3f5"

    nonisolated static let ffmpegExecutable: String? = {
        var candidates = [String]()
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(execDir.deletingLastPathComponent().appendingPathComponent("Helpers/ffmpeg").path)
            candidates.append(execDir.appendingPathComponent("ffmpeg").path)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg"
        ])
        let fm = FileManager.default
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }()

    func setArtwork(data: Data, contentType: String = "image/jpeg") {
        let palette = Self.extractArtworkPalette(from: data)
        artworkData = data
        artworkContentType = contentType
        paletteBgHex = palette.bg
        paletteAccentHex = palette.accent
        artworkVersion &+= 1
    }

    func clearArtwork() {
        artworkData = nil
        paletteBgHex = "#0c0e13"
        paletteAccentHex = "#f2f3f5"
    }

    private static func renderLogoPNG(maxEdge: Int = 160) -> Data? {
        let sourceImage: NSImage? = {
            if let res = Bundle.main.url(forResource: "Logo", withExtension: "png"),
               let img = NSImage(contentsOf: res) {
                return img
            }
            if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
                let direct = execDir.deletingLastPathComponent().appendingPathComponent("Resources/Logo.png")
                if let img = NSImage(contentsOf: direct) { return img }
            }
            let cwdLogo = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Logo.png")
            if let img = NSImage(contentsOf: cwdLogo) { return img }
            return NSApp.applicationIconImage
        }()
        guard let img = sourceImage else { return nil }
        let srcSize = img.size.width > 0 && img.size.height > 0 ? img.size : NSSize(width: maxEdge, height: maxEdge)
        let scale = min(CGFloat(maxEdge) / srcSize.width, CGFloat(maxEdge) / srcSize.height)
        let w = max(1, Int((srcSize.width * scale).rounded()))
        let h = max(1, Int((srcSize.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: w,
            pixelsHigh: h,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: w, height: h)
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            img.draw(in: NSRect(x: 0, y: 0, width: w, height: h),
                     from: .zero,
                     operation: .copy,
                     fraction: 1.0)
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    private static func extractArtworkPalette(from data: Data) -> (bg: String, accent: String) {
        guard let nsImg = NSImage(data: data),
              let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return ("#0c0e13", "#f2f3f5")
        }
        let w = 24, h = 14
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ok = pixels.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let cs = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: base, width: w, height: h,
                      bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return ("#0c0e13", "#f2f3f5") }

        var sumR = 0.0, sumG = 0.0, sumB = 0.0, sumW = 0.0
        var bestScore = -1.0
        var accR = 0.94, accG = 0.95, accB = 0.97

        for i in 0..<(w * h) {
            let r = Double(pixels[i * 4]) / 255.0
            let g = Double(pixels[i * 4 + 1]) / 255.0
            let b = Double(pixels[i * 4 + 2]) / 255.0
            let mx = max(r, max(g, b))
            let mn = min(r, min(g, b))
            let sat = mx > 0.001 ? (mx - mn) / mx : 0.0
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b

            let weight = 0.25 + sat * 2.1 * (luma > 0.08 && luma < 0.88 ? 1.0 : 0.25)
            sumR += r * weight
            sumG += g * weight
            sumB += b * weight
            sumW += weight

            if luma > 0.14 && luma < 0.86 {
                let score = sat * 1.6 + (0.5 - abs(luma - 0.52)) * 0.45
                if score > bestScore {
                    bestScore = score
                    accR = r; accG = g; accB = b
                }
            }
        }

        let avgR = sumW > 0 ? sumR / sumW : 0.07
        let avgG = sumW > 0 ? sumG / sumW : 0.08
        let avgB = sumW > 0 ? sumB / sumW : 0.11

        let avgMax = max(0.001, max(avgR, max(avgG, avgB)))
        let bgScale = min(0.55, 0.145 / avgMax)
        let bgR = min(0.19, max(0.04, avgR * bgScale))
        let bgG = min(0.19, max(0.042, avgG * bgScale))
        let bgB = min(0.22, max(0.05, avgB * bgScale))

        let accMax = max(0.001, max(accR, max(accG, accB)))
        let accMin = min(accR, min(accG, accB))
        let accSat = (accMax - accMin) / accMax
        let fR: Double, fG: Double, fB: Double
        if accSat < 0.15 {
            fR = 0.94; fG = 0.95; fB = 0.97
        } else {
            let lift = 0.95 / accMax
            fR = min(1.0, accR * lift * 0.78 + 0.22)
            fG = min(1.0, accG * lift * 0.78 + 0.22)
            fB = min(1.0, accB * lift * 0.78 + 0.22)
        }

        func hex(_ r: Double, _ g: Double, _ b: Double) -> String {
            String(format: "#%02x%02x%02x", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
        }
        return (hex(bgR, bgG, bgB), hex(fR, fG, fB))
    }

    private static func lanIPv4() -> String? {
        var addrList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrList) == 0, let first = addrList else { return nil }
        defer { freeifaddrs(addrList) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        var fallback: String?
        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0,
                  let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let ok = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                var a = $0.pointee.sin_addr
                return inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN)) != nil
            }
            guard ok else { continue }
            let ip = String(cString: buf)
            guard !ip.hasPrefix("169.254.") else { continue }
            let iface = String(cString: ptr.pointee.ifa_name)
            if iface == "en0" || iface == "en1" { return ip }
            if fallback == nil { fallback = ip }
        }
        return fallback
    }

    private static func generateQR(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 9, y: 9))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 216, height: 216))
    }

    func start() {
        if appIconPNG == nil {
            appIconPNG = Self.renderLogoPNG(maxEdge: 160)
        }
        guard listener == nil else { return }
        guard let ip = Self.lanIPv4() else {
            sessionStatus = "No local network connection"
            return
        }
        sessionStatus = "Starting remote…"
        token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params, on: .any) else {
            token = ""
            sessionStatus = "Unable to start remote"
            return
        }
        listener = l
        l.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.listener === l else { return }
                if case .ready = state, let port = l.port?.rawValue {
                    let url = "http://\(ip):\(port)/?t=\(self.token)"
                    self.urlString = url
                    self.qrImage = Self.generateQR(for: url)
                    self.isRunning = true
                    self.sessionStatus = "Waiting for a controller"
                    self.monitorPresence()
                } else if case .failed = state {
                    self.stop()
                    self.sessionStatus = "Unable to start remote"
                }
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        l.start(queue: queue)
    }

    func stop() {
        presenceTask?.cancel()
        presenceTask = nil
        presence.reset()
        pairingLimit.reset()
        connectedClients = 0
        sessionStatus = "Remote stopped"
        streamRegistry.terminateAll()
        onPrivateListeningChanged?(false)
        token = ""
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        isRunning = false
        urlString = ""
        qrImage = nil
        clearArtwork()
    }

    nonisolated private static func buildWAVHeader(pcmBytes: UInt32) -> Data {
        var h = Data(capacity: 44)
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { h.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { h.append(contentsOf: $0) }
        }
        h.append(contentsOf: "RIFF".utf8)
        appendU32(36 &+ pcmBytes)
        h.append(contentsOf: "WAVE".utf8)
        h.append(contentsOf: "fmt ".utf8)
        appendU32(16)       // PCM fmt chunk size
        appendU16(1)        // PCM format
        appendU16(2)        // 2 channels (stereo)
        appendU32(48_000)   // 48 kHz
        appendU32(192_000)  // 48000 * 2 * 2 bytes/sec
        appendU16(4)        // block align
        appendU16(16)       // 16-bit
        h.append(contentsOf: "data".utf8)
        appendU32(pcmBytes)
        return h
    }

    nonisolated private static func parseRange(_ raw: String?, totalSize: Int64) -> (start: Int64, end: Int64, isPartial: Bool) {
        guard let raw else { return (0, totalSize - 1, false) }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleaned.hasPrefix("bytes=") else { return (0, totalSize - 1, false) }
        let spec = String(cleaned.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let pieces = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 2 else { return (0, totalSize - 1, false) }

        let sStr = pieces[0].trimmingCharacters(in: .whitespaces)
        let eStr = pieces[1].trimmingCharacters(in: .whitespaces)
        var start: Int64 = 0
        var end: Int64 = totalSize - 1
        if sStr.isEmpty, let suffixLen = Int64(eStr), suffixLen > 0 {
            start = max(0, totalSize - suffixLen)
        } else {
            start = Int64(sStr) ?? 0
            if !eStr.isEmpty, let parsedEnd = Int64(eStr) {
                end = min(totalSize - 1, parsedEnd)
            }
        }
        start = max(0, min(totalSize - 1, start))
        end = max(start, min(totalSize - 1, end))
        return (start, end, true)
    }

    nonisolated private static func streamLosslessWAV(
        conn: NWConnection,
        method: String,
        rangeHeader: String?,
        fromSec: Double,
        info: AudioStreamInfo,
        registry: ActiveProcessRegistry
    ) {
        guard let ffmpeg = ffmpegExecutable else {
            let msg = Data("ffmpeg unavailable".utf8)
            let hdr = "HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\nContent-Length: \(msg.count)\r\nConnection: close\r\n\r\n"
            var payload = Data(hdr.utf8)
            payload.append(msg)
            conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        let safeFrom = max(0.0, min(max(0.0, info.duration - 0.5), fromSec))
        let remainingSec = max(1.0, info.duration - safeFrom)
        let bytesPerSec = 192_000.0
        let rawPCMBytes = min(Int64(UInt32.max) - 64, (Int64((remainingSec * bytesPerSec).rounded()) / 4) * 4)
        let totalSize = 44 + rawPCMBytes
        let wavHeader = buildWAVHeader(pcmBytes: UInt32(rawPCMBytes))
        let range = parseRange(rangeHeader, totalSize: totalSize)
        let contentLen = range.end - range.start + 1

        var hdr = range.isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        hdr += "Content-Type: audio/wav\r\n"
        hdr += "Accept-Ranges: bytes\r\n"
        if range.isPartial {
            hdr += "Content-Range: bytes \(range.start)-\(range.end)/\(totalSize)\r\n"
        }
        hdr += "Content-Length: \(contentLen)\r\n"
        hdr += "Cache-Control: no-store\r\n"
        hdr += "Connection: close\r\n\r\n"

        if method == "HEAD" {
            conn.send(content: Data(hdr.utf8), completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        // Pure header probe (e.g. iOS Safari's `Range: bytes=0-1`): reply in <1 ms without spawning ffmpeg.
        if range.end < 44 {
            var payload = Data(hdr.utf8)
            payload.append(wavHeader.subdata(in: Int(range.start)..<(Int(range.end) + 1)))
            conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        let cancelFlag = StreamCancelFlag()
        conn.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                cancelFlag.cancel()
            default:
                break
            }
        }

        Task.detached(priority: .userInitiated) {
            var prefix = Data(hdr.utf8)
            if range.start < 44 {
                prefix.append(wavHeader.subdata(in: Int(range.start)..<44))
            }

            func sendSync(_ chunk: Data) -> Bool {
                guard !cancelFlag.isCancelled else { return false }
                let sem = DispatchSemaphore(value: 0)
                var ok = true
                conn.send(content: chunk, completion: .contentProcessed { err in
                    if err != nil { ok = false }
                    sem.signal()
                })
                sem.wait()
                return ok && !cancelFlag.isCancelled
            }

            guard sendSync(prefix) else {
                conn.cancel()
                return
            }

            let pcmStart = max(Int64(0), range.start - 44)
            var pcmRemaining = (range.end + 1) - max(Int64(44), range.start)
            let seekSec = safeFrom + Double(pcmStart) / bytesPerSec

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpeg)
            var args = [
                "-hide_banner", "-loglevel", "error", "-nostdin",
                "-ss", String(format: "%.3f", seekSec),
                "-i", info.mediaPath,
                "-vn", "-sn", "-dn"
            ]
            if let aIdx = info.audioFFIndex {
                args += ["-map", "0:\(aIdx)"]
            } else {
                args += ["-map", "0:a:0"]
            }
            if pcmRemaining <= 512 * 1024 {
                let span = max(0.5, Double(pcmRemaining) / bytesPerSec + 0.35)
                args += ["-t", String(format: "%.3f", span)]
            }
            args += [
                "-ac", "2",
                "-ar", "48000",
                "-c:a", "pcm_s16le",
                "-f", "s16le",
                "pipe:1"
            ]
            proc.arguments = args
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice

            registry.add(proc)
            cancelFlag.attach(proc)
            defer {
                registry.remove(proc)
                if proc.isRunning { proc.terminate() }
                try? outPipe.fileHandleForReading.close()
            }

            do {
                try proc.run()
            } catch {
                conn.cancel()
                return
            }

            let reader = outPipe.fileHandleForReading
            while pcmRemaining > 0 && !cancelFlag.isCancelled {
                let want = Int(min(Int64(32_768), pcmRemaining))
                let chunk = (try? reader.read(upToCount: want)) ?? Data()
                if chunk.isEmpty {
                    if pcmRemaining <= 96_000 {
                        _ = sendSync(Data(count: Int(pcmRemaining)))
                    }
                    break
                }
                if !sendSync(chunk) { break }
                pcmRemaining -= Int64(chunk.count)
            }
            conn.cancel()
        }
    }

    private func monitorPresence() {
        presenceTask?.cancel()
        presenceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled, isRunning else { return }
                let wasListening = presence.isListening
                presence.prune(retainListening: streamRegistry.hasActiveProcesses)
                if wasListening && !presence.isListening {
                    streamRegistry.terminateAll()
                    onPrivateListeningChanged?(false)
                }
                updatePresenceStatus()
            }
        }
    }

    private func updatePresenceStatus() {
        let count = presence.count
        let status = count == 0 ? "Waiting for a controller" :
            (count == 1 ? "1 controller connected" : "\(count) controllers connected")
        if connectedClients != count { connectedClients = count }
        if sessionStatus != status { sessionStatus = status }
    }

    nonisolated private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        let deadline = DispatchSource.makeTimerSource(queue: queue)
        deadline.schedule(deadline: .now() + .seconds(5))
        deadline.setEventHandler { conn.cancel() }
        deadline.activate()
        receiveRemoteHeader(conn, accumulated: Data(), deadline: deadline)
    }

    nonisolated private func receiveRemoteHeader(_ conn: NWConnection, accumulated: Data,
                                                  deadline: any DispatchSourceTimer) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: CouchRemoteRequest.maximumHeaderBytes) { [weak self] data, _, complete, error in
            guard let self, error == nil else { deadline.cancel(); conn.cancel(); return }
            var buffer = accumulated
            if let data { buffer.append(data) }
            guard buffer.count <= CouchRemoteRequest.maximumHeaderBytes else { deadline.cancel(); conn.cancel(); return }
            guard buffer.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if complete { deadline.cancel(); conn.cancel() }
                else { self.receiveRemoteHeader(conn, accumulated: buffer, deadline: deadline) }
                return
            }
            deadline.cancel()
            guard let request = CouchRemoteRequest(buffer) else { conn.cancel(); return }
            let method = request.method
            let path = request.path
            let query = request.query
            let rangeHeader = request.range
            Task { @MainActor [weak self] in
                guard let self else { conn.cancel(); return }
                guard !self.token.isEmpty, query["t"] == self.token else {
                    let peer: String
                    if case let .hostPort(host, _) = conn.endpoint { peer = String(describing: host) }
                    else { peer = "unknown" }
                    let showPairing = self.pairingLimit.recordFailure(from: peer)
                    let status = showPairing ? "403 Forbidden" : "429 Too Many Requests"
                    let message = showPairing ? "Scan the QR code in Mavlo to pair." : "Wait before retrying pairing."
                    self.sendResponse(status: status, contentType: "text/plain", body: Data(message.utf8), on: conn)
                    return
                }
                guard request.allowedMethod else {
                    self.sendResponse(status: "405 Method Not Allowed", contentType: "text/plain", body: Data(), on: conn)
                    return
                }
                if path == "/api/state" || path == "/api/cmd" {
                    self.presence.touch(request.clientID)
                    self.updatePresenceStatus()
                }
                if path == "/" {
                    self.sendResponse(status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(Self.remoteHTML(token: self.token).utf8), on: conn)
                } else if path == "/api/icon" {
                    if let png = self.appIconPNG {
                        self.sendResponse(status: "200 OK", contentType: "image/png", body: png, cacheControl: "private, max-age=600", on: conn)
                    } else {
                        self.sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data(), on: conn)
                    }
                } else if path == "/api/artwork" {
                    if let art = self.artworkData {
                        self.sendResponse(status: "200 OK", contentType: self.artworkContentType, body: art, cacheControl: "private, max-age=120", on: conn)
                    } else {
                        self.sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data(), on: conn)
                    }
                } else if path == "/api/listen.wav" {
                    guard let info = self.audioStreamProvider?(), info.duration > 1 else {
                        self.sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Private listening requires a local file.".utf8), on: conn)
                        return
                    }
                    let fromSec = Double(query["from"] ?? "0") ?? 0.0
                    let reg = self.streamRegistry
                    Self.streamLosslessWAV(
                        conn: conn,
                        method: method,
                        rangeHeader: rangeHeader,
                        fromSec: fromSec,
                        info: info,
                        registry: reg
                    )
                } else if path == "/api/state" {
                    var snap = self.stateProvider?() ?? StateSnapshot(title: "Mavlo", time: 0, duration: 0, paused: true, volume: 100, muted: false, speed: 1, subsVisible: false, bitstream: false, skipLabel: "")
                    snap.hasArtwork = self.artworkData != nil
                    snap.artworkVersion = self.artworkVersion
                    snap.bgColor = self.paletteBgHex
                    snap.accentColor = self.paletteAccentHex
                    let body = (try? JSONEncoder().encode(snap)) ?? Data("{}".utf8)
                    self.sendResponse(status: "200 OK", contentType: "application/json", body: body, on: conn)
                } else if path == "/api/cmd" {
                    guard request.commandIsValid, let action = query["a"] else {
                        self.sendResponse(status: "400 Bad Request", contentType: "text/plain", body: Data(), on: conn)
                        return
                    }
                    if action == "listen" {
                        let wasListening = self.presence.isListening
                        self.presence.listen(request.clientID, active: query["v"] == "1" || query["v"] == "true")
                        if wasListening != self.presence.isListening {
                            if !self.presence.isListening { self.streamRegistry.terminateAll() }
                            self.onPrivateListeningChanged?(self.presence.isListening)
                        }
                    } else {
                        self.onCommand?(action, query["v"])
                    }
                    self.sendResponse(status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8), on: conn)
                } else {
                    self.sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8), on: conn)
                }
            }
        }
    }

    private func sendResponse(status: String, contentType: String, body: Data, cacheControl: String = "no-store", on conn: NWConnection) {
        var hdr = "HTTP/1.1 \(status)\r\n"
        hdr += "Content-Type: \(contentType)\r\n"
        hdr += "Content-Length: \(body.count)\r\n"
        hdr += "Cache-Control: \(cacheControl)\r\n"
        hdr += "Connection: close\r\n\r\n"
        var payload = Data(hdr.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }

    private static func remoteHTML(token: String) -> String {
        """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <meta name="apple-mobile-web-app-capable" content="yes">
        <meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
        <meta name="theme-color" id="themeColor" content="#0c0e13">
        <link rel="apple-touch-icon" href="/api/icon?t=\(token)">
        <title>Mavlo</title>
        <style>
        :root{--bg:#0c0e13;--accent:#f2f3f5}
        *{box-sizing:border-box;-webkit-tap-highlight-color:transparent;user-select:none;-webkit-user-select:none;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display","SF Pro Text",sans-serif}
        html,body{margin:0;padding:0;min-height:100svh;background:var(--bg);color:#fff;overflow-x:hidden;transition:background-color .7s ease}
        body{position:relative;display:flex;flex-direction:column}
        .ambient{position:fixed;inset:-48px;z-index:0;pointer-events:none;overflow:hidden;background:var(--bg);transition:background-color .7s ease}
        .ambient img{width:100%;height:100%;object-fit:cover;transform:scale(1.22);filter:blur(56px) saturate(1.7) brightness(.44);opacity:0;transition:opacity .8s ease}
        .ambient img.ready{opacity:1}
        .ambient::after{content:"";position:absolute;inset:0;background:linear-gradient(180deg,rgba(8,10,14,.14) 0%,rgba(8,10,14,.42) 48%,rgba(8,10,14,.76) 100%)}
        .hero{position:relative;z-index:1;width:100%;height:clamp(210px,33svh,290px);flex-shrink:0;overflow:hidden}
        .hero-art{position:absolute;inset:0;width:100%;height:100%;object-fit:cover;object-position:center 20%;opacity:0;transition:opacity .65s ease;-webkit-mask-image:linear-gradient(to bottom,#000 46%,rgba(0,0,0,.76) 74%,transparent 100%);mask-image:linear-gradient(to bottom,#000 46%,rgba(0,0,0,.76) 74%,transparent 100%)}
        .hero-art.ready{opacity:1}
        .hero-shade{position:absolute;inset:0;background:linear-gradient(180deg,rgba(0,0,0,.46) 0%,rgba(0,0,0,.04) 38%,transparent 72%);pointer-events:none}
        .topbar{position:relative;z-index:2;display:flex;align-items:center;justify-content:space-between;padding:max(14px,env(safe-area-inset-top)) 20px 0}
        .brand{display:flex;align-items:center;gap:9px}
        .brand img{height:28px;width:auto;max-width:120px;object-fit:contain;filter:drop-shadow(0 2px 10px rgba(0,0,0,.45))}
        .brand span{font-size:16px;font-weight:600;letter-spacing:-.25px;color:rgba(255,255,255,.94);text-shadow:0 1px 8px rgba(0,0,0,.45)}
        .speed-tag{display:none;font-size:12px;font-weight:600;font-variant-numeric:tabular-nums;color:rgba(255,255,255,.86);background:rgba(255,255,255,.14);backdrop-filter:blur(20px);-webkit-backdrop-filter:blur(20px);padding:4px 10px;border-radius:999px}
        .main{position:relative;z-index:2;flex:1;display:flex;flex-direction:column;justify-content:space-between;padding:12px 24px max(26px,env(safe-area-inset-bottom));gap:20px}
        .now-playing{display:flex;flex-direction:column;gap:4px}
        h1{margin:0;font-size:25px;font-weight:700;letter-spacing:-.5px;line-height:1.18;color:rgba(255,255,255,.97);text-shadow:0 2px 14px rgba(0,0,0,.3);display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
        .subline{font-size:13.5px;font-weight:500;color:rgba(255,255,255,.64);min-height:18px}
        .scrubber{margin-top:16px}
        input[type=range]{-webkit-appearance:none;appearance:none;width:100%;height:6px;border-radius:999px;background:rgba(255,255,255,.18);outline:none;margin:0;cursor:pointer}
        input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;appearance:none;width:18px;height:18px;border-radius:50%;background:#fff;box-shadow:0 2px 8px rgba(0,0,0,.38);border:none;transition:transform .12s ease}
        input[type=range]:active::-webkit-slider-thumb{transform:scale(1.22)}
        .times{display:flex;justify-content:space-between;margin-top:8px;font-size:12px;font-weight:500;font-variant-numeric:tabular-nums;color:rgba(255,255,255,.58)}
        #skip{display:none;align-self:flex-start;margin-top:12px;padding:9px 16px;border-radius:999px;border:none;background:rgba(255,255,255,.92);color:#0b0d12;font-size:13px;font-weight:600;letter-spacing:-.1px;box-shadow:0 6px 20px rgba(0,0,0,.28);cursor:pointer;transition:transform .12s ease}
        #skip:active{transform:scale(.95)}
        .transport{display:flex;align-items:center;justify-content:space-between;max-width:348px;width:100%;margin:0 auto;padding:4px 0}
        .icon-btn{border:none;background:transparent;color:rgba(255,255,255,.92);width:50px;height:50px;border-radius:50%;display:flex;align-items:center;justify-content:center;cursor:pointer;transition:transform .12s ease,background-color .15s ease;padding:0}
        .icon-btn:active{transform:scale(.88);background:rgba(255,255,255,.14)}
        .play-btn{width:74px;height:74px;border-radius:50%;border:1px solid rgba(255,255,255,.16);background:rgba(255,255,255,.16);backdrop-filter:blur(24px);-webkit-backdrop-filter:blur(24px);color:#fff;display:flex;align-items:center;justify-content:center;cursor:pointer;box-shadow:0 10px 30px rgba(0,0,0,.26);transition:transform .12s ease,background-color .15s ease;padding:0}
        .play-btn:active{transform:scale(.91);background:rgba(255,255,255,.26)}
        .bottom-controls{display:flex;flex-direction:column;gap:16px}
        .listen-bar{display:none;align-items:center;justify-content:space-between;padding:9px 14px;border-radius:14px;background:rgba(255,255,255,.10);border:1px solid rgba(255,255,255,.14);backdrop-filter:blur(20px);-webkit-backdrop-filter:blur(20px);font-size:12px;font-weight:500;color:rgba(255,255,255,.88)}
        .listen-bar.show{display:flex}
        .resync-btn{border:none;background:rgba(255,255,255,.16);color:#fff;font-size:11.5px;font-weight:600;padding:5px 10px;border-radius:999px;cursor:pointer}
        .resync-btn:active{transform:scale(.94)}
        .vol-wrap{display:flex;flex-direction:column;gap:6px;transition:opacity .25s ease}
        .vol-wrap.dim{opacity:.42}
        .vol-row{display:flex;align-items:center;gap:12px}
        .vol-ic{width:17px;height:17px;flex-shrink:0;color:rgba(255,255,255,.62)}
        .vol-cap{display:flex;justify-content:space-between;align-items:center;font-size:11.5px;font-weight:500;color:rgba(255,255,255,.52);min-height:0}
        .actions{display:grid;grid-template-columns:repeat(4,1fr);gap:9px}
        .actions.three{grid-template-columns:repeat(3,1fr)}
        .pill{border:1px solid rgba(255,255,255,.12);background:rgba(255,255,255,.10);backdrop-filter:blur(24px);-webkit-backdrop-filter:blur(24px);color:rgba(255,255,255,.90);border-radius:16px;padding:12px 6px;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:6px;font-size:11.5px;font-weight:600;letter-spacing:-.1px;cursor:pointer;transition:transform .12s ease,background-color .18s ease,color .18s ease,border-color .18s ease}
        .pill svg{width:19px;height:19px;display:block}
        .pill:active{transform:scale(.94)}
        .pill.on{background:rgba(255,255,255,.92);border-color:rgba(255,255,255,.95);color:#0b0d12}
        :focus-visible{outline:3px solid #ff942b;outline-offset:4px}
        button:disabled,input:disabled{opacity:.48;cursor:default}
        .connection-status{font-size:13px;text-align:center;padding:6px 12px;color:#fff}
        @media(prefers-reduced-motion:reduce){*,*::before,*::after{animation:none!important;transition:none!important;scroll-behavior:auto!important}}
        </style></head><body>
        <div class="connection-status" id="connectionStatus" role="status" aria-live="polite">Connecting…</div>
        <div class="ambient"><img id="ambArt" alt=""></div>
        <audio id="listenAudio" playsinline preload="auto"></audio>
        <header class="hero">
          <img id="heroArt" class="hero-art" alt="">
          <div class="hero-shade"></div>
          <div class="topbar">
            <div class="brand">
              <img src="/api/icon?t=\(token)" alt="Mavlo" onerror="this.style.display='none'">
              <span>Mavlo</span>
            </div>
            <div class="speed-tag" id="spd"></div>
          </div>
        </header>
        <main class="main">
          <section class="now-playing">
            <h1 id="title">Now Playing</h1>
            <div class="subline" id="subline"></div>
            <div class="scrubber">
              <input id="scrub" type="range" min="0" max="100" value="0" step="1" aria-label="Seek">
              <div class="times"><span id="t0">0:00</span><span id="t1">-0:00</span></div>
            </div>
            <button id="skip" onclick="cmd('skip')">Skip</button>
          </section>
          <section class="transport">
            <button class="icon-btn" onclick="cmd('chap',-1)" aria-label="Previous Chapter">
              <svg width="22" height="22" viewBox="0 0 24 24" fill="currentColor" style="display:block"><rect x="4" y="5" width="2.4" height="14" rx="1.2"/><path d="M19 6.4a1.2 1.2 0 0 0-1.86-1l-8.8 5.6a1.2 1.2 0 0 0 0 2l8.8 5.6A1.2 1.2 0 0 0 19 17.6V6.4z"/></svg>
            </button>
            <button class="icon-btn" onclick="cmd('seek',-10)" aria-label="Rewind 10 seconds">
              <svg width="34" height="34" viewBox="0 0 32 32" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" style="display:block"><path d="M15.4 7.8 A10.2 10.2 0 1 1 7.6 12.2"/><path d="M18.0 4.8 L14.4 7.8 L18.0 10.8"/><text x="16" y="21.4" text-anchor="middle" fill="currentColor" stroke="none" font-size="9.4" font-weight="700" letter-spacing="-0.4" font-family="-apple-system,SF Pro Rounded,sans-serif">10</text></svg>
            </button>
            <button id="pp" class="play-btn" onclick="cmd('toggle')" aria-label="Play or Pause"></button>
            <button class="icon-btn" onclick="cmd('seek',10)" aria-label="Forward 10 seconds">
              <svg width="34" height="34" viewBox="0 0 32 32" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" style="display:block"><path d="M16.6 7.8 A10.2 10.2 0 1 0 24.4 12.2"/><path d="M14.0 4.8 L17.6 7.8 L14.0 10.8"/><text x="16" y="21.4" text-anchor="middle" fill="currentColor" stroke="none" font-size="9.4" font-weight="700" letter-spacing="-0.4" font-family="-apple-system,SF Pro Rounded,sans-serif">10</text></svg>
            </button>
            <button class="icon-btn" onclick="cmd('chap',1)" aria-label="Next Chapter">
              <svg width="22" height="22" viewBox="0 0 24 24" fill="currentColor" style="display:block"><rect x="17.6" y="5" width="2.4" height="14" rx="1.2"/><path d="M5 6.4a1.2 1.2 0 0 1 1.86-1l8.8 5.6a1.2 1.2 0 0 1 0 2l-8.8 5.6A1.2 1.2 0 0 1 5 17.6V6.4z"/></svg>
            </button>
          </section>
          <section class="bottom-controls">
            <div class="listen-bar" id="listenBar">
              <span id="listenStatus">Headphones · 48 kHz Lossless</span>
              <button class="resync-btn" onclick="resyncListen()">Re-sync</button>
            </div>
            <div class="vol-wrap" id="volWrap">
              <div class="vol-cap"><span id="vl">Volume</span><span id="volHint"></span></div>
              <div class="vol-row">
                <svg class="vol-ic" viewBox="0 0 24 24" fill="currentColor"><path d="M4.5 9.2h3.4l4.5-3.8c.7-.6 1.6-.1 1.6.8v11.6c0 .9-.9 1.4-1.6.8l-4.5-3.8H4.5c-.8 0-1.5-.7-1.5-1.5v-2.6c0-.8.7-1.5 1.5-1.5z"/></svg>
                <input id="vol" type="range" min="0" max="100" value="100" step="1" aria-label="Volume">
                <svg class="vol-ic" viewBox="0 0 24 24" fill="currentColor"><path d="M3.5 9.2h3.1l4.2-3.6c.6-.5 1.5-.1 1.5.7v11.4c0 .8-.9 1.2-1.5.7l-4.2-3.6H3.5c-.8 0-1.5-.7-1.5-1.5v-2.6c0-.8.7-1.5 1.5-1.5z"/><path d="M15.4 8.5a1 1 0 0 1 1.4 0 5 5 0 0 1 0 7 1 1 0 1 1-1.4-1.4 3 3 0 0 0 0-4.2 1 1 0 0 1 0-1.4z"/><path d="M18.3 5.7a1 1 0 0 1 1.4 0 9 9 0 0 1 0 12.6 1 1 0 1 1-1.4-1.4 7 7 0 0 0 0-9.8 1 1 0 0 1 0-1.4z"/></svg>
              </div>
            </div>
            <div class="actions" id="actionsGrid">
              <button class="pill" id="muteb" onclick="cmd('mute')">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M11 5L6 9H3v6h3l5 4V5z" fill="currentColor" stroke="none"/><line x1="22" y1="9" x2="16" y2="15"/><line x1="16" y1="9" x2="22" y2="15"/></svg>
                <span>Mute</span>
              </button>
              <button class="pill" id="subb" onclick="cmd('sub')">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="5" width="18" height="14" rx="3"/><line x1="7" y1="12" x2="13" y2="12"/><line x1="15.5" y1="12" x2="17" y2="12"/><line x1="7" y1="15.5" x2="11" y2="15.5"/><line x1="13.5" y1="15.5" x2="17" y2="15.5"/></svg>
                <span>Subs</span>
              </button>
              <button class="pill" onclick="cmd('audio')">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><line x1="4" y1="10" x2="4" y2="14"/><line x1="8" y1="7" x2="8" y2="17"/><line x1="12" y1="4" x2="12" y2="20"/><line x1="16" y1="7" x2="16" y2="17"/><line x1="20" y1="10" x2="20" y2="14"/></svg>
                <span>Audio</span>
              </button>
              <button class="pill" id="listenb" onclick="toggleListen()">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M4 13a8 8 0 0 1 16 0"/><rect x="3" y="13" width="4" height="6.5" rx="2"/><rect x="17" y="13" width="4" height="6.5" rx="2"/></svg>
                <span>Listen</span>
              </button>
            </div>
          </section>
        </main>
        <script>
        const T="\(token)";
        const SVG_PLAY='<svg width="32" height="32" viewBox="0 0 24 24" fill="currentColor" style="display:block"><path d="M7.4 6.2C7.4 5.1 8.6 4.4 9.5 5.0L18.7 10.8C19.6 11.35 19.6 12.65 18.7 13.2L9.5 19.0C8.6 19.6 7.4 18.9 7.4 17.8Z"/></svg>';
        const SVG_PAUSE='<svg width="28" height="28" viewBox="0 0 24 24" fill="currentColor" style="display:block"><rect x="5.5" y="4.5" width="4.4" height="15" rx="1.6"/><rect x="14.1" y="4.5" width="4.4" height="15" rx="1.6"/></svg>';
        let drag=false,vdrag=false,dur=0,artVer=-1,lastPaused=null,accent="#f2f3f5";
        let latestState=null,listening=false,streamBase=0,streamTrack="",streamStartedAt=0;
        const fmt=s=>{s=Math.max(0,Math.floor(s));const h=Math.floor(s/3600),m=Math.floor((s%3600)/60),x=s%60;return h?h+":"+String(m).padStart(2,"0")+":"+String(x).padStart(2,"0"):m+":"+String(x).padStart(2,"0")};
        const paintRange=el=>{const pct=Math.max(0,Math.min(100,((el.value-el.min)/(Math.max(1,el.max-el.min)))*100));el.style.background=`linear-gradient(90deg,${accent} 0%,${accent} ${pct}%,rgba(255,255,255,.18) ${pct}%)`};
        const C=(()=>{try{let id=sessionStorage.getItem("mavloRemoteClient");if(!id){id=Math.random().toString(36).slice(2)+Date.now().toString(36);sessionStorage.setItem("mavloRemoteClient",id)}return id}catch(e){return Math.random().toString(36).slice(2)}})();
        let connected=false,polling=false,passThrough=false;
        const status=document.getElementById("connectionStatus");
        function connection(ok,message){
          const changed=status.textContent!==message;connected=ok;if(changed)status.textContent=message;
          document.querySelectorAll("button,input[type=range]").forEach(el=>el.disabled=!ok||(el.id==="vol"&&passThrough));
        }
        async function remoteFetch(path,options={}){
          const controller=new AbortController();const timeout=setTimeout(()=>controller.abort(),4500);
          try{return await fetch(path,{...options,cache:"no-store",signal:controller.signal})}finally{clearTimeout(timeout)}
        }
        const cmd=async(a,v)=>{
          if(!connected)return;
          try{const response=await remoteFetch(`/api/cmd?t=${T}&c=${C}&a=${a}${v!==undefined?"&v="+encodeURIComponent(v):""}`,{method:"POST"});
          if(!response.ok){connection(false,response.status===403?"Pair again using the Mac QR code":"Command failed. Reconnecting…");return}
          setTimeout(poll,110)}catch(e){connection(false,"Connection lost. Reconnecting…")}
        };
        const sc=document.getElementById("scrub"),vo=document.getElementById("vol"),pp=document.getElementById("pp");
        const heroArt=document.getElementById("heroArt"),ambArt=document.getElementById("ambArt");
        const listenEl=document.getElementById("listenAudio"),listenBtn=document.getElementById("listenb");
        const listenBar=document.getElementById("listenBar"),listenStatus=document.getElementById("listenStatus");
        const volWrap=document.getElementById("volWrap"),volHint=document.getElementById("volHint");
        const actionsGrid=document.getElementById("actionsGrid");
        pp.innerHTML=SVG_PAUSE;
        sc.oninput=()=>{drag=true;paintRange(sc);document.getElementById("t0").textContent=fmt(sc.value);document.getElementById("t1").textContent="-"+fmt(Math.max(0,dur-sc.value))};
        sc.onchange=()=>{drag=false;cmd("seekTo",sc.value)};
        vo.oninput=()=>{vdrag=true;paintRange(vo)};
        vo.onchange=()=>{vdrag=false;cmd("vol",vo.value)};
        function updateMediaSession(d){
          if(!("mediaSession" in navigator)||!d)return;
          const art=d.hasArtwork?[{src:`/api/artwork?t=${T}&v=${d.artworkVersion}`,sizes:"1280x720",type:"image/jpeg"}]:[{src:`/api/icon?t=${T}`,sizes:"160x160",type:"image/png"}];
          navigator.mediaSession.metadata=new MediaMetadata({title:d.title||"Mavlo",artist:d.subtitle||"Mavlo Remote",artwork:art});
          try{
            navigator.mediaSession.setActionHandler("play",()=>cmd("play"));
            navigator.mediaSession.setActionHandler("pause",()=>cmd("pause"));
            navigator.mediaSession.setActionHandler("seekbackward",()=>cmd("seek",-10));
            navigator.mediaSession.setActionHandler("seekforward",()=>cmd("seek",10));
          }catch(e){}
        }
        function startListenStream(fromTime){
          const base=Math.max(0,fromTime);
          streamBase=base;
          streamTrack=latestState?(latestState.audioTrackID||""):"";
          streamStartedAt=performance.now();
          listenEl.src=`/api/listen.wav?t=${T}&from=${base.toFixed(3)}&k=${Date.now()}`;
          listenEl.playbackRate=(latestState&&latestState.speed)?latestState.speed:1.0;
          if(!latestState||!latestState.paused){
            listenEl.play().catch(()=>{});
          }
          listenStatus.textContent="Headphones · 48 kHz Lossless";
        }
        function toggleListen(){
          if(listening){
            listening=false;
            listenEl.pause();
            listenEl.removeAttribute("src");
            listenEl.load();
            listenBtn.classList.remove("on");
            listenBar.classList.remove("show");
            volWrap.classList.remove("dim");
            volHint.textContent="";
            cmd("listen",0);
            return;
          }
          try{if(navigator.audioSession)navigator.audioSession.type="playback";}catch(e){}
          listening=true;
          listenBtn.classList.add("on");
          listenBar.classList.add("show");
          volWrap.classList.add("dim");
          volHint.textContent="Use iPhone buttons for headphone volume";
          const lead=(latestState&&!latestState.paused)?0.22:0.0;
          const base=latestState?(latestState.time+lead):0;
          startListenStream(base);
          updateMediaSession(latestState);
          cmd("listen",1);
        }
        function resyncListen(){
          if(!listening||!latestState)return;
          startListenStream(latestState.time+(latestState.paused?0:0.22));
        }
        function syncListenToState(d,rttSec){
          if(!listening||!d)return;
          const spd=d.speed||1.0;
          if(d.paused){
            if(!listenEl.paused)listenEl.pause();
            listenStatus.textContent="Headphones · Paused";
            return;
          }
          if((d.audioTrackID||"")!==streamTrack){
            startListenStream(d.time+0.22);
            return;
          }
          if(listenEl.paused){
            listenEl.play().catch(()=>{});
          }
          const sinceStart=performance.now()-streamStartedAt;
          if(sinceStart<900||listenEl.readyState<2)return;
          const target=d.time+(rttSec*0.5)*spd;
          const actual=streamBase+(listenEl.currentTime||0);
          const drift=target-actual;
          if(Math.abs(drift)>0.70){
            startListenStream(target+0.20);
          }else if(Math.abs(drift)>0.045){
            const adj=Math.max(0.94,Math.min(1.06,1+drift*0.22));
            listenEl.playbackRate=spd*adj;
            listenStatus.textContent="Headphones · Syncing…";
          }else{
            listenEl.playbackRate=spd;
            listenStatus.textContent="Headphones · 48 kHz Lossless";
          }
        }
        window.addEventListener("pagehide",()=>{
          if(listening){
            navigator.sendBeacon(`/api/cmd?t=${T}&c=${C}&a=listen&v=0`);
          }
        });
        function loadArt(v){
          const src=`/api/artwork?t=${T}&v=${v}`;
          heroArt.onload=()=>heroArt.classList.add("ready");
          ambArt.onload=()=>ambArt.classList.add("ready");
          heroArt.src=src;
          ambArt.src=src;
        }
        async function poll(){if(polling)return;polling=true;try{const t0=performance.now();const r=await remoteFetch(`/api/state?t=${T}&c=${C}`);if(!r.ok){connection(false,r.status===403?"Pair again using the Mac QR code":"Remote unavailable. Reconnecting…");return}const d=await r.json();const rtt=(performance.now()-t0)/1000;latestState=d;dur=d.duration||0;
        passThrough=!!d.bitstream;connection(true,d.paused?"Connected · Paused":"Connected · Playing");pp.setAttribute("aria-label",d.paused?"Play":"Pause");
        document.getElementById("title").textContent=d.title||"Mavlo";
        document.getElementById("subline").textContent=d.subtitle||"";
        if(d.bgColor){document.documentElement.style.setProperty("--bg",d.bgColor);document.getElementById("themeColor").setAttribute("content",d.bgColor)}
        if(d.accentColor){accent=d.accentColor;document.documentElement.style.setProperty("--accent",accent)}
        if(d.hasArtwork&&d.artworkVersion!==artVer){artVer=d.artworkVersion;loadArt(artVer);if(listening)updateMediaSession(d)}
        if(lastPaused!==!!d.paused){lastPaused=!!d.paused;pp.innerHTML=lastPaused?SVG_PLAY:SVG_PAUSE}
        const canL=!!d.canListen;
        listenBtn.style.display=canL?"flex":"none";
        actionsGrid.classList.toggle("three",!canL);
        const spdEl=document.getElementById("spd");
        if(d.speed&&Math.abs(d.speed-1)>0.01){spdEl.style.display="block";spdEl.textContent=Number(d.speed.toFixed(2))+"×"}else{spdEl.style.display="none"}
        if(!drag&&dur>0){sc.max=Math.floor(dur);sc.value=Math.floor(d.time||0);paintRange(sc);document.getElementById("t0").textContent=fmt(d.time||0);document.getElementById("t1").textContent="-"+fmt(Math.max(0,dur-(d.time||0)))}
        if(!vdrag){const volVal=Math.round(d.volume||0);vo.disabled=!!d.bitstream;vo.value=volVal;paintRange(vo);document.getElementById("vl").textContent=d.bitstream?"HDMI Pass-Through":(d.muted?"Muted":"")}
        document.getElementById("subb").classList.toggle("on",!!d.subsVisible);
        document.getElementById("subb").setAttribute("aria-pressed",String(!!d.subsVisible));
        document.getElementById("muteb").classList.toggle("on",!!d.muted);
        document.getElementById("muteb").setAttribute("aria-pressed",String(!!d.muted));
        const sk=document.getElementById("skip");if(d.skipLabel){sk.style.display="inline-flex";sk.textContent=d.skipLabel}else{sk.style.display="none"}
        syncListenToState(d,rtt)}catch(e){connection(false,"Connection lost. Reconnecting…")}finally{polling=false}}
        connection(false,"Connecting…");poll();setInterval(poll,750);
        </script></body></html>
        """
    }
}

// MARK: - 16. Power-Aware Battery-Saver Cinema Mode (<25% Unplugged)

enum BatteryPowerMonitor {
    static func isLowBattery() -> Bool {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return false
        }
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            guard (desc["Power Source State"] as? String) == "Battery Power" else { continue }
            let cur = desc["Current Capacity"] as? Int ?? 100
            let maxCap = max(1, desc["Max Capacity"] as? Int ?? 100)
            let pct = Double(cur) / Double(maxCap) * 100.0
            if pct < 25.0 { return true }
        }
        return false
    }
}

// MARK: - 17. Automatic Intermission Slate Detector (140m+ Epics)

actor IntermissionDetector {
    static let shared = IntermissionDetector()
    private var cacheMap = [String: Double]()

    func detect(mediaPath: String, filmKey: String, duration: Double) async -> Double? {
        guard duration >= 8400, FileManager.default.fileExists(atPath: mediaPath) else { return nil }
        if let cached = cacheMap[filmKey] { return cached > 0 ? cached : nil }
        let saved = defaults.double(forKey: "intermission." + filmKey)
        if saved < 0 { return nil }
        if saved > 0 { cacheMap[filmKey] = saved; return saved }

        let scanStart = duration * 0.42
        let scanLen = duration * 0.20
        let found: Double? = await Task.detached(priority: .background) { () -> Double? in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            task.qualityOfService = .background
            task.arguments = [
                "-nostdin", "-v", "info", "-an", "-sn", "-dn",
                "-skip_frame", "nokey",
                "-ss", String(format: "%.1f", scanStart),
                "-t", String(format: "%.1f", scanLen),
                "-i", mediaPath,
                "-vf", "blackdetect=d=1.8:pix_th=0.10",
                "-f", "null", "-"
            ]
            let errPipe = Pipe()
            task.standardOutput = FileHandle.nullDevice
            task.standardError = errPipe
            do { try task.run() } catch { return nil }
            let text = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            task.waitUntilExit()

            var bestStart: Double?
            var bestDur = 0.0
            for line in text.split(whereSeparator: \.isNewline) where line.contains("black_start:") {
                if let sm = line.firstMatch(of: /black_start:([0-9.]+)/),
                   let dm = line.firstMatch(of: /black_duration:([0-9.]+)/),
                   let st = Double(sm.1), let dur = Double(dm.1),
                   dur >= 1.8 && dur <= 35.0 && dur > bestDur {
                    bestDur = dur
                    bestStart = scanStart + st
                }
            }
            return bestStart
        }.value

        if let found {
            cacheMap[filmKey] = found
            defaults.set(found, forKey: "intermission." + filmKey)
            return found
        } else {
            cacheMap[filmKey] = -1
            defaults.set(-1.0, forKey: "intermission." + filmKey)
            return nil
        }
    }
}

// MARK: - 18. Pure-Swift Google Cast / Chromecast Sender (CastV2 TLS + Bonjour _googlecast._tcp)

struct DiscoveredChromecast: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
}

private enum CastV2Wire {
    private static func appendVarint(_ value: UInt64, to out: inout Data) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        out.append(UInt8(v))
    }

    private static func appendString(_ str: String, field: UInt8, to out: inout Data) {
        let bytes = Data(str.utf8)
        out.append((field << 3) | 2)
        appendVarint(UInt64(bytes.count), to: &out)
        out.append(bytes)
    }

    static func encode(source: String = "sender-0",
                       destination: String,
                       namespace: String,
                       json: String) -> Data {
        var body = Data()
        body.append(0x08); body.append(0x00) // protocol_version = CASTV2_1_0
        appendString(source, field: 2, to: &body)
        appendString(destination, field: 3, to: &body)
        appendString(namespace, field: 4, to: &body)
        body.append(0x28); body.append(0x00) // payload_type = STRING
        appendString(json, field: 6, to: &body)

        var lenBE = UInt32(body.count).bigEndian
        var frame = Data(bytes: &lenBE, count: 4)
        frame.append(body)
        return frame
    }

    static func decode(_ data: Data) -> (namespace: String, payload: String)? {
        var idx = 0
        var ns = ""
        var payload = ""
        func readVarint() -> UInt64? {
            var res: UInt64 = 0
            var shift: UInt64 = 0
            while idx < data.count && shift < 64 {
                let b = data[idx]; idx += 1
                res |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return res }
                shift += 7
            }
            return nil
        }
        while idx < data.count {
            guard let tag = readVarint() else { break }
            let field = tag >> 3
            let wire = tag & 0x07
            if wire == 0 {
                _ = readVarint()
            } else if wire == 2 {
                guard let len = readVarint() else { break }
                let end = idx + Int(len)
                guard end <= data.count else { break }
                let slice = data[idx..<end]
                idx = end
                if field == 4 { ns = String(decoding: slice, as: UTF8.self) }
                else if field == 6 { payload = String(decoding: slice, as: UTF8.self) }
            } else if wire == 5 {
                idx += 4
            } else if wire == 1 {
                idx += 8
            } else {
                break
            }
        }
        guard !ns.isEmpty, !payload.isEmpty else { return nil }
        return (ns, payload)
    }
}

private final class CastV2Client: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.mavlo.chromecast.tls", qos: .userInitiated)
    private var conn: NWConnection?
    private var buffer = Data()
    private var heartbeatTimer: DispatchSourceTimer?
    private var requestID = 1
    private var transportID = ""
    private var sessionID = ""
    private var mediaSessionID: Int?
    private var pendingLoad: (url: String, contentType: String, title: String, startTime: Double)?
    private var closed = false

    var onConnected: (@Sendable () -> Void)?
    var onStatus: (@Sendable (Double, Bool) -> Void)?
    var onEnded: (@Sendable () -> Void)?
    var onError: (@Sendable (String) -> Void)?

    func connectAndLoad(endpoint: NWEndpoint, streamURL: String, contentType: String, title: String, startTime: Double) {
        disconnect()
        queue.async { [weak self] in
            guard let self else { return }
            self.closed = false
            self.transportID = ""
            self.sessionID = ""
            self.mediaSessionID = nil
            self.pendingLoad = (streamURL, contentType, title, max(0, startTime))
            self.buffer.removeAll()

            let tlsOpts = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(
                tlsOpts.securityProtocolOptions,
                { _, _, complete in complete(true) },
                self.queue
            )
            let params = NWParameters(tls: tlsOpts)
            let c = NWConnection(to: endpoint, using: params)
            self.conn = c
            c.stateUpdateHandler = { [weak self] state in
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    self.sendJSON(dest: "receiver-0", ns: "urn:x-cast:com.google.cast.tp.connection", obj: ["type": "CONNECT"])
                    self.sendJSON(dest: "receiver-0", ns: "urn:x-cast:com.google.cast.receiver", obj: [
                        "type": "LAUNCH",
                        "appId": "CC1AD845",
                        "requestId": self.nextReq()
                    ])
                    self.startHeartbeatLocked()
                    self.receiveLoopLocked(on: c)
                case .failed(let err):
                    self.onError?("Cast connection failed: \(err.localizedDescription)")
                default:
                    break
                }
            }
            c.start(queue: self.queue)
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self, !self.transportID.isEmpty, let msid = self.mediaSessionID else { return }
            self.sendJSON(dest: self.transportID, ns: "urn:x-cast:com.google.cast.media", obj: [
                "type": paused ? "PAUSE" : "PLAY",
                "mediaSessionId": msid,
                "requestId": self.nextReq()
            ])
        }
    }

    func seek(to seconds: Double) {
        queue.async { [weak self] in
            guard let self, !self.transportID.isEmpty, let msid = self.mediaSessionID else { return }
            self.sendJSON(dest: self.transportID, ns: "urn:x-cast:com.google.cast.media", obj: [
                "type": "SEEK",
                "mediaSessionId": msid,
                "currentTime": max(0, seconds),
                "requestId": self.nextReq()
            ])
        }
    }

    func setVolume(_ level: Double, muted: Bool) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.sendJSON(dest: "receiver-0", ns: "urn:x-cast:com.google.cast.receiver", obj: [
                "type": "SET_VOLUME",
                "volume": ["level": min(1.0, max(0.0, level)), "muted": muted],
                "requestId": self.nextReq()
            ])
        }
    }

    func disconnect(stopReceiver: Bool = false) {
        queue.sync {
            if stopReceiver, !self.sessionID.isEmpty {
                self.sendJSON(dest: "receiver-0", ns: "urn:x-cast:com.google.cast.receiver", obj: [
                    "type": "STOP",
                    "sessionId": self.sessionID,
                    "requestId": self.nextReq()
                ])
            }
            self.closed = true
            self.heartbeatTimer?.cancel()
            self.heartbeatTimer = nil
            self.conn?.cancel()
            self.conn = nil
            self.buffer.removeAll()
            self.pendingLoad = nil
            self.transportID = ""
            self.sessionID = ""
            self.mediaSessionID = nil
        }
    }

    private func nextReq() -> Int {
        requestID += 1
        return requestID
    }

    private func sendJSON(dest: String, ns: String, obj: [String: Any]) {
        guard let conn, !closed,
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else { return }
        let frame = CastV2Wire.encode(destination: dest, namespace: ns, json: str)
        conn.send(content: frame, completion: .idempotent)
    }

    private func startHeartbeatLocked() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 4, repeating: 4)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            self.sendJSON(dest: "receiver-0", ns: "urn:x-cast:com.google.cast.tp.heartbeat", obj: ["type": "PING"])
            if !self.transportID.isEmpty {
                self.sendJSON(dest: self.transportID, ns: "urn:x-cast:com.google.cast.media", obj: [
                    "type": "GET_STATUS",
                    "requestId": self.nextReq()
                ])
            }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func receiveLoopLocked(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                while self.buffer.count >= 4 {
                    let msgLen = Int(
                        (UInt32(self.buffer[0]) << 24)
                            | (UInt32(self.buffer[1]) << 16)
                            | (UInt32(self.buffer[2]) << 8)
                            | UInt32(self.buffer[3])
                    )
                    guard msgLen > 0 && msgLen < 1_048_576 else {
                        self.buffer.removeAll()
                        break
                    }
                    guard self.buffer.count >= 4 + msgLen else { break }
                    let body = Data(self.buffer[4..<(4 + msgLen)])
                    self.buffer.removeSubrange(0..<(4 + msgLen))
                    if let decoded = CastV2Wire.decode(body) {
                        self.handleMessageLocked(namespace: decoded.namespace, payload: decoded.payload)
                    }
                }
            }
            if error == nil && !isComplete && !self.closed {
                self.receiveLoopLocked(on: c)
            }
        }
    }

    private func handleMessageLocked(namespace: String, payload: String) {
        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        if namespace == "urn:x-cast:com.google.cast.tp.heartbeat", type == "PING" {
            sendJSON(dest: "receiver-0", ns: "urn:x-cast:com.google.cast.tp.heartbeat", obj: ["type": "PONG"])
            return
        }

        if namespace == "urn:x-cast:com.google.cast.receiver", type == "RECEIVER_STATUS",
           let status = json["status"] as? [String: Any],
           let apps = status["applications"] as? [[String: Any]],
           let app = apps.first(where: { ($0["appId"] as? String) == "CC1AD845" }),
           let tid = app["transportId"] as? String,
           let sid = app["sessionId"] as? String {
            let needLoad = transportID.isEmpty
            transportID = tid
            sessionID = sid
            if needLoad, let load = pendingLoad {
                pendingLoad = nil
                sendJSON(dest: tid, ns: "urn:x-cast:com.google.cast.tp.connection", obj: ["type": "CONNECT"])
                sendJSON(dest: tid, ns: "urn:x-cast:com.google.cast.media", obj: [
                    "type": "LOAD",
                    "requestId": nextReq(),
                    "autoplay": true,
                    "currentTime": load.startTime,
                    "media": [
                        "contentId": load.url,
                        "streamType": "BUFFERED",
                        "contentType": load.contentType,
                        "metadata": ["metadataType": 0, "title": load.title]
                    ]
                ])
                onConnected?()
            }
            return
        }

        if namespace == "urn:x-cast:com.google.cast.media", type == "MEDIA_STATUS",
           let statuses = json["status"] as? [[String: Any]],
           let first = statuses.first {
            if let msid = first["mediaSessionId"] as? Int { mediaSessionID = msid }
            let state = first["playerState"] as? String ?? ""
            let t = first["currentTime"] as? Double ?? 0
            if state == "IDLE", (first["idleReason"] as? String) == "FINISHED" {
                onEnded?()
            } else if state == "PLAYING" || state == "PAUSED" || state == "BUFFERING" {
                onStatus?(t, state == "PAUSED")
            }
        }
    }
}

@MainActor
final class ChromecastEngine: ObservableObject {
    @Published private(set) var devices: [DiscoveredChromecast] = []
    @Published private(set) var activeDeviceName: String = ""
    @Published private(set) var isActive: Bool = false

    var onTimeUpdate: ((Double, Bool) -> Void)?
    var onEnded: (() -> Void)?
    var onStatusToast: ((String) -> Void)?
    var onDevicesChanged: (() -> Void)?

    private let browseQueue = DispatchQueue(label: "com.mavlo.chromecast.browse", qos: .utility)
    private var browser: NWBrowser?
    private let httpServer = LocalMediaHTTPServer()
    private let client = CastV2Client()
    private var remuxProcess: Process?
    private var tempDir: URL?
    private var castTask: Task<Void, Never>?
    private var hlsStartOffset = 0.0
    private(set) var currentTime = 0.0

    func startDiscovery() {
        stopDiscovery()
        let params = NWParameters.tcp
        let b = NWBrowser(for: .bonjour(type: "_googlecast._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var found = [DiscoveredChromecast]()
            for r in results {
                if case .service(let name, _, _, _) = r.endpoint {
                    var friendly = name
                    if case .bonjour(let txt) = r.metadata,
                       let fn = txt.dictionary["fn"], !fn.isEmpty {
                        friendly = fn
                    }
                    found.append(DiscoveredChromecast(id: name, name: friendly, endpoint: r.endpoint))
                }
            }
            Task { @MainActor [weak self] in
                self?.devices = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                self?.onDevicesChanged?()
            }
        }
        b.start(queue: browseQueue)
        browser = b
    }

    func stopDiscovery() {
        browser?.cancel()
        browser = nil
    }

    func cast(to device: DiscoveredChromecast,
              mediaURL: URL,
              title: String,
              videoCodec: String,
              audioCodec: String,
              audioFFIndex: Int?,
              startSeconds: Double) {
        stop(stopReceiver: false)
        activeDeviceName = device.name
        isActive = true
        currentTime = max(0, startSeconds)
        hlsStartOffset = 0
        onStatusToast?("Connecting to \(device.name)…")

        client.onConnected = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onStatusToast?("Casting to \(device.name)")
            }
        }
        client.onStatus = { [weak self] t, isPaused in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.currentTime = max(0, self.hlsStartOffset + t)
                self.onTimeUpdate?(self.currentTime, isPaused)
            }
        }
        client.onEnded = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.onEnded?()
            }
        }
        client.onError = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.onStatusToast?(msg)
                self?.stop(stopReceiver: false)
            }
        }

        castTask = Task { [weak self] in
            guard let self else { return }
            if !mediaURL.isFileURL {
                self.client.connectAndLoad(
                    endpoint: device.endpoint,
                    streamURL: mediaURL.absoluteString,
                    contentType: "video/mp4",
                    title: title,
                    startTime: startSeconds
                )
                return
            }

            let ext = mediaURL.pathExtension.lowercased()
            let vCodec = videoCodec.lowercased()
            let aCodec = audioCodec.lowercased()
            let directContainer = ["mp4", "m4v", "webm"].contains(ext)
            let directVideo = ["h264", "avc", "hevc", "h265", "vp9", "av1"].contains(vCodec) || vCodec.isEmpty
            let directAudio = ["aac", "mp3", "opus", "ac3", "eac3", ""].contains(aCodec)

            if directContainer && directVideo && directAudio {
                let fileName = "cast.\(ext)"
                guard let baseURL = await self.httpServer.start(directory: nil, directFile: mediaURL, directName: fileName),
                      !Task.isCancelled else { return }
                let contentType = ext == "webm" ? "video/webm" : "video/mp4"
                self.client.connectAndLoad(
                    endpoint: device.endpoint,
                    streamURL: baseURL.appendingPathComponent(fileName).absoluteString,
                    contentType: contentType,
                    title: title,
                    startTime: startSeconds
                )
                return
            }

            let dir = cache.appendingPathComponent("cast-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.tempDir = dir
            guard let baseURL = await self.httpServer.start(directory: dir, directFile: nil),
                  !Task.isCancelled else { return }

            let seekStart = max(0, startSeconds)
            self.hlsStartOffset = seekStart > 1.0 ? seekStart : 0
            var args = ["-nostdin", "-v", "error", "-y", "-drc_scale", "0"]
            if self.hlsStartOffset > 0 { args.append(contentsOf: ["-ss", String(format: "%.2f", self.hlsStartOffset)]) }
            args.append(contentsOf: ["-i", mediaURL.path, "-map", "0:v:0"])
            args.append(contentsOf: ["-map", audioFFIndex.map { "0:\($0)" } ?? "0:a:0?"])
            args.append(contentsOf: ["-sn", "-dn"])
            if vCodec == "h264" || vCodec == "avc" {
                args.append(contentsOf: ["-c:v", "copy", "-tag:v", "avc1"])
            } else if vCodec == "hevc" || vCodec == "h265" {
                args.append(contentsOf: ["-c:v", "copy", "-tag:v", "hvc1"])
            } else {
                args.append(contentsOf: ["-c:v", "h264_videotoolbox", "-b:v", "16M"])
            }
            if ["aac", "ac3", "eac3"].contains(aCodec) {
                args.append(contentsOf: ["-c:a", "copy"])
            } else {
                args.append(contentsOf: ["-c:a", "aac", "-b:a", "384k", "-ac", "2"])
            }
            args.append(contentsOf: [
                "-f", "hls", "-hls_time", "4", "-hls_list_size", "0",
                "-hls_playlist_type", "event", "-hls_segment_type", "fmp4",
                "-hls_flags", "independent_segments+temp_file",
                "-hls_fmp4_init_filename", "init.mp4",
                "-hls_segment_filename", dir.appendingPathComponent("seg_%05d.m4s").path,
                dir.appendingPathComponent("stream.m3u8").path
            ])

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            proc.qualityOfService = .userInitiated
            proc.arguments = args
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do { try proc.run() } catch {
                self.onStatusToast?("Could not start Chromecast stream")
                self.stop(stopReceiver: false)
                return
            }
            self.remuxProcess = proc

            let m3u8 = dir.appendingPathComponent("stream.m3u8")
            for _ in 0..<45 {
                if Task.isCancelled { return }
                if let text = try? String(contentsOf: m3u8, encoding: .utf8), text.contains(".m4s") { break }
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled else { return }

            self.client.connectAndLoad(
                endpoint: device.endpoint,
                streamURL: baseURL.appendingPathComponent("stream.m3u8").absoluteString,
                contentType: "application/x-mpegURL",
                title: title,
                startTime: 0
            )
        }
    }

    func setPaused(_ paused: Bool) { client.setPaused(paused) }
    func seek(to seconds: Double) {
        currentTime = max(0, seconds)
        client.seek(to: max(0, currentTime - hlsStartOffset))
    }
    func setVolume(_ level: Double, muted: Bool) { client.setVolume(level, muted: muted) }

    func stop(stopReceiver: Bool = true) {
        castTask?.cancel()
        castTask = nil
        client.disconnect(stopReceiver: stopReceiver)
        httpServer.stop()
        if let proc = remuxProcess {
            if proc.isRunning { proc.terminate() }
            remuxProcess = nil
        }
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
            tempDir = nil
        }
        isActive = false
        activeDeviceName = ""
    }
}

// MARK: - 19. Authentic Liquid Glass Circle Menu Button (Native Button + NSMenu)

struct NativeMenuEntry {
    enum Kind {
        case item(title: String, symbol: String? = nil, destructive: Bool = false, action: () -> Void)
        case submenu(title: String, symbol: String? = nil, entries: [NativeMenuEntry])
        case separator
    }
    let kind: Kind
    var enabled = true

    static func item(_ title: String, symbol: String? = nil, destructive: Bool = false, enabled: Bool = true, action: @escaping () -> Void) -> NativeMenuEntry {
        NativeMenuEntry(kind: .item(title: title, symbol: symbol, destructive: destructive, action: action), enabled: enabled)
    }
    static func submenu(_ title: String, symbol: String? = nil, entries: [NativeMenuEntry]) -> NativeMenuEntry {
        NativeMenuEntry(kind: .submenu(title: title, symbol: symbol, entries: entries))
    }
    static var separator: NativeMenuEntry { NativeMenuEntry(kind: .separator) }
}

@MainActor
private final class NativeMenuActionTarget: NSObject {
    static let shared = NativeMenuActionTarget()
    private var actions = [ObjectIdentifier: () -> Void]()

    func bind(_ item: NSMenuItem, action: @escaping () -> Void) {
        let id = ObjectIdentifier(item)
        actions[id] = action
        item.target = self
        item.action = #selector(invoke(_:))
    }

    func reset() {
        actions.removeAll()
    }

    @objc private func invoke(_ sender: NSMenuItem) {
        let id = ObjectIdentifier(sender)
        let fn = actions[id]
        actions.removeAll()
        fn?()
    }
}

private struct MenuAnchorNSView: NSViewRepresentable {
    let onReady: (NSView) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        DispatchQueue.main.async { onReady(v) }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onReady(nsView) }
    }
}

struct GlassIconMenuButton: View {
    let systemImage: String
    var tintColor: Color? = nil
    let helpText: String
    let entries: () -> [NativeMenuEntry]
    var onHoverChange: ((Bool) -> Void)? = nil
    var glass: Glass = .regular

    @State private var anchorView: NSView?

    private func buildMenu(from list: [NativeMenuEntry]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in list {
            switch entry.kind {
            case .separator:
                menu.addItem(.separator())
            case .item(let title, let symbol, let destructive, let action):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
                    item.image = img
                }
                if destructive {
                    item.attributedTitle = NSAttributedString(
                        string: title,
                        attributes: [.foregroundColor: NSColor.systemRed]
                    )
                }
                NativeMenuActionTarget.shared.bind(item, action: action)
                item.isEnabled = entry.enabled
                menu.addItem(item)
            case .submenu(let title, let symbol, let subEntries):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
                    item.image = img
                }
                item.submenu = buildMenu(from: subEntries)
                menu.addItem(item)
            }
        }
        return menu
    }

    var body: some View {
        Button {
            guard let anchor = anchorView else { return }
            NativeMenuActionTarget.shared.reset()
            let menu = buildMenu(from: entries())
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: anchor)
        } label: {
            Image(systemName: systemImage)
                .foregroundStyle(tintColor ?? .primary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.glass(glass))
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .tint(nil)
        .background(MenuAnchorNSView { anchorView = $0 }.allowsHitTesting(false))
        .help(helpText)
        .onHover { hovering in onHoverChange?(hovering) }
    }
}

// MARK: - 20. Game Controller Couch Support (PS5 DualSense / Xbox / MFi)

@MainActor
final class GameControllerBridge {
    private var connectObs: NSObjectProtocol?
    private var handlers: (toggle: () -> Void, seek: (Double) -> Void, chapter: (Int) -> Void, volume: (Double) -> Void, hud: () -> Void)?

    func attach(onToggle: @escaping () -> Void,
                onSeek: @escaping (Double) -> Void,
                onChapter: @escaping (Int) -> Void,
                onVolume: @escaping (Double) -> Void,
                onHUD: @escaping () -> Void) {
        detach()
        handlers = (onToggle, onSeek, onChapter, onVolume, onHUD)
        for c in GCController.controllers() { bind(c) }
        connectObs = NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let c = note.object as? GCController else { return }
            Task { @MainActor [weak self] in self?.bind(c) }
        }
    }

    private func bind(_ controller: GCController) {
        guard let gp = controller.extendedGamepad else { return }
        gp.buttonA.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.handlers?.hud(); self?.handlers?.toggle() }
        }
        gp.buttonB.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.handlers?.hud() }
        }
        gp.leftShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.handlers?.hud(); self?.handlers?.chapter(-1) }
        }
        gp.rightShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.handlers?.hud(); self?.handlers?.chapter(1) }
        }
        gp.leftTrigger.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.handlers?.hud(); self?.handlers?.seek(-30) }
        }
        gp.rightTrigger.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.handlers?.hud(); self?.handlers?.seek(30) }
        }
        gp.dpad.left.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.handlers?.hud(); self?.handlers?.seek(-10) }
        }
        gp.dpad.right.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.handlers?.hud(); self?.handlers?.seek(10) }
        }
        gp.dpad.up.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.handlers?.hud(); self?.handlers?.volume(5) }
        }
        gp.dpad.down.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.handlers?.hud(); self?.handlers?.volume(-5) }
        }
    }

    func detach() {
        if let connectObs {
            NotificationCenter.default.removeObserver(connectObs)
            self.connectObs = nil
        }
        for c in GCController.controllers() {
            guard let gp = c.extendedGamepad else { continue }
            gp.buttonA.pressedChangedHandler = nil
            gp.buttonB.pressedChangedHandler = nil
            gp.leftShoulder.pressedChangedHandler = nil
            gp.rightShoulder.pressedChangedHandler = nil
            gp.leftTrigger.pressedChangedHandler = nil
            gp.rightTrigger.pressedChangedHandler = nil
            gp.dpad.left.pressedChangedHandler = nil
            gp.dpad.right.pressedChangedHandler = nil
            gp.dpad.up.pressedChangedHandler = nil
            gp.dpad.down.pressedChangedHandler = nil
        }
        handlers = nil
    }
}

// MARK: - 21. Automatic Broken Single-Channel Stereo Repair Probe

enum MonoChannelRepairProbe {
    /// Checks 4 seconds of a 2.0 stereo track; returns `"left"` or `"right"` if one channel is dead (>28 dB quieter).
    static func detectLiveOnlyChannel(mediaPath: String, audioFFIndex: Int?, at seconds: Double) async -> String? {
        guard FileManager.default.fileExists(atPath: mediaPath) else { return nil }
        return await Task.detached(priority: .utility) { () -> String? in
            let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            task.qualityOfService = .utility
            task.arguments = [
                "-nostdin", "-v", "error", "-drc_scale", "0",
                "-ss", String(format: "%.1f", max(0, seconds)), "-t", "5",
                "-i", mediaPath, "-map", map, "-vn", "-sn", "-dn",
                "-ac", "2", "-ar", "8000", "-f", "f32le", "-"
            ]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0, data.count >= 8000 * 2 * 4 * 2 else { return nil }

            let frames = data.count / 8
            var sumL = 0.0, sumR = 0.0
            data.withUnsafeBytes { raw in
                let f = raw.bindMemory(to: Float.self)
                for i in 0..<frames {
                    let l = Double(f[i * 2])
                    let r = Double(f[i * 2 + 1])
                    sumL += l * l
                    sumR += r * r
                }
            }
            let rmsL = sqrt(sumL / Double(frames))
            let rmsR = sqrt(sumR / Double(frames))
            let dbL = 20.0 * log10(max(1e-9, rmsL))
            let dbR = 20.0 * log10(max(1e-9, rmsR))
            if dbL > -34.0 && dbR < -62.0 && (dbL - dbR) >= 28.0 { return "left" }
            if dbR > -34.0 && dbL < -62.0 && (dbR - dbL) >= 28.0 { return "right" }
            return nil
        }.value
    }
}

// MARK: - 23. Hide Window Toolbar Title ("Mavlo") Cleanly

struct WindowTitleHider: NSViewRepresentable {
    final class HelperView: NSView {
        private var clickMonitor: Any?
        private var savedRestoreFrame: NSRect?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            installMonitorIfNeeded()
        }

        override func layout() {
            super.layout()
            apply()
        }

        private func apply() {
            guard let win = window else { return }
            if win.titleVisibility != .hidden { win.titleVisibility = .hidden }
            if !win.title.isEmpty { win.title = "" }
        }

        private func isInteractiveView(_ view: NSView?) -> Bool {
            var cur = view
            while let v = cur {
                if v is NSControl || v is NSText || v is NSTextView { return true }
                let cls = NSStringFromClass(type(of: v))
                if cls.contains("Tab") || cls.contains("Button") || cls.contains("TextField") || cls.contains("Search") || cls.contains("Segmented") || cls.contains("PopUp") {
                    return true
                }
                cur = v.superview
            }
            return false
        }

        private func toggleFillScreen(window win: NSWindow) {
            guard !win.styleMask.contains(.fullScreen),
                  let visible = (win.screen ?? NSScreen.main)?.visibleFrame else { return }
            let cur = win.frame
            let alreadyFilled = abs(cur.minX - visible.minX) <= 10
                && abs(cur.minY - visible.minY) <= 10
                && abs(cur.width - visible.width) <= 10
                && abs(cur.height - visible.height) <= 10

            if alreadyFilled, let prev = savedRestoreFrame {
                savedRestoreFrame = nil
                win.setFrame(prev, display: true, animate: true)
            } else if alreadyFilled {
                let defaultSize = NSSize(width: min(1200, visible.width * 0.82), height: min(780, visible.height * 0.82))
                let origin = NSPoint(x: visible.midX - defaultSize.width / 2, y: visible.midY - defaultSize.height / 2)
                win.setFrame(NSRect(origin: origin, size: defaultSize), display: true, animate: true)
            } else {
                savedRestoreFrame = cur
                win.setFrame(visible, display: true, animate: true)
            }
        }

        private func installMonitorIfNeeded() {
            if window == nil {
                if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
                return
            }
            guard clickMonitor == nil else { return }
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self,
                      event.clickCount == 2,
                      let win = self.window,
                      event.windowNumber == win.windowNumber,
                      win.sheets.isEmpty else { return event }

                let loc = event.locationInWindow
                let titlebarBandY = win.frame.height - 56
                guard loc.y >= titlebarBandY && loc.y <= win.frame.height else { return event }
                if loc.x < 78 { return event }

                let hit = win.contentView?.superview?.hitTest(loc)
                if self.isInteractiveView(hit) { return event }

                self.toggleFillScreen(window: win)
                return nil
            }
        }

        deinit {
            if let m = clickMonitor { NSEvent.removeMonitor(m) }
        }
    }

    func makeNSView(context: Context) -> HelperView { HelperView(frame: .zero) }
    func updateNSView(_ nsView: HelperView, context: Context) {
        if let win = nsView.window {
            if win.titleVisibility != .hidden { win.titleVisibility = .hidden }
            if !win.title.isEmpty { win.title = "" }
        }
    }
}

// MARK: - 25. Touch ID / System Biometric Auth for Private Folders

enum PrivateFolderAuth {
    static func authenticate(reason: String) async -> Bool {
        await withCheckedContinuation { cont in
            let ctx = LAContext()
            ctx.localizedFallbackTitle = "Use Password"
            var err: NSError?
            let policy: LAPolicy = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
                ? .deviceOwnerAuthentication
                : .deviceOwnerAuthentication
            guard ctx.canEvaluatePolicy(policy, error: &err) else {
                cont.resume(returning: false)
                return
            }
            ctx.evaluatePolicy(policy, localizedReason: reason) { ok, _ in
                cont.resume(returning: ok)
            }
        }
    }
}

// MARK: - 26. Ultra-Compact Offline Watch Stats (<5 KB even for 500+ movies)

struct WatchStatsBlob: Codable {
    var totalSeconds: Double = 0
    var completedShortKeys: [String] = []   // 8-char key prefixes (8 bytes/title)
    var yearlyCompleted: [String: Int] = [:]
}

@MainActor
final class WatchStatsStore {
    static let shared = WatchStatsStore()
    private var activeProfileID: String = defaults.string(forKey: "activeProfileID") ?? "default"
    private var blob: WatchStatsBlob = WatchStatsBlob()
    private var pendingSeconds: Double = 0
    private var lastFlush = Date()

    private init() {
        loadBlob(for: activeProfileID)
    }

    private func storageKey(for profileID: String) -> String {
        profileID == "default" ? "watchStatsV1" : "watchStatsV1.\(profileID)"
    }

    private func loadBlob(for profileID: String) {
        if let data = defaults.data(forKey: storageKey(for: profileID)),
           let decoded = try? JSONDecoder().decode(WatchStatsBlob.self, from: data) {
            blob = decoded
        } else {
            blob = WatchStatsBlob()
        }
    }

    func switchProfile(to profileID: String) {
        guard profileID != activeProfileID else { return }
        flush()
        activeProfileID = profileID
        pendingSeconds = 0
        loadBlob(for: profileID)
    }

    var current: WatchStatsBlob {
        var copy = blob
        copy.totalSeconds += pendingSeconds
        return copy
    }

    func recordPlaybackSeconds(_ seconds: Double) {
        guard activeProfileID != "guest", seconds > 0, seconds < 30 else { return }
        pendingSeconds += seconds
        if Date().timeIntervalSince(lastFlush) >= 60.0 {
            flush()
        }
    }

    func recordCompletion(filmKey: String) {
        guard activeProfileID != "guest" else { return }
        let short = String(filmKey.prefix(8))
        guard !short.isEmpty, !blob.completedShortKeys.contains(short) else {
            flush()
            return
        }
        blob.completedShortKeys.append(short)
        if blob.completedShortKeys.count > 1000 {
            blob.completedShortKeys.removeFirst(blob.completedShortKeys.count - 1000)
        }
        let yearKey = String(Calendar.current.component(.year, from: Date()))
        blob.yearlyCompleted[yearKey, default: 0] += 1
        flush()
    }

    func flush() {
        guard activeProfileID != "guest" else { pendingSeconds = 0; return }
        if pendingSeconds > 0 {
            blob.totalSeconds += pendingSeconds
            pendingSeconds = 0
        }
        lastFlush = Date()
        if let data = try? JSONEncoder().encode(blob) {
            defaults.set(data, forKey: storageKey(for: activeProfileID))
        }
    }

    func reset() {
        pendingSeconds = 0
        blob = WatchStatsBlob()
        defaults.removeObject(forKey: storageKey(for: activeProfileID))
    }
}

// MARK: - 27. Built-In SMPTE PLUGE / Black & White Clipping Calibration Pattern

struct SMPTECalibrationView: View {
    @Environment(\.mavloAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    @State private var pattern = "pluge"

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Display Calibration").font(.title3.bold())
                    Text("Dial in TV or projector Brightness, Contrast, and Overscan visually")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Pattern", selection: $pattern) {
                    Text("Black & White").tag("pluge")
                    Text("Color & Ramp").tag("color")
                    Text("Overscan").tag("overscan")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 280)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            Group {
                if pattern == "pluge" {
                    plugePattern
                } else if pattern == "color" {
                    colorAndRampPattern
                } else {
                    overscanPattern
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.14), lineWidth: 1))

            Text(guideText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(18)
        .frame(width: 760, height: 500)
        .preferredColorScheme(.dark)
        .tint(accent.color)
    }

    private var guideText: String {
        switch pattern {
        case "pluge":
            return "Brightness: Lower until 0% blends seamlessly with the pure black canvas while +2% stays barely visible. Contrast: Adjust so 98% and 100% remain subtly distinct without clipping into one flat block."
        case "color":
            return "Grayscale ramp should transition smoothly without green/magenta tinting or hard banding steps. Primary bars should look saturated without glowing neon."
        default:
            return "All four orange corner brackets and the 1px outer border should be completely visible. If cropped, set your TV/projector to 'Just Scan', '1:1 Pixel', or disable Overscan."
        }
    }

    private var plugePattern: some View {
        VStack(spacing: 0) {
            // Top half: PLUGE near-black shadow-toe bars on true 0% black
            ZStack {
                Color.black
                HStack(spacing: 18) {
                    ForEach([("0%", 0.000), ("+1%", 0.012), ("+2%", 0.024), ("+4%", 0.045), ("+8%", 0.085), ("+16%", 0.165)], id: \.0) { label, luma in
                        VStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(white: luma))
                                .frame(width: 78, height: 126)
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.06), lineWidth: 0.5))
                            Text(label).font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            // Bottom half: Highlight white clipping bars on 90% white field
            ZStack {
                Color(white: 0.90)
                HStack(spacing: 18) {
                    ForEach([("92%", 0.92), ("95%", 0.95), ("97%", 0.97), ("98.5%", 0.985), ("100%", 1.00)], id: \.0) { label, luma in
                        VStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(white: luma))
                                .frame(width: 96, height: 112)
                            Text(label).font(.caption2.monospacedDigit()).foregroundStyle(.black.opacity(0.55))
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private var colorAndRampPattern: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Color(red: 0.75, green: 0.75, blue: 0.75)
                Color(red: 0.75, green: 0.75, blue: 0.00)
                Color(red: 0.00, green: 0.75, blue: 0.75)
                Color(red: 0.00, green: 0.75, blue: 0.00)
                Color(red: 0.75, green: 0.00, blue: 0.75)
                Color(red: 0.75, green: 0.00, blue: 0.00)
                Color(red: 0.00, green: 0.00, blue: 0.75)
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 0) {
                ForEach(0..<16, id: \.self) { step in
                    Color(white: Double(step) / 15.0)
                }
            }
            .frame(height: 82)

            LinearGradient(colors: [.black, .white], startPoint: .leading, endPoint: .trailing)
                .frame(height: 58)
        }
    }

    private var overscanPattern: some View {
        ZStack {
            Color(white: 0.08)
            GeometryReader { geo in
                Path { path in
                    let cols = 12, rows = 8
                    for i in 1..<cols {
                        let x = geo.size.width * CGFloat(i) / CGFloat(cols)
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: geo.size.height))
                    }
                    for j in 1..<rows {
                        let y = geo.size.height * CGFloat(j) / CGFloat(rows)
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: geo.size.width, y: y))
                    }
                }
                .stroke(.white.opacity(0.14), lineWidth: 1)

                Circle()
                    .stroke(.white.opacity(0.55), lineWidth: 1.5)
                    .frame(width: min(geo.size.width, geo.size.height) * 0.62,
                           height: min(geo.size.width, geo.size.height) * 0.62)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)

                Rectangle()
                    .stroke(.orange, lineWidth: 2)
                Rectangle()
                    .inset(by: 16)
                    .stroke(.white.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [6, 6]))
            }
        }
    }
}

// MARK: - 28. Fast Technical Media Probe (Works for Unmatched & Matched Local Files)

struct MediaTechInfo: Codable, Hashable, Sendable {
    let resolution: String
    let hdrBadge: String
    let videoCodec: String
    let audioSummary: String
    let bitrateMbps: Double
    let fpsLabel: String
    let fileSizeBytes: Int64
    let fileName: String

    var formattedSize: String {
        guard fileSizeBytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    var summaryParts: [String] {
        var out = [String]()
        if !formattedSize.isEmpty { out.append(formattedSize) }
        if !videoCodec.isEmpty { out.append(videoCodec) }
        if !resolution.isEmpty { out.append(resolution) }
        if !hdrBadge.isEmpty { out.append(hdrBadge) }
        if !audioSummary.isEmpty { out.append(audioSummary) }
        if bitrateMbps >= 0.3 { out.append(String(format: "%.1f Mbps", bitrateMbps)) }
        if !fpsLabel.isEmpty { out.append(fpsLabel) }
        return out
    }
}

actor MediaTechProbe {
    static let shared = MediaTechProbe()
    private var memoryCache = [String: MediaTechInfo]()

    func probe(_ film: Film) async -> MediaTechInfo? {
        if let hit = memoryCache[film.id] { return hit }
        let cacheKey = "techinfo." + film.key
        if let data = defaults.data(forKey: cacheKey),
           let decoded = try? JSONDecoder().decode(MediaTechInfo.self, from: data) {
            memoryCache[film.id] = decoded
            return decoded
        }
        guard film.url.isFileURL else { return nil }
        let path = film.bluRayTitles.first?.streamPaths.first ?? film.url.path
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        let result: MediaTechInfo? = await Task.detached(priority: .utility) { () -> MediaTechInfo? in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffprobe"))
            task.qualityOfService = .utility
            task.arguments = [
                "-v", "error", "-print_format", "json",
                "-show_format", "-show_streams", path
            ]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

            let streams = root["streams"] as? [[String: Any]] ?? []
            let format = root["format"] as? [String: Any] ?? [:]
            let vStream = streams.first { ($0["codec_type"] as? String) == "video" && (($0["disposition"] as? [String: Any])?["attached_pic"] as? Int ?? 0) == 0 }
            let aStream = streams.first { ($0["codec_type"] as? String) == "audio" }

            let w = vStream?["width"] as? Int ?? 0
            let h = vStream?["height"] as? Int ?? 0
            let res = w >= 3800 ? "4K" : (w >= 1900 ? "1080p" : (w >= 1200 ? "720p" : (h > 0 ? "\(h)p" : "")))
            let vCodecRaw = (vStream?["codec_name"] as? String ?? "").uppercased()
            let vCodec = vCodecRaw == "H264" ? "H.264" : (vCodecRaw == "HEVC" ? "HEVC" : vCodecRaw)

            let transfer = (vStream?["color_transfer"] as? String ?? "").lowercased()
            let sideData = vStream?["side_data_list"] as? [[String: Any]] ?? []
            let hasDV = sideData.contains { (($0["side_data_type"] as? String) ?? "").lowercased().contains("dovi") }
            let hasHDR10Plus = sideData.contains { (($0["side_data_type"] as? String) ?? "").lowercased().contains("hdr10+") || (($0["side_data_type"] as? String) ?? "").lowercased().contains("2094") }
            let hdr: String = {
                if hasDV { return "Dolby Vision" }
                if hasHDR10Plus { return "HDR10+" }
                if transfer == "smpte2084" { return "HDR10" }
                if transfer == "arib-std-b67" { return "HLG" }
                return ""
            }()

            var fpsLabel = ""
            if let rateStr = (vStream?["avg_frame_rate"] as? String) ?? (vStream?["r_frame_rate"] as? String) {
                let parts = rateStr.split(separator: "/")
                if parts.count == 2, let n = Double(parts[0]), let d = Double(parts[1]), d > 0 {
                    let fps = n / d
                    if fps > 10 && fps < 140 {
                        fpsLabel = abs(fps - 23.976) < 0.05 ? "24 fps" : String(format: "%.3g fps", fps)
                    }
                }
            }

            let aCodec = (aStream?["codec_name"] as? String ?? "").lowercased()
            let aProfile = (aStream?["profile"] as? String ?? "").lowercased()
            let ch = aStream?["channels"] as? Int ?? 0
            let chStr = ch >= 8 ? "7.1" : (ch >= 6 ? "5.1" : (ch == 2 ? "2.0" : (ch > 0 ? "\(ch)ch" : "")))
            let aName: String = {
                if aCodec == "truehd" { return aProfile.contains("atmos") ? "TrueHD Atmos" : "TrueHD" }
                if aCodec == "eac3" { return aProfile.contains("atmos") ? "Dolby Atmos" : "DD+" }
                if aCodec == "ac3" { return "Dolby Digital" }
                if aCodec == "dts" { return aProfile.contains("ma") ? "DTS-HD MA" : "DTS" }
                if aCodec == "flac" { return "FLAC" }
                if aCodec == "aac" { return "AAC" }
                if aCodec == "opus" { return "Opus" }
                return aCodec.uppercased()
            }()
            let audioSummary = [aName, chStr].filter { !$0.isEmpty }.joined(separator: " ")

            let brStr = format["bit_rate"] as? String ?? ""
            let mbps = (Double(brStr) ?? 0) / 1_000_000.0
            let szStr = format["size"] as? String ?? ""
            let sz = Int64(szStr) ?? ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0)

            return MediaTechInfo(
                resolution: res,
                hdrBadge: hdr,
                videoCodec: vCodec,
                audioSummary: audioSummary,
                bitrateMbps: mbps,
                fpsLabel: fpsLabel,
                fileSizeBytes: sz,
                fileName: URL(fileURLWithPath: path).lastPathComponent
            )
        }.value

        if let result {
            memoryCache[film.id] = result
            if let enc = try? JSONEncoder().encode(result) {
                defaults.set(enc, forKey: cacheKey)
            }
        }
        return result
    }
}

// MARK: - 29. Smooth Liquid Shimmer Loading Skeleton

struct LiquidShimmer: View {
    var cornerRadius: CGFloat = 10

    var body: some View {
        TimelineView(.animation) { timeline in
            let phase = CGFloat((timeline.date.timeIntervalSinceReferenceDate * 0.85).truncatingRemainder(dividingBy: 1.0))
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(Color.primary.opacity(0.06))
                .overlay {
                    GeometryReader { geo in
                        let w = max(1, geo.size.width)
                        LinearGradient(
                            colors: [.clear, Color.white.opacity(0.14), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: w * 0.65)
                        .offset(x: -w * 0.65 + (w * 1.65) * phase)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 30. Date-Based Apple Weather Physics Snow Simulation (Buttons + Swipe & Hover Physics)

struct SnowLedge: Equatable, Sendable {
    let id: String
    let rect: CGRect
    let cornerRadius: CGFloat
    let isScrolling: Bool
    let isHovered: Bool
    let hoverScale: CGFloat
}

struct SnowCatcherPreferenceKey: PreferenceKey {
    static let defaultValue: [SnowLedge] = []
    static func reduce(value: inout [SnowLedge], nextValue: () -> [SnowLedge]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func snowCatcher(id: String,
                     cornerRadius: CGFloat = 18,
                     isScrolling: Bool = false,
                     isHovered: Bool = false,
                     hoverScale: CGFloat = 1.0,
                     in space: String = "mavloSnowSpace") -> some View {
        background(
            GeometryReader { geo in
                let frame = geo.frame(in: .named(space))
                Color.clear.preference(
                    key: SnowCatcherPreferenceKey.self,
                    value: (frame.width > 12 && frame.height > 12)
                        ? [SnowLedge(id: id, rect: frame, cornerRadius: cornerRadius, isScrolling: isScrolling, isHovered: isHovered, hoverScale: hoverScale)]
                        : []
                )
            }
        )
    }
}

/// Holds live snow-catching rects without triggering SwiftUI state invalidations during scrolling.
@MainActor
final class SnowLedgeBox {
    var ledges: [SnowLedge] = []
    let engine = SnowPhysicsEngine()
}

@MainActor
final class SnowPhysicsEngine {
    private var hasSeededInitialFlakes = false

    var hasAnySnow: Bool {
        if !flakes.isEmpty || !shedParticles.isEmpty { return true }
        return pilesByID.values.contains { ($0.bins.max() ?? 0) >= 0.30 }
    }

    func pauseTick() {
        lastTick = nil
    }

    struct Flake {
        var x: CGFloat
        var y: CGFloat
        var vx: CGFloat
        var vy: CGFloat
        var radius: CGFloat
        var depth: Int // 0 = far mist, 1 = mid physical collider, 2 = near soft bokeh
        var phase: CGFloat
        var swayAmp: CGFloat
        var swayFreq: CGFloat
        var alpha: CGFloat
    }

    struct ShedParticle {
        var x: CGFloat
        var y: CGFloat
        var vx: CGFloat
        var vy: CGFloat
        var radius: CGFloat
        var life: CGFloat
        var maxLife: CGFloat
        var isWaterDrop: Bool
    }

    struct LedgePile {
        var ledge: SnowLedge
        var currentScale: CGFloat
        var visualRect: CGRect
        var bins: [CGFloat]
        var vx: CGFloat = 0
        var vy: CGFloat = 0
        var missingFrames: Int = 0
    }

    private(set) var flakes = [Flake]()
    private(set) var shedParticles = [ShedParticle]()
    private(set) var pilesByID = [String: LedgePile]()
    private var lastTick: Date?
    private var elapsed: CGFloat = 0
    private var canvasSize: CGSize = .zero
    private let binWidth: CGFloat = 3.0

    func reset() {
        flakes.removeAll()
        shedParticles.removeAll()
        pilesByID.removeAll()
        lastTick = nil
        elapsed = 0
    }

    private func scaledRect(_ rect: CGRect, scale: CGFloat) -> CGRect {
        guard abs(scale - 1.0) > 0.0005 else { return rect }
        let nw = rect.width * scale
        let nh = rect.height * scale
        return CGRect(x: rect.midX - nw * 0.5, y: rect.midY - nh * 0.5, width: nw, height: nh)
    }

    private func spawnFlake(in size: CGSize, randomY: Bool) -> Flake {
        let roll = CGFloat.random(in: 0...1)
        let depth: Int = roll < 0.30 ? 0 : (roll < 0.86 ? 1 : 2)
        let radius: CGFloat
        let speed: CGFloat
        let alpha: CGFloat
        let sway: CGFloat
        switch depth {
        case 0:
            radius = CGFloat.random(in: 1.0...1.6)
            speed = CGFloat.random(in: 24...40)
            alpha = CGFloat.random(in: 0.22...0.38)
            sway = CGFloat.random(in: 6...14)
        case 1:
            radius = CGFloat.random(in: 1.7...2.7)
            speed = CGFloat.random(in: 44...72)
            alpha = CGFloat.random(in: 0.58...0.86)
            sway = CGFloat.random(in: 10...22)
        default:
            radius = CGFloat.random(in: 3.3...4.8)
            speed = CGFloat.random(in: 74...104)
            alpha = CGFloat.random(in: 0.24...0.42)
            sway = CGFloat.random(in: 16...28)
        }
        return Flake(
            x: CGFloat.random(in: -20...(max(100, size.width) + 20)),
            y: randomY ? CGFloat.random(in: -10...max(100, size.height)) : CGFloat.random(in: -30 ... -4),
            vx: 0,
            vy: speed,
            radius: radius,
            depth: depth,
            phase: CGFloat.random(in: 0...(.pi * 2)),
            swayAmp: sway,
            swayFreq: CGFloat.random(in: 0.8...1.7),
            alpha: alpha
        )
    }

    func rimY(for rect: CGRect, cornerRadius: CGFloat, atLocalX lx: CGFloat) -> CGFloat {
        let r = min(cornerRadius, min(rect.height * 0.5, rect.width * 0.5))
        if lx < r {
            let dx = r - lx
            let dy = r - sqrt(max(0, r * r - dx * dx))
            return rect.minY + dy
        } else if lx > rect.width - r {
            let dx = lx - (rect.width - r)
            let dy = r - sqrt(max(0, r * r - dx * dx))
            return rect.minY + dy
        }
        return rect.minY
    }

    private func resample(_ old: [CGFloat], to count: Int) -> [CGFloat] {
        guard !old.isEmpty, count > 0 else { return Array(repeating: 0, count: max(1, count)) }
        if old.count == count { return old }
        var out = [CGFloat](repeating: 0, count: count)
        let scale = CGFloat(old.count - 1) / CGFloat(max(1, count - 1))
        for i in 0..<count {
            let pos = CGFloat(i) * scale
            let lo = min(old.count - 1, max(0, Int(floor(pos))))
            let hi = min(old.count - 1, lo + 1)
            let frac = pos - CGFloat(lo)
            out[i] = old[lo] * (1.0 - frac) + old[hi] * frac
        }
        return out
    }

    private func syncPiles(with ledges: [SnowLedge], dt: CGFloat) -> CGFloat {
        var seen = Set<String>()
        var strongestSwipeVx: CGFloat = 0

        var uniqueLedges = [SnowLedge]()
        var uniqueIdx = [String: Int]()
        for l in ledges {
            if let idx = uniqueIdx[l.id] { uniqueLedges[idx] = l }
            else { uniqueIdx[l.id] = uniqueLedges.count; uniqueLedges.append(l) }
        }
        for ledge in uniqueLedges {
            let rawRect = ledge.rect
            guard rawRect.width >= 26 && rawRect.height >= 20 && rawRect.minY > 24 else { continue }
            seen.insert(ledge.id)
            let targetScale: CGFloat = ledge.isHovered ? max(1.0, ledge.hoverScale) : 1.0
            let count = max(8, Int(ceil(rawRect.width / binWidth)))

            if var existing = pilesByID[ledge.id] {
                let prevVis = existing.visualRect
                let scaleAlpha = min(1.0, dt * 16.0)
                let newScale = existing.currentScale + (targetScale - existing.currentScale) * scaleAlpha
                let newVis = scaledRect(rawRect, scale: newScale)

                let dx = newVis.midX - prevVis.midX
                let dy = newVis.minY - prevVis.minY
                let dw = newVis.width - prevVis.width
                let safeDt = max(0.010, dt)
                let instVx = abs(dx) < 420 ? (dx / safeDt) : 0
                let instVy = abs(dy) < 420 ? (dy / safeDt) : 0
                let accelX = (instVx - existing.vx) / safeDt
                let smoothedVx = existing.vx * 0.42 + instVx * 0.58
                let smoothedVy = existing.vy * 0.42 + instVy * 0.58

                if existing.bins.count != count {
                    existing.bins = resample(existing.bins, to: count)
                }

                let n = existing.bins.count
                var bins = existing.bins

                // 1. Vertical or horizontal layout shift (smooth or sudden when switching movies/shows)
                let isButtonVertSlide = !ledge.isScrolling && abs(dy) >= 1.2
                let isBigHorizontalJump = !ledge.isScrolling && (abs(dx) >= 6.0 || abs(dw) >= 10.0)
                if isButtonVertSlide || isBigHorizontalJump {
                    let dropFrac: CGFloat = abs(dy) >= 5.0 ? 0.52 : (isButtonVertSlide ? 0.24 : 0.34)
                    for i in 0..<n where bins[i] > 0.45 && shedParticles.count < 110 {
                        let spawnProb: CGFloat = abs(dy) >= 5.0 ? 0.52 : (isButtonVertSlide ? 0.26 : 0.38)
                        if CGFloat.random(in: 0...1) < spawnProb {
                            let lost = bins[i] * CGFloat.random(in: (dropFrac * 0.7)...min(0.92, dropFrac * 1.25))
                            bins[i] = max(0, bins[i] - lost)
                            let lx = (CGFloat(i) + 0.5) * (prevVis.width / CGFloat(n))
                            let sx = prevVis.minX + lx
                            let sy = rimY(for: prevVis, cornerRadius: ledge.cornerRadius * existing.currentScale, atLocalX: lx) - bins[i] * 0.35
                            // Moving DOWN -> snow stays at old higher Y and cascades downward under gravity;
                            // Moving UP -> snow pops upward slightly before falling back down!
                            let launchVy: CGFloat = dy > 0
                                ? CGFloat.random(in: 4...24)
                                : (dy < 0 ? CGFloat.random(in: -78 ... -24) : CGFloat.random(in: -22...10))
                            let launchVx: CGFloat = max(-110, min(110, -dx * 1.4)) + CGFloat.random(in: -26...26)
                            shedParticles.append(ShedParticle(
                                x: sx,
                                y: sy,
                                vx: launchVx,
                                vy: launchVy,
                                radius: CGFloat.random(in: 1.5...2.9),
                                life: 0,
                                maxLife: CGFloat.random(in: 0.90...1.65),
                                isWaterDrop: false
                            ))
                        }
                    }
                } else {
                    // 2. Smooth hover expansion/contraction (subtle real toss on hover-in, gentle fall on hover-out)
                    if abs(dy) >= 0.14 || abs(dw) >= 0.25 {
                        let liftMag = min(1.0, (abs(instVy) / 55.0) + (abs(dw) / (safeDt * 90.0)))
                        if dy < -0.14 {
                            // Hovering ON lifts rim upward -> pops light powder off the crest
                            for i in 0..<n where bins[i] > 0.75 && shedParticles.count < 110 {
                                if CGFloat.random(in: 0...1) < 0.08 * liftMag {
                                    let lost = min(bins[i], CGFloat.random(in: 0.35...0.95))
                                    bins[i] = max(0, bins[i] - lost)
                                    let lx = (CGFloat(i) + 0.5) * (newVis.width / CGFloat(n))
                                    let sx = newVis.minX + lx
                                    let sy = rimY(for: newVis, cornerRadius: ledge.cornerRadius * newScale, atLocalX: lx) - bins[i] * 0.4
                                    let edgeBias: CGFloat = (lx / max(1, newVis.width) - 0.5) * 42.0
                                    shedParticles.append(ShedParticle(
                                        x: sx,
                                        y: sy,
                                        vx: edgeBias + CGFloat.random(in: -14...14),
                                        vy: CGFloat.random(in: -44 ... -16),
                                        radius: CGFloat.random(in: 1.3...2.3),
                                        life: 0,
                                        maxLife: CGFloat.random(in: 0.75...1.30),
                                        isWaterDrop: false
                                    ))
                                }
                            }
                        } else if dy > 0.14 {
                            // Hovering OFF drops rim downward -> a few flakes detach at old higher rim and fall down
                            for i in 0..<n where bins[i] > 0.75 && shedParticles.count < 110 {
                                if CGFloat.random(in: 0...1) < 0.07 * liftMag {
                                    let lost = min(bins[i], CGFloat.random(in: 0.30...0.85))
                                    bins[i] = max(0, bins[i] - lost)
                                    let lx = (CGFloat(i) + 0.5) * (prevVis.width / CGFloat(n))
                                    let sx = prevVis.minX + lx
                                    let sy = rimY(for: prevVis, cornerRadius: ledge.cornerRadius * existing.currentScale, atLocalX: lx)
                                    shedParticles.append(ShedParticle(
                                        x: sx,
                                        y: sy,
                                        vx: CGFloat.random(in: -12...12),
                                        vy: CGFloat.random(in: 4...18),
                                        radius: CGFloat.random(in: 1.3...2.2),
                                        life: 0,
                                        maxLife: CGFloat.random(in: 0.70...1.25),
                                        isWaterDrop: false
                                    ))
                                }
                            }
                        }
                    }

                    // 3. Horizontal swipe / slide inertia (applies to swiping thumbnails AND sliding buttons!)
                    if abs(smoothedVx) > 22 || abs(accelX) > 240 {
                        if ledge.isScrolling && abs(smoothedVx) > abs(strongestSwipeVx) { strongestSwipeVx = smoothedVx }
                        let intensity = min(1.0, (abs(smoothedVx) / 480.0) + (abs(accelX) / 3600.0))
                        var shifted = bins
                        let shiftWeight = min(0.32, intensity * 0.24)
                        if smoothedVx > 0 {
                            for i in 0..<(n - 1) {
                                let move = bins[i + 1] * shiftWeight
                                shifted[i] += move
                                shifted[i + 1] -= move
                            }
                        } else {
                            for i in stride(from: n - 1, through: 1, by: -1) {
                                let move = bins[i - 1] * shiftWeight
                                shifted[i] += move
                                shifted[i - 1] -= move
                            }
                        }
                        let shedChance = min(0.75, intensity * 0.65)
                        for i in 0..<n where shifted[i] > 0.65 && shedParticles.count < 110 {
                            if CGFloat.random(in: 0...1) < shedChance * 0.16 {
                                let lost = min(shifted[i], CGFloat.random(in: 0.55...1.45) * (0.45 + intensity))
                                shifted[i] = max(0, shifted[i] - lost)
                                let lx = (CGFloat(i) + 0.5) * (newVis.width / CGFloat(n))
                                let sx = newVis.minX + lx
                                let sy = rimY(for: newVis, cornerRadius: ledge.cornerRadius * newScale, atLocalX: lx) - shifted[i] * 0.5
                                shedParticles.append(ShedParticle(
                                    x: sx,
                                    y: sy,
                                    vx: smoothedVx * CGFloat.random(in: 0.22...0.48) + CGFloat.random(in: -22...22),
                                    vy: CGFloat.random(in: -28 ... -6),
                                    radius: CGFloat.random(in: 1.5...2.8),
                                    life: 0,
                                    maxLife: CGFloat.random(in: 0.85...1.55),
                                    isWaterDrop: false
                                ))
                            }
                        }
                        bins = shifted
                    }
                }

                existing.ledge = ledge
                existing.currentScale = newScale
                existing.visualRect = newVis
                existing.bins = bins
                existing.vx = smoothedVx
                existing.vy = smoothedVy
                existing.missingFrames = 0
                pilesByID[ledge.id] = existing
            } else {
                let vis = scaledRect(rawRect, scale: targetScale)
                pilesByID[ledge.id] = LedgePile(
                    ledge: ledge,
                    currentScale: targetScale,
                    visualRect: vis,
                    bins: Array(repeating: 0, count: count)
                )
            }
        }

        // 18-frame grace window so SwiftUI button transitions never randomly erase accumulated snow
        for key in Array(pilesByID.keys) where !seen.contains(key) {
            pilesByID[key]?.missingFrames += 1
            if (pilesByID[key]?.missingFrames ?? 0) > 18 {
                pilesByID.removeValue(forKey: key)
            }
        }
        return strongestSwipeVx
    }

    func step(now: Date, size: CGSize, ledges: [SnowLedge], spawning: Bool) {
        guard size.width > 40, size.height > 40 else { return }
        canvasSize = size
        let dt: CGFloat
        if let lastTick {
            dt = CGFloat(min(0.05, max(0.004, now.timeIntervalSince(lastTick))))
        } else {
            dt = 1.0 / 60.0
        }
        lastTick = now
        elapsed += dt

        let targetCount = 128
        if spawning {
            if !hasSeededInitialFlakes && flakes.isEmpty {
                hasSeededInitialFlakes = true
                flakes = (0..<targetCount).map { _ in spawnFlake(in: size, randomY: true) }
            } else if flakes.count < targetCount {
                // Smoothly ramp snowfall back in from the top when unpaused
                let addCount = min(3, targetCount - flakes.count)
                for _ in 0..<addCount {
                    flakes.append(spawnFlake(in: size, randomY: false))
                }
            }
        }
        let swipeGust = syncPiles(with: ledges, dt: dt)
        let activeIDs = Array(pilesByID.keys)
        let globalWind = sin(elapsed * 0.34) * 14.0 + sin(elapsed * 0.87) * 5.5

        // 1. Advance falling snowflakes & collide against live scaled visualRects
        var remainingFlakes = [Flake]()
        remainingFlakes.reserveCapacity(flakes.count)
        for var f in flakes {
            let prevY = f.y
            let windScale: CGFloat = f.depth == 0 ? 0.55 : (f.depth == 1 ? 1.0 : 1.35)
            let localDrift = cos(elapsed * f.swayFreq + f.phase) * f.swayAmp
            let wake: CGFloat = (abs(swipeGust) > 30 && f.y > size.height * 0.50) ? (swipeGust * 0.14 * windScale) : 0
            f.x += (globalWind * windScale + localDrift + wake) * dt
            f.y += f.vy * dt

            if f.x < -28 { f.x = size.width + 24 }
            else if f.x > size.width + 28 { f.x = -24 }

            var collided = false
            if f.depth == 1 {
                for id in activeIDs {
                    guard var pile = pilesByID[id], pile.missingFrames == 0 else { continue }
                    let rect = pile.visualRect
                    guard rect.maxX > 0 && rect.minX < size.width else { continue }
                    let inset: CGFloat = min(5.0, rect.width * 0.10)
                    guard f.x >= rect.minX + inset && f.x <= rect.maxX - inset else { continue }
                    let lx = f.x - rect.minX
                    let bin = min(pile.bins.count - 1, max(0, Int(lx / (rect.width / CGFloat(pile.bins.count)))))
                    let surfaceY = rimY(for: rect, cornerRadius: pile.ledge.cornerRadius * pile.currentScale, atLocalX: lx) - pile.bins[bin]
                    if prevY <= surfaceY + 4.5 && f.y >= surfaceY - 1.5 {
                        let deposit = f.radius * 0.58
                        pile.bins[bin] += deposit
                        if bin > 0 { pile.bins[bin - 1] += deposit * 0.48 }
                        if bin + 1 < pile.bins.count { pile.bins[bin + 1] += deposit * 0.48 }
                        pilesByID[id] = pile
                        collided = true
                        break
                    }
                }
            }

            if collided || f.y > size.height + 14 {
                if spawning {
                    remainingFlakes.append(spawnFlake(in: size, randomY: false))
                }
            } else {
                remainingFlakes.append(f)
            }
        }
        flakes = remainingFlakes

        // 2. Angle-of-repose settling, gentle equilibrium melt, and edge dripping/clump shedding
        for id in activeIDs {
            guard var pile = pilesByID[id] else { continue }
            let rect = pile.visualRect
            let n = pile.bins.count
            guard n >= 4 else { continue }
            let maxCap: CGFloat = pile.ledge.isScrolling ? 7.8 : (rect.width > 70 ? 7.2 : 5.2)
            var next = pile.bins

            for b in 0..<n {
                if spawning && next[b] > maxCap * 0.55 {
                    next[b] = max(0, next[b] - 0.022 * dt)
                }
                if b + 1 < n {
                    let diff = next[b] - next[b + 1]
                    if abs(diff) > 0.80 {
                        let transfer = (diff - (diff > 0 ? 0.80 : -0.80)) * 0.28
                        next[b] -= transfer
                        next[b + 1] += transfer
                    }
                }
                let lx = (CGFloat(b) + 0.5) * (rect.width / CGFloat(n))
                let edgeDist = min(lx, rect.width - lx)
                let shoulderSlope: CGFloat = pile.ledge.isScrolling ? 0.65 : 0.50
                let shoulderLimit = min(maxCap, max(0.0, (edgeDist - 2.5) * shoulderSlope))
                if next[b] > shoulderLimit {
                    let overflow = next[b] - shoulderLimit
                    next[b] = shoulderLimit
                    if overflow > 0.24 && shedParticles.count < 110 && rect.maxX > 0 && rect.minX < size.width {
                        let isLeft = lx < rect.width * 0.5
                        let dropX = rect.minX + lx
                        let dropY = rimY(for: rect, cornerRadius: pile.ledge.cornerRadius * pile.currentScale, atLocalX: lx) + 1.0
                        let isWater = CGFloat.random(in: 0...1) < 0.38
                        shedParticles.append(ShedParticle(
                            x: dropX,
                            y: dropY,
                            vx: (isLeft ? -1 : 1) * CGFloat.random(in: 4...14) + globalWind * 0.15 + pile.vx * 0.25,
                            vy: CGFloat.random(in: 6...20),
                            radius: isWater ? CGFloat.random(in: 1.2...1.8) : CGFloat.random(in: 1.5...2.4),
                            life: 0,
                            maxLife: CGFloat.random(in: 0.75...1.35),
                            isWaterDrop: isWater
                        ))
                    }
                }
            }
            pile.bins = next
            pilesByID[id] = pile
        }

        // 3. Advance falling clumps & droplets under gravity
        var alive = [ShedParticle]()
        alive.reserveCapacity(shedParticles.count)
        for var p in shedParticles {
            p.life += dt
            if p.life < p.maxLife && p.y < size.height + 16 {
                p.vx *= max(0.88, 1.0 - 1.2 * dt)
                p.vy += (p.isWaterDrop ? 230.0 : 155.0) * dt
                p.x += (p.vx + globalWind * 0.15) * dt
                p.y += p.vy * dt
                alive.append(p)
            }
        }
        shedParticles = alive
    }
}

struct WinterSnowOverlay: View {
    let ledgeBox: SnowLedgeBox
    let enabled: Bool

    static var isWinterDate: Bool {
        let comps = Calendar.current.dateComponents([.month, .day], from: Date())
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return m == 12 || (m == 1 && d <= 7)
    }

    private var engine: SnowPhysicsEngine { ledgeBox.engine }

    var body: some View {
        Group {
            if enabled || engine.hasAnySnow {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                    Canvas { ctx, size in
                        engine.step(now: timeline.date, size: size, ledges: ledgeBox.ledges, spawning: enabled)

                        for f in engine.flakes {
                            let center = CGPoint(x: f.x, y: f.y)
                            let outerR = f.depth == 2 ? (f.radius * 1.45) : (f.radius * 1.2)
                            let grad = Gradient(stops: [
                                .init(color: .white.opacity(f.alpha), location: 0.0),
                                .init(color: Color(red: 0.91, green: 0.96, blue: 1.0).opacity(f.alpha * 0.58), location: 0.52),
                                .init(color: .white.opacity(0.0), location: 1.0)
                            ])
                            let rect = CGRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2)
                            ctx.fill(Path(ellipseIn: rect), with: .radialGradient(grad, center: center, startRadius: 0, endRadius: outerR))
                        }

                        for pile in engine.pilesByID.values where pile.missingFrames == 0 {
                            let rect = pile.visualRect
                            guard rect.maxX > -10 && rect.minX < size.width + 10 else { continue }
                            let bins = pile.bins
                            let maxH = bins.max() ?? 0
                            guard maxH >= 0.30 else { continue }
                            let step = rect.width / CGFloat(bins.count)
                            let effCorner = pile.ledge.cornerRadius * pile.currentScale

                            var topPts = [CGPoint]()
                            var botPts = [CGPoint]()
                            topPts.reserveCapacity(bins.count)
                            botPts.reserveCapacity(bins.count)

                            for i in 0..<bins.count {
                                let lx = (CGFloat(i) + 0.5) * step
                                let x = rect.minX + lx
                                let base = engine.rimY(for: rect, cornerRadius: effCorner, atLocalX: lx)
                                let h = bins[i]
                                topPts.append(CGPoint(x: x, y: base - h))
                                botPts.append(CGPoint(x: x, y: base + min(1.8, h * 0.35)))
                            }
                            guard topPts.count >= 3 else { continue }

                            var snowPath = Path()
                            snowPath.move(to: botPts[0])
                            snowPath.addLine(to: topPts[0])
                            for i in 1..<topPts.count {
                                let prev = topPts[i - 1]
                                let cur = topPts[i]
                                let mid = CGPoint(x: (prev.x + cur.x) * 0.5, y: (prev.y + cur.y) * 0.5)
                                snowPath.addQuadCurve(to: mid, control: prev)
                            }
                            if let lastTop = topPts.last { snowPath.addLine(to: lastTop) }
                            if let lastBot = botPts.last { snowPath.addLine(to: lastBot) }
                            for i in stride(from: botPts.count - 2, through: 0, by: -1) {
                                let prev = botPts[i + 1]
                                let cur = botPts[i]
                                let mid = CGPoint(x: (prev.x + cur.x) * 0.5, y: (prev.y + cur.y) * 0.5)
                                snowPath.addQuadCurve(to: mid, control: prev)
                            }
                            snowPath.closeSubpath()

                            let topY = rect.minY - maxH
                            let botY = rect.minY + 3.0

                            ctx.drawLayer { layer in
                                layer.addFilter(.shadow(color: .black.opacity(0.32), radius: 2.2, x: 0, y: 1.5))
                                layer.fill(
                                    snowPath,
                                    with: .linearGradient(
                                        Gradient(stops: [
                                            .init(color: .white.opacity(0.95), location: 0.0),
                                            .init(color: Color(red: 0.92, green: 0.95, blue: 0.99).opacity(0.90), location: 0.55),
                                            .init(color: Color(red: 0.78, green: 0.85, blue: 0.94).opacity(0.76), location: 1.0)
                                        ]),
                                        startPoint: CGPoint(x: rect.midX, y: topY),
                                        endPoint: CGPoint(x: rect.midX, y: botY)
                                    )
                                )
                            }
                            ctx.stroke(snowPath, with: .color(.white.opacity(0.45)), lineWidth: 0.6)
                        }

                        for p in engine.shedParticles {
                            let fade = max(0.0, 1.0 - (p.life / p.maxLife))
                            if p.isWaterDrop {
                                let r = p.radius
                                let dropRect = CGRect(x: p.x - r * 0.8, y: p.y - r * 1.4, width: r * 1.6, height: r * 2.8)
                                ctx.fill(Path(ellipseIn: dropRect), with: .color(Color(red: 0.84, green: 0.93, blue: 1.0).opacity(0.68 * fade)))
                            } else {
                                let r = p.radius * 1.25
                                let c = CGPoint(x: p.x, y: p.y)
                                let grad = Gradient(colors: [.white.opacity(0.88 * fade), .white.opacity(0.0)])
                                ctx.fill(
                                    Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                                    with: .radialGradient(grad, center: c, startRadius: 0, endRadius: r)
                                )
                            }
                        }
                    }
                }
                .onDisappear { engine.pauseTick() }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 31. Pure-Swift DLNA / UPnP Smart TV Casting (SSDP + SOAP AVTransport)

struct DiscoveredDLNADevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let avTransportURL: URL
    let renderingControlURL: URL?
}

@MainActor
final class DLNACastEngine: ObservableObject {
    @Published private(set) var devices: [DiscoveredDLNADevice] = []
    @Published private(set) var activeDeviceName: String = ""
    @Published private(set) var isActive: Bool = false

    var onTimeUpdate: ((Double, Bool) -> Void)?
    var onEnded: (() -> Void)?
    var onStatusToast: ((String) -> Void)?
    var onDevicesChanged: (() -> Void)?

    private let httpServer = LocalMediaHTTPServer()
    private var discoveryTask: Task<Void, Never>?
    private var castTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var remuxProcess: Process?
    private var tempDir: URL?
    private var activeDevice: DiscoveredDLNADevice?
    private var streamStartOffset = 0.0
    private(set) var currentTime = 0.0

    func startDiscovery() {
        stopDiscovery()
        discoveryTask = Task(priority: .utility) { [weak self] in
            let found = await Self.discoverSSDPDevices()
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.devices = found
                self.onDevicesChanged?()
            }
        }
    }

    func stopDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = nil
    }

    private static func discoverSSDPDevices() async -> [DiscoveredDLNADevice] {
        let locations: [URL] = await Task.detached(priority: .utility) { () -> [URL] in
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return [] }
            defer { close(fd) }

            var reuse: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 1, tv_usec: 600_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = UInt16(1900).bigEndian
            _ = "239.255.255.250".withCString { inet_pton(AF_INET, $0, &dst.sin_addr) }

            let query = [
                "M-SEARCH * HTTP/1.1",
                "HOST: 239.255.255.250:1900",
                "MAN: \"ssdp:discover\"",
                "MX: 2",
                "ST: urn:schemas-upnp-org:service:AVTransport:1",
                "", ""
            ].joined(separator: "\r\n")

            let payload = Data(query.utf8)
            for _ in 0..<2 {
                payload.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    withUnsafePointer(to: &dst) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            _ = sendto(fd, base, payload.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }

            var seen = Set<String>()
            var urls = [URL]()
            var buf = [UInt8](repeating: 0, count: 4096)
            let deadline = Date().addingTimeInterval(2.4)
            while Date() < deadline {
                let n = recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                let text = String(decoding: buf[0..<n], as: UTF8.self)
                for line in text.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("location:") {
                        let raw = line.dropFirst(9).trimmingCharacters(in: .whitespacesAndNewlines)
                        if seen.insert(raw).inserted, let u = URL(string: raw) {
                            urls.append(u)
                        }
                    }
                }
            }
            return urls
        }.value

        var results = [DiscoveredDLNADevice]()
        for loc in locations {
            guard !Task.isCancelled,
                  let (data, resp) = try? await URLSession.shared.data(from: loc),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let xml = String(data: data, encoding: .utf8) else { continue }
            guard let parsed = parseDeviceXML(xml, baseURL: loc) else { continue }
            if !results.contains(where: { $0.id == parsed.id }) {
                results.append(parsed)
            }
        }
        return results.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func parseDeviceXML(_ xml: String, baseURL: URL) -> DiscoveredDLNADevice? {
        let name = xml.firstMatch(of: /(?is)<friendlyName>([^<]+)<\/friendlyName>/)
            .map { String($0.1).trimmingCharacters(in: .whitespacesAndNewlines) }
            ?? (baseURL.host ?? "Smart TV")

        var avURL: URL?
        var rcURL: URL?
        for m in xml.matches(of: /(?is)<service>(.*?)<\/service>/) {
            let block = String(m.1)
            guard let ctrl = block.firstMatch(of: /(?is)<controlURL>([^<]+)<\/controlURL>/)
                .map({ String($0.1).trimmingCharacters(in: .whitespacesAndNewlines) }),
                  let resolved = URL(string: ctrl, relativeTo: baseURL)?.absoluteURL else { continue }
            if block.contains("AVTransport") { avURL = resolved }
            else if block.contains("RenderingControl") { rcURL = resolved }
        }
        guard let avTransportURL = avURL else { return nil }
        return DiscoveredDLNADevice(
            id: avTransportURL.absoluteString,
            name: name,
            avTransportURL: avTransportURL,
            renderingControlURL: rcURL
        )
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func formatHMS(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    private static func parseHMS(_ raw: String) -> Double? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }

    @discardableResult
    private static func sendSOAP(to url: URL, service: String, action: String, innerXML: String) async -> String? {
        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:\(action) xmlns:u="urn:schemas-upnp-org:service:\(service):1">
              \(innerXML)
            </u:\(action)>
          </s:Body>
        </s:Envelope>
        """
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:\(service):1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(envelope.utf8)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func cast(to device: DiscoveredDLNADevice,
              mediaURL: URL,
              title: String,
              videoCodec: String,
              audioCodec: String,
              audioFFIndex: Int?,
              forceAudioRemux: Bool = false,
              startSeconds: Double) {
        stop(stopReceiver: false)
        activeDevice = device
        activeDeviceName = device.name
        isActive = true
        currentTime = max(0, startSeconds)
        streamStartOffset = 0
        onStatusToast?("Connecting to \(device.name)…")

        castTask = Task { [weak self] in
            guard let self else { return }
            let streamURLString: String
            let mimeType: String

            if !mediaURL.isFileURL {
                streamURLString = mediaURL.absoluteString
                mimeType = "video/mp4"
            } else {
                let ext = mediaURL.pathExtension.lowercased()
                let vCodec = videoCodec.lowercased()
                let aCodec = audioCodec.lowercased()
                let directOK = !forceAudioRemux
                    && ["mp4", "m4v", "mkv", "mov", "ts", "m2ts"].contains(ext)
                    && ["h264", "avc", "hevc", "h265", ""].contains(vCodec)
                    && ["aac", "ac3", "eac3", "mp3", ""].contains(aCodec)

                if directOK {
                    let fname = "dlna.\(ext)"
                    guard let base = await self.httpServer.start(directory: nil, directFile: mediaURL, directName: fname),
                          !Task.isCancelled else { return }
                    streamURLString = base.appendingPathComponent(fname).absoluteString
                    mimeType = ext == "mkv" ? "video/x-matroska" : (ext == "ts" || ext == "m2ts" ? "video/mp2t" : "video/mp4")
                } else {
                    let dir = cache.appendingPathComponent("dlna-\(UUID().uuidString)", isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    self.tempDir = dir
                    guard let base = await self.httpServer.start(directory: dir, directFile: nil),
                          !Task.isCancelled else { return }

                    let outTS = dir.appendingPathComponent("stream.ts")
                    let seekStart = max(0, startSeconds)
                    self.streamStartOffset = seekStart > 1.0 ? seekStart : 0
                    var args = ["-nostdin", "-v", "error", "-y", "-drc_scale", "0"]
                    if self.streamStartOffset > 0 { args.append(contentsOf: ["-ss", String(format: "%.2f", self.streamStartOffset)]) }
                    args.append(contentsOf: ["-i", mediaURL.path, "-map", "0:v:0", "-map", audioFFIndex.map { "0:\($0)" } ?? "0:a:0?", "-sn", "-dn"])
                    if vCodec == "h264" || vCodec == "avc" || vCodec == "hevc" || vCodec == "h265" {
                        args.append(contentsOf: ["-c:v", "copy"])
                    } else {
                        args.append(contentsOf: ["-c:v", "h264_videotoolbox", "-b:v", "14M"])
                    }
                    if ["aac", "ac3", "eac3"].contains(aCodec) {
                        args.append(contentsOf: ["-c:a", "copy"])
                    } else {
                        args.append(contentsOf: ["-c:a", "aac", "-b:a", "384k", "-ac", "2"])
                    }
                    args.append(contentsOf: ["-f", "mpegts", outTS.path])

                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
                    proc.qualityOfService = .userInitiated
                    proc.arguments = args
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    do { try proc.run() } catch {
                        self.onStatusToast?("Could not start DLNA stream")
                        self.stop(stopReceiver: false)
                        return
                    }
                    self.remuxProcess = proc
                    for _ in 0..<30 {
                        if Task.isCancelled { return }
                        if let sz = (try? FileManager.default.attributesOfItem(atPath: outTS.path)[.size] as? NSNumber)?.intValue, sz > 256_000 {
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                    streamURLString = base.appendingPathComponent("stream.ts").absoluteString
                    mimeType = "video/mp2t"
                }
            }

            guard !Task.isCancelled else { return }
            let didl = """
            <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
              <item id="0" parentID="-1" restricted="1">
                <dc:title>\(Self.xmlEscape(title))</dc:title>
                <upnp:class>object.item.videoItem.movie</upnp:class>
                <res protocolInfo="http-get:*:\(mimeType):DLNA.ORG_OP=01;DLNA.ORG_CI=0">\(Self.xmlEscape(streamURLString))</res>
              </item>
            </DIDL-Lite>
            """
            let setBody = "<InstanceID>0</InstanceID><CurrentURI>\(Self.xmlEscape(streamURLString))</CurrentURI><CurrentURIMetaData>\(Self.xmlEscape(didl))</CurrentURIMetaData>"
            let okSet = await Self.sendSOAP(to: device.avTransportURL, service: "AVTransport", action: "SetAVTransportURI", innerXML: setBody)
            guard okSet != nil, !Task.isCancelled else {
                self.onStatusToast?("TV rejected DLNA stream")
                self.stop(stopReceiver: false)
                return
            }
            _ = await Self.sendSOAP(to: device.avTransportURL, service: "AVTransport", action: "Play", innerXML: "<InstanceID>0</InstanceID><Speed>1</Speed>")
            if self.streamStartOffset == 0 && startSeconds > 2.0 {
                try? await Task.sleep(for: .milliseconds(700))
                self.seek(to: startSeconds)
            }
            self.onStatusToast?("Casting to \(device.name)")
            self.startPolling(device: device)
        }
    }

    private func startPolling(device: DiscoveredDLNADevice) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            var sawPlaying = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled, self.isActive else { break }
                async let posXML = Self.sendSOAP(to: device.avTransportURL, service: "AVTransport", action: "GetPositionInfo", innerXML: "<InstanceID>0</InstanceID>")
                async let stateXML = Self.sendSOAP(to: device.avTransportURL, service: "AVTransport", action: "GetTransportInfo", innerXML: "<InstanceID>0</InstanceID>")
                let (pResp, sResp) = await (posXML, stateXML)
                guard !Task.isCancelled, self.isActive else { break }

                var isPaused = false
                if let sResp, let m = sResp.firstMatch(of: /(?is)<CurrentTransportState>([^<]+)<\/CurrentTransportState>/) {
                    let st = String(m.1).uppercased()
                    if st == "PLAYING" { sawPlaying = true }
                    else if st == "PAUSED_PLAYBACK" { isPaused = true }
                    else if st == "STOPPED" && sawPlaying {
                        self.onEnded?()
                        break
                    }
                }
                if let pResp, let m = pResp.firstMatch(of: /(?is)<RelTime>([^<]+)<\/RelTime>/),
                   let rel = Self.parseHMS(String(m.1)) {
                    self.currentTime = max(0, self.streamStartOffset + rel)
                    self.onTimeUpdate?(self.currentTime, isPaused)
                }
            }
        }
    }

    func setPaused(_ paused: Bool) {
        guard let dev = activeDevice else { return }
        let action = paused ? "Pause" : "Play"
        let body = paused ? "<InstanceID>0</InstanceID>" : "<InstanceID>0</InstanceID><Speed>1</Speed>"
        Task { _ = await Self.sendSOAP(to: dev.avTransportURL, service: "AVTransport", action: action, innerXML: body) }
    }

    func seek(to seconds: Double) {
        guard let dev = activeDevice else { return }
        currentTime = max(0, seconds)
        let target = Self.formatHMS(max(0, currentTime - streamStartOffset))
        Task {
            _ = await Self.sendSOAP(
                to: dev.avTransportURL,
                service: "AVTransport",
                action: "Seek",
                innerXML: "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(target)</Target>"
            )
        }
    }

    func setVolume(_ level: Double, muted: Bool) {
        guard let rc = activeDevice?.renderingControlURL else { return }
        let vol = Int((min(1.0, max(0.0, level)) * 100.0).rounded())
        Task {
            _ = await Self.sendSOAP(
                to: rc,
                service: "RenderingControl",
                action: "SetMute",
                innerXML: "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredMute>\(muted ? 1 : 0)</DesiredMute>"
            )
            _ = await Self.sendSOAP(
                to: rc,
                service: "RenderingControl",
                action: "SetVolume",
                innerXML: "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>\(vol)</DesiredVolume>"
            )
        }
    }

    func stop(stopReceiver: Bool = true) {
        castTask?.cancel()
        castTask = nil
        pollTask?.cancel()
        pollTask = nil
        if stopReceiver, let dev = activeDevice {
            let url = dev.avTransportURL
            Task { _ = await Self.sendSOAP(to: url, service: "AVTransport", action: "Stop", innerXML: "<InstanceID>0</InstanceID>") }
        }
        httpServer.stop()
        if let proc = remuxProcess {
            if proc.isRunning { proc.terminate() }
            remuxProcess = nil
        }
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
            tempDir = nil
        }
        activeDevice = nil
        isActive = false
        activeDeviceName = ""
    }
}

// MARK: - 32. Native macOS Trackpad Two-Finger Swipe Right to Go Back

/// Marks a SwiftUI shelf even when its scroll bars are hidden or all items fit.
struct HorizontalShelfSwipeRegion: NSViewRepresentable {
    final class RegionView: NSView {
        private static let regions = NSHashTable<RegionView>.weakObjects()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { Self.regions.remove(self) }
            else { Self.regions.add(self) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        static func contains(_ point: NSPoint, in window: NSWindow) -> Bool {
            regions.allObjects.contains { view in
                view.window === window && !view.isHiddenOrHasHiddenAncestor
                    && view.bounds.intersection(view.visibleRect).contains(view.convert(point, from: nil))
            }
        }
    }

    func makeNSView(context: Context) -> RegionView { RegionView() }
    func updateNSView(_ view: RegionView, context: Context) {}
}

struct SwipeBackGestureMonitor: NSViewRepresentable {
    let direction: LibraryBackSwipe
    let onBack: () -> Void

    final class MonitorView: NSView {
        var onBack: (() -> Void)?
        var direction: LibraryBackSwipe = .right
        private var monitor: Any?
        private var accumX: CGFloat = 0
        private var accumY: CGFloat = 0
        private var triggered = false
        private var blockedByHorizontalScroll = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                removeMonitor()
            } else {
                installMonitor()
            }
        }

        private func isOverHorizontalRow(in win: NSWindow, at point: NSPoint) -> Bool {
            if HorizontalShelfSwipeRegion.RegionView.contains(point, in: win) { return true }
            guard let content = win.contentView else { return false }
            var current = content.hitTest(content.convert(point, from: nil))
            while let view = current {
                if let scroll = view as? NSScrollView, let document = scroll.documentView,
                   document.bounds.width > scroll.contentView.bounds.width + 6 {
                    return true
                }
                current = view.superview
            }
            return false
        }

        private func installMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .swipe]) { [weak self] event in
                guard let self, self.direction != .disabled, let win = self.window, event.windowNumber == win.windowNumber, win.sheets.isEmpty else {
                    return event
                }
                if event.type == .swipe {
                    guard !self.blockedByHorizontalScroll,
                          !self.isOverHorizontalRow(in: win, at: event.locationInWindow) else { return event }
                    if self.direction.directedDistance(Double(event.deltaX)) > 0 {
                        DispatchQueue.main.async { self.onBack?() }
                        return nil
                    }
                    return event
                }
                guard event.hasPreciseScrollingDeltas, event.momentumPhase == [] else { return event }
                switch event.phase {
                case .began:
                    self.accumX = 0
                    self.accumY = 0
                    self.triggered = false
                    self.blockedByHorizontalScroll = self.isOverHorizontalRow(in: win, at: event.locationInWindow)
                case .changed:
                    guard !self.triggered && !self.blockedByHorizontalScroll else { break }
                    let physicalDX = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
                    self.accumX += physicalDX
                    self.accumY += event.scrollingDeltaY
                    if self.direction.directedDistance(Double(self.accumX)) >= 70 && abs(self.accumX) > abs(self.accumY) * 1.65 {
                        self.triggered = true
                        DispatchQueue.main.async { self.onBack?() }
                    }
                case .ended, .cancelled:
                    self.accumX = 0
                    self.accumY = 0
                    self.triggered = false
                    self.blockedByHorizontalScroll = false
                default:
                    break
                }
                return event
            }
        }

        private func removeMonitor() {
            if let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
        }

        deinit {
            removeMonitor()
        }
    }

    func makeNSView(context: Context) -> MonitorView {
        let v = MonitorView(frame: .zero)
        v.direction = direction
        v.onBack = onBack
        return v
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.direction = direction
        nsView.onBack = onBack
    }
}
