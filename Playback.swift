import Accelerate
import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers

struct MovieSurface: NSViewRepresentable {
    let surface: MovieView
    func makeNSView(context: Context) -> MovieView { surface }
    func updateNSView(_ nsView: MovieView, context: Context) {}
}

struct Track: Identifiable, Equatable {
    let id: String
    let title: String
    let kind: String
}

struct Chapter: Identifiable, Equatable {
    let id: Int
    let title: String
    let time: Double
}

/// Aligns text subtitles to dialogue by cross-correlating speech-band audio energy against cue timing.
private actor SubtitleSync {
    static let shared = SubtitleSync()
    private var cache = [String: Double]()

    struct Spec: Sendable {
        let filmURL: URL
        let duration: Double
        let position: Double
        let audioStream: Int?
        let subStream: Int?
        let externalSub: String?
        let cacheKey: String
    }

    func offset(for spec: Spec, force: Bool = false) async -> Double? {
        if !force, let hit = cache[spec.cacheKey] { return hit }
        guard spec.duration >= 30 else { return nil }

        let window = min(600.0, max(60.0, spec.duration * 0.75))
        let start: Double
        if spec.duration > window + 150 {
            start = max(120.0, min(spec.position, spec.duration - window - 30.0))
        } else {
            start = max(0.0, min(30.0, spec.duration - window))
        }

        let maxLag = 45.0
        let fps = 10.0 // 100 ms bins
        let bins = Int(window * fps)
        let pad = Int(maxLag * fps)
        guard bins >= 300 else { return nil }

        guard let cues = extractSubtitles(spec: spec, start: max(0, start - maxLag), duration: window + 2 * maxLag),
              !Task.isCancelled else { return nil }

        let subLen = bins + 2 * pad
        var subSignal = [Float](repeating: 0, count: subLen)
        let origin = start - maxLag
        var cuesInWindow = 0
        for (a, b) in cues {
            let i0 = max(0, Int(((a - origin) * fps).rounded(.down)))
            let i1 = min(subLen, Int(((b - origin) * fps).rounded(.up)))
            if i1 > i0 {
                for i in i0..<i1 { subSignal[i] = 1 }
                if a >= start && a <= start + window { cuesInWindow += 1 }
            }
        }
        guard cuesInWindow >= 8 else { return nil }

        guard let audioSignal = extractAudioEnvelope(url: spec.filmURL, stream: spec.audioStream,
                                                     start: start, duration: window, bins: bins),
              !Task.isCancelled else { return nil }

        guard let lagBins = bestLag(audio: audioSignal, sub: subSignal, pad: pad) else { return nil }
        let seconds = lagBins / fps
        let result = abs(seconds) < 0.25 ? 0.0 : (seconds * 20).rounded() / 20
        cache[spec.cacheKey] = result
        return result
    }

    private func runFFmpeg(_ arguments: [String]) -> Data? {
        guard !Task.isCancelled else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .utility
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, !data.isEmpty else { return nil }
        return data
    }

    private func extractSubtitles(spec: Spec, start: Double, duration: Double) -> [(Double, Double)]? {
        let text: String?
        if let path = spec.externalSub, !path.isEmpty {
            if let data = runFFmpeg(["-nostdin", "-v", "error", "-i", path, "-f", "srt", "-"]),
               let converted = String(data: data, encoding: .utf8) {
                text = converted
            } else if let raw = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                text = String(data: raw, encoding: .utf8)
                    ?? String(data: raw, encoding: .windowsCP1252)
                    ?? String(data: raw, encoding: .isoLatin1)
            } else {
                text = nil
            }
        } else if let stream = spec.subStream {
            let args = ["-nostdin", "-v", "error", "-copyts", "-start_at_zero",
                        "-ss", String(format: "%.2f", start), "-t", String(format: "%.2f", duration),
                        "-i", spec.filmURL.path, "-map", "0:\(stream)", "-f", "srt", "-"]
            text = runFFmpeg(args).flatMap { String(data: $0, encoding: .utf8) }
        } else {
            text = nil
        }
        guard let text else { return nil }
        let cues = parseSRT(text)
        return cues.isEmpty ? nil : cues
    }

    private func parseSRT(_ text: String) -> [(Double, Double)] {
        var result = [(Double, Double)]()
        let pattern = /(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})\s*-->\s*(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})/
        for line in text.split(whereSeparator: \.isNewline) {
            guard let m = line.firstMatch(of: pattern) else { continue }
            func secs(_ h: Substring, _ mi: Substring, _ s: Substring, _ ms: Substring) -> Double {
                let frac = Double(ms) ?? 0
                let scale = ms.count == 1 ? 10.0 : (ms.count == 2 ? 100.0 : 1000.0)
                return (Double(h) ?? 0) * 3600 + (Double(mi) ?? 0) * 60 + (Double(s) ?? 0) + frac / scale
            }
            let a = secs(m.1, m.2, m.3, m.4)
            let b = secs(m.5, m.6, m.7, m.8)
            if b > a { result.append((a, b)) }
        }
        return result
    }

    private func extractAudioEnvelope(url: URL, stream: Int?, start: Double, duration: Double, bins: Int) -> [Float]? {
        let map = stream.map { "0:\($0)" } ?? "0:a:0"
        let args = ["-nostdin", "-v", "error",
                    "-ss", String(format: "%.2f", start), "-t", String(format: "%.2f", duration),
                    "-i", url.path, "-map", map, "-vn", "-sn", "-ac", "1", "-ar", "1000",
                    "-af", "highpass=f=300,lowpass=f=3400", "-f", "s16le", "-"]
        guard let pcm = runFFmpeg(args) else { return nil }
        let sampleCount = pcm.count / MemoryLayout<Int16>.size
        let samplesPerBin = 100 // 1000 Hz / 10 Hz
        let availableBins = min(bins, sampleCount / samplesPerBin)
        guard availableBins >= 300 else { return nil }

        var energy = [Float](repeating: 0, count: bins)
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for b in 0..<availableBins {
                let base = b * samplesPerBin
                var sumSq: Float = 0
                for j in 0..<samplesPerBin {
                    let v = Float(samples[base + j]) / 32768.0
                    sumSq += v * v
                }
                energy[b] = log1pf((sumSq / Float(samplesPerBin)).squareRoot() * 20.0)
            }
        }

        // Subtract a 15 s local moving average so dialogue stands out over background music/ambience.
        var prefix = [Float](repeating: 0, count: bins + 1)
        for i in 0..<bins { prefix[i + 1] = prefix[i] + energy[i] }
        let half = 75
        var speech = [Float](repeating: 0, count: bins)
        for i in 0..<bins {
            let lo = max(0, i - half)
            let hi = min(bins, i + half + 1)
            let localMean = (prefix[hi] - prefix[lo]) / Float(hi - lo)
            speech[i] = max(0, energy[i] - localMean)
        }
        return speech
    }

    private func bestLag(audio: [Float], sub: [Float], pad: Int) -> Double? {
        let n = audio.count
        guard n > 0, sub.count == n + 2 * pad else { return nil }

        var meanA: Float = 0
        vDSP_meanv(audio, 1, &meanA, vDSP_Length(n))
        var a = [Float](repeating: 0, count: n)
        var negMeanA = -meanA
        vDSP_vsadd(audio, 1, &negMeanA, &a, 1, vDSP_Length(n))
        var normA: Float = 0
        vDSP_svesq(a, 1, &normA, vDSP_Length(n))
        guard normA > 1e-6 else { return nil }

        var meanS: Float = 0
        vDSP_meanv(sub, 1, &meanS, vDSP_Length(sub.count))
        var s = [Float](repeating: 0, count: sub.count)
        var negMeanS = -meanS
        vDSP_vsadd(sub, 1, &negMeanS, &s, 1, vDSP_Length(sub.count))

        let lagCount = 2 * pad + 1
        var scores = [Float](repeating: 0, count: lagCount)
        a.withUnsafeBufferPointer { aPtr in
            s.withUnsafeBufferPointer { sPtr in
                for idx in 0..<lagCount {
                    let d = idx - pad
                    var dot: Float = 0
                    vDSP_dotpr(aPtr.baseAddress!, 1, sPtr.baseAddress! + (pad - d), 1, &dot, vDSP_Length(n))
                    scores[idx] = dot
                }
            }
        }

        var bestIdx = 0
        var bestVal: Float = -.greatestFiniteMagnitude
        for i in 0..<lagCount where scores[i] > bestVal {
            bestVal = scores[i]
            bestIdx = i
        }

        var meanScore: Float = 0
        vDSP_meanv(scores, 1, &meanScore, vDSP_Length(lagCount))
        var diff = [Float](repeating: 0, count: lagCount)
        var negMeanScore = -meanScore
        vDSP_vsadd(scores, 1, &negMeanScore, &diff, 1, vDSP_Length(lagCount))
        var sumSq: Float = 0
        vDSP_svesq(diff, 1, &sumSq, vDSP_Length(lagCount))
        let std = sqrt(sumSq / Float(lagCount))
        guard std > 1e-6, (bestVal - meanScore) / std >= 3.5 else { return nil }

        var refined = Double(bestIdx - pad)
        if bestIdx > 0 && bestIdx < lagCount - 1 {
            let y0 = Double(scores[bestIdx - 1])
            let y1 = Double(scores[bestIdx])
            let y2 = Double(scores[bestIdx + 1])
            let denom = y0 - 2 * y1 + y2
            if abs(denom) > 1e-9 {
                let delta = 0.5 * (y0 - y2) / denom
                if abs(delta) <= 1.0 { refined += delta }
            }
        }
        return refined
    }
}

/// Matches projector / external display refresh rate to native film cadence (e.g. 23.976 / 24 Hz)
/// and restores the original display mode automatically when playback ends.
@MainActor
private final class DisplaySync {
    private var displayID: CGDirectDisplayID?
    private var originalMode: CGDisplayMode?
    private var matchedFPS: Double = 0

    static func displayID(for screen: NSScreen?) -> CGDirectDisplayID? {
        guard let screen,
              let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return nil }
        return CGDirectDisplayID(screenNumber.uint32Value)
    }

    func match(fps: Double, window: NSWindow?) {
        guard defaults.object(forKey: "matchRefreshRate") as? Bool ?? true else { return }
        guard fps >= 20, fps <= 125, abs(fps - matchedFPS) > 0.05 else { return }
        guard let window, let id = Self.displayID(for: window.screen ?? NSScreen.main) else { return }

        // Switch refresh rate on external projectors/TVs or when in full screen.
        guard CGDisplayIsBuiltin(id) == 0 || window.styleMask.contains(.fullScreen) else { return }
        guard let current = CGDisplayCopyDisplayMode(id) else { return }

        let currentRate = current.refreshRate
        if isCleanMultiple(rate: currentRate, fps: fps, tolerance: 0.06) {
            matchedFPS = fps
            return
        }

        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] else { return }
        let sameRes = modes.filter {
            $0.width == current.width &&
            $0.height == current.height &&
            $0.pixelWidth == current.pixelWidth &&
            $0.pixelHeight == current.pixelHeight &&
            $0.refreshRate > 0 &&
            $0.isUsableForDesktopGUI()
        }

        // Prefer exact 1x match (23.976 / 24 Hz), then clean 2x / 3x / 5x integer multiples.
        let multipliers = [1.0, 2.0, 3.0, 4.0, 5.0]
        var bestMode: CGDisplayMode?
        var bestScore = Double.greatestFiniteMagnitude
        for mode in sameRes {
            for (idx, mult) in multipliers.enumerated() {
                let target = fps * mult
                let delta = abs(mode.refreshRate - target)
                if delta <= 0.08 {
                    let score = delta + Double(idx) * 0.015
                    if score < bestScore {
                        bestScore = score
                        bestMode = mode
                    }
                }
            }
        }

        guard let targetMode = bestMode else { return }
        if originalMode == nil {
            displayID = id
            originalMode = current
        }
        if CGDisplaySetDisplayMode(id, targetMode, nil) == .success {
            matchedFPS = fps
        }
    }

    private func isCleanMultiple(rate: Double, fps: Double, tolerance: Double) -> Bool {
        guard rate > 0, fps > 0 else { return false }
        let ratio = rate / fps
        let nearest = ratio.rounded()
        guard nearest >= 1, nearest <= 6 else { return false }
        return abs(rate - fps * nearest) <= tolerance
    }

    func restore() {
        if let id = displayID, let mode = originalMode {
            CGDisplaySetDisplayMode(id, mode, nil)
        }
        displayID = nil
        originalMode = nil
        matchedFPS = 0
    }
}

/// Fades secondary monitors (like a MacBook screen next to a projector) to black in full screen.
@MainActor
private final class ScreenBlackout {
    private var overlays = [NSWindow]()

    func update(for window: NSWindow?) {
        let enabled = defaults.object(forKey: "blackoutOtherScreens") as? Bool ?? true
        guard enabled,
              let window,
              window.styleMask.contains(.fullScreen),
              let activeScreen = window.screen,
              NSScreen.screens.count > 1 else {
            clear()
            return
        }

        let activeID = DisplaySync.displayID(for: activeScreen)
        let otherScreens = NSScreen.screens.filter { DisplaySync.displayID(for: $0) != activeID }
        guard !otherScreens.isEmpty else {
            clear()
            return
        }

        if overlays.count == otherScreens.count,
           zip(overlays, otherScreens).allSatisfy({ $0.frame == $1.frame }) {
            return
        }

        clear(animated: false)
        for screen in otherScreens {
            let panel = NSWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            panel.backgroundColor = .black
            panel.isOpaque = true
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            overlays.append(panel)
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.32
            for panel in overlays { panel.animator().alphaValue = 1 }
        }
    }

    func clear(animated: Bool = true) {
        guard !overlays.isEmpty else { return }
        let current = overlays
        overlays.removeAll()
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                for panel in current { panel.animator().alphaValue = 0 }
            }, completionHandler: {
                Task { @MainActor in
                    for panel in current { panel.orderOut(nil) }
                }
            })
        } else {
            for panel in current { panel.orderOut(nil) }
        }
    }
}

/// Connects Defuse to macOS hardware media keys, AirPods controls, and Control Center Now Playing.
@MainActor
private final class NowPlayingController {
    private var targets = [(MPRemoteCommand, Any)]()
    private var title = ""

    func activate(title: String,
                  togglePlayPause: @escaping () -> Void,
                  play: @escaping () -> Void,
                  pause: @escaping () -> Void,
                  seekRelative: @escaping (Double) -> Void,
                  seekAbsolute: @escaping (Double) -> Void) {
        clear()
        self.title = title
        let center = MPRemoteCommandCenter.shared()

        func bind(_ command: MPRemoteCommand, _ action: @escaping () -> Void) {
            command.isEnabled = true
            let token = command.addTarget { _ in
                Task { @MainActor in action() }
                return .success
            }
            targets.append((command, token))
        }

        bind(center.togglePlayPauseCommand, togglePlayPause)
        bind(center.playCommand, play)
        bind(center.pauseCommand, pause)

        center.skipForwardCommand.preferredIntervals = [10]
        bind(center.skipForwardCommand) { seekRelative(10) }

        center.skipBackwardCommand.preferredIntervals = [10]
        bind(center.skipBackwardCommand) { seekRelative(-10) }

        center.changePlaybackPositionCommand.isEnabled = true
        let scrubToken = center.changePlaybackPositionCommand.addTarget { event in
            guard let pos = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            Task { @MainActor in seekAbsolute(pos) }
            return .success
        }
        targets.append((center.changePlaybackPositionCommand, scrubToken))
    }

    func update(time: Double, duration: Double, paused: Bool) {
        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.playbackState = paused ? .paused : .playing
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, time),
            MPNowPlayingInfoPropertyPlaybackRate: paused ? 0.0 : 1.0
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        infoCenter.nowPlayingInfo = info
    }

    func clear() {
        for (command, token) in targets {
            command.removeTarget(token)
        }
        targets.removeAll()
        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.nowPlayingInfo = nil
        infoCenter.playbackState = .stopped
    }
}

@MainActor
final class Playback: ObservableObject {
    let surface = MovieView()
    let film: Film
    private let offset: Double
    private let subtitle: URL?
    private let report: (String, Double) -> Void
    private let displaySync = DisplaySync()
    private let screenBlackout = ScreenBlackout()
    private let nowPlaying = NowPlayingController()
    private var sleepActivity: NSObjectProtocol?
    private var started = false
    private var scanStarted = false
    private var appliedInset = 0
    private var preVerifiedCrop = false
    private var letterboxTask: Task<Void, Never>?
    private var rememberNextAudio = false
    private var pendingSeek: (target: Double, at: Date)?
    @Published var cropped = false
    @Published var preparing = true
    @Published var prepareMessage = ""
    @Published var ready = false
    private var finished = false
    private var savedAt = Date.distantPast
    private var syncedTrack: String?
    private var syncTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var bitmapSubs = false
    private var tickCount = 0
    @Published var paused = false
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var volume = 100.0
    @Published var tracks: [Track] = []
    @Published var chapterMarks: [Chapter] = []
    @Published var audio = ""
    @Published var captions = ""
    @Published var subText = ""
    @Published var subsVisible = true
    @Published var videoAspect = 16.0 / 9.0
    @Published var ambientEnabled: Bool
    @Published var bitstream = false
    @Published var chapters = false
    @Published var syncing = false
    @Published var subDelay = 0.0
    @Published var subSyncStatus = ""

    init(film: Film, offset: Double, subtitle: URL?, report: @escaping (String, Double) -> Void) {
        self.film = film
        self.offset = offset
        self.subtitle = subtitle
        self.report = report
        self.subsVisible = subtitle != nil || !defaults.bool(forKey: "hideSubs")
        self.ambientEnabled = !defaults.bool(forKey: "disableAmbient")
    }

    private var percent: Double {
        duration > 0 ? min(100, max(0, time * 100 / duration)) : offset
    }

    private var preferredAudioLanguages: [String] {
        let raw = defaults.string(forKey: "audioLanguage") ?? ""
        let parts = raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? ["eng", "en"] : parts
    }

    private var mpvAudioLanguages: String {
        var list = [String]()
        for code in preferredAudioLanguages {
            if !list.contains(code) { list.append(code) }
            if code == "eng" || code == "en" {
                for extra in ["eng", "en", "en-us", "en-gb", "en-US", "en-GB"] where !list.contains(extra) {
                    list.append(extra)
                }
            }
        }
        return list.joined(separator: ",")
    }

    private var mpvSubtitleLanguages: String {
        let raw = defaults.string(forKey: "language") ?? ""
        let parts = raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? "eng,en" : parts.joined(separator: ",")
    }

    func run() async {
        // Check pre-calculated black-bar cache first so cropping applies on frame 1.
        // If this film was just added and played immediately, run the fast ~1 s probe first.
        var initialCrop: (inset: Int, height: Int)?
        if !defaults.bool(forKey: "keepBlackBars") {
            if let cached = await Letterbox.shared.cached(for: film) {
                preVerifiedCrop = true
                if cached.inset > 0, cached.inset <= cached.height / 4 {
                    initialCrop = (cached.inset, cached.height)
                }
            } else {
                prepareMessage = "Optimizing picture…"
                if let quick = await Letterbox.shared.quickPrepare(for: film) {
                    preVerifiedCrop = quick.verified
                    if quick.inset > 0, quick.inset <= quick.height / 4 {
                        initialCrop = (quick.inset, quick.height)
                    }
                }
                prepareMessage = ""
            }
        }
        guard !Task.isCancelled, !finished else { return }

        let ambientBrightness = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let ambientSpread = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(ambientEnabled, brightness: ambientBrightness, spread: ambientSpread)

        // Automatically tune gamma & HDR tone mapping for external projectors vs. built-in Mac displays.
        let screen = surface.window?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let isExternalDisplay = DisplaySync.displayID(for: screen).map { CGDisplayIsBuiltin($0) == 0 } ?? false
        let hdrBrightness = defaults.string(forKey: "hdrBrightness") ?? "auto"
        let usePCM = defaults.bool(forKey: "pcm")
        let initialSubHeight = defaults.object(forKey: "subHeight") as? Int ?? 24

        let targetTRC: String
        let targetPeak: String
        let toneBoost: String
        switch hdrBrightness {
        case "dim":
            targetTRC = "bt.1886"
            targetPeak = "100"
            toneBoost = "1.0"
        case "bright":
            targetTRC = "gamma2.2"
            targetPeak = "160"
            toneBoost = "1.4"
        default: // Auto: cinema dark-room curve on projectors/TVs, balanced gamma on Mac displays
            targetTRC = isExternalDisplay ? "bt.1886" : "gamma2.2"
            targetPeak = isExternalDisplay ? "100" : "203"
            toneBoost = "1.0"
        }

        // Keep mpv's OpenGL text subtitle renderer hidden (sub-visibility=no) for text tracks and
        // draw sub-text natively in SwiftUI to avoid Apple Silicon OpenGL glyph-atlas corruption.
        var options = [
            "vo":"libmpv", "hwdec":"videotoolbox-copy", "osc":"no", "config":"no",
            "opengl-pbo":"no",
            "keepaspect":"yes",
            // Automatic cinema pipeline: reference scaling, 16-bit internal precision, pure 24p cadence
            "target-prim":"bt.709",
            "target-trc": targetTRC,
            "target-peak": targetPeak,
            "tone-mapping":"bt.2390",
            "tone-mapping-max-boost": toneBoost,
            "hdr-compute-peak":"no",
            "scale":"ewa_lanczossharp",
            "cscale":"ewa_lanczossharp",
            "dscale":"mitchell",
            "correct-downscaling":"yes",
            "linear-downscaling":"yes",
            "sigmoid-upscaling":"yes",
            "dither-depth":"auto",
            "dither":"fruit",
            "fbo-format":"rgba16hf",
            "interpolation":"no",
            // Smooth 4K UHD high-bitrate remux buffering
            "cache":"yes",
            "demuxer-max-bytes":"256MiB",
            "demuxer-readahead-secs":"30",
            // Preserve full theatrical dynamic range and native channel layout
            "audio-normalize-downmix":"no",
            "audio-pitch-correction":"yes",
            "ad-lavc-downmix":"no",
            "audio-channels":"auto-safe",
            "audio-stream-silence":"yes",
            "volume-max":"100",
            // Resample display sync in PCM mode; HDMI Atmos bitstream locks strictly to audio clock
            "video-sync": usePCM ? "display-resample" : "audio",
            "sub-auto":"fuzzy",
            "sub-file-paths":"Subs:Subtitles:subs:subtitles",
            "sub-codepage":"auto",
            "demuxer-mkv-subtitle-preroll":"yes",
            "sub-visibility":"no",
            "sub-use-margins":"no",
            "sub-margin-y": String(Self.mpvSubMargin(for: initialSubHeight)),
            "sub-pos": String(Self.mpvSubPos(for: initialSubHeight)),
            "sub-align-y":"bottom",
            "alang":mpvAudioLanguages,
            "slang":mpvSubtitleLanguages,
            "log-file":cache.appendingPathComponent("playback.log").path
        ]

        if let initialCrop {
            options["vf"] = "@letterbox:lavfi=[crop=iw:\(initialCrop.height - 2 * initialCrop.inset):0:\(initialCrop.inset)]"
            appliedInset = initialCrop.inset
            cropped = true
        }
        if let savedAudio = defaults.string(forKey: "audio." + film.key), !savedAudio.isEmpty {
            options["aid"] = savedAudio
        }
        if offset > 0 && offset < 95 { options["start"] = "\(offset)%" }
        if subtitle == nil {
            if let savedSub = defaults.string(forKey: "sub." + film.key), !savedSub.isEmpty {
                options["sid"] = savedSub
                subsVisible = savedSub != "no"
            } else if defaults.bool(forKey: "hideSubs") {
                options["sid"] = "no"
            }
            let savedDelay = defaults.double(forKey: "subDelay." + film.key)
            if abs(savedDelay) >= 0.05 {
                options["sub-delay"] = String(format: "%.2f", savedDelay)
                subDelay = savedDelay
            }
        }
        guard !finished else { return }
        preparing = false
        updateSleepAssertion(active: true)
        updateScreenBlackout()
        nowPlaying.activate(
            title: film.title,
            togglePlayPause: { [weak self] in self?.surface.send(["cycle", "pause"]) },
            play: { [weak self] in self?.surface.send(["set", "pause", "no"]) },
            pause: { [weak self] in self?.surface.send(["set", "pause", "yes"]) },
            seekRelative: { [weak self] delta in
                guard let self else { return }
                self.seek(to: self.time + delta)
            },
            seekAbsolute: { [weak self] pos in self?.seek(to: pos) }
        )
        guard surface.start(film.id, options: options) else { close(error: true); return }
        while !Task.isCancelled && !finished {
            tick()
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Performs an immediate, bounce-free seek while holding the displayed scrubber position
    /// until mpv finishes landing on the target timestamp.
    func seek(to seconds: Double) {
        let upper = duration > 0 ? duration : max(0, seconds)
        let target = min(upper, max(0, seconds))
        pendingSeek = (target, Date())
        time = target
        surface.send(["seek", String(format: "%.3f", target), "absolute+exact"])
        nowPlaying.update(time: target, duration: duration, paused: paused)
    }

    func adjustSubDelay(by delta: Double) {
        let next = ((subDelay + delta) * 100).rounded() / 100
        subDelay = next
        defaults.set(next, forKey: "subDelay." + film.key)
        surface.send(["set", "sub-delay", String(format: "%.2f", next)])
    }

    func resetSubDelay() {
        subDelay = 0
        defaults.removeObject(forKey: "subDelay." + film.key)
        surface.send(["set", "sub-delay", "0"])
    }

    static func mpvSubMargin(for heightPt: Int) -> Int {
        max(0, Int((Double(max(0, heightPt)) * 1.25).rounded()))
    }

    static func mpvSubPos(for heightPt: Int) -> Int {
        max(55, min(100, Int((100.0 - Double(max(0, heightPt)) * 0.16).rounded())))
    }

    func updateSubtitleHeight(_ heightPt: Int) {
        surface.send(["set", "sub-margin-y", String(Self.mpvSubMargin(for: heightPt))])
        surface.send(["set", "sub-pos", String(Self.mpvSubPos(for: heightPt))])
    }

    func updateScreenBlackout() {
        guard !finished else {
            screenBlackout.clear()
            return
        }
        screenBlackout.update(for: surface.window)
    }

    func matchRefreshRateIfNeeded() {
        guard started, !finished else { return }
        let fps = Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0
        if fps > 0 {
            displaySync.match(fps: fps, window: surface.window)
        }
    }

    /// Automatically applies subtle debanding only on 8-bit compressed streams,
    /// leaving 10-bit UHD Blu-ray / HDR masters untouched to preserve director film grain.
    private func applySmartDebanding() {
        let pixfmt = surface.read("video-params/pixelformat").lowercased()
        guard !pixfmt.isEmpty else { return }
        let highBitDepth = ["10", "12", "16", "p010", "p016", "f16"].contains { pixfmt.contains($0) }
        if highBitDepth {
            surface.send(["set", "deband", "no"])
        } else {
            surface.send(["set", "deband", "yes"])
            surface.send(["set", "deband-iterations", "1"])
            surface.send(["set", "deband-threshold", "28"])
            surface.send(["set", "deband-range", "16"])
            surface.send(["set", "deband-grain", "8"])
        }
    }

    private func updateSleepAssertion(active: Bool) {
        if active {
            guard sleepActivity == nil else { return }
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated],
                reason: "Defuse video playback"
            )
        } else if let token = sleepActivity {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivity = nil
        }
    }

    private func tick() {
        while true {
            let event = surface.poll()
            if event.isEmpty { break }
            switch event {
            case "file-loaded":
                refreshChapters()
                if let subtitle { surface.send(["sub-add",subtitle.path,"select"]) }
                refreshTracks()
                applyPreferredAudio()
            case "tracks-changed", "track-switched": refreshTracks()
            case "playback-restart":
                if !started {
                    started = true
                    readTime()
                    readVideoAspect()
                    applySmartDebanding()
                    matchRefreshRateIfNeeded()
                    updateScreenBlackout()
                    nowPlaying.update(time: time, duration: duration, paused: paused)
                    report("start", percent)
                }
            case "eof": close(completed: true); return
            case "error": close(error: true); return
            default: break
            }
        }
        guard started else { return }
        if !ready, let dw = Double(surface.read("video-out-params/dw")), dw > 0 {
            readVideoAspect()
            matchRefreshRateIfNeeded()
            updateScreenBlackout()
            ready = true
        }
        if subsVisible, !bitmapSubs, !captions.isEmpty, captions != "no" {
            let nextText = surface.read("sub-text")
            if nextText != subText { subText = nextText }
        } else if !subText.isEmpty {
            subText = ""
        }
        tickCount += 1
        guard tickCount % 4 == 1 else { return }
        readTime()
        readVideoAspect()
        if !scanStarted && duration > 0 { checkLetterbox() }
        if !defaults.bool(forKey: "disableAutoSyncSubs"),
           duration >= 30, !captions.isEmpty, captions != "no", syncedTrack != captions {
            syncSubtitles(automatic: true)
        }
        if let delay = Double(surface.read("sub-delay")), abs(delay - subDelay) >= 0.01 {
            subDelay = delay
        }
        let isPaused = surface.read("pause") == "yes"
        if isPaused != paused {
            paused = isPaused
            updateSleepAssertion(active: !paused)
            nowPlaying.update(time: time, duration: duration, paused: paused)
            report(paused ? "pause" : "start", percent)
        }
        if Date().timeIntervalSince(savedAt) >= 3 {
            savedAt = Date()
            nowPlaying.update(time: time, duration: duration, paused: paused)
            report("progress", percent)
        }
        let format = surface.read("audio-out-params/format")
        if bitstream != format.contains("spdif") { bitstream = format.contains("spdif") }
    }

    private func refreshChapters() {
        let count = Int(surface.read("chapter-list/count")) ?? 0
        var marks = [Chapter]()
        for i in 0..<count {
            let prefix = "chapter-list/\(i)/"
            guard let t = Double(surface.read(prefix + "time")), t.isFinite else { continue }
            let rawTitle = surface.read(prefix + "title").trimmingCharacters(in: .whitespacesAndNewlines)
            marks.append(Chapter(id: i, title: rawTitle, time: max(0, t)))
        }
        chapterMarks = marks
        chapters = !marks.isEmpty || (Int(surface.read("chapters")) ?? 0) > 0
    }

    private func matchesLanguage(_ code: String, lang: String, title: String) -> Bool {
        let l = lang.lowercased()
        let t = title.lowercased()
        if !l.isEmpty {
            if l == code || l.hasPrefix(code + "-") || l.hasPrefix(code + "_") { return true }
            if (code == "eng" || code == "en") && (l == "en" || l == "eng" || l.hasPrefix("en-") || l.hasPrefix("en_")) {
                return true
            }
            if code.count == 3, l.count == 2, code.hasPrefix(l) { return true }
        }
        let names: [String: [String]] = [
            "eng": ["english"], "en": ["english"],
            "spa": ["spanish", "español", "espanol"], "es": ["spanish", "español", "espanol"],
            "fre": ["french", "français", "francais"], "fra": ["french", "français", "francais"], "fr": ["french", "français", "francais"],
            "ger": ["german", "deutsch"], "deu": ["german", "deutsch"], "de": ["german", "deutsch"],
            "jpn": ["japanese"], "ja": ["japanese"],
            "kor": ["korean"], "ko": ["korean"],
            "ita": ["italian", "italiano"], "it": ["italian", "italiano"],
            "por": ["portuguese", "português", "portugues"], "pt": ["portuguese", "português", "portugues"],
            "hin": ["hindi"], "hi": ["hindi"],
            "chi": ["chinese", "mandarin", "cantonese"], "zho": ["chinese", "mandarin", "cantonese"], "zh": ["chinese", "mandarin", "cantonese"]
        ]
        if let words = names[code] {
            for word in words where t.range(of: "\\b\(word)\\b", options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    private func applyPreferredAudio() {
        struct AudioInfo {
            let id: String
            let lang: String
            let title: String
            let selected: Bool
            var isCommentary: Bool {
                let t = title.lowercased()
                return t.contains("commentary") || t.contains("description") || t.contains("descriptive")
            }
        }
        var audioTracks = [AudioInfo]()
        for index in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let key = "track-list/\(index)/"
            guard surface.read(key + "type") == "audio" else { continue }
            audioTracks.append(AudioInfo(
                id: surface.read(key + "id"),
                lang: surface.read(key + "lang"),
                title: surface.read(key + "title"),
                selected: surface.read(key + "selected") == "yes"
            ))
        }
        guard !audioTracks.isEmpty else { return }

        if let saved = defaults.string(forKey: "audio." + film.key),
           let savedTrack = audioTracks.first(where: { $0.id == saved }) {
            if !savedTrack.selected {
                surface.send(["set", "aid", savedTrack.id])
                audio = savedTrack.id
            }
            return
        }

        let prefs = preferredAudioLanguages
        if let current = audioTracks.first(where: { $0.selected }),
           !current.isCommentary,
           prefs.contains(where: { matchesLanguage($0, lang: current.lang, title: current.title) }) {
            return
        }

        for code in prefs {
            let matches = audioTracks.filter { matchesLanguage(code, lang: $0.lang, title: $0.title) }
            if let best = matches.first(where: { !$0.isCommentary }) ?? matches.first {
                if !best.selected {
                    surface.send(["set", "aid", best.id])
                    audio = best.id
                }
                return
            }
        }
    }

    func cycleAudio() {
        rememberNextAudio = true
        surface.send(["cycle", "aid"])
    }

    private func applySubtitleVisibility() {
        let codec = surface.read("current-tracks/sub/codec").lowercased()
        bitmapSubs = ["pgs", "dvd", "dvb", "xsub"].contains { codec.contains($0) }
        let showInMpv = subsVisible && bitmapSubs
        surface.send(["set", "sub-visibility", showInMpv ? "yes" : "no"])
        if !subsVisible || bitmapSubs || captions.isEmpty || captions == "no" {
            if !subText.isEmpty { subText = "" }
        }
    }

    func toggleSubtitles() {
        subsVisible.toggle()
        applySubtitleVisibility()
    }

    private func showSyncStatus(_ text: String) {
        subSyncStatus = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard let self, !Task.isCancelled else { return }
            subSyncStatus = ""
        }
    }

    func syncSubtitles(automatic: Bool = false) {
        let sid = captions
        guard !sid.isEmpty, sid != "no", duration >= 30 else { return }
        let codec = surface.read("current-tracks/sub/codec").lowercased()
        let bitmap = ["pgs", "dvd", "dvb", "xsub"].contains { codec.contains($0) }
        if bitmap {
            syncedTrack = sid
            if !automatic { showSyncStatus("Image subtitles cannot be auto-synced") }
            return
        }
        let external = surface.read("current-tracks/sub/external") == "yes"
        let externalPath = external ? surface.read("current-tracks/sub/external-filename") : nil
        let subIndex = Int(surface.read("current-tracks/sub/ff-index"))
        guard (external && !(externalPath ?? "").isEmpty) || subIndex != nil else { return }

        let audioIndex = Int(surface.read("current-tracks/audio/ff-index"))
        let cacheKey = "\(film.key)-\(audioIndex ?? -1)-\(externalPath ?? String(subIndex ?? -1))"
        let spec = SubtitleSync.Spec(
            filmURL: film.url,
            duration: duration,
            position: time,
            audioStream: audioIndex,
            subStream: subIndex,
            externalSub: externalPath,
            cacheKey: cacheKey
        )

        syncedTrack = sid
        syncTask?.cancel()
        syncing = true
        if !automatic { showSyncStatus("Syncing subtitles to dialogue…") }

        syncTask = Task(priority: .utility) { [weak self] in
            let offset = await SubtitleSync.shared.offset(for: spec, force: !automatic)
            guard let self, !Task.isCancelled, !finished, captions == sid else { return }
            syncing = false
            if let offset {
                if abs(offset) >= 0.25 {
                    surface.send(["set", "sub-delay", String(format: "%.2f", offset)])
                    subDelay = offset
                    defaults.set(offset, forKey: "subDelay." + film.key)
                    showSyncStatus(String(format: "Subtitles synced (%+.2fs)", offset))
                } else if !automatic {
                    surface.send(["set", "sub-delay", "0"])
                    subDelay = 0
                    defaults.removeObject(forKey: "subDelay." + film.key)
                    showSyncStatus("Subtitles already in sync")
                }
            } else if !automatic {
                showSyncStatus("Could not detect subtitle sync")
            }
        }
    }

    private func applyCrop(_ inset: Int, height: Int) {
        guard inset > 0, inset <= height / 4 else {
            removeCrop()
            return
        }
        guard inset != appliedInset else { return }
        if appliedInset > 0 { surface.send(["vf", "remove", "@letterbox"]) }
        surface.send(["vf", "add", "@letterbox:lavfi=[crop=iw:\(height - 2 * inset):0:\(inset)]"])
        appliedInset = inset
        cropped = true
        if let width = Double(surface.read("video-dec-params/w")) ?? Double(surface.read("video-params/w")), width > 0 {
            let par = Double(surface.read("video-out-params/par")).flatMap { $0 > 0 ? $0 : nil } ?? 1.0
            videoAspect = (width * par) / Double(height - 2 * inset)
        }
    }

    private func removeCrop() {
        guard appliedInset > 0 || cropped else { return }
        surface.send(["vf", "remove", "@letterbox"])
        appliedInset = 0
        cropped = false
        readVideoAspect()
    }

    private func checkLetterbox() {
        guard !defaults.bool(forKey: "keepBlackBars") else { scanStarted = true; return }
        if preVerifiedCrop { scanStarted = true; return }
        guard let height = Int(surface.read("video-dec-params/h")) ?? Int(surface.read("video-params/h")) else { return }
        let index = Int(surface.read("current-tracks/video/ff-index"))
        scanStarted = true
        let length = duration
        let currentFilm = film
        letterboxTask?.cancel()
        letterboxTask = Task(priority: .background) { [weak self] in
            let verified = await Letterbox.shared.verifyInset(for: currentFilm, stream: index,
                                                              height: height, duration: length)
            guard let self, !Task.isCancelled, !finished,
                  !defaults.bool(forKey: "keepBlackBars") else { return }
            if verified > 0 {
                applyCrop(verified, height: height)
            } else {
                removeCrop()
            }
        }
    }

    func restoreFrame() {
        letterboxTask?.cancel()
        removeCrop()
    }

    func setAmbient(enabled: Bool, brightness: Double, spread: Double) {
        ambientEnabled = enabled
        surface.setAmbientEnabled(enabled, brightness: brightness, spread: spread)
    }

    func toggleAmbient(brightness: Double? = nil, spread: Double? = nil) {
        let b = brightness ?? (defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75)
        let s = spread ?? (defaults.object(forKey: "ambientSpread") as? Double ?? 0.95)
        setAmbient(enabled: !ambientEnabled, brightness: b, spread: s)
    }

    func updateAmbient(brightness: Double, spread: Double) {
        surface.setAmbientEnabled(ambientEnabled, brightness: brightness, spread: spread)
    }

    private func readVideoAspect() {
        if let ar = Double(surface.read("video-out-params/aspect")), ar > 0.2 {
            if abs(ar - videoAspect) > 0.005 { videoAspect = ar }
            return
        }
        if let dw = Double(surface.read("video-out-params/dw")),
           let dh = Double(surface.read("video-out-params/dh")), dw > 0, dh > 0 {
            let ar = dw / dh
            if abs(ar - videoAspect) > 0.005 { videoAspect = ar }
        }
    }

    private func readTime() {
        if let total = Double(surface.read("duration")), total.isFinite, total > 0, total != duration {
            duration = total
            defaults.set(total, forKey: "duration." + film.key)
        }
        if let rawSeconds = Double(surface.read("time-pos")), rawSeconds.isFinite {
            let clamped = max(0, duration > 0 ? min(rawSeconds, duration) : rawSeconds)
            if let pending = pendingSeek {
                let elapsed = Date().timeIntervalSince(pending.at)
                if elapsed < 0.9 && abs(clamped - pending.target) > 1.5 {
                    return
                }
                pendingSeek = nil
            }
            if clamped != time { time = clamped }
        }
    }

    /// Converts ISO-639 / BCP-47 language codes (e.g. "es-419", "hi", "eng") into clean human names.
    private func languageName(for rawCode: String) -> String? {
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.lowercased().replacingOccurrences(of: "_", with: "-")
        if ["und", "unk", "zxx", "mul", "mis", "qaa"].contains(normalized) { return nil }

        let known: [String: String] = [
            "en": "English", "eng": "English", "en-us": "English", "en-gb": "English (UK)",
            "es": "Spanish", "spa": "Spanish", "es-419": "Spanish (Latin America)", "es-mx": "Spanish (Mexico)", "es-es": "Spanish (Spain)",
            "hi": "Hindi", "hin": "Hindi",
            "fr": "French", "fre": "French", "fra": "French", "fr-ca": "French (Canada)", "fr-fr": "French",
            "de": "German", "ger": "German", "deu": "German",
            "ja": "Japanese", "jpn": "Japanese",
            "ko": "Korean", "kor": "Korean",
            "it": "Italian", "ita": "Italian",
            "pt": "Portuguese", "por": "Portuguese", "pt-br": "Portuguese (Brazil)", "pt-pt": "Portuguese (Portugal)",
            "zh": "Chinese", "zho": "Chinese", "chi": "Chinese",
            "zh-hans": "Chinese (Simplified)", "zh-cn": "Chinese (Simplified)", "zh-sg": "Chinese (Simplified)", "chs": "Chinese (Simplified)",
            "zh-hant": "Chinese (Traditional)", "zh-tw": "Chinese (Traditional)", "zh-hk": "Chinese (Traditional)", "cht": "Chinese (Traditional)",
            "ru": "Russian", "rus": "Russian",
            "ar": "Arabic", "ara": "Arabic",
            "ta": "Tamil", "tam": "Tamil",
            "te": "Telugu", "tel": "Telugu",
            "ml": "Malayalam", "mal": "Malayalam",
            "kn": "Kannada", "kan": "Kannada",
            "bn": "Bengali", "ben": "Bengali",
            "mr": "Marathi", "mar": "Marathi",
            "pa": "Punjabi", "pan": "Punjabi",
            "ur": "Urdu", "urd": "Urdu",
            "tr": "Turkish", "tur": "Turkish",
            "pl": "Polish", "pol": "Polish",
            "nl": "Dutch", "dut": "Dutch", "nld": "Dutch",
            "sv": "Swedish", "swe": "Swedish",
            "no": "Norwegian", "nor": "Norwegian", "nb": "Norwegian",
            "da": "Danish", "dan": "Danish",
            "fi": "Finnish", "fin": "Finnish",
            "th": "Thai", "tha": "Thai",
            "vi": "Vietnamese", "vie": "Vietnamese",
            "id": "Indonesian", "ind": "Indonesian",
            "ms": "Malay", "may": "Malay", "msa": "Malay",
            "he": "Hebrew", "heb": "Hebrew",
            "el": "Greek", "gre": "Greek", "ell": "Greek",
            "cs": "Czech", "cze": "Czech", "ces": "Czech",
            "hu": "Hungarian", "hun": "Hungarian",
            "ro": "Romanian", "rum": "Romanian", "ron": "Romanian",
            "uk": "Ukrainian", "ukr": "Ukrainian",
            "fil": "Filipino", "tl": "Filipino", "tgl": "Filipino"
        ]
        if let hit = known[normalized] { return hit }
        let locale = Locale(identifier: "en")
        if let localized = locale.localizedString(forIdentifier: normalized), !localized.isEmpty {
            return localized
        }
        let base = String(normalized.split(separator: "-").first ?? Substring(normalized))
        if let hit = known[base] { return hit }
        if let localized = locale.localizedString(forLanguageCode: base), !localized.isEmpty {
            return localized
        }
        return nil
    }

    private func isRawLanguageTag(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return true }
        return lower.wholeMatch(of: /[a-z]{2,3}(?:[-_](?:[a-z]{2,4}|\d{3}))?/) != nil
    }

    private func channelLabel(_ count: Int) -> String? {
        switch count {
        case 8: return "7.1"
        case 7: return "6.1"
        case 6: return "5.1"
        case 3: return "2.1"
        case 2: return "2.0"
        case 1: return "Mono"
        default: return count > 8 ? "\(count)ch" : nil
        }
    }

    private func formatAudioQuality(codec: String, codecDesc: String, title: String, channels: Int) -> String? {
        let c = codec.lowercased()
        let desc = (codecDesc + " " + title).lowercased()
        let isAtmos = desc.contains("atmos") || desc.contains("joc")

        let base: String
        switch c {
        case "truehd":
            base = isAtmos ? "TrueHD Atmos" : "Dolby TrueHD"
        case "eac3":
            base = isAtmos ? "Dolby Atmos (DD+)" : "Dolby Digital+"
        case "ac3":
            base = "Dolby Digital"
        case "dts":
            if desc.contains("dts:x") || desc.contains("dts-x") { base = "DTS:X" }
            else if desc.contains("ma") || desc.contains("master") { base = "DTS-HD MA" }
            else if desc.contains("hra") || desc.contains("high resolution") { base = "DTS-HD HRA" }
            else { base = "DTS" }
        case "aac":
            base = "AAC"
        case "flac":
            base = "FLAC"
        case "opus":
            base = "Opus"
        case "mp3":
            base = "MP3"
        case "alac":
            base = "ALAC"
        default:
            if c.hasPrefix("pcm") { base = "PCM" }
            else if !c.isEmpty { base = c.uppercased() }
            else { base = "" }
        }

        let ch = channelLabel(channels)
        let parts = [base, ch].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func formatTrackTitle(kind: String, id: String, lang: String, title: String,
                                  codec: String, codecDesc: String, channels: Int,
                                  forced: Bool, sdh: Bool, descriptive: Bool) -> String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerTitle = cleanTitle.lowercased()
        var langName = languageName(for: lang)
        if langName == nil, isRawLanguageTag(cleanTitle) {
            langName = languageName(for: cleanTitle)
        }

        if kind == "audio" {
            var parts = [String]()
            if let langName {
                parts.append(langName)
            } else if !cleanTitle.isEmpty, !isRawLanguageTag(cleanTitle) {
                parts.append(cleanTitle)
            } else {
                parts.append("Track \(id)")
            }

            if lowerTitle.contains("commentary") {
                parts.append("Commentary")
            } else if descriptive || lowerTitle.contains("description") || lowerTitle.contains("descriptive") {
                parts.append("Audio Description")
            }

            if let quality = formatAudioQuality(codec: codec, codecDesc: codecDesc, title: cleanTitle, channels: channels) {
                parts.append(quality)
            }
            return parts.joined(separator: " · ")
        } else {
            var parts = [String]()
            if let langName {
                parts.append(langName)
                // Keep meaningful non-redundant notes from the subtitle title (e.g. "Signs & Songs")
                let looksGeneric = isRawLanguageTag(cleanTitle)
                    || lowerTitle == langName.lowercased()
                    || lowerTitle.contains(langName.lowercased())
                    || ["sdh", "cc", "forced", "full", "regular", "default", "english", "spanish", "hindi"].contains(lowerTitle)
                if !cleanTitle.isEmpty, !looksGeneric,
                   !lowerTitle.contains("commentary"), !lowerTitle.contains("forced"), !lowerTitle.contains("sdh") {
                    parts.append(cleanTitle)
                }
            } else if !cleanTitle.isEmpty, !isRawLanguageTag(cleanTitle) {
                parts.append(cleanTitle)
            } else {
                parts.append("Subtitle \(id)")
            }

            if forced || lowerTitle.contains("forced") { parts.append("Forced") }
            if sdh || lowerTitle.contains("sdh") || lowerTitle.contains("hearing") || lowerTitle.contains("[cc]") || lowerTitle == "cc" {
                parts.append("SDH")
            }
            if lowerTitle.contains("commentary") { parts.append("Commentary") }
            return parts.joined(separator: " · ")
        }
    }

    private func refreshTracks() {
        var list = [Track]()
        for index in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let key = "track-list/\(index)/"
            let kind = surface.read(key + "type")
            guard kind == "audio" || kind == "sub" else { continue }
            let id = surface.read(key + "id")
            let formatted = formatTrackTitle(
                kind: kind,
                id: id,
                lang: surface.read(key + "lang"),
                title: surface.read(key + "title"),
                codec: surface.read(key + "codec"),
                codecDesc: surface.read(key + "codec-desc"),
                channels: Int(surface.read(key + "demux-channel-count")) ?? 0,
                forced: surface.read(key + "forced") == "yes",
                sdh: surface.read(key + "hearing-impaired") == "yes",
                descriptive: surface.read(key + "visual-impaired") == "yes"
            )
            list.append(Track(id: id, title: formatted, kind: kind))
        }
        tracks = list
        let nextAudio = surface.read("aid")
        if rememberNextAudio, !nextAudio.isEmpty, nextAudio != "no", nextAudio != audio {
            defaults.set(nextAudio, forKey: "audio." + film.key)
            rememberNextAudio = false
        }
        audio = nextAudio
        let nextCaptions = surface.read("sid")
        if nextCaptions != captions { syncedTrack = nil }
        captions = nextCaptions
        applySubtitleVisibility()
    }

    func choose(_ property: String, _ id: String) {
        surface.send(["set",property,id])
        if property == "aid" {
            audio = id
            defaults.set(id, forKey: "audio." + film.key)
        } else {
            captions = id
            defaults.set(id, forKey: "sub." + film.key)
            syncedTrack = nil
            subsVisible = id != "no"
            resetSubDelay()
            applySubtitleVisibility()
        }
    }

    func addSubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt","ass","ssa","vtt","sub","idx","sup"].compactMap { UTType(filenameExtension:$0) }
        if panel.runModal() == .OK, let url = panel.url {
            syncedTrack = nil
            subsVisible = true
            resetSubDelay()
            surface.send(["sub-add",url.path,"select"])
        }
    }

    func close(completed: Bool = false, error: Bool = false) {
        guard !finished else { return }
        finished = true
        letterboxTask?.cancel()
        syncTask?.cancel()
        noticeTask?.cancel()
        nowPlaying.clear()
        updateSleepAssertion(active: false)
        screenBlackout.clear()
        displaySync.restore()
        if started { readTime() }
        surface.shutdown()
        if started { report("stop", completed ? 100 : percent) }
        if error { report("error", percent) }
        else if !started { report("cancel", percent) }
    }
}

/// Smooth, bounce-free liquid-amber timeline scrubber with instant click-to-seek,
/// chapter tick marks, and a floating hover timestamp / chapter badge.
private struct LiquidScrubber: View {
    let value: Double
    let duration: Double
    let chapters: [Chapter]
    @Binding var drag: Double?
    let seek: (Double) -> Void

    @State private var hoverX: CGFloat?
    @State private var hovering = false

    private var safeDuration: Double { max(1, duration) }
    private var displayValue: Double { min(safeDuration, max(0, drag ?? value)) }
    private var fraction: CGFloat { CGFloat(displayValue / safeDuration) }

    private func formatClock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func chapterTitle(at seconds: Double) -> String? {
        guard let mark = chapters.last(where: { $0.time <= seconds + 0.5 }),
              !mark.title.isEmpty else { return nil }
        return mark.title
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let pill = Capsule()
            let expanded = hovering || drag != nil
            let trackH: CGFloat = expanded ? 10 : 7
            let fillW = fraction > 0.001 ? max(trackH, width * fraction) : 0

            ZStack(alignment: .leading) {
                // Translucent glass track
                pill.fill(Color.white.opacity(expanded ? 0.22 : 0.16))

                // Subtle hover highlight ahead of playhead
                if let hoverX, drag == nil {
                    let clampedX = min(width, max(0, hoverX))
                    pill.fill(Color.white.opacity(0.14))
                        .frame(width: clampedX)
                }

                // Liquid-amber progress fill (no thumb)
                if fillW > 0 {
                    LiquidFill()
                        .frame(width: fillW)
                        .shadow(color: amber.opacity(0.5), radius: 5, x: 1)
                }

                // Chapter markers along the timeline
                ForEach(chapters) { mark in
                    if mark.time > 2 && mark.time < safeDuration - 2 {
                        let x = CGFloat(mark.time / safeDuration) * width
                        Capsule()
                            .fill(Color.black.opacity(0.45))
                            .frame(width: 2, height: trackH)
                            .offset(x: x - 1)
                    }
                }
            }
            .frame(height: trackH)
            .clipShape(pill)
            .overlay(
                pill.strokeBorder(.white.opacity(expanded ? 0.30 : 0.14), lineWidth: 0.75)
            )
            .frame(maxHeight: .infinity, alignment: .center)
            .overlay(alignment: .topLeading) {
                if let previewX = (drag != nil ? width * fraction : hoverX), duration > 0 {
                    let clampedX = min(width, max(0, previewX))
                    let previewTime = drag ?? (Double(clampedX / width) * safeDuration)
                    let chap = chapterTitle(at: previewTime)
                    let label = chap.map { "\(formatClock(previewTime)) · \($0)" } ?? formatClock(previewTime)
                    Text(label)
                        .font(.caption.weight(.medium).monospacedDigit())
                        .lineLimit(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .glassEffect(.regular, in: Capsule())
                        .fixedSize()
                        .position(x: min(max(34, clampedX), max(34, width - 34)), y: -14)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    hovering = true
                    hoverX = pt.x
                case .ended:
                    hovering = false
                    hoverX = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let ratio = min(1, max(0, Double(gesture.location.x / width)))
                        drag = ratio * safeDuration
                    }
                    .onEnded { gesture in
                        let ratio = min(1, max(0, Double(gesture.location.x / width)))
                        let target = ratio * safeDuration
                        drag = nil
                        seek(target)
                    }
            )
            .animation(.easeOut(duration: 0.14), value: expanded)
        }
        .frame(height: 22)
        .accessibilityLabel("Playback position")
    }
}

struct Screening: View {
    @ObservedObject var player: Playback
    @AppStorage("size") private var subSize = 28
    @AppStorage("subHeight") private var subHeight = 24
    @AppStorage("ambientBrightness") private var ambientBrightness = 0.75
    @AppStorage("ambientSpread") private var ambientSpread = 0.95
    @State private var audioOpen = false
    @State private var ambientOpen = false
    @State private var subOpen = false
    @State private var hudVisible = true
    @State private var controlsHovered = false
    @State private var popoverHovered = false
    @State private var lastCursor: CGPoint?
    @State private var hideTask: Task<Void, Never>?
    @State private var drag: Double?
    @FocusState private var focused: Bool

    private var anyPopoverOpen: Bool { audioOpen || subOpen || ambientOpen }

    private func dismissPopovers() {
        audioOpen = false
        subOpen = false
        ambientOpen = false
        popoverHovered = false
    }

    private func hideHUD() {
        hideTask?.cancel()
        dismissPopovers()
        controlsHovered = false
        hudVisible = false
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    private func showHUD(autoHide: Bool = true) {
        if !hudVisible { hudVisible = true }
        if autoHide { scheduleAutoHide() }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            guard drag == nil && !controlsHovered && !popoverHovered else { return }
            if player.paused {
                dismissPopovers()
            } else {
                hideHUD()
            }
        }
    }

    private func clock(_ value: Double) -> String {
        let seconds = max(0, Int(value))
        return seconds >= 3600
            ? String(format:"%d:%02d:%02d",seconds/3600,seconds/60%60,seconds%60)
            : String(format:"%d:%02d",seconds/60,seconds%60)
    }

    private func command(_ symbol: String, _ label: String, _ args: [String]) -> some View {
        Button { player.surface.send(args) } label: { Image(systemName: symbol).frame(width: 28,height: 28) }
            .help(label).accessibilityLabel(label)
    }

    private var audioPopoverButton: some View {
        let audioTracks = player.tracks.filter { $0.kind == "audio" }
        let listHeight = min(CGFloat(max(1, audioTracks.count)) * 30, 190)
        return Button {
            subOpen = false
            ambientOpen = false
            audioOpen.toggle()
        } label: {
            Image(systemName: "waveform").frame(width: 28, height: 28)
        }
        .help("Audio").accessibilityLabel("Audio")
        .popover(isPresented: $audioOpen) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Audio Track").font(.caption).foregroundStyle(.secondary)
                if audioTracks.isEmpty {
                    Text("No audio tracks").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(audioTracks) { track in
                                Button {
                                    player.choose("aid", track.id)
                                    audioOpen = false
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(track.title).lineLimit(1)
                                        Spacer()
                                        if player.audio == track.id {
                                            Image(systemName: "checkmark").foregroundStyle(.orange)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .frame(height: listHeight)
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(minWidth: 230, maxWidth: 310)
            .tint(.orange)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }

    private var subtitlePopoverButton: some View {
        let subTracks = player.tracks.filter { $0.kind == "sub" }
        let listHeight = min(CGFloat(subTracks.count + 1) * 28, 176)
        return Button {
            audioOpen = false
            ambientOpen = false
            subOpen.toggle()
        } label: {
            Image(systemName: player.subsVisible && player.captions != "no" && !player.captions.isEmpty
                  ? "captions.bubble.fill" : "captions.bubble")
                .frame(width: 28, height: 28)
        }
        .help("Subtitles").accessibilityLabel("Subtitles")
        .popover(isPresented: $subOpen) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Track").font(.caption).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            Button { player.choose("sid", "no") } label: {
                                HStack {
                                    Text("Off")
                                    Spacer()
                                    if player.captions == "no" || player.captions.isEmpty || !player.subsVisible {
                                        Image(systemName: "checkmark").foregroundStyle(.orange)
                                    }
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            ForEach(subTracks) { track in
                                Button { player.choose("sid", track.id) } label: {
                                    HStack(spacing: 8) {
                                        Text(track.title).lineLimit(1)
                                        Spacer()
                                        if player.subsVisible && player.captions == track.id {
                                            Image(systemName: "checkmark").foregroundStyle(.orange)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .frame(height: listHeight)
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Height above picture")
                        Spacer()
                        Text("\(subHeight) pt").foregroundStyle(.secondary).monospacedDigit()
                    }
                    LiquidSlider(
                        value: Binding(
                            get: { Double(subHeight) },
                            set: { val in
                                let rounded = Int(val.rounded())
                                subHeight = rounded
                                player.updateSubtitleHeight(rounded)
                            }
                        ),
                        range: 0...140,
                        step: 2
                    )
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Size")
                        Spacer()
                        Text("\(subSize) pt").foregroundStyle(.secondary).monospacedDigit()
                    }
                    LiquidSlider(
                        value: Binding(
                            get: { Double(subSize) },
                            set: { subSize = Int($0.rounded()) }
                        ),
                        range: 22...64,
                        step: 1
                    )
                }

                Divider()

                HStack(spacing: 8) {
                    Button("-0.1s") { player.adjustSubDelay(by: -0.1) }
                    Button(abs(player.subDelay) >= 0.01 ? String(format: "%+.1fs", player.subDelay) : "0.0s") {
                        player.resetSubDelay()
                    }
                    .monospacedDigit()
                    Button("+0.1s") { player.adjustSubDelay(by: 0.1) }
                    Spacer()
                    Button(player.syncing ? "Syncing…" : "Sync") {
                        player.syncSubtitles()
                    }
                    .disabled(player.syncing || player.captions.isEmpty || player.captions == "no")
                }
                .controlSize(.small)

                Button("Load Subtitle File…") {
                    subOpen = false
                    player.addSubtitle()
                }
                .controlSize(.small)
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 268)
            .tint(.orange)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }

    private var ambientPopoverButton: some View {
        Button {
            audioOpen = false
            subOpen = false
            ambientOpen.toggle()
        } label: {
            Image(systemName: player.ambientEnabled ? "light.max" : "light.min").frame(width: 28, height: 28)
        }
        .help("Ambient glow").accessibilityLabel("Ambient glow")
        .popover(isPresented: $ambientOpen) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Ambient glow", isOn: Binding(
                    get: { player.ambientEnabled },
                    set: { enabled in
                        player.setAmbient(enabled: enabled, brightness: ambientBrightness, spread: ambientSpread)
                    }
                ))
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Brightness")
                        Spacer()
                        Text("\(Int((ambientBrightness * 100).rounded()))%").foregroundStyle(.secondary).monospacedDigit()
                    }
                    LiquidSlider(
                        value: Binding(
                            get: { ambientBrightness },
                            set: { val in
                                ambientBrightness = val
                                player.updateAmbient(brightness: val, spread: ambientSpread)
                            }
                        ),
                        range: 0.15...1.50
                    )
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Spread")
                        Spacer()
                        Text("\(Int((ambientSpread * 100).rounded()))%").foregroundStyle(.secondary).monospacedDigit()
                    }
                    LiquidSlider(
                        value: Binding(
                            get: { ambientSpread },
                            set: { val in
                                ambientSpread = val
                                player.updateAmbient(brightness: ambientBrightness, spread: val)
                            }
                        ),
                        range: 0.25...1.60
                    )
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 240)
            .tint(.orange)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }

    private var controls: some View {
        let displayTime = min(max(0, drag ?? player.time), max(0, player.duration))
        let remaining = max(0, player.duration - displayTime)
        return VStack(spacing: 12) {
            HStack(spacing: 12) {
                command("speaker.wave.2.fill","Mute",["cycle","mute"]).disabled(player.bitstream)
                LiquidSlider(value: $player.volume, range: 0...100, trackHeight: 6, disabled: player.bitstream) { value in
                    player.surface.send(["set", "volume", String(value)])
                }
                .frame(width: 85)
                Spacer()
                if player.chapters { command("backward.end.fill","Previous chapter",["add","chapter","-1"]) }
                command("gobackward.10","Back 10 seconds",["seek","-10"])
                command(player.paused ? "play.fill" : "pause.fill","Play or pause",["cycle","pause"]).font(.title)
                command("goforward.10","Forward 10 seconds",["seek","10"])
                if player.chapters { command("forward.end.fill","Next chapter",["add","chapter","1"]) }
                Spacer()
                if player.cropped {
                    Button { player.restoreFrame() } label: { Image(systemName: "crop") }
                        .help("Restore black bars for this playback")
                }
                audioPopoverButton
                subtitlePopoverButton
                ambientPopoverButton
                Button {
                    player.surface.window?.toggleFullScreen(nil)
                } label: {
                    Image(systemName:"arrow.up.left.and.arrow.down.right")
                }.help("Full screen")
            }.font(.title3).buttonStyle(.plain)
            HStack(spacing: 14) {
                Text(clock(displayTime))
                LiquidScrubber(value: player.time,
                               duration: max(1, player.duration),
                               chapters: player.chapterMarks,
                               drag: $drag) { target in
                    player.seek(to: target)
                }
                Text("−" + clock(remaining))
            }.monospacedDigit()
        }
        .padding(.horizontal,20).padding(.vertical,13).frame(maxWidth:620)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius:26))
        .onHover { hovering in
            controlsHovered = hovering
            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
        }
    }

    var body: some View {
        GeometryReader { rect in
            let winAspect = rect.size.width / max(1, rect.size.height)
            let contentHeight = player.videoAspect > winAspect
                ? rect.size.width / max(0.5, player.videoAspect)
                : rect.size.height
            let bottomEdge = max(0, (rect.size.height - contentHeight) / 2)
            let subBottomPadding = bottomEdge + CGFloat(max(0, subHeight))
            let controlsVisible = hudVisible || drag != nil

            ZStack {
                Color.black.ignoresSafeArea()
                MovieSurface(surface:player.surface)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .opacity(player.ready ? 1 : 0)
                    .animation(.easeOut(duration: 0.18), value: player.ready)
                Color.clear.contentShape(Rectangle()).onTapGesture {
                    if hudVisible || anyPopoverOpen {
                        hideHUD()
                    } else {
                        showHUD()
                    }
                }
                if player.subsVisible, !player.subText.isEmpty {
                    VStack {
                        Spacer()
                        Text(player.subText)
                            .font(.system(size: CGFloat(subSize), weight: .medium))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.95), radius: 2, x: 0, y: 1)
                            .shadow(color: .black.opacity(0.85), radius: 6, x: 0, y: 2)
                            .padding(.horizontal, 48)
                            .padding(.bottom, subBottomPadding)
                    }
                    .allowsHitTesting(false)
                }
                if player.preparing || !player.ready {
                    VStack(spacing: 14) {
                        DefuseLoader(size: 68)
                        if !player.prepareMessage.isEmpty {
                            Text(player.prepareMessage)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    .allowsHitTesting(false)
                }
                if !player.subSyncStatus.isEmpty {
                    VStack {
                        HStack(spacing: 8) {
                            if player.syncing { DefuseLoader(size: 18) }
                            Text(player.subSyncStatus)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: Capsule())
                        .padding(.top, 28)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
                if controlsVisible {
                    VStack {
                        HStack {
                            Button { player.close() } label: { Label("Close", systemImage: "xmark") }
                                .buttonStyle(.glass).controlSize(.large).tint(nil)
                                .onHover { hovering in
                                    controlsHovered = hovering
                                    if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                                }
                            Spacer()
                        }
                        Spacer()
                        controls
                    }
                    .padding(24).padding(.top, 20)
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.18), value: controlsVisible)
            .frame(width: rect.size.width, height: rect.size.height)
            .onChange(of: anyPopoverOpen) { _, open in
                if !open {
                    popoverHovered = false
                    scheduleAutoHide()
                } else {
                    scheduleAutoHide()
                }
            }
            .onChange(of: drag) { _, current in
                if current == nil { scheduleAutoHide() } else { hideTask?.cancel() }
            }
            .onChange(of: player.paused) { _, paused in
                if paused { showHUD(autoHide: false) } else { scheduleAutoHide() }
            }
        }
        .ignoresSafeArea()
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .preferredColorScheme(.dark)
        .focusable().focusEffectDisabled().focused($focused)
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                let moved: Bool
                if let last = lastCursor {
                    moved = hypot(point.x - last.x, point.y - last.y) > 4
                } else {
                    moved = false
                }
                lastCursor = point
                if moved { showHUD() }
            case .ended:
                controlsHovered = false
                popoverHovered = false
                scheduleAutoHide()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            player.updateScreenBlackout()
            player.matchRefreshRateIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            player.updateScreenBlackout()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            player.updateScreenBlackout()
        }
        .onKeyPress { key in
            showHUD()
            switch key.key {
            case .space: player.surface.send(["cycle","pause"])
            case .escape, "q": player.close()
            case .leftArrow: player.surface.send(["seek","-10"])
            case .rightArrow: player.surface.send(["seek","10"])
            case "f": player.surface.window?.toggleFullScreen(nil)
            case "b": player.toggleAmbient(brightness: ambientBrightness, spread: ambientSpread)
            case "a": player.cycleAudio()
            case "s": player.surface.send(["cycle","sid"])
            case "v": player.toggleSubtitles()
            case "z": player.adjustSubDelay(by: -0.1)
            case "x": player.adjustSubDelay(by: 0.1)
            default: return .ignored
            }
            return .handled
        }
        .task {
            focused = true
            scheduleAutoHide()
            await player.run()
        }
        .onDisappear {
            hideTask?.cancel()
            player.close()
        }
    }
}