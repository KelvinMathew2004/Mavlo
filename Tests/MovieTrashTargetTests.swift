import Foundation

@main
struct MovieTrashTargetTests {
    static func main() throws {
        let fm = FileManager.default
        let workspace = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = workspace.appendingPathComponent("Udta Teer (2026) [1080p] [WEBRip]", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workspace) }

        let film = folder.appendingPathComponent("Udta.Teer.2026.1080p.WEBRip.mp4")
        let subtitle = folder.appendingPathComponent("Udta.Teer.2026.1080p.WEBRip.eng.srt")
        let poster = folder.appendingPathComponent("poster.jpg")
        let subtitles = folder.appendingPathComponent("Subs", isDirectory: true)
        try fm.createDirectory(at: subtitles, withIntermediateDirectories: false)
        let note = folder.appendingPathComponent("Release notes.txt")
        for file in [film, subtitle, poster, note, subtitles.appendingPathComponent("English.srt")] {
            try Data().write(to: file)
        }

        func target(protecting paths: Set<String> = []) -> URL? {
            MovieTrashTarget.dedicatedFolder(for: film, protectedPaths: paths)
        }
        precondition(target(protecting: [workspace.path])?.path == folder.path)
        precondition(target(protecting: [folder.path]) == nil)
        precondition(target(protecting: [subtitle.path]) == nil)

        for name in ["Another movie.mp4", "Udta Teer (2026).2160p.mkv", "notes.pdf"] {
            let other = folder.appendingPathComponent(name)
            try Data().write(to: other)
            precondition(target() == nil)
            try fm.removeItem(at: other)
        }
        let misplacedMovie = subtitles.appendingPathComponent("Another movie.mp4")
        try Data().write(to: misplacedMovie)
        precondition(target() == nil)
        try fm.removeItem(at: misplacedMovie)

        let nested = folder.appendingPathComponent("Other content", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        precondition(target() == nil)
        try fm.removeItem(at: nested)

        let link = folder.appendingPathComponent("Udta.Teer.2026.1080p.WEBRip.fra.srt")
        try fm.createSymbolicLink(at: link, withDestinationURL: subtitle)
        precondition(target() == nil)
        try fm.removeItem(at: link)

        try fm.removeItem(at: film)
        precondition(target() == nil)
        print("Movie folder Trash targets and shared folder safeguards passed")
    }
}
