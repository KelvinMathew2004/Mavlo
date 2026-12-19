import SwiftUI
import UniformTypeIdentifiers

struct MediaExportView: View {
    let source: URL
    @Environment(\.dismiss) private var dismiss
    @State private var format = MediaExportFormat.matroska
    @State private var task: Task<Void, Never>?
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export Media").font(.title2.bold())
            Text(source.lastPathComponent).foregroundStyle(.secondary).lineLimit(2)
            Picker("Format", selection: $format) {
                ForEach(MediaExportFormat.allCases) { format in
                    Text(format.title).tag(format)
                }
            }
            .disabled(task != nil)
            if task != nil { ProgressView("Exporting…") }
            if let status { Text(status).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                if let task {
                    Button("Cancel Export") { task.cancel() }
                } else {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Save As…", action: chooseDestination).buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(22)
        .frame(width: 480)
        .onDisappear { task?.cancel() }
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .data]
        panel.nameFieldStringValue = source.deletingPathExtension().lastPathComponent + " Export." + format.fileExtension
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        status = nil
        task = Task {
            defer { task = nil }
            do {
                try await MediaExport.run(source: source, destination: destination, format: format,
                                          executable: bundledToolPath("ffmpeg"))
                status = "Saved " + destination.lastPathComponent
            } catch is CancellationError {
                status = "Export cancelled."
            } catch {
                status = error.localizedDescription
            }
        }
    }
}
