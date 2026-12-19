import SwiftUI

struct MediaIntegrityView: View {
    let url: URL
    let duration: Double?
    @Environment(\.dismiss) private var dismiss
    @State private var progress: Double?
    @State private var outcome: MediaIntegrityCheck.Outcome?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Media Integrity").font(.title2.bold())
            Text(url.lastPathComponent).font(.callout).lineLimit(2)
            if let outcome {
                Label(result(outcome), systemImage: outcome == .passed ? "checkmark.circle" : "info.circle")
                    .foregroundStyle(outcome == .passed ? Color.green : Color.secondary)
            } else if task != nil {
                if let progress { ProgressView(value: progress) }
                else { ProgressView() }
                Text("Checking video and audio streams…").foregroundStyle(.secondary)
            } else {
                Text("Decode the full file to check for playback errors. Large movies may take several minutes.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                if task != nil {
                    Button("Cancel") { task?.cancel() }
                } else {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    if outcome != .passed {
                        Button(outcome == nil ? "Check File" : "Check Again") { start() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 440)
        .onDisappear { task?.cancel() }
    }

    private func start() {
        progress = nil
        outcome = nil
        task = Task {
            let result = await MediaIntegrityCheck.run(url: url, ffmpeg: bundledToolPath("ffmpeg"), duration: duration) {
                progress = $0
            }
            outcome = result
            task = nil
        }
    }

    private func result(_ outcome: MediaIntegrityCheck.Outcome) -> String {
        switch outcome {
        case .passed: return "Video and audio decoded without reported errors."
        case .failed: return "The decoder reported an error. The file may be damaged or contain an unsupported stream."
        case .cancelled: return "Check cancelled."
        case .unavailable: return "The file or decoder is unavailable."
        }
    }
}
