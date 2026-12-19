import Foundation

@main
struct MediaExportTests {
    @MainActor
    static func main() async throws {
        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let ffmpeg = CommandLine.arguments[2]
        let root = source.deletingLastPathComponent()
        let mkv = root.appendingPathComponent("export.mkv")
        let audio = root.appendingPathComponent("export.m4a")
        try await MediaExport.run(source: source, destination: mkv, format: .matroska, executable: ffmpeg)
        try await MediaExport.run(source: source, destination: audio, format: .audio, executable: ffmpeg)
        let prior = try Data(contentsOf: audio)
        let broken = root.appendingPathComponent("corrupt.mkv")
        do {
            try await MediaExport.run(source: broken, destination: audio, format: .audio, executable: ffmpeg)
            preconditionFailure("Corrupt media was exported")
        } catch MediaExport.Failure.unsupported {}
        let unchanged = try Data(contentsOf: audio)
        precondition(prior == unchanged)
        do {
            try await MediaExport.run(source: source, destination: source, format: .matroska, executable: ffmpeg)
            preconditionFailure("Allowed the export to replace its source")
        } catch MediaExport.Failure.sameFile {}
        let slowTool = root.appendingPathComponent("slow-exporter")
        try "#!/bin/sh\nexec /bin/sleep 8\n".write(to: slowTool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: slowTool.path)
        let running = Task {
            try await MediaExport.run(source: source, destination: audio, format: .audio, executable: slowTool.path)
        }
        try await Task.sleep(for: .milliseconds(150))
        running.cancel()
        do {
            try await running.value
            preconditionFailure("Cancelled export reported success")
        } catch is CancellationError {}
        let afterCancel = try Data(contentsOf: audio)
        precondition(afterCancel == prior)
        let residue = try FileManager.default.contentsOfDirectory(atPath: root.path)
        precondition(!residue.contains(where: { $0.hasPrefix(".mavlo-export-") }))
        print("Media export and failure-safe output checks passed")
    }
}
