import Foundation

@main
struct PlaybackDiagnosticsTests {
    static func main() {
        let display: [String: Any] = ["name": "Cinema Screen", "class": "Projector", "refreshRate": 23.976]
        let video: [String: Any] = [
            "codec": "hevc", "width": 3840, "height": 2160, "fps": 23.976,
            "engine": "libmpv-Metal-HDR-to-SDR", "hwdecCurrent": "videotoolbox",
            "dvProfile": 8, "toneMapping": "spline", "droppedFrames": 3
        ]
        let audio: [String: Any] = [
            "sourceCodec": "eac3", "sourceChannels": 6, "mpvOutFormat": "spdif-eac3",
            "mpvOutChannels": 2, "mpvOutSampleRate": 192000, "deviceName": "HDMI"
        ]
        let encoded = PlaybackDiagnostics(display: display, video: video, audio: audio)
        precondition(encoded.report.contains("Dolby Vision P8"))
        precondition(encoded.report.contains("videotoolbox · spline"))
        precondition(encoded.report.contains("EAC3 · 6 ch"))
        precondition(encoded.report.contains("carrier") && !encoded.report.contains("2 ch"))
        precondition(encoded.footnote?.contains("receiver") == true)
        precondition(encoded.report.contains("Dropped frames — 3"))

        let pcm = PlaybackDiagnostics(display: [:], video: [:], audio: [
            "sourceCodec": "aac", "mpvOutFormat": "float", "mpvOutChannels": 6, "mpvOutSampleRate": 48000
        ])
        precondition(pcm.report.contains("PCM · 6 ch") && pcm.footnote == nil)

        let spatial = PlaybackDiagnostics(display: [:], video: [:], audio: [
            "mpvOutFormat": "float", "spatialAudioMode": "Spatial Audio · 7.1"
        ])
        precondition(spatial.report.contains("Spatial Audio · 7.1"))
        precondition(!spatial.report.contains("PCM"))

        let remote = PlaybackDiagnostics(display: [:], video: [:], audio: [:], serverDelivery: "Direct Stream")
        precondition(remote.report.contains("Server stream — Direct Stream"))
        let silent = PlaybackDiagnostics(display: [:], video: [:], audio: [:])
        precondition(silent.report.contains("No active audio"))
        let cast = PlaybackDiagnostics(castRoute: "Chromecast · Theater")
        precondition(cast.rows.count == 1 && cast.report.contains("receiving device"))
        print("Playback diagnostics checks passed")
    }
}
