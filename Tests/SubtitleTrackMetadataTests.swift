import Foundation

@main
struct SubtitleTrackMetadataTests {
    static func main() throws {
        let english = Locale(identifier: "en_US")
        precondition(SubtitleTrackMetadata.languageName("eng", locale: english) == "English")
        precondition(SubtitleTrackMetadata.languageName("mal", locale: english) == "Malayalam")
        precondition(SubtitleTrackMetadata.languageName("srt", locale: english) == nil)
        precondition(SubtitleTrackMetadata.languageTag("PT_BR") == "pt-br")
        precondition(SubtitleTrackMetadata.matches("pob", preferences: ["por", "pt"]))
        precondition(SubtitleTrackMetadata.matches("es-MX", preferences: ["spa", "es"]))
        precondition(!SubtitleTrackMetadata.matches("eng", preferences: ["mal", "ml"]))
        precondition(SubtitleTrackMetadata.languageFromFilename("/tmp/title.mal.forced.srt") == "mal")
        precondition(SubtitleTrackMetadata.languageFromFilename("/tmp/osub-key-120.en.srt") == "en")
        precondition(SubtitleTrackMetadata.languageFromFilename("/tmp/title.srt") == nil)
        precondition(SubtitleTrackMetadata.readableTitle(".srt", external: true, fallbackID: "1") == "External subtitles")
        precondition(SubtitleTrackMetadata.readableTitle("Commentary", external: false, fallbackID: "2") == "Commentary")

        let input = "1\r\n00:00:01,000 --> 00:00:02,000\r\n<i>Iâ€™ll goâ€¦</i> മലയാളം 日本語\r\n"
        let expected = "1\r\n00:00:01,000 --> 00:00:02,000\r\n<i>I’ll go…</i> മലയാളം 日本語\r\n"
        precondition(DownloadedSubtitleText.prepared(Data(input.utf8)).text == expected)
        precondition(DownloadedSubtitleText.prepared(Data(expected.utf8)).data == Data(expected.utf8))
        let ass = "[Script Info]\n[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\\i1}Iâ€™ll go{\\i0}"
        precondition(DownloadedSubtitleText.prepared(Data(ass.utf8)).text == ass.replacingOccurrences(of: "â€™", with: "’"))
        precondition(DownloadedSubtitleText.prepared(input.data(using: .utf16)!).data == Data(expected.utf8))
        let unknown = Data([0x80, 0x92, 0xA0])
        precondition(DownloadedSubtitleText.prepared(unknown).data == unknown)
        precondition(DownloadedSubtitleText.repairPunctuation("Youâ€¦") == "You…")
        precondition(DownloadedSubtitleText.repairPunctuation("Look, ma'amâ\u{0080}\u{00A6}") == "Look, ma'am…")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let external = directory.appendingPathComponent("original.ass")
        let fixed = directory.appendingPathComponent("fixed.ass")
        try Data(ass.utf8).write(to: external)
        precondition(DownloadedSubtitleText.preparedFile(external, destination: fixed) == fixed)
        let originalText = try String(contentsOf: external, encoding: .utf8)
        let correctedText = try String(contentsOf: fixed, encoding: .utf8)
        precondition(originalText == ass && correctedText.contains("{\\i1}I’ll go{\\i0}"))
        let bitmap = directory.appendingPathComponent("image.sup")
        try Data([0, 1, 2]).write(to: bitmap)
        precondition(DownloadedSubtitleText.preparedFile(bitmap, destination: fixed) == bitmap)

        if let path = CommandLine.arguments.dropFirst().first {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let cleaned = DownloadedSubtitleText.prepared(data)
            precondition(cleaned.text != nil && cleaned.data != data)
            precondition(!(cleaned.text?.contains("â€™") ?? true))
            let timings: (String) -> [Substring] = { $0.split(whereSeparator: \.isNewline).filter { $0.contains(" --> ") } }
            precondition(timings(String(decoding: data, as: UTF8.self)) == timings(cleaned.text!))
            print("Current cached subtitle repair preserves every cue timestamp")
        }
        print("Subtitle language and text repair checks passed")
    }
}
