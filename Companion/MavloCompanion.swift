import AVKit
import SwiftUI

@main
struct MavloCompanion: App {
    var body: some Scene {
        WindowGroup { CompanionHome().tint(.orange) }
    }
}

private struct CompanionHome: View {
    @State private var address = ""
    @State private var path = [MediaAddress]()
    @State private var invalidAddress = false

    init() {
        #if targetEnvironment(simulator)
        // Allow repeatable playback smoke tests without automated keyboard entry.
        let arguments = ProcessInfo.processInfo.arguments
        if let flag = arguments.firstIndex(of: "--media-url"), flag + 1 < arguments.count,
           let media = MediaAddress(arguments[flag + 1]) {
            _path = State(initialValue: [media])
        }
        #endif
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(alignment: .leading, spacing: 32) {
                Text("Mavlo").font(.largeTitle.bold())
                Text("Open a video or HLS stream").font(.title2)
                TextField("HTTPS media URL", text: $address)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(open)
                    .accessibilityLabel("Media URL")
                Button(action: open) { Label("Play", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent)
                    .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(32)
            .frame(maxWidth: 940)
            .navigationDestination(for: MediaAddress.self) { media in
                CompanionPlayback(media: media)
            }
            .alert("Invalid media URL", isPresented: $invalidAddress) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("Enter a direct HTTPS video or HLS URL without embedded credentials.")
            }
        }
    }

    private func open() {
        guard let media = MediaAddress(address) else { invalidAddress = true; return }
        path.append(media)
        address = ""
    }
}

private struct CompanionPlayback: View {
    let media: MediaAddress
    @State private var player: AVPlayer?
    @State private var failed = false
    @State private var resumeApplied = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if failed {
                ContentUnavailableView {
                    Label("Unable to play", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("Check that the URL is reachable and uses an Apple-supported video format.")
                } actions: {
                    Button("Back") { dismiss() }
                }
            } else if let player {
                NativePlayer(player: player).ignoresSafeArea()
            } else {
                ProgressView("Opening video…")
            }
        }
        .task { await play() }
        .onDisappear {
            if let player { checkpoint(player) }
            player?.pause()
        }
    }

    @MainActor private func play() async {
        let asset = AVURLAsset(url: media.url)
        do {
            guard try await asset.load(.isPlayable), !Task.isCancelled else {
                if !Task.isCancelled { failed = true }
                return
            }
            let item = AVPlayerItem(asset: asset)
            let playback = AVPlayer(playerItem: item)
            player = playback
            let duration = try? await asset.load(.duration)
            let resume = PlaybackResume.resumePosition(UserDefaults.standard.double(forKey: media.resumeKey),
                                                      duration: duration?.seconds ?? .nan)
            if resume > 0 {
                _ = await playback.seek(to: CMTime(seconds: resume, preferredTimescale: 600))
            }
            guard !Task.isCancelled else { return }
            resumeApplied = true
            playback.play()
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(2))
                if item.status == .failed {
                    failed = true
                    playback.pause()
                    return
                }
                checkpoint(playback)
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    private func checkpoint(_ playback: AVPlayer) {
        guard resumeApplied, let item = playback.currentItem, item.status == .readyToPlay else { return }
        let duration = item.duration.seconds
        let position = playback.currentTime().seconds
        guard duration.isFinite, duration > 0, position.isFinite else { return }
        let saved = PlaybackResume.resumePosition(position, duration: duration)
        if saved > 0 { UserDefaults.standard.set(saved, forKey: media.resumeKey) }
        else { UserDefaults.standard.removeObject(forKey: media.resumeKey) }
    }
}

private struct NativePlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}
