import AppKit
import AVFoundation
import CoreMedia
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreServices
import Foundation
import IOKit.ps
import Network
import Security
import FoundationModels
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

    static func parse(plain: String, rawAss: String, baseSize: CGFloat, baseColor: Color, defaultItalic: Bool) -> AttributedString {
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
            var font = Font.system(size: baseSize, weight: weight)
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
            var font = Font.system(size: baseSize, weight: .semibold)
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
                    proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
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
                proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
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
            proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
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

        // Keep strictly earlier dialogue sampled across the watched portion so it fits cleanly in on-device context.
        let joinedAll = prior.map(\.text).joined(separator: " ")
        let excerpt: String
        if joinedAll.count <= 6500 {
            excerpt = joinedAll
        } else {
            let early = String(joinedAll.prefix(2000))
            let recent = String(joinedAll.suffix(4200))
            excerpt = early + "\n[...]\n" + recent
        }

        do {
            let session = LanguageModelSession(
                instructions: "You write concise, spoiler-free movie and TV recaps strictly from the dialogue provided. Never invent plot points or mention anything after the dialogue ends."
            )
            let prompt = "Title: \(title)\nDialogue watched so far:\n\(excerpt)\n\nGive a crisp 3-bullet spoiler-free recap of what has happened up to this moment."
            let response = try await session.respond(to: prompt)
            return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return "Could not generate recap: \(error.localizedDescription)"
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
    private var onChange: (() -> Void)?
    private var watchedPaths: [String] = []

    func watch(paths: [String], onChange: @escaping () -> Void) {
        let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }.sorted()
        guard existing != watchedPaths || stream == nil else {
            self.onChange = onChange
            return
        }
        stop()
        self.onChange = onChange
        self.watchedPaths = existing
        guard !existing.isEmpty else { return }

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
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let ref = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &ctx,
            existing as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.2,
            flags
        ) else { return }

        FSEventStreamSetDispatchQueue(ref, queue)
        FSEventStreamStart(ref)
        stream = ref
    }

    private func scheduleDebounce() {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async { self?.onChange?() }
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    func stop() {
        debounceWork?.cancel()
        debounceWork = nil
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
    private static var lastUpdate = Date.distantPast

    static func update(percent: Double) {
        let clamped = max(0, min(100, Int(percent.rounded())))
        let now = Date()
        guard clamped != lastPercent, (lastPercent < 0 || now.timeIntervalSince(lastUpdate) >= 5.0 || clamped == 100) else {
            return
        }
        lastPercent = clamped
        lastUpdate = now
        NSApp.applicationIconImage = render(fraction: CGFloat(clamped) / 100.0)
    }

    static func clear() {
        guard lastPercent != -1 else { return }
        lastPercent = -1
        lastUpdate = .distantPast
        NSApp.applicationIconImage = nil
    }

    private static func playTrianglePath(in rect: CGRect) -> CGPath {
        let side = min(rect.width, rect.height)
        let h = side * 0.72
        let w = h * 0.875
        let leftX = rect.midX - w * 0.44
        let rightX = leftX + w
        let p1 = CGPoint(x: leftX, y: rect.midY + h * 0.5)
        let p2 = CGPoint(x: rightX, y: rect.midY)
        let p3 = CGPoint(x: leftX, y: rect.midY - h * 0.5)
        let start = CGPoint(x: leftX, y: rect.midY)
        let radius = side * 0.092

        let path = CGMutablePath()
        path.move(to: start)
        path.addArc(tangent1End: p1, tangent2End: p2, radius: radius)
        path.addArc(tangent1End: p2, tangent2End: p3, radius: radius)
        path.addArc(tangent1End: p3, tangent2End: p1, radius: radius)
        path.closeSubpath()
        return path
    }

    private static func render(fraction: CGFloat) -> NSImage {
        let size = NSSize(width: 256, height: 256)
        return NSImage(size: size, flipped: false) { bounds in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let card = bounds.insetBy(dx: 22, dy: 22)
            let squircle = CGPath(roundedRect: card, cornerWidth: 48, cornerHeight: 48, transform: nil)

            // Deep obsidian glass backdrop matching Mavlo's dark app icon
            ctx.saveGState()
            ctx.addPath(squircle)
            ctx.clip()
            let bgColors = [
                NSColor(red: 0.07, green: 0.085, blue: 0.12, alpha: 1).cgColor,
                NSColor(red: 0.035, green: 0.042, blue: 0.06, alpha: 1).cgColor
            ] as CFArray
            if let bgGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: bgColors, locations: [0, 1]) {
                ctx.drawLinearGradient(bgGrad, start: CGPoint(x: card.midX, y: card.maxY), end: CGPoint(x: card.midX, y: card.minY), options: [])
            }
            if fraction > 0.02 {
                let glowColors = [
                    NSColor(red: 1.0, green: 0.44, blue: 0.02, alpha: 0.22 * fraction).cgColor,
                    NSColor.clear.cgColor
                ] as CFArray
                if let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: glowColors, locations: [0, 1]) {
                    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: bounds.midX, y: bounds.midY), startRadius: 8, endCenter: CGPoint(x: bounds.midX, y: bounds.midY), endRadius: 112, options: [])
                }
            }
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(squircle)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
            ctx.setLineWidth(2.5)
            ctx.strokePath()
            ctx.restoreGState()

            let logoRect = bounds.insetBy(dx: 48, dy: 48)
            let tri = playTrianglePath(in: logoRect)
            let tubeW: CGFloat = 24.0
            let liquidW: CGFloat = tubeW * 0.86

            // 1. Hollow glass triangle tube outline
            ctx.saveGState()
            ctx.addPath(tri)
            ctx.setLineWidth(tubeW)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.20).cgColor)
            ctx.strokePath()
            ctx.addPath(tri)
            ctx.setLineWidth(liquidW)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
            ctx.strokePath()
            ctx.restoreGState()

            // 2. Molten amber liquid rising inside the hollow play-triangle tube
            let clamped = max(0.0, min(1.0, fraction))
            if clamped > 0.005 {
                let strokedTri = tri.copy(strokingWithWidth: liquidW, lineCap: .round, lineJoin: .round, miterLimit: 4)
                let box = strokedTri.boundingBoxOfPath
                let fillTopY = box.minY + box.height * clamped

                ctx.saveGState()
                ctx.addPath(strokedTri)
                ctx.clip()
                ctx.clip(to: CGRect(x: box.minX - 4, y: box.minY - 4, width: box.width + 8, height: max(2, fillTopY - box.minY + 4)))

                let liqColors = [
                    NSColor(red: 0.98, green: 0.24, blue: 0.00, alpha: 1).cgColor,
                    NSColor(red: 1.00, green: 0.46, blue: 0.02, alpha: 1).cgColor,
                    NSColor(red: 1.00, green: 0.68, blue: 0.12, alpha: 1).cgColor
                ] as CFArray
                if let liqGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: liqColors, locations: [0, 0.55, 1]) {
                    ctx.drawLinearGradient(liqGrad, start: CGPoint(x: box.minX, y: box.minY), end: CGPoint(x: box.maxX, y: box.maxY), options: [])
                }
                // Subtle golden meniscus crest at the liquid surface
                if clamped < 0.98 {
                    ctx.setFillColor(NSColor(red: 1.0, green: 0.88, blue: 0.48, alpha: 0.55).cgColor)
                    ctx.fill(CGRect(x: box.minX, y: fillTopY - 3.5, width: box.width, height: 3.5))
                }
                ctx.restoreGState()
            }

            // 3. Top specular highlight along tube rim
            ctx.saveGState()
            ctx.translateBy(x: -3.0, y: 3.5)
            ctx.addPath(tri)
            ctx.setLineWidth(3.2)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.42).cgColor)
            ctx.strokePath()
            ctx.restoreGState()

            return true
        }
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

struct ViewerProfile: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var name: String
    var isGuest: Bool

    static let primary = ViewerProfile(id: "default", name: "Primary", isGuest: false)
    static let guest = ViewerProfile(id: "guest", name: "Guest (No Tracking)", isGuest: true)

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

// MARK: - 11. On-the-Fly SDH Caption Cleaner (Edge-Case Safe)

enum SDHSubtitleCleaner {
    static func clean(_ raw: String, isAss: Bool = false) -> String {
        guard !raw.isEmpty else { return "" }
        let lines = raw
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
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

            // Strip [bracketed sound effects] and standalone (parenthesized cues) while sparing years like (2024)
            line = line.replacingOccurrences(of: #"(?i)\[[^\]\n]{1,70}\]"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"(?i)\((?!\d{4}\))[a-z][^\)\n]{1,55}\)"#, with: "", options: .regularExpression)
            // Strip leading ALL-CAPS speaker prefixes like "JOHN:" or "- SARAH:"
            line = line.replacingOccurrences(of: #"^(\s*[-–—]\s*)?[A-Z][A-Z0-9 .'\-]{1,20}:\s+"#, with: "$1", options: .regularExpression)
            line = line.replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
            line = line.trimmingCharacters(in: .whitespacesAndNewlines)

            // Drop residual music notes or lone punctuation if all text in the line was an SDH sound cue
            let strippedCheck = line
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\{[^}]+\}"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: " -–—♪♫•·.,:;!"))
            if !strippedCheck.isEmpty {
                cleanedLines.append(leadingTags + line)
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

// MARK: - 14. Automatic Night Shift Suspension During Full Screen Playback

@MainActor
final class NightShiftGuard {
    static let shared = NightShiftGuard()
    private static var loadedFramework = false
    private var client: NSObject?
    private var suspendedByMavlo = false
    private var terminateObserver: NSObjectProtocol?

    private func ensureClient() -> NSObject? {
        if let client { return client }
        if !Self.loadedFramework {
            Self.loadedFramework = Bundle(path: "/System/Library/PrivateFrameworks/CoreBrightness.framework")?.load() ?? false
        }
        guard let cls = NSClassFromString("CBBlueLightClient") as? NSObject.Type else { return nil }
        let obj = cls.init()
        self.client = obj
        if terminateObserver == nil {
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in NightShiftGuard.shared.restore() }
            }
        }
        return obj
    }

    private func isNightShiftCurrentlyEnabled(_ obj: NSObject) -> Bool {
        let sel = NSSelectorFromString("getBlueLightStatus:")
        guard obj.responds(to: sel), let imp = obj.method(for: sel) else { return false }
        typealias GetFn = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer) -> ObjCBool
        let fn = unsafeBitCast(imp, to: GetFn.self)
        var rawBuf = [UInt8](repeating: 0, count: 128)
        let ok = rawBuf.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            return fn(obj, sel, base).boolValue
        }
        // CBBlueLightStatus layout: byte 0 = active (BOOL), byte 1 = enabled (BOOL)
        return ok && rawBuf[1] != 0
    }

    private func setNightShiftEnabled(_ enabled: Bool, on obj: NSObject) {
        let sel = NSSelectorFromString("setEnabled:")
        guard obj.responds(to: sel), let imp = obj.method(for: sel) else { return }
        typealias SetFn = @convention(c) (AnyObject, Selector, ObjCBool) -> ObjCBool
        let fn = unsafeBitCast(imp, to: SetFn.self)
        _ = fn(obj, sel, ObjCBool(enabled))
    }

    func suspendIfNeeded() {
        guard !suspendedByMavlo, let obj = ensureClient() else { return }
        if isNightShiftCurrentlyEnabled(obj) {
            setNightShiftEnabled(false, on: obj)
            suspendedByMavlo = true
        }
    }

    func restore() {
        guard suspendedByMavlo, let obj = client else { return }
        suspendedByMavlo = false
        setNightShiftEnabled(true, on: obj)
    }
}

// MARK: - 15. Zero-App iPhone Couch Remote (Token-Protected Local Web Remote + QR Code)

@MainActor
final class CouchRemoteServer: ObservableObject {
    struct StateSnapshot: Encodable {
        let title: String
        let time: Double
        let duration: Double
        let paused: Bool
        let volume: Double
        let muted: Bool
        let speed: Double
        let subsVisible: Bool
        let bitstream: Bool
        let skipLabel: String
    }

    @Published private(set) var isRunning = false
    @Published private(set) var urlString = ""
    @Published private(set) var qrImage: NSImage?

    var stateProvider: (() -> StateSnapshot)?
    var onCommand: ((String, String?) -> Void)?

    private let queue = DispatchQueue(label: "com.mavlo.couchremote", qos: .userInitiated)
    private var listener: NWListener?
    private var token = ""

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
        guard !isRunning else { return }
        token = String(UUID().uuidString.filter(\.isHexDigit).prefix(8)).lowercased()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params, on: .any) else { return }
        l.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .ready = state, let port = l.port?.rawValue {
                    let ip = Self.lanIPv4() ?? "127.0.0.1"
                    let url = "http://\(ip):\(port)/?t=\(self.token)"
                    self.urlString = url
                    self.qrImage = Self.generateQR(for: url)
                    self.isRunning = true
                } else if case .failed = state {
                    self.stop()
                }
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        urlString = ""
        qrImage = nil
    }

    nonisolated private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let raw = String(data: data, encoding: .utf8),
                  let reqLine = raw.components(separatedBy: "\r\n").first else {
                conn.cancel()
                return
            }
            let parts = reqLine.split(separator: " ")
            guard parts.count >= 2 else { conn.cancel(); return }
            let target = String(parts[1])
            let comps = URLComponents(string: "http://localhost" + target)
            let path = comps?.path ?? "/"
            let query = Dictionary(uniqueKeysWithValues: (comps?.queryItems ?? []).map { ($0.name, $0.value ?? "") })

            Task { @MainActor [weak self] in
                guard let self else { conn.cancel(); return }
                guard query["t"] == self.token else {
                    self.sendResponse(status: "403 Forbidden", contentType: "text/plain", body: Data("Scan the QR code in Mavlo to pair.".utf8), on: conn)
                    return
                }
                if path == "/" {
                    self.sendResponse(status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(Self.remoteHTML(token: self.token).utf8), on: conn)
                } else if path == "/api/state" {
                    let snap = self.stateProvider?() ?? StateSnapshot(title: "Mavlo", time: 0, duration: 0, paused: true, volume: 100, muted: false, speed: 1, subsVisible: false, bitstream: false, skipLabel: "")
                    let body = (try? JSONEncoder().encode(snap)) ?? Data("{}".utf8)
                    self.sendResponse(status: "200 OK", contentType: "application/json", body: body, on: conn)
                } else if path == "/api/cmd" {
                    if let action = query["a"], !action.isEmpty {
                        self.onCommand?(action, query["v"])
                    }
                    self.sendResponse(status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8), on: conn)
                } else {
                    self.sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8), on: conn)
                }
            }
        }
    }

    private func sendResponse(status: String, contentType: String, body: Data, on conn: NWConnection) {
        var hdr = "HTTP/1.1 \(status)\r\n"
        hdr += "Content-Type: \(contentType)\r\n"
        hdr += "Content-Length: \(body.count)\r\n"
        hdr += "Cache-Control: no-store\r\n"
        hdr += "Connection: close\r\n\r\n"
        var payload = Data(hdr.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }

    private static func remoteHTML(token: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover,user-scalable=no">
        <meta name="apple-mobile-web-app-capable" content="yes"><meta name="apple-mobile-web-app-status-bar-style" content="black-translucent"><title>Mavlo Remote</title>
        <style>
        *{box-sizing:border-box;-webkit-tap-highlight-color:transparent;user-select:none;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display",sans-serif}
        body{margin:0;min-height:100svh;background:radial-gradient(ellipse at 50% -10%,rgba(255,112,16,.24),transparent 58%),radial-gradient(circle at 85% 95%,rgba(255,140,26,.12),transparent 45%),#090b10;color:#fff;display:flex;flex-direction:column;justify-content:space-between;gap:18px;padding:max(22px,env(safe-area-inset-top)) 20px max(24px,env(safe-area-inset-bottom))}
        .brand{display:flex;align-items:center;justify-content:space-between;padding:0 4px}
        .brand-left{display:flex;align-items:center;gap:10px;font-weight:700;letter-spacing:-.3px;font-size:16px;color:rgba(255,255,255,.92)}
        .dot{width:8px;height:8px;border-radius:50%;background:#ff8410;box-shadow:0 0 12px rgba(255,132,16,.85)}
        .pill-live{font-size:11px;font-weight:600;color:rgba(255,255,255,.68);background:rgba(255,255,255,.07);border:1px solid rgba(255,255,255,.12);padding:5px 10px;border-radius:999px;backdrop-filter:blur(16px)}
        .glass{background:linear-gradient(180deg,rgba(255,255,255,.10),rgba(255,255,255,.045));border:1px solid rgba(255,255,255,.16);box-shadow:inset 0 1px 0 rgba(255,255,255,.18),0 18px 44px rgba(0,0,0,.45);backdrop-filter:blur(28px);-webkit-backdrop-filter:blur(28px);border-radius:26px;padding:18px}
        h1{margin:0 0 4px;font-size:21px;font-weight:700;letter-spacing:-.4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
        .meta{font-size:12.5px;color:rgba(255,255,255,.62);display:flex;justify-content:space-between;font-variant-numeric:tabular-nums;margin-top:4px}
        input[type=range]{-webkit-appearance:none;appearance:none;width:100%;height:7px;border-radius:999px;background:rgba(255,255,255,.15);outline:none;margin:14px 0 6px}
        input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;appearance:none;width:28px;height:18px;border-radius:999px;background:#fff;box-shadow:0 3px 10px rgba(0,0,0,.45);border:1px solid rgba(0,0,0,.15)}
        .transport{display:flex;align-items:center;justify-content:center;gap:18px;padding:6px 0}
        button{border:1px solid rgba(255,255,255,.18);background:linear-gradient(180deg,rgba(255,255,255,.13),rgba(255,255,255,.06));color:#fff;border-radius:999px;font-weight:600;font-size:14px;cursor:pointer;backdrop-filter:blur(20px);-webkit-backdrop-filter:blur(20px);box-shadow:inset 0 1px 0 rgba(255,255,255,.22),0 8px 20px rgba(0,0,0,.32);transition:transform .12s ease,background .15s ease}
        button:active{transform:scale(.93);background:rgba(255,255,255,.22)}
        .circle{width:54px;height:54px;display:flex;align-items:center;justify-content:center;font-size:14px}
        .play{width:82px;height:82px;font-size:30px;background:linear-gradient(135deg,#ec4d00,#ff8614 55%,#ffb038);border:1px solid rgba(255,255,255,.35);box-shadow:inset 0 1px 1px rgba(255,255,255,.45),0 12px 32px rgba(255,120,16,.42)}
        .grid{display:grid;grid-template-columns:repeat(4,1fr);gap:10px;margin-top:10px}
        .chip{padding:12px 6px;font-size:12.5px;border-radius:16px}
        .chip.on{border-color:rgba(255,140,26,.78);background:rgba(255,132,16,.20)}
        #skip{display:none;width:100%;margin-top:12px;padding:12px;background:linear-gradient(135deg,#ec4d00,#ff9320);border:none;font-size:14px}
        </style></head><body>
        <div class="brand"><div class="brand-left"><span class="dot"></span>Mavlo</div><div class="pill-live" id="spd">1×</div></div>
        <div class="glass">
          <h1 id="title">Now Playing</h1>
          <input id="scrub" type="range" min="0" max="100" value="0" step="1">
          <div class="meta"><span id="t0">0:00</span><span id="t1">-0:00</span></div>
          <button id="skip" onclick="cmd('skip')">Skip</button>
        </div>
        <div class="transport">
          <button class="circle" onclick="cmd('chap',-1)" title="Prev Chapter">⏮</button>
          <button class="circle" onclick="cmd('seek',-10)">-10s</button>
          <button id="pp" class="circle play" onclick="cmd('toggle')">❚❚</button>
          <button class="circle" onclick="cmd('seek',10)">+10s</button>
          <button class="circle" onclick="cmd('chap',1)" title="Next Chapter">⏭</button>
        </div>
        <div class="glass">
          <div class="meta"><span>Volume</span><span id="vl">100%</span></div>
          <input id="vol" type="range" min="0" max="150" value="100" step="1">
          <div class="grid">
            <button class="chip" id="muteb" onclick="cmd('mute')">Mute</button>
            <button class="chip" id="subb" onclick="cmd('sub')">Subs</button>
            <button class="chip" onclick="cmd('audio')">Audio</button>
            <button class="chip" onclick="cmd('wdts')">-10s Sub</button>
          </div>
        </div>
        <script>
        const T="\(token)";let drag=false,vdrag=false,dur=0;
        const fmt=s=>{s=Math.max(0,Math.floor(s));const h=Math.floor(s/3600),m=Math.floor((s%3600)/60),x=s%60;return h?h+":"+String(m).padStart(2,"0")+":"+String(x).padStart(2,"0"):m+":"+String(x).padStart(2,"0")};
        const paintRange=el=>{const pct=Math.max(0,Math.min(100,((el.value-el.min)/(Math.max(1,el.max-el.min)))*100));el.style.background=`linear-gradient(90deg,#f56205 0%,#ff9e24 ${pct}%,rgba(255,255,255,.15) ${pct}%)`};
        const cmd=(a,v)=>fetch(`/api/cmd?t=${T}&a=${a}${v!==undefined?"&v="+encodeURIComponent(v):""}`,{method:"POST"}).then(()=>setTimeout(poll,110));
        const sc=document.getElementById("scrub"),vo=document.getElementById("vol");
        sc.oninput=()=>{drag=true;paintRange(sc);document.getElementById("t0").textContent=fmt(sc.value);document.getElementById("t1").textContent="-"+fmt(Math.max(0,dur-sc.value))};
        sc.onchange=()=>{drag=false;cmd("seekTo",sc.value)};
        vo.oninput=()=>{vdrag=true;paintRange(vo);document.getElementById("vl").textContent=vo.value+"%"};
        vo.onchange=()=>{vdrag=false;cmd("vol",vo.value)};
        async function poll(){try{const r=await fetch(`/api/state?t=${T}`);if(!r.ok)return;const d=await r.json();dur=d.duration||0;
        document.getElementById("title").textContent=d.title||"Mavlo";document.getElementById("pp").textContent=d.paused?"▶":"❚❚";
        document.getElementById("spd").textContent=(d.speed&&Math.abs(d.speed-1)>0.01?Number(d.speed.toFixed(2))+"×":"Live");
        if(!drag&&dur>0){sc.max=Math.floor(dur);sc.value=Math.floor(d.time||0);paintRange(sc);document.getElementById("t0").textContent=fmt(d.time||0);document.getElementById("t1").textContent="-"+fmt(Math.max(0,dur-(d.time||0)))}
        if(!vdrag){vo.disabled=!!d.bitstream;vo.value=Math.round(d.volume||0);paintRange(vo);document.getElementById("vl").textContent=d.bitstream?"HDMI":(d.muted?"Muted":Math.round(d.volume||0)+"%")}
        document.getElementById("subb").classList.toggle("on",!!d.subsVisible);
        document.getElementById("muteb").classList.toggle("on",!!d.muted);
        const sk=document.getElementById("skip");if(d.skipLabel){sk.style.display="block";sk.textContent=d.skipLabel}else{sk.style.display="none"}}catch(e){}}
        poll();setInterval(poll,1000);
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
            task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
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
            proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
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
