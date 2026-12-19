import Foundation

@main
struct PreferredLanguageTests {
    static func main() {
        let preferred = PreferredLanguage.orderedPreferences(for: "eng,en,mal,ml,tam,ta")
        precondition(preferred.map(\.name) == ["English", "Malayalam", "Tamil"])
        precondition(PreferredLanguage.orderedPreferences(for: "auto").isEmpty)
        precondition(PreferredLanguage.orderedPreferences(for: "ml,eng").map(\.name) == ["Malayalam", "English"])
        precondition(PreferredLanguage.audioCodes(for: "eng,en,mal,ml", originalLanguage: "ml") == "mal,ml,eng,en")
        func rank(_ language: String, title: String = "", original: String? = "ml") -> Int? {
            PreferredLanguage.audioRank(language: language, title: title, preferred: preferred, originalLanguage: original)
        }
        precondition(rank("mal") == 0)
        precondition(rank("en-US") == 1)
        precondition(rank("tam") == 2)
        precondition(rank("eng", original: "ja") == 0)
        precondition(rank("mal", title: "Commentary")! > rank("eng")!)
        precondition(rank("und", title: "Malayalam Atmos") == 0)
        precondition(rank("jpn") == nil)
        print("Ordered audio language preferences and original-language priority passed")
    }
}
