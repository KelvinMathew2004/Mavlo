import AuthenticationServices
import SwiftUI
import UniformTypeIdentifiers

let amber = Color.orange
let ink = Color(red:0.045,green:0.054,blue:0.075)

/// Reusable molten-amber liquid fill with top glass sheen and soft leading glow.
struct LiquidFill: View {
    var leadingGlow: Bool = true

    var body: some View {
        ZStack(alignment: .trailing) {
            LinearGradient(
                colors: [
                    Color(red: 0.94, green: 0.36, blue: 0.02),
                    Color(red: 1.00, green: 0.52, blue: 0.06),
                    Color(red: 1.00, green: 0.67, blue: 0.20)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            LinearGradient(
                colors: [.white.opacity(0.38), .white.opacity(0.05), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            if leadingGlow {
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.45)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: 8)
                    .blur(radius: 1.6)
            }
        }
    }
}

/// Smooth, thumb-free liquid-amber glass slider with zero tick marks.
struct LiquidSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var trackHeight: CGFloat = 8
    var disabled: Bool = false
    var onChange: ((Double) -> Void)? = nil

    @State private var hovering = false
    @State private var dragging = false

    private var fraction: CGFloat {
        let span = max(0.0001, range.upperBound - range.lowerBound)
        return CGFloat(min(1, max(0, (value - range.lowerBound) / span)))
    }

    private func update(at x: CGFloat, width: CGFloat) {
        guard !disabled, width > 0 else { return }
        let ratio = min(1, max(0, Double(x / width)))
        var next = range.lowerBound + ratio * (range.upperBound - range.lowerBound)
        if let step, step > 0 {
            next = (next / step).rounded() * step
            next = min(range.upperBound, max(range.lowerBound, next))
        }
        if abs(next - value) > 1e-6 {
            value = next
            onChange?(next)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let pill = Capsule()
            let h = (hovering || dragging) && !disabled ? trackHeight + 2 : trackHeight
            let fillW = fraction > 0.001 ? max(h, geo.size.width * fraction) : 0
            ZStack(alignment: .leading) {
                pill
                    .fill(Color.white.opacity(disabled ? 0.08 : (hovering ? 0.19 : 0.14)))
                if fillW > 0 {
                    LiquidFill()
                        .frame(width: fillW)
                        .opacity(disabled ? 0.35 : 1)
                        .shadow(color: amber.opacity(disabled ? 0 : 0.45), radius: 5, x: 1)
                }
            }
            .frame(height: h)
            .clipShape(pill)
            .overlay(
                pill.strokeBorder(.white.opacity(hovering && !disabled ? 0.28 : 0.14), lineWidth: 0.75)
            )
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        dragging = true
                        update(at: gesture.location.x, width: geo.size.width)
                    }
                    .onEnded { gesture in
                        update(at: gesture.location.x, width: geo.size.width)
                        dragging = false
                    }
            )
            .animation(.easeOut(duration: 0.12), value: hovering)
            .animation(.easeOut(duration: 0.12), value: dragging)
        }
        .frame(height: max(20, trackHeight + 10))
        .onHover { hovering = $0 }
        .allowsHitTesting(!disabled)
    }
}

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

/// Crossfades and subtly morphs between selected backdrop images without flashing black while loading.
private struct HeroBackdrop: View {
    let film: Film
    let remote: String?

    @State private var current: NSImage?
    @State private var previous: NSImage?
    @State private var loadedKey = ""
    @State private var morph: CGFloat = 1

    private var targetKey: String { "\(film.id)|\(remote ?? "")" }

    var body: some View {
        GeometryReader { rect in
            ZStack {
                ink
                if let previous {
                    Image(nsImage: previous)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: rect.size.width, height: rect.size.height)
                        .scaleEffect(1.0 - 0.015 * morph)
                        .opacity(Double(1.0 - morph))
                        .clipped()
                }
                if let current {
                    Image(nsImage: current)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: rect.size.width, height: rect.size.height)
                        .scaleEffect(1.0 + 0.03 * (1.0 - morph))
                        .blur(radius: 4.0 * (1.0 - morph))
                        .opacity(Double(morph))
                        .clipped()
                }
            }
            .frame(width: rect.size.width, height: rect.size.height)
            .clipped()
        }
        .allowsHitTesting(false)
        .task(id: targetKey) {
            let key = targetKey
            guard key != loadedKey else { return }
            var image: NSImage?
            if let remote, let request = ArtworkRequests.request(remote, wide: true) {
                if let cached = ArtworkRequests.session.configuration.urlCache?.cachedResponse(for: request) {
                    image = NSImage(data: cached.data)
                } else if let (data, response) = try? await ArtworkRequests.session.data(for: request),
                          (response as? HTTPURLResponse)?.statusCode == 200 {
                    image = NSImage(data: data)
                }
            }
            if image == nil, !Task.isCancelled {
                if let data = await Artwork.shared.still(film) {
                    image = NSImage(data: data)
                }
            }
            guard !Task.isCancelled, let next = image else { return }
            loadedKey = key
            if current == nil {
                current = next
                morph = 1
            } else {
                previous = current
                current = next
                morph = 0
                withAnimation(.easeOut(duration: 0.34)) {
                    morph = 1
                }
            }
        }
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
                        if progress > 0 && !selected {
                            GeometryReader { rect in
                                LiquidFill(leadingGlow: false)
                                    .frame(width: max(6, rect.size.width * progress / 100))
                            }.frame(height: 4).background(.white.opacity(0.22))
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

/// Compact 5-star (half-star = 1–10) rating popover with automatic Trakt sync (+ mark watched)
/// and one-click Letterboxd Diary & IMDb browser handoff.
private struct RatingPopover: View {
    @ObservedObject var library: Library
    let film: Film
    let match: Match?
    @Binding var isPresented: Bool

    @Environment(\.openURL) private var openURL
    @AppStorage("rateOpenLetterboxd") private var autoOpenLetterboxd = false
    @AppStorage("rateOpenIMDb") private var autoOpenIMDb = false
    @State private var hovered: Int?

    private var displayScore: Int { hovered ?? library.rating }
    private var isMovie: Bool { film.episode == nil }

    private func starFill(for index: Int, score: Int) -> CGFloat {
        let full = index * 2
        if score >= full { return 1.0 }
        if score == full - 1 { return 0.5 }
        return 0.0
    }

    private func openLetterboxdPage(_ match: Match) {
        if let url = URL(string: "https://letterboxd.com/tmdb/\(match.id)/") {
            openURL(url)
        }
    }

    private func openIMDbPage(_ match: Match) {
        if let cachedID = RatingLookup.cached(id: match.id, movie: isMovie)?.scores.imdbID,
           let url = URL(string: "https://www.imdb.com/title/\(cachedID)/") {
            openURL(url)
            return
        }
        let movie = isMovie
        let id = match.id
        let fallbackTitle = (match.title ?? match.name ?? film.title)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        Task {
            let scores = await RatingLookup.ratings(id: id, movie: movie)
            if let imdbID = scores.imdbID, let url = URL(string: "https://www.imdb.com/title/\(imdbID)/") {
                openURL(url)
            } else if let url = URL(string: "https://www.imdb.com/find/?q=\(fallbackTitle)") {
                openURL(url)
            }
        }
    }

    private func commit(_ value: Int) {
        library.rate(film, value)
        if let match {
            if autoOpenLetterboxd && isMovie { openLetterboxdPage(match) }
            if autoOpenIMDb { openIMDbPage(match) }
        }
        isPresented = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                if displayScore > 0 {
                    Text("\(displayScore)/10")
                        .font(.headline.monospacedDigit())
                    Text(String(format: "%.1f ★", Double(displayScore) / 2.0))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("Rate").font(.headline)
                }
                Spacer()
                if library.rating > 0 {
                    Button("Clear") {
                        library.rate(film, 0)
                        isPresented = false
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 4) {
                ForEach(1...5, id: \.self) { index in
                    let half = index * 2 - 1
                    let full = index * 2
                    let fill = starFill(for: index, score: displayScore)
                    let highlighted = hovered == half || hovered == full
                    ZStack {
                        Image(systemName: "star.fill")
                            .font(.system(size: 25))
                            .foregroundStyle(.white.opacity(0.14))
                        if fill > 0 {
                            GeometryReader { geo in
                                LiquidFill(leadingGlow: fill < 1.0)
                                    .frame(width: geo.size.width * fill, height: geo.size.height)
                            }
                            .mask(
                                Image(systemName: "star.fill")
                                    .font(.system(size: 25))
                            )
                            .shadow(color: amber.opacity(highlighted ? 0.72 : 0.48), radius: highlighted ? 6 : 3)
                        }
                        Image(systemName: "star")
                            .font(.system(size: 25, weight: .light))
                            .foregroundStyle(.white.opacity(fill > 0 ? 0.36 : 0.22))
                        HStack(spacing: 0) {
                            Button { commit(half) } label: { Color.clear.contentShape(Rectangle()) }
                                .buttonStyle(.plain)
                                .onHover { if $0 { hovered = half } else if hovered == half { hovered = nil } }
                                .accessibilityLabel("\(half) out of 10")
                            Button { commit(full) } label: { Color.clear.contentShape(Rectangle()) }
                                .buttonStyle(.plain)
                                .onHover { if $0 { hovered = full } else if hovered == full { hovered = nil } }
                                .accessibilityLabel("\(full) out of 10")
                        }
                    }
                    .frame(width: 34, height: 32)
                    .scaleEffect(highlighted ? 1.14 : 1.0)
                    .animation(.spring(response: 0.20, dampingFraction: 0.75), value: displayScore)
                }
            }
            .frame(maxWidth: .infinity)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: library.trakt.connected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(library.trakt.connected ? amber : .secondary)
                    Text("Trakt")
                    Spacer()
                    if library.trakt.connected {
                        Text(library.isWatched(film) ? "Auto" : "Auto · +Watched")
                            .font(.caption)
                            .foregroundStyle(amber)
                    } else {
                        Text("Not connected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let match {
                    if isMovie {
                        HStack(spacing: 6) {
                            Toggle("Letterboxd Diary", isOn: $autoOpenLetterboxd)
                                .toggleStyle(.checkbox)
                            Spacer()
                            Button { openLetterboxdPage(match) } label: {
                                Image(systemName: "arrow.up.right.square")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Open on Letterboxd to log in diary")
                        }
                    }

                    HStack(spacing: 6) {
                        Toggle("IMDb", isOn: $autoOpenIMDb)
                            .toggleStyle(.checkbox)
                        Spacer()
                        Button { openIMDbPage(match) } label: {
                            Image(systemName: "arrow.up.right.square")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Open on IMDb to rate")
                    }
                }
            }
            .font(.subheadline)
        }
        .padding(14)
        .frame(width: 236)
        .tint(.orange)
    }
}

/// Glass capsule Resume button partially filled with a subtle, thumb-free liquid amber gauge.
private struct ResumeProgressButton: View {
    let progress: Double
    let action: () -> Void
    @State private var hovering = false

    private var fraction: CGFloat {
        CGFloat(min(0.96, max(0.08, progress / 100.0)))
    }

    var body: some View {
        let pill = Capsule()
        Button(action: action) {
            Label("Resume", systemImage: "play.fill")
                .font(.headline)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                .padding(.horizontal, 18)
                .frame(minWidth: 118, minHeight: 36)
                .background {
                    GeometryReader { geo in
                        let fillWidth = max(14, geo.size.width * fraction)
                        ZStack(alignment: .leading) {
                            // Translucent tinted glass base for the unwatched portion
                            amber.opacity(hovering ? 0.22 : 0.14)

                            // Partial liquid-amber fill with soft glass sheen and luminous front meniscus
                            LiquidFill()
                                .frame(width: fillWidth)
                                .shadow(color: amber.opacity(0.55), radius: 6, x: 2)
                                .animation(.easeOut(duration: 0.32), value: fraction)
                        }
                    }
                    .clipShape(pill)
                    .glassEffect(.regular, in: pill)
                    .overlay(
                        pill.strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(hovering ? 0.45 : 0.30), .white.opacity(0.08)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                    )
                }
                .contentShape(pill)
                .scaleEffect(hovering ? 1.02 : 1.0)
                .animation(.easeOut(duration: 0.14), value: hovering)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.return, modifiers: [])
        .onHover { hovering = $0 }
        .help("Resume (\(Int(progress.rounded()))% watched)")
        .accessibilityValue("\(Int(progress.rounded())) percent watched")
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
                if resume {
                    ResumeProgressButton(progress: position) {
                        library.play(film)
                    }
                } else {
                    Button { library.play(film) } label: {
                        Label("Play", systemImage: "play.fill")
                            .frame(minWidth: 92, minHeight: 24)
                    }
                    .buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(.orange)
                    .keyboardShortcut(.return, modifiers: [])
                }
                if resume {
                    Button { library.play(film, restart: true) } label: { icon("arrow.counterclockwise") }
                        .help("Restart").accessibilityLabel("Restart")
                }
                Button { ratingOpen.toggle() } label: {
                    icon(library.rating > 0 ? "star.fill" : "star")
                }
                .accessibilityLabel("Rate").help("Rate")
                .popover(isPresented: $ratingOpen) {
                    RatingPopover(library: library, film: film, match: match, isPresented: $ratingOpen)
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
        .id(film.id)
        .transition(.opacity.combined(with: .offset(y: 6)))
        .animation(.easeOut(duration: 0.24), value: film.id)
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
                    HeroBackdrop(film: film, remote: library.info[film.id]?.backdrop_path)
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
    @AppStorage("hdrBrightness") var hdrBrightness = "auto"
    @AppStorage("matchRefreshRate") var matchRefreshRate = true
    @AppStorage("blackoutOtherScreens") var blackoutOtherScreens = true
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

    private var pictureTab: some View {
        Form {
            Section {
                Picker("HDR brightness", selection: $hdrBrightness) {
                    Text("Auto").tag("auto")
                    Text("Dark Room").tag("dim")
                    Text("Bright Room").tag("bright")
                }
                .pickerStyle(.segmented)
                Toggle("Match movie frame rate", isOn: $matchRefreshRate)
                Toggle("Black out other screens in full screen", isOn: $blackoutOtherScreens)
            } header: {
                Text("Cinema")
            } footer: {
                Text("Color accuracy, cinema scaling, HDR tone mapping, and smooth 24 fps motion are tuned automatically for your projector or Mac display.")
            }

            Section("Widescreen & Ambient") {
                Toggle("Remove constant black bars", isOn: Binding(
                    get: { !keepBlackBars }, set: { keepBlackBars = !$0 }
                ))
                Toggle("Ambient glow", isOn: Binding(
                    get: { !disableAmbient }, set: { disableAmbient = !$0 }
                ))
                if !disableAmbient {
                    HStack(spacing: 12) {
                        Text("Brightness")
                        LiquidSlider(value: $ambientBrightness, range: 0.15...1.50)
                        Text("\(Int((ambientBrightness * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                    HStack(spacing: 12) {
                        Text("Spread")
                        LiquidSlider(value: $ambientSpread, range: 0.25...1.60)
                        Text("\(Int((ambientSpread * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var audioSubtitlesTab: some View {
        Form {
            Section {
                Picker("Sound output", selection: $pcm) {
                    Text("HDMI Receiver / Projector").tag(false)
                    Text("Mac Speakers").tag(true)
                }
                .pickerStyle(.segmented)
                if !pcm {
                    TextField("HDMI device name", text: $hdmiName)
                }
                TextField("Preferred language", text: $audioLanguage)
            } header: {
                Text("Audio")
            } footer: {
                Text(pcm
                    ? "Plays full-range cinema sound through your Mac or headphones."
                    : "Sends lossless Dolby Atmos and surround sound directly to your sound system.")
            }

            Section {
                TextField("Preferred language", text: $language)
                HStack(spacing: 12) {
                    Text("Size")
                    LiquidSlider(
                        value: Binding(
                            get: { Double(size) },
                            set: { size = Int($0.rounded()) }
                        ),
                        range: 22...64,
                        step: 1
                    )
                    Text("\(size) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .trailing)
                }
                HStack(spacing: 12) {
                    Text("Height above picture")
                    LiquidSlider(
                        value: Binding(
                            get: { Double(subHeight) },
                            set: { subHeight = Int($0.rounded()) }
                        ),
                        range: 0...140,
                        step: 2
                    )
                    Text("\(subHeight) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .trailing)
                }
                Toggle("Auto-sync to dialogue", isOn: Binding(
                    get: { !disableAutoSyncSubs }, set: { disableAutoSyncSubs = !$0 }
                ))
                Toggle("Start with subtitles off", isOn: $hide)
            } header: {
                Text("Subtitles")
            } footer: {
                Text("Height sits above the bottom edge of the visible movie frame and can also be adjusted live while watching.")
            }
        }
        .formStyle(.grouped)
    }

    private var accountsTab: some View {
        Form {
            Section {
                SecureField("TMDB read token", text: $token)
                    .onSubmit { _ = save() }
                HStack {
                    SecureField("OMDb API key", text: $omdb)
                        .onSubmit { _ = save() }
                    Button("Test") {
                        let key = omdb.trimmingCharacters(in: .whitespacesAndNewlines)
                        omdbTesting = true
                        omdbStatus = "Testing…"
                        Task {
                            omdbStatus = await RatingLookup.testOMDb(key: key)
                            omdbTesting = false
                        }
                    }
                    .disabled(omdbTesting || omdb.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !omdbStatus.isEmpty {
                    HStack(spacing: 6) {
                        if omdbTesting { DefuseLoader(size: 16) }
                        Text(omdbStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 16) {
                    Link("Get TMDB token", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
                    Link("Get free OMDb key", destination: URL(string: "https://www.omdbapi.com/apikey.aspx")!)
                }
                .font(.caption)
            } header: {
                Text("Artwork & Ratings")
            } footer: {
                Text("TMDB provides posters, title logos, and metadata. OMDb adds Rotten Tomatoes and Metacritic scores.")
            }

            Section {
                TextField("Client ID", text: $client)
                    .disabled(trakt.connecting)
                HStack {
                    if trakt.connected {
                        Button("Disconnect Trakt") {
                            do { try Vault.save("oauth", ""); trakt.connected = false; trakt.status = "" }
                            catch { self.error = error.localizedDescription }
                        }
                    } else {
                        Button("Connect Trakt") {
                            client = client.trimmingCharacters(in: .whitespacesAndNewlines)
                            if save() { Task { await trakt.connect(authentication) } }
                        }
                        .disabled(trakt.connecting || client.isEmpty)
                    }
                    Spacer()
                    Link("Register app", destination: URL(string: "https://trakt.tv/oauth/applications")!)
                        .font(.caption)
                }
                if !trakt.status.isEmpty {
                    Text(trakt.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } header: {
                Text("Trakt")
            } footer: {
                Text("Redirect URI: " + Trakt.redirectURI).textSelection(.enabled)
            }

            Section {
                HStack {
                    Button("Restore from previous build…") {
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
                    Spacer()
                    Button("Save Keys") { _ = save() }
                        .buttonStyle(.borderedProminent)
                }
                if !error.isEmpty {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var libraryTab: some View {
        Form {
            Section("Watched Folders") {
                if library.roots.isEmpty {
                    Text("No folders added yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(library.roots, id: \.self) { root in
                        HStack {
                            Image(systemName: "folder.fill").foregroundStyle(.orange)
                            Text(root).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button(role: .destructive) { library.remove(root) } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove folder")
                        }
                    }
                }
                HStack {
                    Button("Add Folder…", action: library.browse)
                    Button("Rescan Now") { library.scan() }
                }
            }

            Section("Playback Shortcuts") {
                LabeledContent("Play / Pause", value: "Space")
                LabeledContent("Seek ±10 s", value: "← / →")
                LabeledContent("Full Screen", value: "F")
                LabeledContent("Ambient Glow", value: "B")
                LabeledContent("Cycle Audio / Subtitles", value: "A / S")
                LabeledContent("Toggle Subtitles", value: "V")
                LabeledContent("Subtitle Delay ±0.1 s", value: "Z / X")
                LabeledContent("Close Player", value: "Esc / Q")
            }
            .font(.subheadline)
        }
        .formStyle(.grouped)
    }

    var body: some View {
        TabView {
            Tab("Picture", systemImage: "sparkles.tv") { pictureTab }
            Tab("Audio & Subs", systemImage: "waveform") { audioSubtitlesTab }
            Tab("Accounts", systemImage: "person.crop.circle") { accountsTab }
            Tab("Library", systemImage: "folder") { libraryTab }
        }
        .frame(width: 520, height: 470)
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