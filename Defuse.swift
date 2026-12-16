import AuthenticationServices
import CoreSpotlight
import SwiftUI
import UniformTypeIdentifiers

let amber = Color.orange
let ink = Color(red: 0.045, green: 0.054, blue: 0.075)

/// Self-contained glass search field for the library toolbar.
private struct DefuseSearchField: View {
    @Binding var query: String
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            TextField("Search", text: $query)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .focused($isFocused)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: Capsule())
    }
}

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
            .overlay(
                LinearGradient(
                    colors: [.white.opacity(0.32), .clear, .black.opacity(0.14)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            if leadingGlow {
                Rectangle()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: 2)
                    .blur(radius: 1.5)
            }
        }
    }
}

/// Native-sized macOS 26/27 Liquid Glass capsule thumb that stays crisp white at rest
/// and morphs into a refracting clear glass droplet while dragging.
struct AppleSliderThumb: View {
    var dragging: Bool
    var hovering: Bool = false
    var compact: Bool = false
    var disabled: Bool = false

    var body: some View {
        let pill = Capsule()
        let baseW: CGFloat = compact ? 28 : 34
        let baseH: CGFloat = compact ? 16 : 20
        let width: CGFloat = dragging ? baseW + 4 : baseW
        let height: CGFloat = dragging ? baseH + 2 : baseH

        Group {
            if dragging && !disabled {
                pill
                    .fill(Color.white.opacity(0.14))
                    .glassEffect(.clear, in: pill)
                    .overlay(
                        pill.strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.85), .white.opacity(0.28)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.9
                        )
                    )
                    .shadow(color: .black.opacity(0.32), radius: 5, y: 2)
            } else {
                pill
                    .fill(Color.white.opacity(disabled ? 0.45 : 0.98))
                    .overlay(pill.strokeBorder(.black.opacity(0.16), lineWidth: 0.5))
                    .shadow(color: .black.opacity(hovering ? 0.50 : 0.38), radius: hovering ? 4 : 3, y: 1.2)
            }
        }
        .frame(width: width, height: height)
        .animation(.smooth(duration: 0.16), value: dragging)
    }
}

/// Molten-amber liquid slider paired with Apple's native-sized Liquid Glass capsule thumb
/// and optional hidden snap stops (no dotted tick marks).
struct LiquidSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var stops: [Double] = []
    var trackHeight: CGFloat = 6
    var disabled: Bool = false
    var onChange: ((Double) -> Void)? = nil

    @State private var hovering = false
    @State private var dragging = false

    private var compact: Bool { trackHeight <= 5 }
    private var thumbWidth: CGFloat { compact ? 28 : 34 }

    private var fraction: CGFloat {
        let span = max(0.0001, range.upperBound - range.lowerBound)
        return CGFloat(min(1, max(0, (value - range.lowerBound) / span)))
    }

    private func update(at x: CGFloat, width: CGFloat) {
        guard !disabled, width > 0 else { return }
        let usable = max(1, width - thumbWidth)
        let ratio = min(1, max(0, Double((x - thumbWidth / 2) / usable)))
        var next = range.lowerBound + ratio * (range.upperBound - range.lowerBound)
        if !stops.isEmpty {
            let snapRadius = (range.upperBound - range.lowerBound) * 0.03
            if let closest = stops.min(by: { abs($0 - next) < abs($1 - next) }),
               abs(closest - next) <= snapRadius {
                next = closest
            }
        }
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
            let active = (hovering || dragging) && !disabled
            let usable = max(1, geo.size.width - thumbWidth)
            let thumbX = thumbWidth / 2 + usable * fraction
            let fillW = max(trackHeight, thumbX)

            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    pill
                        .fill(Color.white.opacity(disabled ? 0.08 : (hovering ? 0.22 : 0.16)))
                    if fillW > 0 {
                        LiquidFill()
                            .frame(width: fillW)
                            .opacity(disabled ? 0.35 : 1)
                            .shadow(color: amber.opacity(disabled ? 0 : 0.50), radius: 5, x: 1)
                    }
                }
                .frame(height: active ? trackHeight + 1.5 : trackHeight)
                .clipShape(pill)
                .overlay(
                    pill.strokeBorder(.white.opacity(active ? 0.28 : 0.14), lineWidth: 0.75)
                )

                AppleSliderThumb(dragging: dragging, hovering: hovering, compact: compact, disabled: disabled)
                    .position(x: thumbX, y: geo.size.height / 2)
            }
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
            .animation(.easeOut(duration: 0.12), value: active)
        }
        .frame(height: compact ? 22 : 24)
        .onHover { hovering = $0 }
        .allowsHitTesting(!disabled)
    }
}

/// Rounded hollow play-triangle matching Defuse's tube logo geometry.
struct PlayTriangleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let inset = min(rect.width, rect.height) * 0.14
        let r = rect.insetBy(dx: inset, dy: inset)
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

/// Animated rising liquid surface used to fill the Defuse logo on app launch.
private struct LiquidWaveShape: Shape {
    var progress: CGFloat
    var phase: CGFloat
    var amplitude: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(progress, phase) }
        set {
            progress = newValue.first
            phase = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let clamped = max(0, min(1.06, progress))
        let baseY = rect.height * (1.0 - clamped)
        let waveAmp = amplitude * (1.0 - min(1.0, max(0.0, (clamped - 0.85) / 0.20)))
        var path = Path()
        path.move(to: CGPoint(x: 0, y: rect.height))
        path.addLine(to: CGPoint(x: 0, y: baseY))
        let steps = 40
        for i in 0...steps {
            let x = rect.width * CGFloat(i) / CGFloat(steps)
            let norm = x / max(1, rect.width)
            let y = baseY
                + sin(norm * .pi * 2.4 + phase) * waveAmp
                + cos(norm * .pi * 4.2 - phase * 1.35) * (waveAmp * 0.42)
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: rect.width, y: rect.height))
        path.closeSubpath()
        return path
    }
}

/// Cinematic launch screen: zooms into the glass Defuse logo while molten amber liquid fills it,
/// then fades the background away to reveal the loaded library smoothly (preventing any empty-state flash).
private struct LaunchSplashView: View {
    let isReady: Bool
    let onFinished: () -> Void

    @State private var startDate = Date()
    @State private var revealStarted = false
    @State private var bgOpacity: Double = 1.0
    @State private var logoScale: CGFloat = 0.84
    @State private var logoOpacity: Double = 1.0

    private func triggerRevealIfReady(elapsed: TimeInterval) {
        guard !revealStarted, isReady, elapsed >= 0.78 else { return }
        revealStarted = true
        withAnimation(.easeInOut(duration: 0.44)) {
            bgOpacity = 0.0
        }
        withAnimation(.easeIn(duration: 0.40)) {
            logoScale = 1.28
            logoOpacity = 0.0
        }
        Task {
            try? await Task.sleep(for: .milliseconds(460))
            onFinished()
        }
    }

    var body: some View {
        TimelineView(.animation) { timeline in
            let elapsed = max(0, timeline.date.timeIntervalSince(startDate))
            let rawFill = min(1.0, elapsed / 0.72)
            let easedFill = 1.0 - pow(1.0 - rawFill, 2.3)
            let fillLevel = CGFloat(easedFill * 1.05)
            let phase = CGFloat(elapsed * 6.4)
            let activeScale: CGFloat = revealStarted ? logoScale : (0.84 + 0.18 * CGFloat(easedFill))

            ZStack {
                ZStack {
                    ink
                    RadialGradient(
                        colors: [
                            Color(red: 1.0, green: 0.48, blue: 0.04).opacity(0.18 * Double(easedFill)),
                            Color.clear
                        ],
                        center: .center,
                        startRadius: 10,
                        endRadius: 320
                    )
                }
                .ignoresSafeArea()
                .opacity(bgOpacity)

                ZStack {
                    // Subtle glass play-triangle body
                    PlayTriangleShape()
                        .fill(Color.white.opacity(0.05))
                        .overlay(
                            PlayTriangleShape()
                                .stroke(
                                    LinearGradient(
                                        colors: [.white.opacity(0.32), .white.opacity(0.08), .white.opacity(0.22)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    style: StrokeStyle(lineWidth: 10, lineCap: .round, lineJoin: .round)
                                )
                        )

                    // Rising glowing molten-amber liquid masked cleanly inside the play logo
                    ZStack {
                        LinearGradient(
                            colors: [
                                Color(red: 0.90, green: 0.28, blue: 0.01),
                                Color(red: 1.00, green: 0.48, blue: 0.04),
                                Color(red: 1.00, green: 0.74, blue: 0.24)
                            ],
                            startPoint: .bottom,
                            endPoint: .top
                        )
                        .mask(
                            LiquidWaveShape(progress: fillLevel, phase: phase, amplitude: 7.5)
                        )

                        // Soft secondary wave crest for depth
                        Color.white.opacity(0.22)
                            .mask(
                                LiquidWaveShape(progress: max(0, fillLevel - 0.03), phase: -phase * 0.85 + 1.4, amplitude: 5.5)
                            )
                    }
                    .mask(PlayTriangleShape())
                    .shadow(color: amber.opacity(0.65 * Double(easedFill)), radius: 22)

                    // Specular top-left glass reflection along the tube rim
                    PlayTriangleShape()
                        .stroke(
                            LinearGradient(
                                colors: [.white.opacity(0.68), .clear, .white.opacity(0.20)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
                        )
                        .offset(x: -1.5, y: -1.5)
                        .blendMode(.screen)
                }
                .frame(width: 132, height: 132)
                .scaleEffect(activeScale)
                .opacity(logoOpacity)
                .shadow(color: .black.opacity(0.55), radius: 24, y: 8)
            }
            .onChange(of: timeline.date) { _, _ in
                triggerRevealIfReady(elapsed: elapsed)
            }
        }
        .allowsHitTesting(!revealStarted)
        .onChange(of: isReady) { _, ready in
            if ready {
                triggerRevealIfReady(elapsed: Date().timeIntervalSince(startDate))
            }
        }
        .accessibilityHidden(true)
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

                PlayTriangleShape()
                    .stroke(Color.black.opacity(0.32),
                            style: StrokeStyle(lineWidth: fluidWidth * 1.06, lineCap: .round, lineJoin: .round))

                fluidSegment(from: trailStart, length: trailLen, lineWidth: fluidWidth * 0.9, gradient: fluidGradient)
                    .opacity(0.42)
                    .blur(radius: max(0.8, size * 0.035))

                fluidSegment(from: head, length: primaryLen, lineWidth: fluidWidth, gradient: fluidGradient)
                    .shadow(color: Color.orange.opacity(0.75), radius: max(2, size * 0.12))

                fluidSegment(from: head + primaryLen - 0.09, length: 0.085, lineWidth: fluidWidth * 0.55,
                             gradient: AngularGradient(colors: [.white.opacity(0.85), Color(red: 1.0, green: 0.85, blue: 0.4)], center: .center))
                    .blur(radius: max(0.4, size * 0.015))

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
            .drawingGroup()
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
            }.frame(width: rect.size.width, height: rect.size.height).clipped()
        }.allowsHitTesting(false)
        .task(id: film.id + (remote == nil || failedImage == remote ? ".local" : ".remote")) {
            frame = nil
            guard remote == nil || failedImage == remote else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            if let data = await Artwork.shared.still(film), !Task.isCancelled { frame = NSImage(data: data) }
        }
    }
}

struct LibraryTile: View {
    let film: Film
    let hit: Match?
    let selected: Bool
    let progress: Double
    var badgeText: String? = nil
    let select: () -> Void

    var body: some View {
        let rounded = RoundedRectangle(cornerRadius: 12)
        return Button(action: select) {
            VStack(alignment: .leading, spacing: 10) {
                Art(film: film, remote: hit?.poster_path)
                    .aspectRatio(hit?.poster_path == nil ? 1.65 : 2.0 / 3, contentMode: .fit)
                    .overlay(alignment: .topTrailing) {
                        if let badgeText, !badgeText.isEmpty {
                            Text(badgeText)
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.68), in: Capsule())
                                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                                .padding(8)
                        }
                    }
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
                if let badgeText, !badgeText.isEmpty {
                    Text(badgeText).font(.caption).foregroundStyle(.secondary)
                } else if film.episode != nil {
                    Text(film.label).font(.caption).foregroundStyle(.secondary)
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Groups episodes of the same TV show into a single poster card on the Home screen.
private struct LibraryGroup: Identifiable, Equatable {
    let id: String
    let isShow: Bool
    let episodes: [Film]
    let active: Film

    var badgeText: String? {
        if active.isBluRayDisc { return "Blu-ray" }
        guard isShow else { return nil }
        let seasons = Set(episodes.compactMap(\.season)).count
        if seasons > 1 { return "\(seasons) Seasons" }
        return "\(episodes.count) \(episodes.count == 1 ? "Episode" : "Episodes")"
    }
}

/// Blu-ray BDMV Disc Title Picker (Main Feature, Alternate Cuts, and Bonus Extras parsed from .mpls playlists).
private struct BluRayDrawer: View {
    @ObservedObject var library: Library
    let film: Film
    let discTitle: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(discTitle).font(.title2.bold())
                    Text("\(film.bluRayTitles.count) Blu-ray playlists detected")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(film.bluRayTitles) { item in
                        Button {
                            dismiss()
                            library.play(film, restart: !item.isMainFeature, bluRayTitle: item)
                        } label: {
                            HStack(spacing: 14) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.white.opacity(item.isMainFeature ? 0.14 : 0.06))
                                        .frame(width: 58, height: 38)
                                    Image(systemName: item.isMainFeature ? "opticaldisc.fill" : "film")
                                        .font(.headline)
                                        .foregroundStyle(item.isMainFeature ? amber : .white.opacity(0.8))
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                    let segs = item.streamPaths.count
                                    let chs = item.chapters.count
                                    Text("Playlist #\(item.id) · \(segs) \(segs == 1 ? "segment" : "segments")\(chs > 0 ? " · \(chs) chapters" : "")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "play.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(item.isMainFeature ? amber : .white.opacity(0.75))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(Color.white.opacity(item.isMainFeature ? 0.10 : 0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .strokeBorder(item.isMainFeature ? amber.opacity(0.55) : .white.opacity(0.08), lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 520, height: 420)
        .preferredColorScheme(.dark)
        .tint(.orange)
    }
}

/// Infuse/Plex-style Season & Episode picker drawer for grouped TV shows.
private struct EpisodeDrawer: View {
    @ObservedObject var library: Library
    let showTitle: String
    let episodes: [Film]
    @Environment(\.dismiss) private var dismiss
    @State private var selectedSeason: Int
    @State private var pendingDelete: [Film] = []
    @State private var deletePromptOpen = false

    private var seasons: [Int] {
        Array(Set(episodes.compactMap(\.season))).sorted()
    }

    private var seasonEpisodes: [Film] {
        episodes
            .filter { ($0.season ?? 1) == selectedSeason }
            .sorted { ($0.episode ?? 0) < ($1.episode ?? 0) }
    }

    init(library: Library, showTitle: String, episodes: [Film]) {
        self.library = library
        self.showTitle = showTitle
        self.episodes = episodes
        let initial = library.selected?.season ?? episodes.compactMap(\.season).min() ?? 1
        _selectedSeason = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(showTitle).font(.title2.bold())
                    Text("\(episodes.count) episodes across \(max(1, seasons.count)) \(seasons.count == 1 ? "season" : "seasons")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if episodes.contains(where: { !$0.isRemote }) {
                    Menu {
                        Button(role: .destructive) {
                            pendingDelete = episodes
                            deletePromptOpen = true
                        } label: {
                            Label("Move Entire Show to Trash…", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Show options")
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            if seasons.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(seasons, id: \.self) { season in
                            let active = selectedSeason == season
                            Button("Season \(season)") { selectedSeason = season }
                                .buttonStyle(.bordered)
                                .tint(active ? .orange : .secondary)
                        }
                    }
                }
            }

            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(seasonEpisodes) { ep in
                        let prog = library.progress[ep.id] ?? 0
                        let watched = library.isWatched(ep)
                        let isCurrent = library.selected == ep
                        Button {
                            dismiss()
                            library.play(ep)
                        } label: {
                            HStack(spacing: 14) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.white.opacity(isCurrent ? 0.14 : 0.06))
                                        .frame(width: 54, height: 38)
                                    Text("E\(ep.episode ?? 0)")
                                        .font(.headline.monospacedDigit())
                                        .foregroundStyle(isCurrent ? amber : .white)
                                }
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text("\(ep.label) · \(ep.url.deletingPathExtension().lastPathComponent)")
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                            .foregroundStyle(.white)
                                        Spacer()
                                        if watched {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(amber)
                                        } else if prog > 0 {
                                            Text("\(Int(prog.rounded()))%")
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if prog > 0 && prog < 95 {
                                        GeometryReader { geo in
                                            ZStack(alignment: .leading) {
                                                Capsule().fill(Color.white.opacity(0.14))
                                                LiquidFill(leadingGlow: false)
                                                    .frame(width: max(8, geo.size.width * prog / 100))
                                                    .clipShape(Capsule())
                                            }
                                        }
                                        .frame(height: 4)
                                    }
                                }
                                Image(systemName: "play.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(isCurrent ? amber : .white.opacity(0.75))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(Color.white.opacity(isCurrent ? 0.10 : 0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .strokeBorder(isCurrent ? amber.opacity(0.6) : .white.opacity(0.08), lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                library.toggleWatched(for: ep)
                            } label: {
                                Label(watched ? "Mark as Unwatched" : "Mark as Watched",
                                      systemImage: watched ? "eye.slash" : "checkmark.circle")
                            }
                            if !ep.isRemote {
                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([ep.url])
                                } label: {
                                    Label("Reveal in Finder", systemImage: "folder")
                                }
                            }
                            if (library.progress[ep.id] ?? 0) > 0 {
                                Button {
                                    library.resetProgress(for: ep)
                                } label: {
                                    Label("Reset Watch Progress", systemImage: "arrow.counterclockwise")
                                }
                            }
                            Divider()
                            Button(role: .destructive) {
                                pendingDelete = [ep]
                                deletePromptOpen = true
                            } label: {
                                Label(ep.isRemote ? "Remove from Library" : "Move Episode to Trash…", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 560, height: 460)
        .preferredColorScheme(.dark)
        .tint(.orange)
        .confirmationDialog(
            pendingDelete.count > 1
                ? "Move all \(pendingDelete.count) episodes of \"\(showTitle)\" to Trash?"
                : "Move \(pendingDelete.first?.label ?? "this episode") to Trash?",
            isPresented: $deletePromptOpen,
            titleVisibility: .visible
        ) {
            Button(pendingDelete.count > 1 ? "Move Show to Trash" : "Move to Trash", role: .destructive) {
                let deletingAll = pendingDelete.count >= episodes.count
                library.deleteFilms(pendingDelete)
                pendingDelete = []
                if deletingAll { dismiss() }
            }
            Button("Cancel", role: .cancel) { pendingDelete = [] }
        } message: {
            Text("The file will be moved to your Mac's Trash and all cached posters, progress, and settings for it will be removed.")
        }
    }
}

/// Glass capsule Resume button partially filled with a subtle, thumb-free liquid amber gauge.
private struct ResumeProgressButton: View {
    var title: String = "Resume"
    let progress: Double
    let action: () -> Void
    @State private var hovering = false

    private var fraction: CGFloat {
        CGFloat(min(0.96, max(0.08, progress / 100.0)))
    }

    var body: some View {
        let pill = Capsule()
        Button(action: action) {
            Label(title, systemImage: "play.fill")
                .font(.headline)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                .padding(.horizontal, 18)
                .frame(minWidth: 118, minHeight: 36)
                .background {
                    GeometryReader { geo in
                        let fillWidth = max(14, geo.size.width * fraction)
                        ZStack(alignment: .leading) {
                            amber.opacity(hovering ? 0.22 : 0.14)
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

/// Compact 5-star half-star rating popover with liquid-amber fills, automatic Trakt rating + watched sync,
/// and optional one-click Letterboxd Diary & IMDb page opening.
private struct RatingPopover: View {
    @ObservedObject var library: Library
    let film: Film
    let match: Match?
    @Binding var isPresented: Bool

    @AppStorage("rateOpenLetterboxd") private var openLetterboxd = false
    @AppStorage("rateOpenIMDb") private var openIMDb = false
    @State private var hoverRating: Int?

    private var displayedRating: Int { hoverRating ?? library.rating }

    private var letterboxdURL: URL? {
        if let id = match?.id, film.episode == nil {
            return URL(string: "https://letterboxd.com/tmdb/\(id)/")
        }
        let q = (match?.title ?? match?.name ?? film.title)
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? film.title
        return URL(string: "https://letterboxd.com/search/\(q)/")
    }

    @MainActor
    private var imdbURL: URL? {
        if let match, let id = RatingLookup.cached(id: match.id, movie: film.episode == nil)?.scores.imdbID, !id.isEmpty {
            return URL(string: "https://www.imdb.com/title/\(id)/")
        }
        let q = (match?.title ?? match?.name ?? film.title)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? film.title
        return URL(string: "https://www.imdb.com/find/?q=\(q)")
    }

    private func starFillFraction(for starIndex: Int) -> CGFloat {
        let low = (starIndex - 1) * 2
        let delta = displayedRating - low
        if delta >= 2 { return 1.0 }
        if delta == 1 { return 0.5 }
        return 0.0
    }

    private func commit(_ value: Int) {
        library.rate(film, value)
        if value > 0 {
            if openLetterboxd, let url = letterboxdURL { NSWorkspace.shared.open(url) }
            if openIMDb, let url = imdbURL { NSWorkspace.shared.open(url) }
        }
        isPresented = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Rate").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if displayedRating > 0 {
                    Text(String(format: "%.1f ★  (%d/10)", Double(displayedRating) / 2.0, displayedRating))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(amber)
                }
                if library.rating > 0 {
                    Button("Clear") { commit(0) }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                ForEach(1...5, id: \.self) { star in
                    let fill = starFillFraction(for: star)
                    let halfVal = star * 2 - 1
                    let fullVal = star * 2
                    ZStack {
                        Image(systemName: "star.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(.white.opacity(0.18))
                        if fill > 0 {
                            GeometryReader { geo in
                                LiquidFill(leadingGlow: false)
                                    .frame(width: geo.size.width * fill)
                            }
                            .mask(
                                Image(systemName: "star.fill")
                                    .font(.system(size: 26))
                            )
                            .shadow(color: amber.opacity(0.45), radius: 4)
                        }
                    }
                    .frame(width: 30, height: 30)
                    .overlay {
                        HStack(spacing: 0) {
                            Color.clear
                                .contentShape(Rectangle())
                                .onHover { if $0 { hoverRating = halfVal } }
                                .onTapGesture { commit(halfVal) }
                            Color.clear
                                .contentShape(Rectangle())
                                .onHover { if $0 { hoverRating = fullVal } }
                                .onTapGesture { commit(fullVal) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .onHover { if !$0 { hoverRating = nil } }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Also open when rating").font(.caption2).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Toggle("Letterboxd", isOn: $openLetterboxd)
                        .toggleStyle(.checkbox)
                    Spacer()
                    if let url = letterboxdURL {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right.square").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Open on Letterboxd")
                    }
                }
                HStack(spacing: 8) {
                    Toggle("IMDb", isOn: $openIMDb)
                        .toggleStyle(.checkbox)
                    Spacer()
                    if let url = imdbURL {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right.square").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Open on IMDb")
                    }
                }
            }
            .font(.caption)
        }
        .padding(14)
        .frame(width: 236)
        .tint(.orange)
    }
}

struct Home: View {
    @ObservedObject var library: Library
    @State private var ratingOpen = false
    @State private var episodesOpen = false
    @State private var bluRayOpen = false
    @State private var castOpen = false
    @State private var pendingDelete: [Film] = []
    @State private var pendingDeleteTitle = ""
    @State private var deletePromptOpen = false
    @State private var filter = "Library"
    @State private var sortBy = "title"
    @State private var search = ""
    @State private var durations = [String: Double]()
    private var generation: Int { library.generation }

    /// Smart library search: matches titles, cast, directors, genres, years, and natural phrases.
    private func matchesSearch(_ film: Film, query rawQuery: String) -> Bool {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        let match = library.info[film.id]
        let title = (match?.title ?? match?.name ?? film.title).lowercased()
        if title.contains(q) || film.title.lowercased().contains(q) { return true }
        if let dir = match?.director?.lowercased(), dir.contains(q) { return true }
        if let cast = match?.cast, cast.contains(where: { $0.lowercased().contains(q) }) { return true }

        let genres = (match?.genreNames ?? []).map { $0.lowercased() }
        let people = ([match?.director].compactMap { $0 } + (match?.cast ?? [])).map { $0.lowercased() }
        let year = String((match?.release_date ?? match?.first_air_date ?? film.year).prefix(4))
        let durSec = durations[film.id] ?? defaults.double(forKey: "duration." + film.key)
        let watched = library.isWatched(film)
        let prog = library.progress[film.id] ?? 0

        let tokens = q.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var matchedSmart = false
        for token in tokens {
            if token == "unwatched" || token == "new" {
                if watched { return false }
                matchedSmart = true
            } else if token == "watched" || token == "finished" {
                if !watched { return false }
                matchedSmart = true
            } else if token == "short" {
                if durSec <= 0 || durSec > 6300 { return false }
                matchedSmart = true
            } else if token == "long" {
                if durSec < 8100 { return false }
                matchedSmart = true
            } else if token == "4k" || token == "uhd" {
                if !film.url.lastPathComponent.lowercased().contains("2160") &&
                   !film.url.lastPathComponent.lowercased().contains("4k") { return false }
                matchedSmart = true
            } else if token == "bluray" || token == "blu-ray" || token == "bdmv" {
                if !film.isBluRayDisc { return false }
                matchedSmart = true
            } else if token == "top" || token == "best" || token == "rated" {
                if (match?.vote_average ?? 0) < 7.5 { return false }
                matchedSmart = true
            } else if token == "continue" || token == "resume" {
                if prog <= 0 || prog >= 95 { return false }
                matchedSmart = true
            } else if token.count == 4, Int(token) != nil {
                if year != token { return false }
                matchedSmart = true
            } else if genres.contains(where: { $0.contains(token) }) || people.contains(where: { $0.contains(token) }) {
                matchedSmart = true
            } else if title.contains(token) || (match?.overview?.lowercased().contains(token) == true) {
                matchedSmart = true
            } else {
                return false
            }
        }
        return matchedSmart
    }

    var visible: [Film] {
        library.films.filter { f in
            let progress = library.progress[f.id] ?? 0
            let include = filter == "Library" || (filter == "Movies" && f.episode == nil) ||
                (filter == "TV" && f.episode != nil) || (filter == "Continue" && progress > 0 && progress < 95)
            return include && matchesSearch(f, query: search)
        }
    }

    /// Groups episodes of the same TV show into one poster card while keeping movies individual.
    private var groupedVisible: [LibraryGroup] {
        var result = [LibraryGroup]()
        var showBuckets = [String: [Film]]()
        var showOrder = [String]()

        for film in visible {
            if film.episode != nil {
                let key = film.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if showBuckets[key] == nil { showOrder.append(key) }
                showBuckets[key, default: []].append(film)
            } else {
                result.append(LibraryGroup(id: film.id, isShow: false, episodes: [film], active: film))
            }
        }

        for key in showOrder {
            guard let eps = showBuckets[key], !eps.isEmpty else { continue }
            let sorted = eps.sorted {
                if ($0.season ?? 0) != ($1.season ?? 0) { return ($0.season ?? 0) < ($1.season ?? 0) }
                return ($0.episode ?? 0) < ($1.episode ?? 0)
            }
            let active: Film
            if let sel = library.selected, sorted.contains(sel) {
                active = sel
            } else if let inProgress = sorted.first(where: { let p = library.progress[$0.id] ?? 0; return p > 0 && p < 95 }) {
                active = inProgress
            } else if let unwatched = sorted.first(where: { !library.isWatched($0) }) {
                active = unwatched
            } else {
                active = sorted[0]
            }
            result.append(LibraryGroup(id: "show::\(key)", isShow: true, episodes: sorted, active: active))
        }

        return result.sorted { a, b in
            if filter == "Continue" {
                let la = a.episodes.map { library.lastWatchedDate(for: $0) }.max() ?? 0
                let lb = b.episodes.map { library.lastWatchedDate(for: $0) }.max() ?? 0
                if abs(la - lb) > 0.5 { return la > lb }
            }
            switch sortBy {
            case "recent":
                if a.active.addedDate != b.active.addedDate { return a.active.addedDate > b.active.addedDate }
            case "rating":
                let ra = library.info[a.active.id]?.vote_average ?? 0
                let rb = library.info[b.active.id]?.vote_average ?? 0
                if abs(ra - rb) > 0.01 { return ra > rb }
            case "year":
                let ya = Int((library.info[a.active.id]?.release_date ?? library.info[a.active.id]?.first_air_date ?? a.active.year).prefix(4)) ?? 0
                let yb = Int((library.info[b.active.id]?.release_date ?? library.info[b.active.id]?.first_air_date ?? b.active.year).prefix(4)) ?? 0
                if ya != yb { return ya > yb }
            case "duration":
                let da = durations[a.active.id] ?? defaults.double(forKey: "duration." + a.active.key)
                let db = durations[b.active.id] ?? defaults.double(forKey: "duration." + b.active.key)
                let sa = da > 0 ? da : Double.greatestFiniteMagnitude
                let sb = db > 0 ? db : Double.greatestFiniteMagnitude
                if abs(sa - sb) > 1 { return sa < sb }
            default:
                break
            }
            return a.active.title.localizedStandardCompare(b.active.title) == .orderedAscending
        }
    }

    private func showEpisodes(for film: Film) -> [Film] {
        guard film.episode != nil else { return [] }
        let key = film.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return library.films
            .filter { $0.episode != nil && $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key }
            .sorted {
                if ($0.season ?? 0) != ($1.season ?? 0) { return ($0.season ?? 0) < ($1.season ?? 0) }
                return ($0.episode ?? 0) < ($1.episode ?? 0)
            }
    }

    private func stepSelection(by delta: Int) {
        let groups = groupedVisible
        guard !groups.isEmpty else { return }
        let currentIndex = groups.firstIndex { group in
            group.active == library.selected || (library.selected != nil && group.episodes.contains(library.selected!))
        } ?? 0
        let nextIndex = min(groups.count - 1, max(0, currentIndex + delta))
        library.select(groups[nextIndex].active)
    }

    private func pickSurprise() {
        let pool = groupedVisible.map(\.active).filter { $0 != library.selected }
        let unwatched = pool.filter { !library.isWatched($0) }
        if let choice = (unwatched.isEmpty ? pool : unwatched).randomElement() {
            library.select(choice)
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
        if film.isBluRayDisc { parts.append("Blu-ray Disc") }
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
        let seconds = durations[film.id] ?? (stored > 0 ? stored : film.remoteDuration)
        if let seconds, let formatted = formatDuration(seconds) {
            parts.append(formatted)
        }
        return parts.joined(separator: "  ·  ")
    }

    func hero(_ film: Film) -> some View {
        let match = library.info[film.id]
        let position = library.progress[film.id] ?? 0
        let resume = position > 0 && position < 95
        let watched = library.isWatched(film)
        let meta = heroMeta(for: film, match: match)
        let episodes = showEpisodes(for: film)
        let primaryLabel = film.episode != nil
            ? (resume ? "Resume \(film.label)" : "Play \(film.label)")
            : (resume ? "Resume" : "Play")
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
                if let match, (match.director != nil || !(match.cast ?? []).isEmpty) {
                    let creditRole = film.episode == nil ? "Directed by" : "Created by"
                    let creditParts: [String] = {
                        var items = [String]()
                        if let dir = match.director, !dir.isEmpty { items.append("\(creditRole) \(dir)") }
                        if let cast = match.cast, !cast.isEmpty { items.append(cast.prefix(3).joined(separator: ", ")) }
                        return items
                    }()
                    Button { castOpen.toggle() } label: {
                        Text(creditParts.joined(separator: "  ·  "))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help("View cast & crew or filter library by person")
                    .popover(isPresented: $castOpen) {
                        VStack(alignment: .leading, spacing: 10) {
                            if let dir = match.director, !dir.isEmpty {
                                Text(film.episode == nil ? "Director" : "Creator")
                                    .font(.caption).foregroundStyle(.secondary)
                                Button {
                                    search = dir
                                    castOpen = false
                                } label: {
                                    Label(dir, systemImage: "megaphone.fill")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            if let cast = match.cast, !cast.isEmpty {
                                Text("Cast · Click to filter library")
                                    .font(.caption).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 5) {
                                    ForEach(cast, id: \.self) { person in
                                        Button {
                                            search = person
                                            castOpen = false
                                        } label: {
                                            HStack {
                                                Text(person)
                                                Spacer()
                                                Image(systemName: "magnifyingglass")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            if let key = match.trailer_key, let url = URL(string: "https://www.youtube.com/watch?v=\(key)") {
                                Divider()
                                Link(destination: url) {
                                    Label("Watch Official Trailer", systemImage: "play.tv")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                        .padding(14)
                        .frame(width: 244)
                        .tint(.orange)
                    }
                }
            }
            HStack(spacing: 12) {
                if resume {
                    ResumeProgressButton(title: primaryLabel, progress: position) {
                        library.play(film)
                    }
                } else {
                    Button { library.play(film) } label: {
                        Label(primaryLabel, systemImage: "play.fill")
                            .frame(minWidth: 92, minHeight: 24)
                    }
                    .buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(.orange)
                    .keyboardShortcut(.return, modifiers: [])
                }
                if film.isBluRayDisc && film.bluRayTitles.count > 1 {
                    Button { bluRayOpen = true } label: {
                        Label("Titles", systemImage: "opticaldisc")
                            .frame(minHeight: 24)
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule)
                    .help("Choose Main Feature, Alternate Cuts, or Extras")
                    .sheet(isPresented: $bluRayOpen) {
                        BluRayDrawer(
                            library: library,
                            film: film,
                            discTitle: match?.title ?? match?.name ?? film.title
                        )
                    }
                }
                if episodes.count > 1 {
                    Button { episodesOpen = true } label: {
                        Label("Episodes", systemImage: "list.bullet.rectangle")
                            .frame(minHeight: 24)
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule)
                    .help("Browse seasons and episodes")
                    .sheet(isPresented: $episodesOpen) {
                        EpisodeDrawer(library: library,
                                      showTitle: match?.name ?? match?.title ?? film.title,
                                      episodes: episodes)
                    }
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
                    panel.allowedContentTypes = ["srt", "ass", "ssa", "vtt", "sub", "idx", "sup"].compactMap { UTType(filenameExtension: $0) }
                    if panel.runModal() == .OK { library.play(film, subtitle: panel.url) }
                } label: { icon("captions.bubble") }
                .help("Play with a subtitle file").disabled(library.playing)
                Menu {
                    Button {
                        library.toggleWatched(for: film)
                    } label: {
                        Label(watched ? "Mark as Unwatched" : "Mark as Watched",
                              systemImage: watched ? "eye.slash" : "checkmark.circle")
                    }
                    if let key = match?.trailer_key, let url = URL(string: "https://www.youtube.com/watch?v=\(key)") {
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            Label("Watch Trailer", systemImage: "play.tv")
                        }
                    }
                    if !film.isRemote {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([film.bdmvRoot ?? film.url])
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                        }
                    }
                    Button {
                        library.refreshMetadata(for: film)
                    } label: {
                        Label("Refresh Artwork & Info", systemImage: "arrow.clockwise")
                    }
                    if position > 0 || watched {
                        Button {
                            library.resetProgress(for: film)
                        } label: {
                            Label("Reset Watch Progress", systemImage: "arrow.counterclockwise")
                        }
                    }
                    Divider()
                    if episodes.count > 1 {
                        Button(role: .destructive) {
                            pendingDelete = [film]
                            pendingDeleteTitle = "\(match?.name ?? film.title) · \(film.label)"
                            deletePromptOpen = true
                        } label: {
                            Label("Move \(film.label) to Trash…", systemImage: "trash")
                        }
                        Button(role: .destructive) {
                            pendingDelete = episodes
                            pendingDeleteTitle = "\(match?.name ?? film.title) (\(episodes.count) episodes)"
                            deletePromptOpen = true
                        } label: {
                            Label("Move Entire Show to Trash…", systemImage: "trash.fill")
                        }
                    } else {
                        Button(role: .destructive) {
                            pendingDelete = [film]
                            pendingDeleteTitle = match?.title ?? match?.name ?? film.title
                            deletePromptOpen = true
                        } label: {
                            Label(film.isRemote ? "Remove from Library" : "Move to Trash…", systemImage: "trash")
                        }
                    }
                } label: {
                    icon("ellipsis")
                }
                .menuIndicator(.hidden)
                .help("More options")
                if let match {
                    RatingStrip(match: match, movie: film.episode == nil, generation: generation)
                }
                if library.rating > 0 {
                    Label(String(library.rating), systemImage: "star.fill").foregroundStyle(.orange)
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
                if !library.initialScanDone {
                    Color.clear
                    Spacer()
                } else if library.films.isEmpty {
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
                    let horizontalPadding: CGFloat = 40
                    let availableWidth = max(width, rect.size.width - horizontalPadding * 2)
                    let minGap: CGFloat = 16
                    let columnsCount = max(1, Int(floor((availableWidth + minGap) / (width + minGap))))
                    let dynamicGap: CGFloat = columnsCount > 1
                        ? max(minGap, (availableWidth - CGFloat(columnsCount) * width) / CGFloat(columnsCount - 1))
                        : minGap
                    let gridColumns = Array(
                        repeating: GridItem(.fixed(width), spacing: dynamicGap, alignment: .top),
                        count: columnsCount
                    )
                    ScrollView {
                        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 24) {
                            ForEach(groupedVisible) { group in
                                let film = group.active
                                let isSelected = library.selected == film ||
                                    (group.isShow && library.selected != nil && group.episodes.contains(library.selected!))
                                let tileWatched = library.isWatched(film)
                                LibraryTile(film: film,
                                            hit: library.info[film.id],
                                            selected: isSelected,
                                            progress: library.progress[film.id] ?? 0,
                                            badgeText: group.badgeText) {
                                    library.select(film)
                                }
                                .contextMenu {
                                    Button {
                                        library.play(film)
                                    } label: {
                                        Label((library.progress[film.id] ?? 0) > 0 ? "Resume" : "Play", systemImage: "play.fill")
                                    }
                                    Button {
                                        library.toggleWatched(for: film)
                                    } label: {
                                        Label(tileWatched ? "Mark as Unwatched" : "Mark as Watched",
                                              systemImage: tileWatched ? "eye.slash" : "checkmark.circle")
                                    }
                                    if !film.isRemote {
                                        Button {
                                            NSWorkspace.shared.activateFileViewerSelecting([film.bdmvRoot ?? film.url])
                                        } label: {
                                            Label("Reveal in Finder", systemImage: "folder")
                                        }
                                    }
                                    Button {
                                        library.refreshMetadata(for: film)
                                    } label: {
                                        Label("Refresh Artwork & Info", systemImage: "arrow.clockwise")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        pendingDelete = group.episodes
                                        let name = library.info[film.id]?.title ?? library.info[film.id]?.name ?? film.title
                                        pendingDeleteTitle = group.isShow && group.episodes.count > 1
                                            ? "\(name) (\(group.episodes.count) episodes)"
                                            : name
                                        deletePromptOpen = true
                                    } label: {
                                        Label(
                                            film.isRemote
                                                ? "Remove from Library"
                                                : (group.isShow && group.episodes.count > 1 ? "Move Show to Trash…" : "Move to Trash…"),
                                            systemImage: "trash"
                                        )
                                    }
                                }
                                .task(id: generation) { await library.metadata(film) }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, horizontalPadding)
                        .padding(.vertical, 8)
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
            ToolbarItemGroup(placement: .primaryAction) {
                if !library.films.isEmpty {
                    if groupedVisible.count > 1 {
                        Menu {
                            Picker("Sort By", selection: $sortBy) {
                                Text("Title (A–Z)").tag("title")
                                Text("Recently Added").tag("recent")
                                Text("Highest Rated").tag("rating")
                                Text("Release Year").tag("year")
                                Text("Shortest First").tag("duration")
                            }
                            .pickerStyle(.inline)
                        } label: {
                            Image(systemName: "arrow.up.arrow.down")
                        }
                        .help("Sort library")

                        Button(action: pickSurprise) {
                            Image(systemName: "shuffle")
                        }
                        .help("Pick a random unwatched title")
                    }
                    DefuseSearchField(query: $search).frame(width: 170)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onKeyPress(.leftArrow) {
            stepSelection(by: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            stepSelection(by: 1)
            return .handled
        }
        .onChange(of: visible) { _, list in
            if let first = list.first, !list.contains(where: { $0 == library.selected }) { library.select(first) }
        }
        .confirmationDialog(
            pendingDelete.first?.isRemote == true
                ? "Remove \"\(pendingDeleteTitle)\" from Defuse?"
                : "Move \"\(pendingDeleteTitle)\" to Trash?",
            isPresented: $deletePromptOpen,
            titleVisibility: .visible
        ) {
            Button(pendingDelete.first?.isRemote == true ? "Remove" : "Move to Trash", role: .destructive) {
                library.deleteFilms(pendingDelete)
                pendingDelete = []
            }
            Button("Cancel", role: .cancel) { pendingDelete = [] }
        } message: {
            Text(pendingDelete.first?.isRemote == true
                 ? "All cached artwork, progress, and settings for this title will be removed."
                 : "The file will be moved to your Mac's Trash and all cached posters, progress, and settings will be removed.")
        }
    }
}

struct Preferences: View {
    @ObservedObject var library: Library
    @ObservedObject var trakt: Trakt
    @Environment(\.dismiss) var dismiss
    @AppStorage("hdrBrightness") var hdrBrightness = "auto"
    @AppStorage("matchRefreshRate") var matchRefreshRate = true
    @AppStorage("motionSmoothing") var motionSmoothing = false
    @AppStorage("blackoutOtherScreens") var blackoutOtherScreens = true
    @AppStorage("enableSkipSegments") var enableSkipSegments = true
    @AppStorage("autoSkipIntro") var autoSkipIntro = false
    @AppStorage("autoplayNextEpisode") var autoplayNextEpisode = true
    @AppStorage("autoFetchMissingSubs") var autoFetchMissingSubs = true
    @AppStorage("keepBlackBars") var keepBlackBars = false
    @AppStorage("disableAmbient") var disableAmbient = false
    @AppStorage("ambientBrightness") var ambientBrightness = 0.75
    @AppStorage("ambientSpread") var ambientSpread = 0.95
    @AppStorage("disableAutoSyncSubs") var disableAutoSyncSubs = false
    @AppStorage("audioMode") var audioMode = "auto"
    @AppStorage("preferredAudioDevice") var preferredAudioDevice = "auto"
    @AppStorage("enableSpatialAudio") var enableSpatialAudio = true
    @AppStorage("enableDACIntegerMode") var enableDACIntegerMode = true
    @AppStorage("enableCloudSync") var enableCloudSync = true
    @AppStorage("audioLanguage") var audioLanguage = "eng,en"
    @AppStorage("language") var language = "eng,en"
    @AppStorage("size") var size = 28
    @AppStorage("subPlacementMode") var subPlacementMode = "screen"
    @AppStorage("subHeight") var subHeight = 24
    @AppStorage("subHeightScreen") var subHeightScreen = 36
    @AppStorage("hideSubs") var hide = false
    @State var audioDevices = [CoreAudioDevice]()
    @State var token = ""
    @State var omdb = ""
    @State var omdbStatus = ""
    @State var omdbTesting = false
    @State var client = defaults.string(forKey: "client") ?? ""
    @State var newServerKind: MediaServer.Kind = .jellyfin
    @State var newServerName = ""
    @State var newServerURL = ""
    @State var newServerKey = ""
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
            if cleanClient != defaults.string(forKey: "client") {
                if trakt.connected { try Vault.save("oauth", ""); trakt.connected = false }
                RatingLookup.clearMemory()
            }
            if cleanToken != Vault.read("tmdb") { try Vault.save("tmdb", cleanToken); library.info.removeAll() }
            if cleanOMDb != Vault.read("omdb") {
                try Vault.save("omdb", cleanOMDb)
                RatingLookup.clearMemory()
            }
            defaults.set(cleanClient, forKey: "client")
            library.generation += 1
            error = ""
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    private var activeSubHeight: Int {
        subPlacementMode == "picture" ? subHeight : subHeightScreen
    }

    private var activeSubHeightBinding: Binding<Double> {
        Binding(
            get: { Double(subPlacementMode == "picture" ? subHeight : subHeightScreen) },
            set: { val in
                let rounded = Int(val.rounded())
                if subPlacementMode == "picture" { subHeight = rounded }
                else { subHeightScreen = rounded }
            }
        )
    }

    private var audioLanguageBinding: Binding<String> {
        Binding(
            get: { PreferredLanguage.normalizedTag(for: audioLanguage) },
            set: { audioLanguage = $0 }
        )
    }

    private var subtitleLanguageBinding: Binding<String> {
        Binding(
            get: { PreferredLanguage.normalizedTag(for: language) },
            set: { language = $0 }
        )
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
                Toggle("Motion smoothing", isOn: $motionSmoothing)
                Toggle("Black out other screens in full screen", isOn: $blackoutOtherScreens)
                Toggle("Show Skip Intro & Credits buttons", isOn: $enableSkipSegments)
                Toggle("Auto-skip intros & recaps", isOn: $autoSkipIntro)
                Toggle("Autoplay next episode when finished", isOn: $autoplayNextEpisode)
            } header: {
                Text("Cinema")
            } footer: {
                Text("Automatically adapts color, HDR10+ / Dolby Vision RPU scene metadata, EDR headroom, and 24 fps cadence to any HDMI projector, TV (including mirrored displays), or MacBook Pro XDR screen.")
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
        let activeRoute = CoreAudioProbe.resolveRoute(mode: audioMode, preferredDeviceName: preferredAudioDevice)
        return Form {
            Section {
                Picker("Sound output", selection: $audioMode) {
                    Text("Automatic").tag("auto")
                    Text("HDMI Bitstream").tag("bitstream")
                    Text("PCM / Spatial").tag("pcm")
                }
                .pickerStyle(.segmented)
                Picker("Output device", selection: $preferredAudioDevice) {
                    Text("Automatic (System / HDMI)").tag("auto")
                    ForEach(audioDevices) { dev in
                        Text("\(dev.name) (\(dev.transport))").tag(dev.name)
                    }
                }
                if let dev = activeRoute.device {
                    LabeledContent("Active Output") {
                        Text(activeRoute.bitstream
                             ? "\(dev.name) · \(dev.bitstreamSummary)"
                             : "\(dev.name) · \(dev.midiSummary)")
                            .foregroundStyle(.secondary)
                    }
                }
                Picker("Preferred language", selection: audioLanguageBinding) {
                    ForEach(PreferredLanguage.all) { lang in
                        Text(lang.name).tag(lang.codes)
                    }
                }
                Toggle("AirPods Spatial Audio (5.1 / 7.1 / Atmos)", isOn: $enableSpatialAudio)
                Toggle("Audiophile USB DAC Integer Mode", isOn: $enableDACIntegerMode)
            } header: {
                Text("Audio")
            } footer: {
                Text(activeRoute.bitstream
                    ? "Automatically sends bit-exact Dolby Atmos, TrueHD, and DTS-HD straight to your receiver or soundbar. AirPods automatically switch to native Spatial Audio and USB DACs engage bit-perfect Integer Hog Mode."
                    : "Automatically switches between HDMI Atmos bitstream, native Apple Spatial Audio on AirPods, Integer Hog Mode on USB DACs, and pure neutral stereo on wired headphones.")
            }

            Section {
                Picker("Preferred language", selection: subtitleLanguageBinding) {
                    ForEach(PreferredLanguage.all) { lang in
                        Text(lang.name).tag(lang.codes)
                    }
                }
                Picker("Position", selection: $subPlacementMode) {
                    Text("Default").tag("screen")
                    Text("Picture").tag("picture")
                    Text("Speaker").tag("speaker")
                }
                .pickerStyle(.segmented)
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
                    Text(subPlacementMode == "picture"
                         ? "Height above picture"
                         : (subPlacementMode == "speaker" ? "Fallback height" : "Height from bottom"))
                    LiquidSlider(
                        value: activeSubHeightBinding,
                        range: 0...140,
                        step: 2
                    )
                    Text("\(activeSubHeight) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .trailing)
                }
                Toggle("Auto-download missing subtitles", isOn: $autoFetchMissingSubs)
                Toggle("Auto-sync to dialogue", isOn: Binding(
                    get: { !disableAutoSyncSubs }, set: { disableAutoSyncSubs = !$0 }
                ))
                Toggle("Start with subtitles off", isOn: $hide)
            } header: {
                Text("Subtitles")
            } footer: {
                Text(
                    subPlacementMode == "speaker"
                        ? "Uses on-device Apple Vision to detect mouth movement and position subtitles near the active speaker without covering faces or clipping off-screen."
                        : (subPlacementMode == "picture"
                            ? "Measures height from the bottom edge of the visible movie frame after black bars are removed."
                            : "Standard subtitle placement measured from the bottom of the screen. Switch anytime while watching.")
                )
            }
        }
        .formStyle(.grouped)
    }

    private var accountsTab: some View {
        Form {
            Section {
                Toggle("Sync watch progress, ratings & delays", isOn: $enableCloudSync)
                HStack {
                    LabeledContent("Sync Engine") {
                        Text(library.cloudSyncStatus.isEmpty ? "Checking…" : library.cloudSyncStatus)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Sync Now") { library.syncCloudNow() }
                        .disabled(!enableCloudSync)
                }
            } header: {
                Text("iCloud Sync")
            } footer: {
                Text("Uses CloudKit Private Database on Xcode-signed builds and automatically falls back to iCloud Drive on local builds.")
            }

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
        let needsKey = newServerKind == .jellyfin || newServerKind == .emby || newServerKind == .plex
        return Form {
            Section("Watched Folders & Blu-ray Discs") {
                if library.roots.isEmpty {
                    Text("No folders added yet. Local movies, TV shows, and Blu-ray BDMV folders are supported.").foregroundStyle(.secondary)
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

            Section {
                if library.servers.isEmpty {
                    Text("Connect Jellyfin, Emby, Plex, SMB NAS shares, WebDAV, or an M3U playlist URL to stream your shows and movies seamlessly.")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                } else {
                    ForEach(library.servers) { server in
                        HStack {
                            Image(systemName: server.kind == .smb ? "externaldrive.connected.to.line.below" : "server.rack")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(server.name.isEmpty ? server.kind.rawValue : server.name)
                                Text("\(server.kind.rawValue) · \(server.baseURL)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button(role: .destructive) { library.removeServer(server.id) } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                Picker("Source type", selection: $newServerKind) {
                    ForEach(MediaServer.Kind.allCases, id: \.self) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                TextField(
                    newServerKind == .smb
                        ? "SMB Share (e.g. smb://nas.local/Movies)"
                        : (newServerKind == .m3u
                            ? "Playlist URL (e.g. https://example.com/movies.m3u8)"
                            : (newServerKind == .webdav ? "WebDAV URL (e.g. https://nas.local/movies)" : "Server URL (e.g. http://192.168.1.10:8096)")),
                    text: $newServerURL
                )
                SecureField(
                    newServerKind == .plex ? "Plex Token" :
                    (newServerKind == .smb ? "Username:Password (optional for Guest)" :
                    (newServerKind == .webdav ? "Username:Password (optional)" :
                    (newServerKind == .m3u ? "Bearer Token (optional)" : "API Key"))),
                    text: $newServerKey
                )
                TextField("Label (optional)", text: $newServerName)
                Button("Add Source") {
                    let server = MediaServer(
                        kind: newServerKind,
                        name: newServerName.trimmingCharacters(in: .whitespacesAndNewlines),
                        baseURL: newServerURL.trimmingCharacters(in: .whitespacesAndNewlines),
                        apiKey: newServerKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    library.addServer(server)
                    newServerName = ""
                    newServerURL = ""
                    newServerKey = ""
                }
                .disabled(newServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          (needsKey && newServerKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            } header: {
                Text("Media Servers, SMB Shares & Playlists")
            }

            Section("Playback Shortcuts") {
                LabeledContent("Play / Pause", value: "Space")
                LabeledContent("Seek ±10 s / ±5 s", value: "← → / ⇧← ⇧→")
                LabeledContent("Volume", value: "↑ / ↓ / Scroll")
                LabeledContent("What Did They Say? (-10s)", value: "W")
                LabeledContent("Frame Step", value: ", / .")
                LabeledContent("A-B Scene Loop", value: "L")
                LabeledContent("Skip Intro / Credits", value: "Tab")
                LabeledContent("Next Episode", value: "N")
                LabeledContent("Picture in Picture", value: "P")
                LabeledContent("Float Window on Top", value: "T")
                LabeledContent("Zoom to Fill", value: "E")
                LabeledContent("Save Screenshot", value: "C")
                LabeledContent("Identify Song (Shazam)", value: "M")
                LabeledContent("Playback Speed", value: "[ / ]")
                LabeledContent("Stream Info", value: "I")
                LabeledContent("Full Screen", value: "F / Double-Click")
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
        .frame(width: 530, height: 500)
        .tint(.orange)
        .onAppear {
            audioDevices = CoreAudioProbe.allOutputDevices()
            token = Vault.read("tmdb")
            omdb = Vault.read("omdb")
            client = defaults.string(forKey: "client") ?? ""
            Task { library.cloudSyncStatus = await CloudSyncManager.shared.statusLabel() }
        }
        .onDisappear { _ = save() }
    }
}

@main struct Defuse: App {
    @StateObject var library = Library()
    @State private var showLaunchSplash = true
    @State private var streamPrompt = false
    @State private var streamURLText = ""
    @State private var streamTitleText = ""
    init() { try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true) }
    var body: some Scene {
        Window("Defuse", id: "main") {
            ZStack {
                if let playback = library.playback {
                    Screening(player: playback)
                } else {
                    Home(library: library)
                }
                if showLaunchSplash {
                    LaunchSplashView(isReady: library.initialScanDone) {
                        showLaunchSplash = false
                    }
                    .zIndex(100)
                }
            }
            .frame(minWidth: 950, minHeight: 680)
            .tint(.orange)
            .onAppear { library.scan() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                library.rescanIfNeeded()
            }
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
                    library.openFromSpotlight(id: id)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                for provider in providers {
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        guard let data = item as? Data,
                              let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                        Task { @MainActor in library.openDropped(urls: [url]) }
                    }
                }
                return true
            }
            .sheet(isPresented: $streamPrompt) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Open Stream URL").font(.headline)
                    TextField("https://example.com/movie.mkv or .m3u8", text: $streamURLText)
                    TextField("Title (optional)", text: $streamTitleText)
                    HStack {
                        Spacer()
                        Button("Cancel") { streamPrompt = false }
                        Button("Play") {
                            if let url = URL(string: streamURLText.trimmingCharacters(in: .whitespacesAndNewlines)) {
                                library.playStream(url: url, title: streamTitleText.trimmingCharacters(in: .whitespacesAndNewlines))
                                streamPrompt = false
                                streamURLText = ""
                                streamTitleText = ""
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(URL(string: streamURLText.trimmingCharacters(in: .whitespacesAndNewlines)) == nil)
                    }
                }
                .padding(20)
                .frame(width: 440)
                .tint(.orange)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1350, height: 850)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Files or Folders…", action: library.browse).keyboardShortcut("o")
                Button("Open Stream URL…") { streamPrompt = true }.keyboardShortcut("u")
            }
        }
        Settings { Preferences(library: library, trakt: library.trakt) }
    }
}