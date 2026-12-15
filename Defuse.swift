import AuthenticationServices
import SwiftUI
import UniformTypeIdentifiers

let amber = Color.orange
let ink = Color(red:0.045,green:0.054,blue:0.075)

/// Rounded hollow play-triangle matching Defuse's tube logo geometry.
struct PlayTriangleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let inset = min(rect.width, rect.height) * 0.14
        let r = rect.insetBy(dx: inset, dy: inset)
        // Optically center the right-pointing triangle
        let p1 = CGPoint(x: r.minX + r.width * 0.08, y: r.minY)
        let p2 = CGPoint(x: r.maxX, y: r.midY)
        let p3 = CGPoint(x: r.minX + r.width * 0.08, y: r.maxY)
        let start = CGPoint(x: p1.x, y: r.midY)
        let radius = min(r.width, r.height) * 0.20

        var path = Path()
        path.move(to: start)
        path.addArc(tangent1End: p1, tangent2End: p2, radius: radius)
        path.addArc(tangent1End: p2, tangent2End: p3, radius: radius)
        path.addArc(tangent1End: p3, tangent2End: p1, radius: radius)
        path.closeSubpath()
        return path
    }
}

/// Fluid glowing amber liquid flowing inside a translucent glass play-triangle tube.
struct DefuseLoader: View {
    var size: CGFloat = 56

    @ViewBuilder
    private func fluidSegment(from start: CGFloat, length: CGFloat, lineWidth: CGFloat, gradient: AngularGradient) -> some View {
        let s = start.truncatingRemainder(dividingBy: 1.0)
        let normStart = s < 0 ? s + 1.0 : s
        let end = normStart + length
        let style = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)

        if end <= 1.0 {
            PlayTriangleShape()
                .trim(from: normStart, to: end)
                .stroke(gradient, style: style)
        } else {
            ZStack {
                PlayTriangleShape()
                    .trim(from: normStart, to: 1.0)
                    .stroke(gradient, style: style)
                PlayTriangleShape()
                    .trim(from: 0.0, to: end - 1.0)
                    .stroke(gradient, style: style)
            }
        }
    }

    var body: some View {
        let tubeWidth = max(2.6, size * 0.15)
        let fluidWidth = tubeWidth * 0.72
        let highlightWidth = max(0.8, tubeWidth * 0.22)

        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let head = CGFloat((t * 0.52).truncatingRemainder(dividingBy: 1.0))
            // Subtle breathing length so the liquid feels fluid rather than mechanical
            let wave = CGFloat(0.06 * sin(t * 2.8))
            let primaryLen: CGFloat = 0.44 + wave
            let trailLen: CGFloat = 0.20 - wave * 0.5
            let trailStart = head - 0.16

            let fluidGradient = AngularGradient(
                gradient: Gradient(colors: [
                    Color(red: 1.0, green: 0.30, blue: 0.02),
                    Color(red: 1.0, green: 0.56, blue: 0.05),
                    Color(red: 1.0, green: 0.80, blue: 0.28),
                    Color(red: 1.0, green: 0.45, blue: 0.03),
                    Color(red: 1.0, green: 0.30, blue: 0.02)
                ]),
                center: .center,
                angle: .degrees(Double(head) * 360.0)
            )

            ZStack {
                // Soft translucent glass tube wall
                PlayTriangleShape()
                    .stroke(
                        LinearGradient(
                            colors: [.white.opacity(0.24), .white.opacity(0.07), .white.opacity(0.18)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        style: StrokeStyle(lineWidth: tubeWidth, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: .black.opacity(0.45), radius: size * 0.08, y: size * 0.03)

                // Subtle dark interior bore so liquid reads inside the tube
                PlayTriangleShape()
                    .stroke(Color.black.opacity(0.32),
                            style: StrokeStyle(lineWidth: fluidWidth * 1.06, lineCap: .round, lineJoin: .round))

                // Trailing ambient fluid glow inside the tube
                fluidSegment(from: trailStart, length: trailLen, lineWidth: fluidWidth * 0.9, gradient: fluidGradient)
                    .opacity(0.42)
                    .blur(radius: max(0.8, size * 0.035))

                // Main luminous fluid body
                fluidSegment(from: head, length: primaryLen, lineWidth: fluidWidth, gradient: fluidGradient)
                    .shadow(color: Color.orange.opacity(0.75), radius: max(2, size * 0.12))

                // Hot fluid leading meniscus highlight
                fluidSegment(from: head + primaryLen - 0.09, length: 0.085, lineWidth: fluidWidth * 0.55,
                             gradient: AngularGradient(colors: [.white.opacity(0.85), Color(red: 1.0, green: 0.85, blue: 0.4)], center: .center))
                    .blur(radius: max(0.4, size * 0.015))

                // Outer glass rim & top-left specular refraction over the liquid
                PlayTriangleShape()
                    .stroke(
                        LinearGradient(
                            colors: [.white.opacity(0.55), .clear, .white.opacity(0.20)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        style: StrokeStyle(lineWidth: highlightWidth, lineCap: .round, lineJoin: .round)
                    )
                    .offset(x: -tubeWidth * 0.14, y: -tubeWidth * 0.16)
                    .blendMode(.screen)
            }
            .frame(width: size, height: size)
        }
        .accessibilityLabel("Loading")
    }
}

private enum ArtworkRequests {
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 48 * 1024 * 1024,
                                   diskCapacity: 320 * 1024 * 1024,
                                   directory: cache.appendingPathComponent("Artwork"))
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()

    static func request(_ path: String, size: String) -> URLRequest? {
        guard let url = URL(string: "https://image.tmdb.org/t/p/" + size + path) else { return nil }
        // TMDB changes the path when artwork changes.
        return URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
    }

    static func request(_ path: String, wide: Bool) -> URLRequest? {
        request(path, size: wide ? "w1280" : "w342")
    }
}

private struct TitleLogo: View {
    let path: String?
    let title: String
    @State private var failed = false

    private var resolvedPath: String? {
        guard let path else { return nil }
        return path.lowercased().hasSuffix(".svg") ? String(path.dropLast(4)) + ".png" : path
    }

    private var text: some View {
        Text(title)
            .font(.system(size: 48, weight: .bold)).tracking(-1.2)
            .lineLimit(2).minimumScaleFactor(0.55)
    }

    var body: some View {
        Group {
            if let resolvedPath, !failed, let request = ArtworkRequests.request(resolvedPath, size: "w500") {
                AsyncImage(request: request) { phase in
                    if let image = phase.image {
                        image.resizable()
                            .scaledToFit()
                            .frame(maxWidth: 440, maxHeight: 116, alignment: .bottomLeading)
                            .shadow(color: .black.opacity(0.65), radius: 10, y: 3)
                            .accessibilityLabel(title)
                    } else if phase.error != nil {
                        text.onAppear { failed = true }
                    } else {
                        Color.clear.frame(height: 76)
                    }
                }
                .id(resolvedPath)
            } else {
                text
            }
        }
        .onChange(of: path) { _, _ in failed = false }
    }
}

struct Art: View {
    let film: Film
    let remote: String?
    var wide = false
    @State private var failedImage: String?
    @State private var frame: NSImage?
    var body: some View {
        GeometryReader { rect in
            ZStack {
                Color.white.opacity(0.045)
                if let frame {
                    Image(nsImage: frame).resizable().scaledToFill()
                }
                if let remote {
                    AsyncImage(request: ArtworkRequests.request(remote, wide: wide)) { phase in
                        if let image = phase.image {
                            image.resizable()
                                .aspectRatio(contentMode: wide ? .fill : .fit)
                                .frame(width: rect.size.width, height: rect.size.height)
                                .background(ink)
                        } else if phase.error != nil {
                            Color.clear.onAppear { failedImage = remote }
                        }
                    }
                }
            }.frame(width:rect.size.width,height:rect.size.height).clipped()
        }.allowsHitTesting(false)
        .task(id: film.id + (remote == nil || failedImage == remote ? ".local" : ".remote")) {
            frame = nil
            guard remote == nil || failedImage == remote else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            if let data = await Artwork.shared.still(film), !Task.isCancelled { frame = NSImage(data:data) }
        }
    }
}

struct LibraryTile: View {
    let film: Film
    let hit: Match?
    let selected: Bool
    let progress: Double
    let select: () -> Void

    var body: some View {
        let rounded = RoundedRectangle(cornerRadius: 12)
        return Button(action: select) {
            VStack(alignment: .leading, spacing: 10) {
                Art(film: film, remote: hit?.poster_path)
                    .aspectRatio(hit?.poster_path == nil ? 1.65 : 2.0/3, contentMode: .fit)
                    .overlay(alignment: .bottom) {
                        if progress > 0 {
                            GeometryReader { rect in
                                amber.frame(width: max(5, rect.size.width * progress / 100))
                            }.frame(height: 4).background(.white.opacity(0.25))
                        }
                    }
                    .clipShape(rounded)
                    .overlay(rounded.strokeBorder(selected ? amber : .white.opacity(0.12), lineWidth: selected ? 3 : 1))
                Text(hit?.title ?? hit?.name ?? film.title)
                    .font(.system(size: 14, weight: .medium)).lineLimit(1)
                    .foregroundStyle(selected ? amber : Color.white)
                if film.episode != nil { Text(film.label).foregroundStyle(.secondary) }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct LibrarySearch: NSViewRepresentable {
    @Binding var query: String

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var query: Binding<String>
        init(_ query: Binding<String>) { self.query = query }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField {
                query.wrappedValue = field.stringValue
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($query) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search"
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != query { field.stringValue = query }
    }
}

struct Home: View {
    @ObservedObject var library: Library
    @State private var ratingOpen = false
    @State private var filter = "Library"
    @State private var search = ""
    @State private var durations = [String: Double]()
    private var generation: Int { library.generation }
    var visible:[Film] {
        library.films.filter { f in
            let progress = library.progress[f.id] ?? 0
            let include = filter == "Library" || (filter == "Movies" && f.episode == nil) ||
                (filter == "TV" && f.episode != nil) || (filter == "Continue" && progress > 0 && progress < 95)
            return include && (search.isEmpty || f.title.localizedCaseInsensitiveContains(search))
        }
    }
    func icon(_ symbol: String) -> some View {
        Image(systemName: symbol).frame(width: 24, height: 24)
    }

    private func formatDuration(_ seconds: Double) -> String? {
        let totalMinutes = Int((seconds / 60).rounded())
        guard totalMinutes > 0 else { return nil }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 && minutes > 0 { return "\(hours)h \(minutes)m" }
        if hours > 0 { return "\(hours)h" }
        return "\(minutes)m"
    }

    private func heroMeta(for film: Film, match: Match?) -> String {
        var parts = [String]()
        if let genres = match?.genreNames, !genres.isEmpty {
            parts.append(genres.joined(separator: ", "))
        }
        let rawDate = match?.release_date ?? match?.first_air_date ?? ""
        let prefix = String(rawDate.prefix(4))
        if prefix.count == 4, Int(prefix) != nil {
            parts.append(prefix)
        } else if !film.year.isEmpty {
            parts.append(film.year)
        }
        let stored = defaults.double(forKey: "duration." + film.key)
        let seconds = durations[film.id] ?? (stored > 0 ? stored : nil)
        if let seconds, let formatted = formatDuration(seconds) {
            parts.append(formatted)
        }
        return parts.joined(separator: "  ·  ")
    }

    func hero(_ film: Film) -> some View {
        let match = library.info[film.id]
        let position = library.progress[film.id] ?? 0
        let resume = position > 0 && position < 95
        let meta = heroMeta(for: film, match: match)
        return VStack(alignment: .leading, spacing: 14) {
            TitleLogo(path: match?.logo_path, title: match?.title ?? match?.name ?? film.title)
                .padding(.bottom, 10)
            VStack(alignment: .leading, spacing: 8) {
                if film.episode != nil || !meta.isEmpty {
                    HStack(spacing: 8) {
                        if film.episode != nil {
                            Text(film.label).foregroundStyle(amber)
                            if !meta.isEmpty { Text("·").foregroundStyle(.white.opacity(0.45)) }
                        }
                        if !meta.isEmpty {
                            Text(meta).foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .shadow(color: .black.opacity(0.7), radius: 4, y: 1)
                }
                if let overview = match?.overview, !overview.isEmpty {
                    Text(overview).font(.system(size: 18)).lineSpacing(3)
                        .lineLimit(2).foregroundStyle(.white.opacity(0.9)).frame(maxWidth: 640, alignment: .leading)
                }
            }
            HStack(spacing: 12) {
                Button { library.play(film) } label: {
                    Label(resume ? "Resume" : "Play", systemImage: "play.fill")
                        .frame(minWidth: 92, minHeight: 24)
                }
                .buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(.orange)
                .keyboardShortcut(.return, modifiers: [])
                if resume {
                    Button { library.play(film, restart: true) } label: { icon("arrow.counterclockwise") }
                        .help("Restart").accessibilityLabel("Restart")
                }
                Button { ratingOpen.toggle() } label: {
                    icon(library.rating > 0 ? "star.fill" : "star")
                }
                .accessibilityLabel("Rate").help("Rate")
                .popover(isPresented: $ratingOpen) {
                    HStack(spacing: 4) {
                        ForEach(1...10, id: \.self) { value in
                            Button(String(value)) {
                                library.rate(film, value)
                                ratingOpen = false
                            }.tint(library.rating == value ? Color.orange : Color.secondary)
                        }
                    }.padding()
                }
                Button {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = ["srt","ass","ssa","vtt","sub","idx","sup"].compactMap { UTType(filenameExtension:$0) }
                    if panel.runModal() == .OK { library.play(film, subtitle: panel.url) }
                } label: { icon("captions.bubble") }
                .help("Play with a subtitle file").disabled(library.playing)
                if let match {
                    RatingStrip(match: match, movie: film.episode == nil, generation: generation)
                }
                if library.rating > 0 {
                    Label(String(library.rating),systemImage:"star.fill").foregroundStyle(.orange)
                }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .tint(nil)
            .font(.headline)
            .padding(.top, 4)
        }
        .frame(maxWidth: 800, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 40).padding(.bottom, 30)
        .task(id: film.id + String(generation)) {
            await library.metadata(film)
            if durations[film.id] == nil,
               let seconds = await Artwork.shared.duration(film),
               !Task.isCancelled {
                durations[film.id] = seconds
            }
        }
    }

    private var content: some View {
        GeometryReader { rect in
            VStack(spacing: 0) {
                if !library.message.isEmpty {
                    Text(library.message).foregroundStyle(amber).padding(.top, 64)
                }
                Spacer(minLength: 0)
                if library.films.isEmpty {
                    Button("Add movies or folders", action: library.browse)
                        .buttonStyle(.borderedProminent).tint(amber).foregroundStyle(.black).controlSize(.large)
                    Spacer()
                } else if visible.isEmpty {
                    Text("No matching titles").font(.title2)
                    Spacer()
                } else if let film = library.selected {
                    hero(film)
                    let shelfHeight = min(320, rect.size.height * 0.38)
                    let width = floor((shelfHeight - 76) / 1.5)
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: width, maximum: width), spacing: 16, alignment: .top)], spacing: 24) {
                            ForEach(visible) { film in
                                LibraryTile(film: film, hit: library.info[film.id],
                                            selected: library.selected == film,
                                            progress: library.progress[film.id] ?? 0) {
                                    library.select(film)
                                }
                                .task(id: generation) { await library.metadata(film) }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 40).padding(.vertical, 8)
                    }
                    .frame(height: shelfHeight)
                }
            }
            .frame(width: rect.size.width, height: rect.size.height)
            .background {
                if let film = library.selected, !visible.isEmpty {
                    Art(film: film, remote: library.info[film.id]?.backdrop_path, wide: true)
                        .overlay(LinearGradient(colors: [ink.opacity(0.84), .clear], startPoint: .leading, endPoint: .trailing))
                        .overlay(LinearGradient(stops: [
                            .init(color: ink.opacity(0.28), location: 0),
                            .init(color: .clear, location: 0.24),
                            .init(color: ink, location: 0.81)
                        ], startPoint: .top, endPoint: .bottom))
                        .allowsHitTesting(false)
                }
            }
        }
        .background(ink)
        .ignoresSafeArea(.container, edges: .top)
    }

    var body: some View {
        TabView(selection: $filter) {
            Tab("Library", systemImage: "square.grid.2x2", value: "Library") { content }
            Tab("Continue", systemImage: "play.circle", value: "Continue") { content }
            Tab("Movies", systemImage: "film", value: "Movies") { content }
            Tab("TV", systemImage: "tv", value: "TV") { content }
        }
        .tabViewStyle(.tabBarOnly)
        .asyncImageURLSession(ArtworkRequests.session)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                LibrarySearch(query: $search).frame(width: 165)
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of:visible) { _,list in
            if let first = list.first, !list.contains(where:{$0 == library.selected}) { library.select(first) }
        }

    }
}

struct Preferences:View {
    @ObservedObject var library:Library
    @ObservedObject var trakt:Trakt
    @Environment(\.dismiss) var dismiss
    @AppStorage("keepBlackBars") var keepBlackBars = false
    @AppStorage("disableAmbient") var disableAmbient = false
    @AppStorage("ambientBrightness") var ambientBrightness = 0.75
    @AppStorage("ambientSpread") var ambientSpread = 0.95
    @AppStorage("disableAutoSyncSubs") var disableAutoSyncSubs = false
    @AppStorage("hdmiName") var hdmiName = "EPSON PJ"
    @AppStorage("pcm") var pcm = false
    @AppStorage("audioLanguage") var audioLanguage = "eng,en"
    @AppStorage("language") var language = "eng,en"
    @AppStorage("size") var size = 28
    @AppStorage("subHeight") var subHeight = 24
    @AppStorage("hideSubs") var hide = false
    @State var token = ""
    @State var omdb = ""
    @State var omdbStatus = ""
    @State var omdbTesting = false
    @State var client = defaults.string(forKey:"client") ?? ""
    @Environment(\.webAuthenticationSession) private var authentication
    @State var error = ""
    func save() -> Bool {
        do {
            let cleanClient = client.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanOMDb = omdb.trimmingCharacters(in: .whitespacesAndNewlines)
            client = cleanClient
            token = cleanToken
            omdb = cleanOMDb
            if cleanClient != defaults.string(forKey:"client") {
                if trakt.connected { try Vault.save("oauth",""); trakt.connected = false }
                RatingLookup.clearMemory()
            }
            if cleanToken != Vault.read("tmdb") { try Vault.save("tmdb", cleanToken); library.info.removeAll() }
            if cleanOMDb != Vault.read("omdb") {
                try Vault.save("omdb", cleanOMDb)
                RatingLookup.clearMemory()
            }
            defaults.set(cleanClient,forKey:"client")
            library.generation += 1
            error = ""
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Projector & subtitles") {
                    Toggle("Ambient widescreen edges", isOn: Binding(
                        get: { !disableAmbient }, set: { disableAmbient = !$0 }
                    ))
                    HStack {
                        Text("Ambient brightness")
                        Slider(value: $ambientBrightness, in: 0.15...1.50)
                        Text("\(Int((ambientBrightness * 100).rounded()))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                    }.disabled(disableAmbient)
                    HStack {
                        Text("Ambient spread")
                        Slider(value: $ambientSpread, in: 0.25...1.60)
                        Text("\(Int((ambientSpread * 100).rounded()))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                    }.disabled(disableAmbient)
                    Toggle("Crop constant black bars after a full movie scan", isOn: Binding(
                        get: { !keepBlackBars }, set: { keepBlackBars = !$0 }
                    ))
                    Toggle("Auto-sync subtitles to audio", isOn: Binding(
                        get: { !disableAutoSyncSubs }, set: { disableAutoSyncSubs = !$0 }
                    ))
                    Toggle("Use system audio", isOn: $pcm)
                    TextField("HDMI passthrough device", text: $hdmiName).disabled(pcm)
                    TextField("Preferred audio languages", text: $audioLanguage)
                    TextField("Preferred subtitle languages",text:$language)
                    Toggle("Start with subtitles off",isOn:$hide)
                    Stepper("Subtitle size  \(size)",value:$size,in:24...80)
                    Stepper("Subtitle height  \(subHeight) pt above picture", value: $subHeight, in: -40...160, step: 4)
                    Text("B  Ambient     S  Cycle subtitles     A  Cycle audio     V  Toggle subtitles     Z / X  Delay     Q  Library")
                }
                Section("Artwork and ratings") {
                    Button("Restore saved accounts from the previous build…") {
                        do {
                            try Vault.restore()
                            token = Vault.read("tmdb")
                            omdb = Vault.read("omdb")
                            trakt.connected = !Vault.read("oauth").isEmpty
                            library.info.removeAll()
                            RatingLookup.clearMemory()
                            library.generation += 1
                            error = token.isEmpty && omdb.isEmpty && !trakt.connected ? "No accounts restored." : ""
                        } catch { self.error = error.localizedDescription }
                    }
                    Link("Get an API read access token",destination:URL(string:"https://www.themoviedb.org/settings/api")!)
                    SecureField("Read token",text:$token)
                    Link("Get a free OMDb key for Rotten Tomatoes and Metacritic", destination:URL(string:"https://www.omdbapi.com/apikey.aspx")!)
                    HStack {
                        SecureField("OMDb API key", text: $omdb)
                        Button("Test") {
                            let key = omdb.trimmingCharacters(in: .whitespacesAndNewlines)
                            omdbTesting = true
                            omdbStatus = "Testing…"
                            Task {
                                omdbStatus = await RatingLookup.testOMDb(key: key)
                                omdbTesting = false
                            }
                        }.disabled(omdbTesting || omdb.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if !omdbStatus.isEmpty {
                        HStack(spacing: 6) {
                            if omdbTesting { DefuseLoader(size: 16) }
                            Text(omdbStatus).font(.caption).foregroundStyle(.secondary)
                        }
                    } else if omdb.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Rotten Tomatoes and Metacritic require an activated OMDb API key (free at omdbapi.com).").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
                }
                Section("Trakt") {
                    Link("Register a Trakt app",destination:URL(string:"https://trakt.tv/oauth/applications")!)
                    Text("Development · Redirect URI  " + Trakt.redirectURI).textSelection(.enabled)
                    TextField("Client ID",text:$client)
                        .disabled(trakt.connecting)
                    if trakt.connected {
                        Button("Disconnect Trakt") {
                            do { try Vault.save("oauth",""); trakt.connected = false; trakt.status = "" }
                            catch { self.error = error.localizedDescription }
                        }
                    } else {
                        Button("Connect Trakt") {
                            client = client.trimmingCharacters(in: .whitespacesAndNewlines)
                            if save() { Task { await trakt.connect(authentication) } }
                        }.disabled(trakt.connecting || client.isEmpty)
                    }
                    Text(trakt.status).textSelection(.enabled)
                }
                Section("Library") {
                    ForEach(library.roots,id:\.self) { root in
                        HStack { Text(root).lineLimit(1); Spacer(); Button("Remove") { library.remove(root) } }
                    }
                    HStack {
                        Button("Add files or folders…", action: library.browse)
                        Button("Rescan folders") { library.scan() }
                    }
                }
            }.formStyle(.grouped)
            HStack { Text(error); Spacer(); Button("Done") { if save() { dismiss() } }.keyboardShortcut(.defaultAction) }.padding()
        }
        .frame(width: 620, height: 700)
        .tint(.orange)
        .onAppear {
            token = Vault.read("tmdb")
            omdb = Vault.read("omdb")
            client = defaults.string(forKey:"client") ?? ""
        }
        .onDisappear { _ = save() }
    }
}

@main struct Defuse: App {
    @StateObject var library = Library()
    init() { try? FileManager.default.createDirectory(at:cache,withIntermediateDirectories:true) }
    var body: some Scene {
        Window("Defuse",id:"main") {
            Group {
                if let playback = library.playback {
                    Screening(player: playback)
                } else {
                    Home(library:library)
                }
            }
            .frame(minWidth: 950, minHeight: 680)
            .tint(.orange)
            .onAppear { library.scan() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                library.rescanIfNeeded()
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width:1350,height:850)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Files or Folders…", action: library.browse).keyboardShortcut("o")
            }
        }
        Settings { Preferences(library: library, trakt: library.trakt) }
    }
}