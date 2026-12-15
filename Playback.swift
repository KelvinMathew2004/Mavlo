import Accelerate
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

@MainActor
final class Playback: ObservableObject {
    let surface = MovieView()
    let film: Film
    private let offset: Double
    private let subtitle: URL?
    private let report: (String, Double) -> Void
    private var started = false
    private var scanStarted = false
    @Published var cropped = false
    private var finished = false
    private var savedAt = Date.distantPast
    private var syncedTrack: String?
    private var syncTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    @Published var paused = false
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var volume = 100.0
    @Published var tracks: [Track] = []
    @Published var audio = ""
    @Published var captions = ""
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
    }

    private var percent: Double {
        duration > 0 ? min(100, max(0, time * 100 / duration)) : offset
    }

    func run() async {
        // mpv color options use #AARRGGBB.
        var options = [
            "vo":"libmpv", "hwdec":"videotoolbox-copy", "osc":"no", "config":"no",
            "target-prim":"bt.709", "target-trc":"bt.1886", "target-peak":"100",
            "tone-mapping":"bt.2390",
            "sub-auto":"fuzzy",
            "sub-file-paths":"Subs:Subtitles:subs:subtitles",
            "sub-codepage":"auto",
            "sub-fix-timing":"yes",
            "demuxer-mkv-subtitle-preroll":"yes",
            "sub-font":"Helvetica Neue",
            "sub-font-size":String(defaults.object(forKey:"size") as? Int ?? 28),
            "sub-color":"#F5FFFFFF",
            "sub-border-size":"1.2",
            "sub-border-color":"#80000000",
            "sub-shadow-offset":"1.5",
            "sub-shadow-color":"#A6000000",
            "sub-use-margins":"no",
            "sub-margin-y":"58",
            "sub-align-y":"bottom",
            "slang":defaults.string(forKey:"language") ?? "eng,en",
            "log-file":cache.appendingPathComponent("playback.log").path,
            "scripts":Bundle.main.resourceURL!.appendingPathComponent("ambient").path
        ]
        if defaults.bool(forKey:"disableAmbient") { options["script-opts"] = "ambient-enabled=no" }
        if offset > 0 && offset < 95 { options["start"] = "\(offset)%" }
        if subtitle == nil && defaults.bool(forKey:"hideSubs") { options["sid"] = "no" }
        guard !finished else { return }
        guard surface.start(film.id, options: options) else { close(error: true); return }
        while !Task.isCancelled && !finished {
            tick()
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func tick() {
        while true {
            let event = surface.poll()
            if event.isEmpty { break }
            switch event {
            case "file-loaded":
                chapters = (Int(surface.read("chapters")) ?? 0) > 0
                if let subtitle { surface.send(["sub-add",subtitle.path,"select"]) }
                refreshTracks()
            case "tracks-changed", "track-switched": refreshTracks()
            case "playback-restart":
                if !started {
                    started = true
                    readTime()
                    report("start", percent)
                }
            case "eof": close(completed: true); return
            case "error": close(error: true); return
            default: break
            }
        }
        guard started else { return }
        readTime()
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
            report(paused ? "pause" : "start", percent)
        }
        if Date().timeIntervalSince(savedAt) >= 3 {
            savedAt = Date()
            report("progress", percent)
        }
        let format = surface.read("audio-out-params/format")
        if bitstream != format.contains("spdif") { bitstream = format.contains("spdif") }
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
        if !automatic { showSyncStatus("Syncing subtitles to audio…") }

        syncTask = Task(priority: .utility) { [weak self] in
            let offset = await SubtitleSync.shared.offset(for: spec, force: !automatic)
            guard let self, !Task.isCancelled, !finished, captions == sid else { return }
            syncing = false
            if let offset {
                if abs(offset) >= 0.25 {
                    surface.send(["set", "sub-delay", String(format: "%.2f", offset)])
                    subDelay = offset
                    showSyncStatus(String(format: "Subtitles synced (%+.2fs)", offset))
                } else if !automatic {
                    surface.send(["set", "sub-delay", "0"])
                    subDelay = 0
                    showSyncStatus("Subtitles already in sync")
                }
            } else if !automatic {
                showSyncStatus("Could not detect subtitle sync")
            }
        }
    }

    private func checkLetterbox() {
        guard !defaults.bool(forKey: "keepBlackBars") else { scanStarted = true; return }
        guard let height = Int(surface.read("video-dec-params/h")),
              let index = Int(surface.read("current-tracks/video/ff-index")) else { return }
        scanStarted = true
        let url = film.url
        let file = cache.appendingPathComponent("bars-\(film.key)-\(index)-\(height).json")
        let length = duration
        Task(priority: .background) { [weak self] in
            let inset = await Letterbox.shared.inset(for: url, stream: index, height: height,
                                                      duration: length, cacheFile: file)
            guard let self, !finished, inset > 0, inset <= height / 4,
                  !defaults.bool(forKey: "keepBlackBars"),
                  Int(surface.read("current-tracks/video/ff-index")) == index else { return }
            surface.send(["vf", "add", "@letterbox:lavfi=[crop=iw:\(height - 2 * inset):0:\(inset)]"])
            cropped = true
        }
    }

    func restoreFrame() {
        guard cropped else { return }
        surface.send(["vf", "remove", "@letterbox"])
        cropped = false
    }

    private func readTime() {
        if let seconds = Double(surface.read("time-pos")), seconds != time { time = seconds }
        if let total = Double(surface.read("duration")), total != duration { duration = total }
    }

    private func refreshTracks() {
        var list = [Track]()
        for index in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let key = "track-list/\(index)/"
            let kind = surface.read(key + "type")
            guard kind == "audio" || kind == "sub" else { continue }
            let id = surface.read(key + "id")
            let fields = ["lang","title","codec"].map { surface.read(key + $0) }.filter { !$0.isEmpty }
            list.append(Track(id: id, title: fields.isEmpty ? id : fields.joined(separator: " · "), kind: kind))
        }
        tracks = list
        audio = surface.read("aid")
        let nextCaptions = surface.read("sid")
        if nextCaptions != captions { syncedTrack = nil }
        captions = nextCaptions
    }

    func choose(_ property: String, _ id: String) {
        surface.send(["set",property,id])
        if property == "aid" {
            audio = id
        } else {
            captions = id
            syncedTrack = nil
            surface.send(["set", "sub-delay", "0"])
            subDelay = 0
        }
    }

    func addSubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt","ass","ssa","vtt","sub","idx","sup"].compactMap { UTType(filenameExtension:$0) }
        if panel.runModal() == .OK, let url = panel.url {
            syncedTrack = nil
            surface.send(["set", "sub-delay", "0"])
            subDelay = 0
            surface.send(["sub-add",url.path,"select"])
        }
    }

    func close(completed: Bool = false, error: Bool = false) {
        guard !finished else { return }
        finished = true
        syncTask?.cancel()
        noticeTask?.cancel()
        if started { readTime() }
        surface.shutdown()
        if started { report("stop", completed ? 100 : percent) }
        if error { report("error", percent) }
        else if !started { report("cancel", percent) }
    }
}

private struct VolumeControl: NSViewRepresentable {
    @Binding var level: Double
    let bitstream: Bool

    final class Coordinator: NSObject {
        let value: Binding<Double>
        init(_ value: Binding<Double>) { self.value = value }
        @objc func changed(_ sender: NSSlider) { value.wrappedValue = sender.doubleValue }
    }

    func makeCoordinator() -> Coordinator { Coordinator($level) }
    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider(value: level, minValue: 0, maxValue: 100,
                              target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        slider.trackFillColor = .systemOrange
        slider.isContinuous = true
        slider.setAccessibilityLabel("Volume")
        return slider
    }
    func updateNSView(_ slider: NSSlider, context: Context) {
        slider.isEnabled = !bitstream
        slider.doubleValue = level
    }
}

struct Screening: View {
    @ObservedObject var player: Playback
    @State private var activity = Date()
    @State private var drag: Double?
    @FocusState private var focused: Bool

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

    private func trackMenu(_ kind: String) -> some View {
        let audio = kind == "audio"
        let selection = audio ? player.audio : player.captions
        return Menu {
            if !audio { Button("Off") { player.choose("sid","no") } }
            ForEach(player.tracks.filter { $0.kind == kind }) { track in
                Button { player.choose(audio ? "aid" : "sid",track.id) } label: {
                    if selection == track.id { Label(track.title,systemImage:"checkmark") }
                    else { Text(track.title) }
                }
            }
            if !audio {
                Divider()
                Button("Load subtitles…") { player.addSubtitle() }
                Button(player.syncing ? "Syncing subtitles…" : "Auto-sync to audio") {
                    player.syncSubtitles()
                }.disabled(player.syncing || player.captions.isEmpty || player.captions == "no")
                if abs(player.subDelay) >= 0.01 {
                    Button(String(format: "Reset delay (%+.1fs)", player.subDelay)) {
                        player.surface.send(["set", "sub-delay", "0"])
                        player.subDelay = 0
                    }
                }
                Button("Earlier by 0.1 s") { player.surface.send(["add","sub-delay","-0.1"]) }
                Button("Later by 0.1 s") { player.surface.send(["add","sub-delay","0.1"]) }
            }
        } label: { Image(systemName: audio ? "waveform" : "captions.bubble") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(audio ? "Audio" : "Subtitles")
    }

    private var controls: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                command("speaker.wave.2.fill","Mute",["cycle","mute"]).disabled(player.bitstream)
                VolumeControl(level: $player.volume, bitstream: player.bitstream)
                    .frame(width: 85)
                    .onChange(of: player.volume) { _, value in player.surface.send(["set","volume",String(value)]) }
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
                trackMenu("audio")
                trackMenu("sub")
                command("light.max","Ambient edges",["script-binding","ambient/ambient"])
                Button { player.surface.window?.toggleFullScreen(nil) } label: {
                    Image(systemName:"arrow.up.left.and.arrow.down.right")
                }.help("Full screen")
            }.font(.title3).buttonStyle(.plain)
            HStack(spacing: 14) {
                Text(clock(drag ?? player.time))
                Slider(value: Binding(get: { drag ?? player.time }, set: { drag = $0 }),
                       in: 0...max(1,player.duration)) { editing in
                    if !editing, let target = drag {
                        player.surface.send(["seek",String(target),"absolute+exact"])
                        drag = nil
                    }
                }
                Text("−" + clock(player.duration - (drag ?? player.time)))
            }.monospacedDigit()
        }
        .padding(.horizontal,20).padding(.vertical,13).frame(maxWidth:620)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius:26))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MovieSurface(surface:player.surface).ignoresSafeArea().allowsHitTesting(false)
            Color.clear.contentShape(Rectangle()).onTapGesture { player.surface.send(["cycle","pause"]) }
            if !player.subSyncStatus.isEmpty {
                VStack {
                    Text(player.subSyncStatus)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glassEffect(.regular, in: Capsule())
                    Spacer()
                }.padding(.top, 28).allowsHitTesting(false)
            }
            if player.paused || drag != nil || Date().timeIntervalSince(activity) < 3 {
                VStack {
                    HStack {
                        Button { player.close() } label: { Label("Library",systemImage:"chevron.left") }
                            .buttonStyle(.glass).controlSize(.large).tint(nil)
                        Spacer()
                    }
                    Spacer()
                    controls
                }.padding(24).padding(.top, 20)
            }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .preferredColorScheme(.dark)
        .focusable().focusEffectDisabled().focused($focused)
        .onContinuousHover { phase in if case .active = phase { activity = Date() } }
        .onKeyPress { key in
            activity = Date()
            switch key.key {
            case .space: player.surface.send(["cycle","pause"])
            case .escape, "q": player.close()
            case .leftArrow: player.surface.send(["seek","-10"])
            case .rightArrow: player.surface.send(["seek","10"])
            case "f": player.surface.window?.toggleFullScreen(nil)
            case "b": player.surface.send(["script-binding","ambient/ambient"])
            case "a": player.surface.send(["cycle","aid"])
            case "s": player.surface.send(["cycle","sid"])
            case "v": player.surface.send(["cycle","sub-visibility"])
            case "z": player.surface.send(["add","sub-delay","-0.1"])
            case "x": player.surface.send(["add","sub-delay","0.1"])
            default: return .ignored
            }
            return .handled
        }
        .task { focused = true; await player.run() }
        .onDisappear { player.close() }
    }
}