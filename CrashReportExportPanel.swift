import AppKit
import UniformTypeIdentifiers

@MainActor
enum CrashReportExportPanel {
    static func export() {
        let picker = NSOpenPanel()
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        picker.allowedContentTypes = [UTType(filenameExtension: "ips") ?? .data]
        picker.prompt = "Choose Crash Report"
        picker.message = "Choose a Mavlo crash report to create a redacted summary. The original report stays on this Mac."
        guard picker.runModal() == .OK, let input = picker.url else { return }

        do {
            let summary = try CrashReportSummary.export(file: input)
            let save = NSSavePanel()
            save.nameFieldStringValue = "Mavlo-Crash-Summary.json"
            save.allowedContentTypes = [.json]
            save.message = "Save a local copy to review before sharing."
            guard save.runModal() == .OK, let output = save.url else { return }
            try summary.write(to: output, options: .atomic)
        } catch {
            NSApp.presentError(error)
        }
    }
}
