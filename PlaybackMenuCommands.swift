import SwiftUI

struct PlaybackMenuCommands: Commands {
    @ObservedObject var library: Library
    let showQueue: () -> Void
    let showTimeEntry: () -> Void
    let showExport: () -> Void

    var body: some Commands {
        CommandMenu("Playback") {
            Button("Play / Pause") { library.playback?.togglePlayPause() }.disabled(!library.playing)
            Button("Close Playback") { library.playback?.close() }.disabled(!library.playing)
            Divider()
            Button("Jump to Time…", action: showTimeEntry)
                .keyboardShortcut("j", modifiers: .command)
                .disabled(!library.playing)
            Button("Back 10 Seconds") { library.playback?.nudgeSeek(by: -10) }.disabled(!library.playing)
            Button("Forward 10 Seconds") { library.playback?.nudgeSeek(by: 10) }.disabled(!library.playing)
            Button("Previous Chapter") { library.playback?.stepChapter(-1) }.disabled(!library.playing)
            Button("Next Chapter") { library.playback?.stepChapter(1) }.disabled(!library.playing)
            Divider()
            Menu("Speed") {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { speed in
                    Button("\(speed.formatted())×") { library.playback?.setSpeed(speed) }
                }
            }
            .disabled(!library.playing)
            Button("Picture in Picture") { library.playback?.togglePiP() }.disabled(!library.playing)
            Button("Take Screenshot") { library.playback?.takeScreenshot() }.disabled(!library.playing)
            Button("Export Current Media…", action: showExport)
                .disabled(library.playback?.film.url.isFileURL != true)
            Button("Share Original via SharePlay…", action: library.startDirectMovieShare)
                .disabled(library.playback?.canHostMovieStream != true)
            if library.directMovieSharePlay.hosting {
                Button("Stop Sharing Original Movie", action: library.stopDirectMovieShare)
            }
            Button("Share on Local Network…") { library.playback?.movieStreamHostSheetOpen = true }
                .disabled(library.playback?.canHostMovieStream != true)
            Button("Playback Info") { library.playback?.toggleSpecs() }.disabled(!library.playing)
            Divider()
            Button("Play Next in Queue", action: library.playNextInQueue)
                .disabled(library.upNextQueue.isEmpty)
            Button("Playback Queue…", action: showQueue)
                .keyboardShortcut("k", modifiers: [.command, .shift])
        }
        CommandMenu("Tracks") {
            Button("Next Audio Track") { library.playback?.cycleAudioTrack() }.disabled(!library.playing)
            Button("Mute / Unmute") { library.playback?.toggleMute() }.disabled(!library.playing)
            Divider()
            Button("Show / Hide Subtitles") { library.playback?.toggleSubtitleVisibility() }.disabled(!library.playing)
            Button("Next Subtitle Track") { library.playback?.cycleSubtitleTrack() }.disabled(!library.playing)
            Button("Add Subtitle File…") { library.playback?.addSubtitle() }.disabled(!library.playing)
        }
    }
}
