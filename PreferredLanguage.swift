import Foundation

/// Maps clean human-readable language names in Settings to the exact ISO 639-2/639-1 codes
/// understood by libmpv (`alang` / `slang`), OpenSubtitles, and embedded MKV/MP4 tracks.
struct PreferredLanguage: Identifiable, Hashable, Sendable {
    let name: String
    let codes: String
    var id: String { codes }

    static let all: [PreferredLanguage] = [
        PreferredLanguage(name: "English", codes: "eng,en"),
        PreferredLanguage(name: "Spanish", codes: "spa,es,es-419"),
        PreferredLanguage(name: "French", codes: "fre,fra,fr"),
        PreferredLanguage(name: "German", codes: "ger,deu,de"),
        PreferredLanguage(name: "Italian", codes: "ita,it"),
        PreferredLanguage(name: "Portuguese", codes: "por,pt,pt-br"),
        PreferredLanguage(name: "Japanese", codes: "jpn,ja"),
        PreferredLanguage(name: "Korean", codes: "kor,ko"),
        PreferredLanguage(name: "Chinese", codes: "chi,zho,zh"),
        PreferredLanguage(name: "Hindi", codes: "hin,hi"),
        PreferredLanguage(name: "Malayalam", codes: "mal,ml"),
        PreferredLanguage(name: "Tamil", codes: "tam,ta"),
        PreferredLanguage(name: "Telugu", codes: "tel,te"),
        PreferredLanguage(name: "Arabic", codes: "ara,ar"),
        PreferredLanguage(name: "Russian", codes: "rus,ru"),
        PreferredLanguage(name: "Dutch", codes: "dut,nld,nl"),
        PreferredLanguage(name: "Swedish", codes: "swe,sv"),
        PreferredLanguage(name: "Norwegian", codes: "nor,nob,no"),
        PreferredLanguage(name: "Danish", codes: "dan,da"),
        PreferredLanguage(name: "Finnish", codes: "fin,fi"),
        PreferredLanguage(name: "Polish", codes: "pol,pl"),
        PreferredLanguage(name: "Turkish", codes: "tur,tr"),
        PreferredLanguage(name: "Thai", codes: "tha,th"),
        PreferredLanguage(name: "Vietnamese", codes: "vie,vi"),
        PreferredLanguage(name: "Indonesian", codes: "ind,id"),
        PreferredLanguage(name: "Original / Auto", codes: "auto")
    ]

    /// Maps any stored setting string (including legacy manual text like "en" or "es") onto a valid picker tag.
    static func normalizedTag(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "auto" { return "auto" }
        if all.contains(where: { $0.codes == trimmed }) { return trimmed }
        let tokens = trimmed
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " })
            .map(String.init)
        for item in all where item.codes != "auto" {
            let itemTokens = Set(item.codes.split(separator: ",").map(String.init))
            if tokens.contains(where: { itemTokens.contains($0) }) || tokens.contains(item.name.lowercased()) {
                return item.codes
            }
        }
        return "eng,en"
    }

    static func displayName(for raw: String) -> String {
        let tag = normalizedTag(for: raw)
        return all.first(where: { $0.codes == tag })?.name ?? "English"
    }
}

extension PreferredLanguage {
    private static func tokenMatches(_ token: String, language: PreferredLanguage) -> Bool {
        let normalized = token.lowercased()
        let base = normalized.split(separator: "-").first.map(String.init) ?? normalized
        let codes = language.codes.split(separator: ",").map(String.init)
        return codes.contains(normalized) || codes.contains(base) || normalized == language.name.lowercased()
    }

    static func orderedPreferences(for raw: String) -> [PreferredLanguage] {
        let tokens = raw.lowercased().split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " }).map(String.init)
        var selected: [PreferredLanguage] = []
        for token in tokens where token != "auto" {
            if let match = all.first(where: { $0.codes != "auto" && tokenMatches(token, language: $0) }),
               !selected.contains(match) { selected.append(match) }
        }
        return selected
    }

    private static func ordered(_ preferred: [PreferredLanguage], originalLanguage: String?) -> [PreferredLanguage] {
        guard let originalLanguage, let index = preferred.firstIndex(where: { tokenMatches(originalLanguage, language: $0) }) else {
            return preferred
        }
        var result = preferred
        let original = result.remove(at: index)
        result.insert(original, at: 0)
        return result
    }

    static func audioCodes(for raw: String, originalLanguage: String?) -> String {
        ordered(orderedPreferences(for: raw), originalLanguage: originalLanguage).map(\.codes).joined(separator: ",")
    }

    static func audioRank(language: String, title: String, preferred: [PreferredLanguage], originalLanguage: String?) -> Int? {
        let lower = title.lowercased()
        // Commentary and descriptive tracks are only eligible when no normal preferred track is available.
        let penalty = lower.contains("commentary") || lower.contains("audio description") || lower.contains("descriptive") ? 100 : 0
        let choices = ordered(preferred, originalLanguage: originalLanguage)
        if let index = choices.firstIndex(where: { tokenMatches(language, language: $0) }) { return penalty + index }
        // Container tags are more reliable than track labels when a tag is present.
        guard language.isEmpty || language == "und" || language == "unknown" else { return nil }
        let words = Set(lower.split(whereSeparator: { !$0.isLetter }).map(String.init))
        return choices.firstIndex(where: { words.contains($0.name.lowercased()) }).map { penalty + $0 }
    }
}
