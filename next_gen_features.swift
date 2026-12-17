import AVFoundation
import CoreMedia
import CoreServices
import Foundation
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
