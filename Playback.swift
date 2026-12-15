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

@MainActor
final class Playback: ObservableObject {
    let surface = MovieView()
    let film: Film
    private let offset: Double
    private let subtitle: URL?
    private let report: (String, Double) -> Void
    private var started = false
    private var finished = false
    private var savedAt = Date.distantPast
    @Published var paused = false
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var volume = 100.0
    @Published var tracks: [Track] = []
    @Published var audio = ""
    @Published var captions = ""
    @Published var bitstream = false
    @Published var chapters = false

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
        var options = [
            "vo":"libmpv", "hwdec":"videotoolbox-copy", "osc":"no", "config":"no",
            "target-prim":"bt.709", "target-trc":"bt.1886", "target-peak":"100",
            "tone-mapping":"bt.2390", "sub-auto":"fuzzy", "sub-border-size":"2",
            "sub-use-margins":"no", "sub-margin-y":"58", "sub-align-y":"bottom",
            "sub-file-paths":"Subs:Subtitles:subs:subtitles",
            "sub-font-size":String(defaults.object(forKey:"size") as? Int ?? 28),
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
        captions = surface.read("sid")
    }

    func choose(_ property: String, _ id: String) {
        surface.send(["set",property,id])
        if property == "aid" { audio = id } else { captions = id }
    }

    func addSubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt","ass","ssa","vtt","sub","idx","sup"].compactMap { UTType(filenameExtension:$0) }
        if panel.runModal() == .OK, let url = panel.url {
            surface.send(["sub-add",url.path,"select"])
        }
    }

    func close(completed: Bool = false, error: Bool = false) {
        guard !finished else { return }
        finished = true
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
