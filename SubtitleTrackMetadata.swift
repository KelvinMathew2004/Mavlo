import Foundation

enum SubtitleTrackMetadata {
    private static let formats: Set<String> = ["srt", "subrip", "ass", "ssa", "vtt", "webvtt", "sub", "sup", "pgs", "idx"]

    static func languageTag(_ raw: String) -> String? {
        let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "_", with: "-")
        guard tag.range(of: #"^[a-z]{2,3}(?:-[a-z0-9]{2,8})*$"#, options: .regularExpression) != nil,
              !["und", "unk", "mul", "zxx"].contains(tag), !formats.contains(tag) else { return nil }
        switch tag {
        case "pob": return "pt-br"
        case "spl": return "es-419"
        case "scc": return "sr"
        case "scr": return "hr"
        default: return tag
        }
    }

    private static func base(_ tag: String) -> String {
        String(tag.split(separator: "-").first ?? "")
    }

    static func languageName(_ raw: String, locale: Locale = .current) -> String? {
        guard let tag = languageTag(raw) else { return nil }
        let head = base(tag)
        guard let name = locale.localizedString(forLanguageCode: head),
              name.caseInsensitiveCompare(head) != .orderedSame else { return nil }
        let display = locale.localizedString(forIdentifier: tag) ?? name
        let resolved = display.caseInsensitiveCompare(tag) == .orderedSame ? name : display
        return resolved.prefix(1).uppercased(with: locale) + resolved.dropFirst()
    }

    static func matches(_ candidate: String, preferences: [String]) -> Bool {
        guard let candidate = languageTag(candidate) else { return false }
        let primary = base(candidate)
        let matching = Set(preferences.compactMap(languageTag).map(base))
        if matching.contains(primary) { return true }
        return PreferredLanguage.all.contains { item in
            let aliases = Set(item.codes.split(separator: ",").map { base(String($0)) })
            return aliases.contains(primary) && !aliases.isDisjoint(with: matching)
        }
    }

    static func languageFromFilename(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let tags = stem.split(separator: ".")
        // mpv-style sidecars use Movie.en.srt or Movie.en.forced.srt.
        guard tags.count > 1 else { return nil }
        var suffix = tags.dropFirst()
        while let last = suffix.last, ["forced", "sdh", "cc", "default"].contains(last.lowercased()) {
            suffix = suffix.dropLast()
        }
        guard let last = suffix.last, languageName(String(last)) != nil else { return nil }
        return languageTag(String(last))
    }

    static func readableTitle(_ title: String, external: Bool, fallbackID: String) -> String {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if !cleaned.isEmpty && !formats.contains(stem.lowercased()) { return cleaned }
        return external ? "External subtitles" : "Subtitle \(fallbackID)"
    }
}

enum DownloadedSubtitleText {
    private static let windowsMojibake = [
        "â€™": "’", "â€˜": "‘",
        "â€œ": "“", "â€\u{009D}": "”",
        "â€“": "–", "â€”": "—",
        "â€¦": "…", "â€¢": "•", "â€²": "′", "â€³": "″", "â€¯": " "
    ]
    private static let latinMojibake = Dictionary(uniqueKeysWithValues: Set(windowsMojibake.values).map { punctuation in
        (String(punctuation.utf8.map { Character(UnicodeScalar($0)) }), punctuation)
    })

    static func repairPunctuation(_ text: String) -> String {
        guard text.contains("â") else { return text }
        var repaired = text
        for (garbled, punctuation) in windowsMojibake where repaired.contains(garbled) {
            repaired = repaired.replacingOccurrences(of: garbled, with: punctuation)
        }
        for (garbled, punctuation) in latinMojibake where repaired.contains(garbled) {
            repaired = repaired.replacingOccurrences(of: garbled, with: punctuation)
        }
        return repaired
    }

    /// Repair an external text subtitle via a cached copy. The original and
    /// bitmap formats are left untouched, and ambiguous legacy encodings remain
    /// available to mpv’s charset detection.
    static func preparedFile(_ source: URL, destination: URL) -> URL {
        guard source.isFileURL, ["srt", "vtt", "ass", "ssa"].contains(source.pathExtension.lowercased()),
              let fileSize = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              fileSize <= 8 * 1024 * 1024,
              let raw = try? Data(contentsOf: source), raw.count <= 8 * 1024 * 1024 else { return source }
        let result = prepared(raw)
        guard result.data != raw else { return source }
        do {
            try result.data.write(to: destination, options: .atomic)
            return destination
        } catch { return source }
    }

    /// Repair exact punctuation sequences produced by decoding UTF-8 as Windows-1252.
    /// Preserve other characters, cue timing, line breaks, and styling.
    static func prepared(_ data: Data) -> (data: Data, text: String?) {
        let bytes: Data
        let encoding: String.Encoding
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            bytes = data
            encoding = .utf16
        } else {
            bytes = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
            encoding = .utf8
        }
        guard let decoded = String(data: bytes, encoding: encoding) else { return (data, nil) }
        let text = repairPunctuation(decoded)
        return (Data(text.utf8), text)
    }
}
