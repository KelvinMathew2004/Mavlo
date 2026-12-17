import AppKit
import AuthenticationServices
import CoreSpotlight
import SwiftUI
import UniformTypeIdentifiers

let amber = Color.orange
let ink = Color(red: 0.045, green: 0.054, blue: 0.075)

/// Self-contained glass search field sized to match the exact thickness of macOS Liquid Glass toolbar buttons.
private struct MavloSearchField: View {
    @Binding var query: String
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("Search", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .focused($isFocused)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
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
            let w = max(1, geo.size.width)
            let pill = Capsule()
            let active = hovering || dragging
            let h = active && !disabled ? trackHeight + 1.5 : trackHeight
            let usable = max(1, w - thumbWidth)
            let thumbX = thumbWidth / 2 + usable * fraction
            let fillW = max(h, thumbX)

            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    pill.fill(Color.white.opacity(disabled ? 0.10 : (active ? 0.22 : 0.16)))
                    if fillW > 0 {
                        LiquidFill(leadingGlow: !disabled)
                            .opacity(disabled ? 0.35 : 1.0)
                            .frame(width: fillW)
                            .shadow(color: amber.opacity(disabled ? 0 : 0.45), radius: 4, x: 1)
                    }
                }
                .frame(height: h)
                .clipShape(pill)
                .overlay(pill.strokeBorder(.white.opacity(active && !disabled ? 0.28 : 0.12), lineWidth: 0.75))

                AppleSliderThumb(dragging: dragging, hovering: hovering, compact: compact, disabled: disabled)
                    .position(x: thumbX, y: geo.size.height / 2)
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        dragging = true
                        update(at: gesture.location.x, width: w)
                    }
                    .onEnded { gesture in
                        update(at: gesture.location.x, width: w)
                        dragging = false
                    }
            )
            .animation(.easeOut(duration: 0.12), value: active)
        }
        .frame(height: compact ? 18 : 22)
        .opacity(disabled ? 0.55 : 1.0)
    }
}

/// Rounded hollow play-triangle matching Mavlo's sleek 3D equilateral-tube logo geometry.
struct PlayTriangleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let h = side * 0.72
        let w = h * 0.875
        let leftX = rect.midX - w * 0.44
        let rightX = leftX + w
        let p1 = CGPoint(x: leftX, y: rect.midY - h * 0.5)
        let p2 = CGPoint(x: rightX, y: rect.midY)
        let p3 = CGPoint(x: leftX, y: rect.midY + h * 0.5)
        let start = CGPoint(x: leftX, y: rect.midY)
        let radius = side * 0.092

        var path = Path()
        path.move(to: start)
        path.addArc(tangent1End: p1, tangent2End: p2, radius: radius)
        path.addArc(tangent1End: p2, tangent2End: p3, radius: radius)
        path.addArc(tangent1End: p3, tangent2End: p1, radius: radius)
        path.closeSubpath()
        return path
    }
}

/// Animated rising liquid surface used to fill the hollow glass Mavlo play-triangle tube on app launch.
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
        let clamped = max(0, min(1.10, progress))
        let baseY = rect.height * (1.0 - clamped)
        let waveAmp = amplitude * (1.0 - min(1.0, max(0.0, (clamped - 0.88) / 0.18)))
        var path = Path()
        path.move(to: CGPoint(x: 0, y: rect.height))
        path.addLine(to: CGPoint(x: 0, y: baseY))
        let steps = 48
        for i in 0...steps {
            let x = rect.width * CGFloat(i) / CGFloat(steps)
            let norm = x / max(1, rect.width)
            let y = baseY
                + sin(norm * .pi * 2.5 + phase) * waveAmp
                + cos(norm * .pi * 4.4 - phase * 1.4) * (waveAmp * 0.45)
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: rect.width, y: rect.height))
        path.closeSubpath()
        return path
    }
}

/// Cinematic Mavlo launch screen: a large hollow 3D glass play-triangle tube (matching Mavlo's logo)
/// zooms gently in while molten tangerine-orange liquid rises inside the tube to 100%, holds briefly
/// in full 3D gloss, then fades the dark backdrop out to reveal the loaded library seamlessly.
private struct LaunchSplashView: View {
    let isReady: Bool
    let onFinished: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var startDate = Date()
    @State private var revealStarted = false
    @State private var bgOpacity: Double = 1.0
    @State private var logoScale: CGFloat = 0.84
    @State private var logoOpacity: Double = 1.0

    private func triggerRevealIfReady(elapsed: TimeInterval) {
        guard !revealStarted, isReady, elapsed >= 2.0 else { return }
        revealStarted = true
        withAnimation(.easeInOut(duration: 0.50)) {
            bgOpacity = 0.0
        }
        withAnimation(.easeIn(duration: 0.44)) {
            logoScale = 1.18
            logoOpacity = 0.0
        }
        Task {
            try? await Task.sleep(for: .milliseconds(520))
            onFinished()
        }
    }

    var body: some View {
        let isDark = (colorScheme == .dark)
        TimelineView(.animation) { timeline in
            let elapsed = max(0, timeline.date.timeIntervalSince(startDate))
            let rawFill = min(1.0, elapsed / 1.55)
            let easedFill = 1.0 - pow(1.0 - rawFill, 2.2)
            let fillLevel = CGFloat(easedFill * 1.08)
            let phase = CGFloat(elapsed * 5.6)
            let activeScale: CGFloat = revealStarted ? logoScale : (0.84 + 0.16 * CGFloat(easedFill))

            let logoSize: CGFloat = 216
            let tubeWidth: CGFloat = logoSize * 0.148
            let tubeStyle = StrokeStyle(lineWidth: tubeWidth, lineCap: .round, lineJoin: .round)
            let liquidStyle = StrokeStyle(lineWidth: tubeWidth * 0.90, lineCap: .round, lineJoin: .round)

            ZStack {
                (isDark ? Color(red: 0.098, green: 0.100, blue: 0.108) : Color(nsColor: .windowBackgroundColor))
                    .ignoresSafeArea()
                    .opacity(bgOpacity)

                ZStack {
                    // 1. Hollow 3D neutral tube outline (zero bloom / zero glow)
                    PlayTriangleShape()
                        .stroke(
                            isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.09),
                            style: tubeStyle
                        )

                    PlayTriangleShape()
                        .stroke(
                            isDark ? Color(white: 0.08) : Color(white: 0.90),
                            style: liquidStyle
                        )

                    // 2. Clean 3D orange-to-tangerine liquid rising inside the hollow play triangle
                    ZStack {
                        LinearGradient(
                            colors: [
                                Color(red: 0.98, green: 0.28, blue: 0.00),
                                Color(red: 1.00, green: 0.46, blue: 0.00),
                                Color(red: 1.00, green: 0.65, blue: 0.08)
                            ],
                            startPoint: .bottomLeading,
                            endPoint: .topTrailing
                        )
                        .mask(LiquidWaveShape(progress: fillLevel, phase: phase, amplitude: 10.0))

                        PlayTriangleShape()
                            .stroke(
                                LinearGradient(
                                    colors: [Color(red: 1.0, green: 0.86, blue: 0.44).opacity(0.65), .clear],
                                    startPoint: .topTrailing,
                                    endPoint: .bottomLeading
                                ),
                                style: StrokeStyle(lineWidth: tubeWidth * 0.34, lineCap: .round, lineJoin: .round)
                            )
                            .offset(x: 3.5, y: -5.5)
                            .blur(radius: 5.0)
                            .blendMode(.screen)
                            .mask(LiquidWaveShape(progress: fillLevel, phase: phase, amplitude: 10.0))

                        PlayTriangleShape()
                            .stroke(
                                Color(red: 0.62, green: 0.10, blue: 0.00).opacity(0.42),
                                style: StrokeStyle(lineWidth: tubeWidth * 0.30, lineCap: .round, lineJoin: .round)
                            )
                            .offset(x: -3.5, y: 6.0)
                            .blur(radius: 5.0)
                            .blendMode(.multiply)
                            .mask(LiquidWaveShape(progress: fillLevel, phase: phase, amplitude: 10.0))
                    }
                    .mask(PlayTriangleShape().stroke(style: liquidStyle))
                }
                .frame(width: logoSize, height: logoSize)
                .scaleEffect(activeScale)
                .opacity(logoOpacity)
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

/// Fluid glowing amber liquid flowing inside a translucent hollow glass play-triangle tube.
struct MavloLoader: View {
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
        let tubeWidth = max(2.4, size * 0.135)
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

typealias DefuseLoader = MavloLoader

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
            if let remote, remote.hasPrefix("file://"), let u = URL(string: remote) {
                image = NSImage(contentsOf: u)
            } else if let remote, let request = ArtworkRequests.request(remote, wide: true) {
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
            if let resolvedPath, resolvedPath.hasPrefix("file://"),
               let u = URL(string: resolvedPath), let img = NSImage(contentsOf: u) {
                Image(nsImage: img).resizable()
                    .scaledToFit()
                    .frame(maxWidth: 440, maxHeight: 116, alignment: .bottomLeading)
                    .shadow(color: .black.opacity(0.65), radius: 10, y: 3)
                    .accessibilityLabel(title)
            } else if let resolvedPath, !failed, let request = ArtworkRequests.request(resolvedPath, size: "w500") {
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
                if let remote, remote.hasPrefix("file://"),
                   let u = URL(string: remote), let localImg = NSImage(contentsOf: u) {
                    Image(nsImage: localImg).resizable()
                        .aspectRatio(contentMode: wide ? .fill : .fit)
                        .frame(width: rect.size.width, height: rect.size.height)
                        .background(ink)
                } else if let remote {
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
            guard let data = await Artwork.shared.still(film), !Task.isCancelled else { return }
            frame = NSImage(data: data)
        }
    }
}

/// Reconstructed library tile: artwork, selection, title, grouping badge and liquid watch progress.
private struct LibraryTile: View {
    let film: Film
    let hit: Match?
    let selected: Bool
    let progress: Double
    let badgeText: String?
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    private var title: String { hit?.title ?? hit?.name ?? film.title }
    private var fraction: CGFloat { CGFloat(min(1, max(0, progress / 100))) }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                Art(film: film, remote: hit?.poster_path)
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .overlay(alignment: .bottom) {
                        if fraction > 0 {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(.black.opacity(0.55))
                                    LiquidFill(leadingGlow: fraction < 0.99).frame(width: geo.size.width * fraction)
                                }
                                .clipShape(Capsule())
                            }
                            .frame(height: 4)
                            .padding(7)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let badgeText, !badgeText.isEmpty {
                            Text(badgeText)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(.black.opacity(0.7), in: Capsule())
                                .padding(7)
                        }
                    }
                    .overlay {
                        let borderBase = colorScheme == .dark ? Color.white : Color.black
                        RoundedRectangle(cornerRadius: 11)
                            .strokeBorder(selected ? amber : borderBase.opacity(hovering ? 0.32 : 0.12), lineWidth: selected ? 2 : 1)
                    }
                Text(title)
                    .font(.subheadline.weight(selected ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(String((hit?.release_date ?? hit?.first_air_date ?? film.year).prefix(4)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
    }
}

/// Bonus Extras & Featurettes drawer for movies that have bonus clips tucked inside their folder.
private struct ExtrasDrawer: View {
    @ObservedObject var library: Library
    let movieTitle: String
    let extras: [URL]
    @Environment(\.dismiss) private var dismiss

    private func cleanExtraName(_ url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "[._]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "(?i)-(featurette|behindthescenes|deleted|interview|scene|short|trailer|extra)$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? url.lastPathComponent : stem
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(movieTitle) · Extras").font(.title2.bold())
                    Text("\(extras.count) bonus \(extras.count == 1 ? "clip" : "clips")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(extras, id: \.self) { url in
                        Button {
                            dismiss()
                            library.play(Film(url), restart: true)
                        } label: {
                            HStack(spacing: 14) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.white.opacity(0.08))
                                        .frame(width: 54, height: 38)
                                    Image(systemName: "film.stack")
                                        .font(.headline)
                                        .foregroundStyle(amber)
                                }
                                Text(cleanExtraName(url))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "play.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(.white.opacity(0.8))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.08), lineWidth: 1))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 500, height: 380)
        .tint(.orange)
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
        .tint(.orange)
    }
}

/// Season & Episode picker drawer for grouped TV shows.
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
            Text(pendingDelete.first?.isRemote == true
                 ? "All cached artwork, progress, and settings will be removed."
                 : "Files will be moved to your Mac's Trash and all cached Mavlo data will be removed.")
        }
    }
}

/// Glass capsule Play / Resume / Rewatch button:
/// - Play (unwatched): empty clear Liquid Glass capsule (no liquid fill)
/// - Resume (in progress): proportionally filled molten-amber liquid gauge
/// - Rewatch (already watched): 100% full molten-amber liquid fill
private struct ResumeProgressButton: View {
    enum FillMode: Equatable {
        case empty
        case progress(Double)
        case full
    }

    var title: String = "Play"
    let mode: FillMode
    let action: () -> Void
    @State private var hovering = false

    private var fraction: CGFloat {
        switch mode {
        case .empty: return 0.0
        case .progress(let pct): return CGFloat(min(0.96, max(0.06, pct / 100.0)))
        case .full: return 1.0
        }
    }

    private var helpText: String {
        switch mode {
        case .empty: return "Play"
        case .progress(let pct): return "Resume (\(Int(pct.rounded()))% watched)"
        case .full: return "Rewatch from beginning"
        }
    }

    private var accessibilityText: String {
        switch mode {
        case .empty: return "Play"
        case .progress(let pct): return "\(Int(pct.rounded())) percent watched"
        case .full: return "Watched"
        }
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
                        ZStack(alignment: .leading) {
                            switch mode {
                            case .empty:
                                Color.white.opacity(hovering ? 0.12 : 0.04)
                            case .progress:
                                amber.opacity(hovering ? 0.22 : 0.14)
                                LiquidFill(leadingGlow: true)
                                    .frame(width: max(14, geo.size.width * fraction))
                                    .shadow(color: amber.opacity(0.55), radius: 6, x: 2)
                                    .animation(.easeOut(duration: 0.32), value: fraction)
                            case .full:
                                LiquidFill(leadingGlow: false)
                                    .frame(width: geo.size.width)
                                    .brightness(hovering ? 0.05 : 0.0)
                                    .shadow(color: amber.opacity(0.45), radius: 6, x: 0)
                            }
                        }
                    }
                    .clipShape(pill)
                    .glassEffect(.regular, in: pill)
                    .overlay(
                        pill.strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(hovering ? 0.50 : 0.32), .white.opacity(0.10)],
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
        .help(helpText)
        .accessibilityValue(accessibilityText)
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

private struct LibraryGroup: Identifiable {
    let id: String
    let isShow: Bool
    let episodes: [Film]
    let active: Film

    var badgeText: String? {
        if isShow {
            return episodes.count > 1 ? "\(episodes.count) eps" : active.label
        }
        if episodes.count > 1 { return "\(episodes.count) Versions" }
        return active.isBluRayDisc ? "Blu-ray" : nil
    }
}

private struct ArtworkPickerSheet: View {
    @ObservedObject var library: Library
    let film: Film
    @Environment(\.dismiss) private var dismiss
    @State private var tab = "posters"
    @State private var loading = true
    @State private var artwork = TMDBArtworkSet(posters: [], backdrops: [], logos: [])

    private var match: Match? { library.info[film.id] }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(match?.title ?? match?.name ?? film.title).font(.title3.bold())
                    Text("Choose Artwork from TMDB").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Kind", selection: $tab) {
                    Text("Posters").tag("posters")
                    Text("Backdrops").tag("backdrops")
                    Text("Logos").tag("logos")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            if loading {
                Spacer()
                MavloLoader(size: 40).frame(maxWidth: .infinity)
                Spacer()
            } else {
                let items: [TMDBArtworkImage] = tab == "posters" ? artwork.posters : (tab == "backdrops" ? artwork.backdrops : artwork.logos)
                if items.isEmpty {
                    Spacer()
                    Text("No \(tab) available on TMDB for this title.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                    Spacer()
                } else {
                    let cols = tab == "posters"
                        ? [GridItem(.adaptive(minimum: 120, maximum: 150), spacing: 14)]
                        : [GridItem(.adaptive(minimum: 200, maximum: 280), spacing: 14)]
                    ScrollView {
                        LazyVGrid(columns: cols, spacing: 14) {
                            ForEach(items) { item in
                                let isCurrent = (tab == "posters" && match?.poster_path == item.file_path)
                                    || (tab == "backdrops" && match?.backdrop_path == item.file_path)
                                    || (tab == "logos" && match?.logo_path == item.file_path)
                                Button {
                                    if tab == "posters" { library.applyCustomArtwork(for: film, poster: item.file_path) }
                                    else if tab == "backdrops" { library.applyCustomArtwork(for: film, backdrop: item.file_path) }
                                    else { library.applyCustomArtwork(for: film, logo: item.file_path) }
                                    dismiss()
                                } label: {
                                    ZStack(alignment: .topTrailing) {
                                        Color.white.opacity(0.05)
                                        if let req = ArtworkRequests.request(item.file_path, size: tab == "posters" ? "w342" : "w500") {
                                            AsyncImage(request: req) { phase in
                                                if let img = phase.image {
                                                    if tab == "logos" {
                                                        img.resizable().scaledToFit().padding(12)
                                                    } else {
                                                        img.resizable().scaledToFit()
                                                    }
                                                } else {
                                                    Color.white.opacity(0.06)
                                                }
                                            }
                                        }
                                        if isCurrent {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(amber)
                                                .padding(6)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                    .aspectRatio(tab == "posters" ? (2.0 / 3.0) : (tab == "backdrops" ? (16.0 / 9.0) : 2.4), contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10)
                                            .strokeBorder(isCurrent ? amber : .white.opacity(0.14), lineWidth: isCurrent ? 2 : 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(2)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 640, height: 480)
        .tint(.orange)
        .task {
            let id = match?.id ?? 0
            let tok = Vault.read("tmdb")
            artwork = await Artwork.shared.allArtwork(id: id, movie: film.episode == nil, token: tok)
            loading = false
        }
    }
}

private struct LiquidTileRevealModifier: ViewModifier {
    let isNew: Bool
    @State private var isAnimating = false
    @State private var revealProgress: CGFloat = 1.15
    @State private var wavePhase: CGFloat = 0.0
    @State private var tileScale: CGFloat = 1.0

    func body(content: Content) -> some View {
        Group {
            if isAnimating {
                content
                    .scaleEffect(tileScale)
                    .mask(LiquidWaveShape(progress: revealProgress, phase: wavePhase, amplitude: 7.0))
            } else {
                content
            }
        }
        .onAppear {
            guard isNew else { return }
            isAnimating = true
            revealProgress = 0.0
            wavePhase = 0.0
            tileScale = 0.90
            withAnimation(.easeOut(duration: 0.72)) {
                revealProgress = 1.12
                wavePhase = .pi * 2.2
            }
            withAnimation(.spring(response: 0.50, dampingFraction: 0.78)) {
                tileScale = 1.0
            }
            Task {
                try? await Task.sleep(for: .milliseconds(760))
                isAnimating = false
            }
        }
    }
}

private struct ProfileAvatarCircle: View {
    let profile: ViewerProfile
    var size: CGFloat = 24

    var body: some View {
        let rendered = profile.avatarImage ?? ProfileAvatarRenderer.image(for: profile.effectivePreset, size: max(48, size * 2))
        Image(nsImage: rendered)
            .resizable()
            .renderingMode(.original)
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(Circle())
    }
}

private struct WatchStatsSheet: View {
    @ObservedObject var library: Library
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let blob = WatchStatsStore.shared.current
        let watchedFilms = library.films.filter { library.isWatched($0) }
        let completedCount = max(blob.completedShortKeys.count, watchedFilms.count)
        let hours = blob.totalSeconds / 3600.0
        let yearKey = String(Calendar.current.component(.year, from: Date()))
        let thisYear = blob.yearlyCompleted[yearKey] ?? 0
        let completionPct = library.films.isEmpty ? 0 : Int((Double(watchedFilms.count) / Double(library.films.count) * 100.0).rounded())

        let topGenres: [(String, Int)] = {
            var counts = [String: Int]()
            let pool = watchedFilms.isEmpty ? library.films : watchedFilms
            for f in pool {
                for g in (library.info[f.id]?.genreNames ?? []) { counts[g, default: 0] += 1 }
            }
            return counts.sorted { $0.value > $1.value }.prefix(4).map { ($0.key, $0.value) }
        }()

        let topDirectors: [(String, Int)] = {
            var counts = [String: Int]()
            for f in library.films {
                if let d = library.info[f.id]?.director, !d.isEmpty { counts[d, default: 0] += 1 }
            }
            return counts.sorted { $0.value > $1.value }.prefix(4).map { ($0.key, $0.value) }
        }()

        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Watch Stats", systemImage: "chart.bar.xaxis")
                        .font(.title3.bold())
                        .foregroundStyle(amber)
                    Text("\(library.activeProfile.name) · Offline Library Summary")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 12) {
                statCard(title: "Hours Watched", value: hours >= 1 ? String(format: "%.1f h", hours) : "\(Int((blob.totalSeconds / 60).rounded())) m")
                statCard(title: "Completed", value: "\(completedCount)")
                statCard(title: "In \(yearKey)", value: "\(thisYear)")
                statCard(title: "Library Seen", value: "\(completionPct)%")
            }

            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Top Genres").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if topGenres.isEmpty {
                        Text("Watch a few titles to populate").font(.caption).foregroundStyle(.tertiary)
                    } else {
                        let maxG = max(1, topGenres.first?.1 ?? 1)
                        ForEach(topGenres, id: \.0) { name, count in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(name).font(.subheadline)
                                    Spacer()
                                    Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                GeometryReader { g in
                                    Capsule()
                                        .fill(amber.opacity(0.82))
                                        .frame(width: max(8, g.size.width * CGFloat(count) / CGFloat(maxG)), height: 4)
                                }
                                .frame(height: 4)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Top Directors in Library").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if topDirectors.isEmpty {
                        Text("No director metadata yet").font(.caption).foregroundStyle(.tertiary)
                    } else {
                        ForEach(topDirectors, id: \.0) { name, count in
                            HStack {
                                Text(name).font(.subheadline).lineLimit(1)
                                Spacer()
                                Text("\(count) \(count == 1 ? "title" : "titles")")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 0)

            HStack {
                Text("Compact local ledger · <5 KB")
                    .font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                if blob.totalSeconds > 0 || !blob.completedShortKeys.isEmpty {
                    Button("Reset Stats", role: .destructive) {
                        WatchStatsStore.shared.reset()
                        dismiss()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(20)
        .frame(width: 520, height: 350)
        .tint(.orange)
    }

    private func statCard(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.title2.bold().monospacedDigit())
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct Home: View {
    @ObservedObject var library: Library
    @Environment(\.colorScheme) private var colorScheme
    private var canvasColor: Color {
        colorScheme == .dark ? ink : Color(nsColor: .windowBackgroundColor)
    }
    @State private var ratingOpen = false
    @State private var episodesOpen = false
    @State private var bluRayOpen = false
    @State private var extrasOpen = false
    @State private var artworkPickerFilm: Film?
    @State private var queueOpen = false
    @State private var addProfileOpen = false
    @State private var statsOpen = false
    @State private var newProfileName = ""
    @State private var castOpen = false
    @State private var overviewOpen = false
    @State private var profileFlipAngle: Double = 0
    @State private var activeCollection: (id: Int, name: String)?
    @State private var pendingDelete: [Film] = []
    @State private var pendingDeleteTitle = ""
    @State private var deletePromptOpen = false
    @State private var filter = "Library"
    @State private var sortBy = "title"
    @State private var search = ""
    @State private var durations = [String: Double]()
    @State private var knownFilmIDs = Set<String>()
    @State private var newlyAddedIDs = Set<String>()
    @State private var seededKnownIDs = false
    @State private var preloadTask: Task<Void, Never>?

    private func preloadLibraryAssets(_ list: [Film]) {
        preloadTask?.cancel()
        let targets = Array(list.prefix(24))
        preloadTask = Task(priority: .utility) {
            for film in targets {
                if Task.isCancelled { return }
                await library.metadata(film)
                if durations[film.id] == nil, let sec = await Artwork.shared.duration(film), !Task.isCancelled {
                    durations[film.id] = sec
                }
                if let hit = library.info[film.id] {
                    _ = await RatingLookup.ratings(id: hit.id, movie: film.episode == nil)
                    if let bd = hit.backdrop_path, !bd.hasPrefix("file://"),
                       let req = ArtworkRequests.request(bd, wide: true),
                       ArtworkRequests.session.configuration.urlCache?.cachedResponse(for: req) == nil {
                        _ = try? await ArtworkRequests.session.data(for: req)
                    }
                    if let lg = hit.logo_path, !lg.hasPrefix("file://") {
                        let resolved = lg.lowercased().hasSuffix(".svg") ? String(lg.dropLast(4)) + ".png" : lg
                        if let req = ArtworkRequests.request(resolved, size: "w500"),
                           ArtworkRequests.session.configuration.urlCache?.cachedResponse(for: req) == nil {
                            _ = try? await ArtworkRequests.session.data(for: req)
                        }
                    }
                }
            }
        }
    }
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

    private var tabItems: [Film] {
        library.films.filter { f in
            let progress = library.progress[f.id] ?? 0
            return filter == "Library"
                || (filter == "Movies" && f.episode == nil)
                || (filter == "TV" && f.episode != nil)
                || (filter == "Continue" && progress > 0 && progress < 95)
        }
    }

    var visible: [Film] {
        tabItems.filter { film in
            if let col = activeCollection {
                guard library.info[film.id]?.collection_id == col.id else { return false }
            }
            return matchesSearch(film, query: search)
        }
    }

    /// Returns the collection (id, name, count) if the selected movie belongs to a TMDB collection with 2+ titles in the library.
    private func collectionFor(_ film: Film) -> (id: Int, name: String, count: Int)? {
        guard let m = library.info[film.id],
              let cid = m.collection_id,
              let cname = m.collection_name, !cname.isEmpty else { return nil }
        let count = library.films.filter { library.info[$0.id]?.collection_id == cid }.count
        return count >= 2 ? (cid, cname, count) : nil
    }

    private var emptyTabMessage: String {
        if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No matching titles"
        }
        switch filter {
        case "Continue": return "Nothing in Continue Watching"
        case "Movies": return "No movies in your library"
        case "TV": return "No TV shows in your library"
        default: return "No matching titles"
        }
    }

    private func movieVersionKey(for film: Film) -> String {
        if let tid = library.info[film.id]?.id, tid > 0 { return "tmdb::\(tid)" }
        let normTitle = film.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let yr = String((library.info[film.id]?.release_date ?? film.year).prefix(4))
        return "mv::\(normTitle)|\(yr)"
    }

    private func versionLabel(for film: Film) -> String {
        let name = (film.bdmvRoot ?? film.url).lastPathComponent.lowercased()
        var tags = [String]()
        if film.isBluRayDisc { tags.append("Blu-ray") }
        if name.contains("2160") || name.contains("4k") || name.contains("uhd") { tags.append("4K") }
        else if name.contains("1080") { tags.append("1080p") }
        else if name.contains("720") { tags.append("720p") }
        if name.contains("dovi") || name.contains("dv.") || name.contains("dolby.vision") { tags.append("DV") }
        else if name.contains("hdr10+") || name.contains("hdr10plus") { tags.append("HDR10+") }
        else if name.contains("hdr") { tags.append("HDR") }
        if name.contains("remux") { tags.append("Remux") }
        if name.contains("director") { tags.append("Director's Cut") }
        else if name.contains("extended") { tags.append("Extended") }
        else if name.contains("imax") { tags.append("IMAX") }
        return tags.isEmpty ? film.url.deletingPathExtension().lastPathComponent : tags.joined(separator: " · ")
    }

    private func movieVersions(for film: Film) -> [Film] {
        guard film.episode == nil else { return [] }
        let key = movieVersionKey(for: film)
        return library.films.filter { $0.episode == nil && movieVersionKey(for: $0) == key }
    }

    /// Groups episodes of the same TV show and multi-version editions of the same movie into one poster card.
    private var groupedVisible: [LibraryGroup] {
        var result = [LibraryGroup]()
        var showBuckets = [String: [Film]]()
        var showOrder = [String]()
        var movieBuckets = [String: [Film]]()
        var movieOrder = [String]()

        for film in visible {
            if film.episode != nil {
                let key = film.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if showBuckets[key] == nil { showOrder.append(key) }
                showBuckets[key, default: []].append(film)
            } else {
                let key = movieVersionKey(for: film)
                if movieBuckets[key] == nil { movieOrder.append(key) }
                movieBuckets[key, default: []].append(film)
            }
        }

        for key in movieOrder {
            guard let versions = movieBuckets[key], !versions.isEmpty else { continue }
            if versions.count == 1 {
                result.append(LibraryGroup(id: versions[0].id, isShow: false, episodes: versions, active: versions[0]))
            } else {
                let active = (library.selected.flatMap { sel in versions.first { $0 == sel } }) ?? versions[0]
                result.append(LibraryGroup(id: "ver::\(key)", isShow: false, episodes: versions, active: active))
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
            case "resolution":
                func qualityRank(_ f: Film) -> Int {
                    let n = (f.bdmvRoot ?? f.url).lastPathComponent.lowercased()
                    var score = 0
                    if n.contains("2160") || n.contains("4k") || n.contains("uhd") { score += 400 }
                    else if n.contains("1080") { score += 200 }
                    else if n.contains("720") { score += 100 }
                    if f.isBluRayDisc || n.contains("remux") { score += 40 }
                    if n.contains("dovi") || n.contains("dv.") || n.contains("dolby") { score += 25 }
                    else if n.contains("hdr") { score += 15 }
                    return score
                }
                let qa = qualityRank(a.active)
                let qb = qualityRank(b.active)
                if qa != qb { return qa > qb }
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
        let rewatch = watched && !resume
        let meta = heroMeta(for: film, match: match)
        let episodes = showEpisodes(for: film)
        let versions = movieVersions(for: film)
        let primaryLabel = film.episode != nil
            ? (resume ? "Resume \(film.label)" : (rewatch ? "Rewatch \(film.label)" : "Play \(film.label)"))
            : (resume ? "Resume" : (rewatch ? "Rewatch" : "Play"))
        let buttonMode: ResumeProgressButton.FillMode = resume
            ? .progress(position)
            : (rewatch ? .full : .empty)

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
                    Button { overviewOpen.toggle() } label: {
                        Text(overview).font(.system(size: 18)).lineSpacing(3)
                            .lineLimit(2).foregroundStyle(.white.opacity(0.9))
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: 640, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Click to read full description")
                    .popover(isPresented: $overviewOpen) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(match?.title ?? match?.name ?? film.title)
                                .font(.headline)
                            ScrollView {
                                Text(overview)
                                    .font(.body)
                                    .lineSpacing(4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .frame(maxHeight: 240)
                        }
                        .padding(16)
                        .frame(width: 400)
                    }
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
                ResumeProgressButton(title: primaryLabel, mode: buttonMode) {
                    library.play(film, restart: rewatch)
                }
                if versions.count > 1 {
                    Menu {
                        ForEach(versions) { ver in
                            Button {
                                library.select(ver)
                            } label: {
                                if ver == film {
                                    Label(versionLabel(for: ver), systemImage: "checkmark")
                                } else {
                                    Text(versionLabel(for: ver))
                                }
                            }
                        }
                    } label: {
                        Label(versionLabel(for: film), systemImage: "square.on.square")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .glassEffect(.regular.interactive(), in: Capsule())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Switch movie version or cut")
                }
                if let col = collectionFor(film) {
                    let filtering = activeCollection?.id == col.id
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) {
                            activeCollection = filtering ? nil : (col.id, col.name)
                        }
                    } label: {
                        Label(filtering ? "All Titles" : "\(col.count) in Series",
                              systemImage: filtering ? "xmark" : "square.stack.3d.up")
                            .frame(minHeight: 24)
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule)
                    .help(filtering ? "Exit \(col.name)" : "Show all \(col.count) movies in \(col.name)")
                }
                if !film.extras.isEmpty {
                    Button { extrasOpen = true } label: {
                        Label("Extras", systemImage: "film.stack")
                            .frame(minHeight: 24)
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule)
                    .help("Watch bonus featurettes & deleted scenes")
                    .sheet(isPresented: $extrasOpen) {
                        ExtrasDrawer(
                            library: library,
                            movieTitle: match?.title ?? match?.name ?? film.title,
                            extras: film.extras
                        )
                    }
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
                GlassIconMenuButton(systemImage: "ellipsis", tintColor: .white, helpText: "More options") {
                    var items = [NativeMenuEntry]()
                    items.append(.item("Play Next", symbol: "text.insert") { library.enqueueNext(film) })
                    if let col = collectionFor(film) {
                        items.append(.item("Queue \(col.name)", symbol: "square.stack.3d.up") {
                            let seriesFilms = library.films.filter { library.info[$0.id]?.collection_id == col.id }
                            library.enqueueCollection(seriesFilms)
                        })
                    }
                    items.append(.item(watched ? "Mark as Unwatched" : "Mark as Watched",
                                       symbol: watched ? "eye.slash" : "checkmark.circle") {
                        library.toggleWatched(for: film)
                    })
                    if let key = match?.trailer_key, let url = URL(string: "https://www.youtube.com/watch?v=\(key)") {
                        items.append(.item("Watch Trailer", symbol: "play.tv") { NSWorkspace.shared.open(url) })
                    }
                    if !film.isRemote {
                        items.append(.item("Reveal in Finder", symbol: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([film.bdmvRoot ?? film.dvdRoot ?? film.url])
                        })
                    }
                    items.append(.item("Refresh Artwork & Info", symbol: "arrow.clockwise") { library.refreshMetadata(for: film) })
                    if (library.info[film.id]?.id ?? 0) > 0 {
                        items.append(.item("Choose Artwork…", symbol: "photo.on.rectangle.angled") { artworkPickerFilm = film })
                    }
                    if position > 0 || watched {
                        items.append(.item("Reset Watch Progress", symbol: "arrow.counterclockwise") { library.resetProgress(for: film) })
                    }
                    items.append(.separator)
                    if episodes.count > 1 {
                        items.append(.item("Move \(film.label) to Trash…", symbol: "trash", destructive: true) {
                            pendingDelete = [film]
                            pendingDeleteTitle = "\(match?.name ?? film.title) · \(film.label)"
                            deletePromptOpen = true
                        })
                        items.append(.item("Move Entire Show to Trash…", symbol: "trash.fill", destructive: true) {
                            pendingDelete = episodes
                            pendingDeleteTitle = "\(match?.name ?? film.title) (\(episodes.count) episodes)"
                            deletePromptOpen = true
                        })
                    } else {
                        items.append(.item(film.isRemote ? "Remove from Library" : "Move to Trash…", symbol: "trash", destructive: true) {
                            pendingDelete = [film]
                            pendingDeleteTitle = match?.title ?? match?.name ?? film.title
                            deletePromptOpen = true
                        })
                    }
                    return items
                }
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
                    Text(emptyTabMessage).font(.title2).foregroundStyle(.secondary)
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
                                    (library.selected != nil && group.episodes.contains(library.selected!))
                                let tileWatched = library.isWatched(film)
                                let rawProgress = library.progress[film.id] ?? 0
                                let tileProgress = (tileWatched && !(rawProgress > 0 && rawProgress < 95)) ? 100.0 : rawProgress
                                LibraryTile(film: film,
                                            hit: library.info[film.id],
                                            selected: isSelected,
                                            progress: tileProgress,
                                            badgeText: group.badgeText) {
                                    library.select(film)
                                }
                                .modifier(LiquidTileRevealModifier(isNew: newlyAddedIDs.contains(film.id)))
                                .contextMenu {
                                    Button {
                                        library.play(film)
                                    } label: {
                                        Label((library.progress[film.id] ?? 0) > 0 ? "Resume" : "Play", systemImage: "play.fill")
                                    }
                                    Button {
                                        library.enqueueNext(film)
                                    } label: {
                                        Label("Play Next", systemImage: "text.insert")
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
                                    if (library.info[film.id]?.id ?? 0) > 0 {
                                        Button {
                                            artworkPickerFilm = film
                                        } label: {
                                            Label("Choose Artwork…", systemImage: "photo.on.rectangle.angled")
                                        }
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
                        .animation(.spring(response: 0.52, dampingFraction: 0.82), value: groupedVisible.map(\.id))
                    }
                    .frame(height: shelfHeight)
                }
            }
            .frame(width: rect.size.width, height: rect.size.height)
            .background {
                if let film = library.selected, !visible.isEmpty {
                    let heroVeil = colorScheme == .dark ? ink : Color.black
                    HeroBackdrop(film: film, remote: library.info[film.id]?.backdrop_path)
                        .overlay(LinearGradient(colors: [heroVeil.opacity(colorScheme == .dark ? 0.84 : 0.68), .clear], startPoint: .leading, endPoint: .trailing))
                        .overlay(LinearGradient(stops: [
                            .init(color: heroVeil.opacity(0.24), location: 0),
                            .init(color: .clear, location: 0.24),
                            .init(color: heroVeil.opacity(colorScheme == .dark ? 0.55 : 0.38), location: 0.58),
                            .init(color: canvasColor, location: 0.80)
                        ], startPoint: .top, endPoint: .bottom))
                        .allowsHitTesting(false)
                }
            }
        }
        .background(canvasColor)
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
        .navigationTitle("")
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar {
            if (!tabItems.isEmpty || !search.isEmpty) && groupedVisible.count > 1 {
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu {
                        Picker("Sort By", selection: $sortBy) {
                            Text("Title (A–Z)").tag("title")
                            Text("Recently Added").tag("recent")
                            Text("Highest Rated").tag("rating")
                            Text("Release Year").tag("year")
                            Text("Shortest First").tag("duration")
                            Text("Resolution (4K First)").tag("resolution")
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

                    if !library.upNextQueue.isEmpty {
                        Button { queueOpen.toggle() } label: {
                            Image(systemName: "list.and.film")
                        }
                        .help("Up Next Queue (\(library.upNextQueue.count))")
                        .popover(isPresented: $queueOpen) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("Up Next").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    Spacer()
                                    Button("Clear") { library.clearQueue(); queueOpen = false }
                                        .buttonStyle(.plain).font(.caption).foregroundStyle(.orange)
                                }
                                ForEach(library.upNextQueue) { qFilm in
                                    HStack(spacing: 8) {
                                        Button {
                                            queueOpen = false
                                            library.play(qFilm)
                                        } label: {
                                            Text(library.info[qFilm.id]?.title ?? qFilm.title)
                                                .lineLimit(1)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)
                                        Button { library.removeFromQueue(qFilm) } label: {
                                            Image(systemName: "xmark").font(.caption2).foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(14)
                            .frame(width: 240)
                        }
                    }

                    if !library.privateFolders.isEmpty {
                        Button {
                            library.togglePrivateFoldersLock()
                        } label: {
                            Image(systemName: library.privateFoldersUnlocked ? "lock.open" : "lock.fill")
                                .foregroundStyle(library.privateFoldersUnlocked ? amber : .primary)
                        }
                        .help(library.privateFoldersUnlocked ? "Lock Private Folders" : "Unlock Private Folders with Touch ID")
                    }

                    Menu {
                        ForEach(library.profiles) { prof in
                            Button {
                                library.switchProfile(to: prof.id)
                            } label: {
                                if library.activeProfileID == prof.id {
                                    Label(prof.name, systemImage: "checkmark")
                                } else {
                                    Text(prof.name)
                                }
                            }
                        }
                        Divider()
                        Button {
                            statsOpen = true
                        } label: {
                            Label("Watch Stats…", systemImage: "chart.bar.xaxis")
                        }
                        Button {
                            newProfileName = ""
                            addProfileOpen = true
                        } label: {
                            Label("Add Profile…", systemImage: "person.badge.plus")
                        }
                        if library.activeProfileID != "default" && library.activeProfileID != "guest" {
                            Button(role: .destructive) {
                                library.removeProfile(library.activeProfileID)
                            } label: {
                                Label("Delete \"\(library.activeProfile.name)\"", systemImage: "trash")
                            }
                        }
                    } label: {
                        ProfileAvatarCircle(profile: library.activeProfile, size: 22)
                            .rotation3DEffect(.degrees(profileFlipAngle), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
                    }
                    .help("Profile: \(library.activeProfile.name)")
                    .onChange(of: library.activeProfileID) { _, _ in
                        withAnimation(.spring(response: 0.48, dampingFraction: 0.72)) {
                            profileFlipAngle += 360
                        }
                    }
                }
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }

            if !tabItems.isEmpty || !search.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    MavloSearchField(query: $search).frame(width: 204)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .onKeyPress(.leftArrow) {
            stepSelection(by: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            stepSelection(by: 1)
            return .handled
        }
        .onAppear {
            if library.initialScanDone && !seededKnownIDs {
                knownFilmIDs = Set(library.films.map(\.id))
                seededKnownIDs = true
            }
            if !library.films.isEmpty {
                preloadLibraryAssets(library.films)
            }
        }
        .onChange(of: library.initialScanDone) { _, done in
            if done && !seededKnownIDs {
                knownFilmIDs = Set(library.films.map(\.id))
                seededKnownIDs = true
            }
            if done && !library.films.isEmpty {
                preloadLibraryAssets(library.films)
            }
        }
        .onChange(of: library.films) { _, updated in
            let nextIDs = Set(updated.map(\.id))
            guard seededKnownIDs else {
                if library.initialScanDone {
                    knownFilmIDs = nextIDs
                    seededKnownIDs = true
                }
                return
            }
            let added = nextIDs.subtracting(knownFilmIDs)
            knownFilmIDs = nextIDs
            if !added.isEmpty {
                newlyAddedIDs.formUnion(added)
                let addedFilms = updated.filter { added.contains($0.id) }
                preloadLibraryAssets(addedFilms + updated)
                Task {
                    try? await Task.sleep(for: .milliseconds(1400))
                    newlyAddedIDs.subtract(added)
                }
            }
        }
        .onChange(of: visible) { _, list in
            if let first = list.first, !list.contains(where: { $0 == library.selected }) { library.select(first) }
        }
        .sheet(item: $artworkPickerFilm) { target in
            ArtworkPickerSheet(library: library, film: target)
        }
        .sheet(isPresented: $statsOpen) {
            WatchStatsSheet(library: library)
        }
        .alert("New Viewer Profile", isPresented: $addProfileOpen) {
            TextField("Name", text: $newProfileName)
            Button("Create") { library.addProfile(name: newProfileName) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Keeps watch progress and ratings separate without touching your primary profile or Trakt.")
        }
        .confirmationDialog(
            pendingDelete.first?.isRemote == true
                ? "Remove \"\(pendingDeleteTitle)\" from Mavlo?"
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
    @AppStorage("enableNativeAppleHDR") var enableNativeAppleHDR = true
    @AppStorage("enableGpuNext") var enableGpuNext = false
    @AppStorage("enableCinemaUpscaling") var enableCinemaUpscaling = false
    @AppStorage("enableIVTC") var enableIVTC = false
    @AppStorage("blackoutOtherScreens") var blackoutOtherScreens = true
    @AppStorage("enableSkipSegments") var enableSkipSegments = true
    @AppStorage("autoSkipIntro") var autoSkipIntro = false
    @AppStorage("autoplayNextEpisode") var autoplayNextEpisode = true
    @AppStorage("autoSkipCredits") var autoSkipCredits = false
    @AppStorage("autoPiPOnBackground") var autoPiPOnBackground = false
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
    @AppStorage("headphoneSpatialMode") var headphoneSpatialMode = "off"
    @AppStorage("enableLoudnessNorm") var enableLoudnessNorm = false
    @AppStorage("lpcmLfeBoost") var lpcmLfeBoost = 0
    @AppStorage("enableCloudSync") var enableCloudSync = true
    @AppStorage("audioLanguage") var audioLanguage = "eng,en"
    @AppStorage("language") var language = "eng,en"
    @AppStorage("size") var size = 28
    @AppStorage("subPlacementMode") var subPlacementMode = "screen"
    @AppStorage("subPosPercentPicture") var subPosPicture = 4.0
    @AppStorage("subPosPercentScreen") var subPosScreen = 5.0
    @AppStorage("subBackdrop") var subBackdrop = false
    @AppStorage("hideSubs") var hide = false
    @AppStorage("smartForcedSubs") var smartForcedSubs = false
    @State var audioDevices = [CoreAudioDevice]()
    @State var activeDisplayLUT = ""
    @State var activeAutoEQName = ""
    @State var activeSOFAName = ""
    @State var speakerEngineStatus = ""
    @State var showProPicture = false
    @State var showProAudio = false
    @State var token = ""
    @State var omdb = ""
    @State var omdbStatus = ""
    @State var omdbTesting = false
    @State var client = defaults.string(forKey: "client") ?? ""
    @State var newServerKind: MediaServer.Kind = .jellyfin
    @State var newServerName = ""
    @State var newServerURL = ""
    @State var newServerKey = ""
    @StateObject private var lanDiscovery = LANDiscoveryBrowser()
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

    private var activeSubPosPercent: Double {
        subPlacementMode == "picture" ? subPosPicture : subPosScreen
    }

    private var activeSubPosBinding: Binding<Double> {
        Binding(
            get: { subPlacementMode == "picture" ? subPosPicture : subPosScreen },
            set: { val in
                let clamped = min(100, max(0, val.rounded()))
                if subPlacementMode == "picture" { subPosPicture = clamped }
                else { subPosScreen = clamped }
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

    private func optionToggle(_ title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var pictureTab: some View {
        let displaySnap = AutomaticDeviceEnvironment.currentDisplay(for: NSApp.mainWindow?.screen)
        return Form {
            Section {
                Picker("Room brightness", selection: $hdrBrightness) {
                    Text("Auto").tag("auto")
                    Text("Dark Room").tag("dim")
                    Text("Bright Room").tag("bright")
                }
                .pickerStyle(.segmented)
                optionToggle(
                    "Match movie frame rate",
                    subtitle: "Syncs your TV or projector to 24 fps movies to eliminate stutter on slow pans.",
                    isOn: $matchRefreshRate
                )
                optionToggle(
                    "Motion smoothing",
                    subtitle: "Blends frames for extra smoothness. Keep off for the authentic cinema look.",
                    isOn: $motionSmoothing
                )
                optionToggle(
                    "Sharpen 1080p for 4K screens",
                    subtitle: "Uses Apple Silicon MetalFX to gently crisp up HD movies on 4K displays.",
                    isOn: $enableCinemaUpscaling
                )
                optionToggle(
                    "Dim other screens in full screen",
                    subtitle: "Turns extra monitors black so stray light doesn't wash out a dark room.",
                    isOn: $blackoutOtherScreens
                )
            } header: {
                Text("Picture")
            } footer: {
                Text("HDR color, 4:4:4 chroma precision, 4K-to-1080p downscaling, and display detection are tuned automatically under the hood.")
            }

            Section("Playback") {
                Toggle("Show Skip Intro & Credits buttons", isOn: $enableSkipSegments)
                Toggle("Auto-skip intros & recaps", isOn: $autoSkipIntro)
                Toggle("Autoplay next episode when finished", isOn: $autoplayNextEpisode)
                Toggle("Auto-skip credits for next episode (Binge Mode)", isOn: $autoSkipCredits)
                optionToggle(
                    "Automatic Picture in Picture",
                    subtitle: "Switches to PiP when Mavlo leaves view and returns when the full window is back in view.",
                    isOn: $autoPiPOnBackground
                )
            }

            Section("Widescreen & Ambient") {
                optionToggle(
                    "Remove constant black bars",
                    subtitle: "Crops fixed letterbox bars while keeping full-frame and IMAX scenes untouched.",
                    isOn: Binding(get: { !keepBlackBars }, set: { keepBlackBars = !$0 })
                )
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

            Section {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { showProPicture.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showProPicture ? 90 : 0))
                            .frame(width: 12)
                        Text("Advanced (Pro)")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showProPicture {
                    optionToggle(
                        "Native Apple Dolby Vision & HDR10+",
                        subtitle: "Uses macOS's built-in HDR display engine on supported XDR screens and HDR TVs.",
                        isOn: $enableNativeAppleHDR
                    )
                    optionToggle(
                        "4K Blu-ray Dual-Layer HDR Engine",
                        subtitle: "Experimental renderer (libplacebo / Vulkan gpu-next) for dual-layer Blu-ray Dolby Vision Profile 7 FEL & per-frame HDR10+.",
                        isOn: $enableGpuNext
                    )
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Display Calibration Pattern (SMPTE PLUGE)")
                            Text("Visually dial in TV or projector black level, white clipping, and overscan.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Open Pattern…") { calibrationOpen = true }
                            .controlSize(.small)
                    }
                    optionToggle(
                        "Fix Old DVD & TV Motion",
                        subtitle: "Restores 29.97 fps interlaced DVD or broadcast rips back to smooth 24 fps film (IVTC).",
                        isOn: $enableIVTC
                    )
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Display color calibration (.cube LUT)")
                            Text(activeDisplayLUT.isEmpty
                                 ? "Optional calibration file for projectors or studio monitors."
                                 : URL(fileURLWithPath: activeDisplayLUT).lastPathComponent)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !activeDisplayLUT.isEmpty {
                            Button("Clear") {
                                CinemaShaderCatalog.saveLUTPath(nil, for: displaySnap.displayID)
                                activeDisplayLUT = ""
                            }
                        }
                        Button("Load .cube…") {
                            let panel = NSOpenPanel()
                            panel.allowedContentTypes = [UTType(filenameExtension: "cube")].compactMap { $0 }
                            if panel.runModal() == .OK, let url = panel.url {
                                CinemaShaderCatalog.saveLUTPath(url.path, for: displaySnap.displayID)
                                activeDisplayLUT = url.path
                            }
                        }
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
                VStack(alignment: .leading, spacing: 6) {
                    Text("Sound output")
                    Picker("Sound output", selection: $audioMode) {
                        Text("Automatic").tag("auto")
                        Text("Home Theater (HDMI)").tag("bitstream")
                        Text("Standard / Spatial").tag("pcm")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                Picker("Output device", selection: $preferredAudioDevice) {
                    Text("Automatic (Follow Mac)").tag("auto")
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
                optionToggle(
                    "Spatial Audio for AirPods",
                    subtitle: "Delivers 3D surround sound and Dolby Atmos with head tracking on AirPods & Beats.",
                    isOn: $enableSpatialAudio
                )
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("3D sound for wired headphones")
                        Spacer()
                        Picker("3D sound for wired headphones", selection: $headphoneSpatialMode) {
                            Text("Off").tag("off")
                            Text("Subtle").tag("crossfeed")
                            Text("Cinema Room").tag("cinema")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 280)
                    }
                    Text("Makes wired headphones sound like speakers in a room instead of inside your head.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                optionToggle(
                    "Keep movie volumes consistent",
                    subtitle: "Evens out quiet and loud movies automatically without squashing action scenes.",
                    isOn: $enableLoudnessNorm
                )
            } header: {
                Text("Audio")
            } footer: {
                Text("Automatically sends Dolby Atmos to HDMI soundbars/receivers, lossless surround to eARC, and studio-grade audio to AirPods, headphones, and USB DACs.")
            }

            Section {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { showProAudio.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showProAudio ? 90 : 0))
                            .frame(width: 12)
                        Text("Advanced Audio (Pro)")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showProAudio {
                    optionToggle(
                        "Exclusive USB DAC mode",
                        subtitle: "Sends bit-perfect audio straight to USB/Thunderbolt DACs (mutes other Mac apps while playing).",
                        isOn: $enableDACIntegerMode
                    )
                    if let dev = activeRoute.device, dev.isDigitalVideoAudio && dev.midiChannels >= 6 {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker("Soundbar bass boost (LPCM)", selection: $lpcmLfeBoost) {
                                Text("0 dB (Default)").tag(0)
                                Text("+5 dB").tag(5)
                                Text("+10 dB").tag(10)
                            }
                            Text("Adds extra subwoofer punch if your soundbar sounds quiet on non-Dolby surround tracks.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if headphoneSpatialMode == "cinema" {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Custom 3D Headphone Profile (.sofa)")
                                Text(activeSOFAName.isEmpty ? "Built-In Cinema Room" : activeSOFAName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !activeSOFAName.isEmpty {
                                Button("Built-In") {
                                    CinemaShaderCatalog.saveSOFAPath(nil)
                                    activeSOFAName = ""
                                }
                            }
                            Button("Load .sofa…") {
                                let panel = NSOpenPanel()
                                panel.allowedContentTypes = [UTType(filenameExtension: "sofa")].compactMap { $0 }
                                if panel.runModal() == .OK, let url = panel.url {
                                    CinemaShaderCatalog.saveSOFAPath(url.path)
                                    activeSOFAName = url.lastPathComponent
                                }
                            }
                        }
                    }
                    if let dev = activeRoute.device, dev.isHeadphones && !dev.isAirPods {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Headphone EQ Profile (\(dev.name))")
                                Text(activeAutoEQName.isEmpty ? "Import an AutoEQ / EqualizerAPO .txt tuning file." : activeAutoEQName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !activeAutoEQName.isEmpty {
                                Button("Clear") {
                                    AutoEQStore.save(nil, forDeviceUID: dev.uid)
                                    activeAutoEQName = ""
                                }
                            }
                            Button("Import .txt…") {
                                let panel = NSOpenPanel()
                                panel.allowedContentTypes = [.plainText]
                                if panel.runModal() == .OK, let url = panel.url,
                                   let text = try? String(contentsOf: url, encoding: .utf8),
                                   let parsed = AutoEQStore.parseEqualizerAPO(text, name: url.deletingPathExtension().lastPathComponent) {
                                    AutoEQStore.save(parsed, forDeviceUID: dev.uid)
                                    activeAutoEQName = "\(parsed.name) (\(parsed.bandCount) bands)"
                                }
                            }
                        }
                    }
                }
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
                        step: 1,
                        stops: [28]
                    )
                    Text("\(size) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .trailing)
                }
                HStack(spacing: 12) {
                    Text(subPlacementMode == "picture"
                         ? "Height in picture"
                         : (subPlacementMode == "speaker" ? "Fallback height" : "Vertical position"))
                    LiquidSlider(
                        value: activeSubPosBinding,
                        range: 0...100,
                        step: 1,
                        stops: [subPlacementMode == "picture" ? 4.0 : 5.0]
                    )
                    Text("\(Int(activeSubPosPercent.rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .trailing)
                }
                Toggle("Readable dark backdrop", isOn: $subBackdrop)
                Toggle("Auto-download missing subtitles", isOn: $autoFetchMissingSubs)
                optionToggle(
                    "Auto-sync to voices",
                    subtitle: "Automatically lines up text subtitles if they're ahead or behind speech.",
                    isOn: Binding(get: { !disableAutoSyncSubs }, set: { disableAutoSyncSubs = !$0 })
                )
                optionToggle(
                    "Forced-only when audio matches language",
                    subtitle: "Keeps only forced captions when dialogue matches your language, and enables full subs on foreign audio.",
                    isOn: $smartForcedSubs
                )
                Toggle("Start with subtitles off", isOn: $hide)
            } header: {
                Text("Subtitles")
            } footer: {
                Text(
                    subPlacementMode == "speaker"
                        ? "Follows whoever is speaking on screen (\(speakerEngineStatus.isEmpty ? "Vision + Audio-Visual Sync" : speakerEngineStatus)). Fallback height spans 0% (bottom) to 100% (top). Changes made during a movie save only for that title."
                        : (subPlacementMode == "picture"
                            ? "Positioned inside the movie frame from 0% (bottom) to 100% (top). Changes made during a movie save only for that title."
                            : "Measured from 0% (bottom of screen) to 100% (top of screen). Changes made during a movie save only for that title.")
                )
            }
        }
        .formStyle(.grouped)
    }

    @State private var addProfileNameSettings = ""
    @State private var editingAvatarProfileID: String? = nil
    @State private var calibrationOpen = false

    private var accountsTab: some View {
        Form {
            Section {
                ForEach(library.profiles) { prof in
                    HStack(spacing: 12) {
                        Button {
                            editingAvatarProfileID = prof.id
                        } label: {
                            ProfileAvatarCircle(profile: prof, size: 34)
                                .overlay(
                                    Circle().strokeBorder(library.activeProfileID == prof.id ? amber : .white.opacity(0.18),
                                                          lineWidth: library.activeProfileID == prof.id ? 2 : 0.8)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Choose avatar or import photo")
                        .popover(isPresented: Binding(
                            get: { editingAvatarProfileID == prof.id },
                            set: { if !$0 { editingAvatarProfileID = nil } }
                        )) {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Choose Avatar").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 10)], spacing: 10) {
                                    ForEach(ViewerProfile.presets) { preset in
                                        let selected = prof.avatarImagePath == nil && prof.effectivePreset.id == preset.id
                                        Button {
                                            library.setProfilePreset(prof.id, presetID: preset.id)
                                            editingAvatarProfileID = nil
                                        } label: {
                                            Image(nsImage: ProfileAvatarRenderer.image(for: preset, size: 64))
                                                .resizable()
                                                .renderingMode(.original)
                                                .frame(width: 44, height: 44)
                                                .clipShape(Circle())
                                                .overlay(
                                                    Circle().strokeBorder(selected ? amber : .clear, lineWidth: 2.5)
                                                )
                                        }
                                        .buttonStyle(.plain)
                                        .help(preset.name)
                                    }
                                }
                                Divider()
                                Button {
                                    editingAvatarProfileID = nil
                                    library.importProfileAvatar(for: prof.id)
                                } label: {
                                    Label("Import Custom Photo…", systemImage: "photo.badge.plus")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(14)
                            .frame(width: 244)
                        }

                        if prof.isGuest {
                            Text(prof.name)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            TextField("Profile Name", text: Binding(
                                get: { prof.name },
                                set: { library.renameProfile(prof.id, to: $0) }
                            ))
                            .textFieldStyle(.roundedBorder)
                        }

                        if library.activeProfileID == prof.id {
                            Text("Active")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(amber)
                        } else {
                            Button("Switch") { library.switchProfile(to: prof.id) }
                                .controlSize(.small)
                        }

                        if prof.id != "default" && prof.id != "guest" {
                            Button(role: .destructive) {
                                library.removeProfile(prof.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                HStack {
                    TextField("New profile name…", text: $addProfileNameSettings)
                        .onSubmit {
                            library.addProfile(name: addProfileNameSettings)
                            addProfileNameSettings = ""
                        }
                    Button("Add Profile") {
                        library.addProfile(name: addProfileNameSettings)
                        addProfileNameSettings = ""
                    }
                    .disabled(addProfileNameSettings.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("Viewer Profiles")
            } footer: {
                Text("Rename your primary profile, import custom avatar photos, or switch to Guest so visitors never affect your watch history or Trakt.")
            }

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
                        if omdbTesting { MavloLoader(size: 16) }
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
                        Button("Sync History") {
                            library.syncTraktNow()
                        }
                    } else {
                        Button("Connect Trakt") {
                            client = client.trimmingCharacters(in: .whitespacesAndNewlines)
                            if save() {
                                Task {
                                    await trakt.connect(authentication)
                                    if trakt.connected { library.syncTraktNow() }
                                }
                            }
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
                            let isLocked = library.privateFolders.contains(root)
                            Button {
                                library.togglePrivateFolder(root)
                            } label: {
                                Image(systemName: isLocked ? "lock.fill" : "lock.open")
                                    .foregroundStyle(isLocked ? amber : .secondary)
                            }
                            .buttonStyle(.borderless)
                            .help(isLocked ? "Remove Touch ID lock" : "Require Touch ID to show this folder")
                            Button(role: .destructive) { library.remove(root) } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove folder")
                        }
                    }
                }
                HStack {
                    Button("Add Folder…", action: library.browseFolders)
                    Button("Add Files…", action: library.browse)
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
                if !lanDiscovery.devices.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Discovered on Local Network").font(.caption).foregroundStyle(.secondary)
                        ForEach(lanDiscovery.devices) { dev in
                            HStack {
                                Image(systemName: "wifi").foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(dev.name).font(.subheadline)
                                    Text("\(dev.kind.rawValue) · \(dev.suggestedURL)")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Use") {
                                    newServerKind = dev.kind
                                    newServerName = dev.name
                                    newServerURL = dev.suggestedURL
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(.vertical, 2)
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
                LabeledContent("Play / Pause (Hold: 2× Speed)", value: "Space")
                LabeledContent("Seek ±10 s / ±5 s", value: "← → / ⇧← ⇧→")
                LabeledContent("Scrub / Volume", value: "Trackpad Swipe / ↑ ↓")
                LabeledContent("Chapters", value: "K")
                LabeledContent("What Did They Say? (-10s)", value: "W")
                LabeledContent("Frame Step", value: ", / .")
                LabeledContent("A-B Scene Loop", value: "L")
                LabeledContent("Skip Intro / Credits", value: "Tab")
                LabeledContent("Next Episode", value: "N")
                LabeledContent("Picture in Picture", value: "P")
                LabeledContent("Float Window on Top", value: "T")
                LabeledContent("Zoom to Fill", value: "E")
                LabeledContent("Screenshot / Copy Text", value: "C / ⇧C")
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
            let disp = AutomaticDeviceEnvironment.currentDisplay(for: NSApp.mainWindow?.screen)
            activeDisplayLUT = CinemaShaderCatalog.lutPath(for: disp.displayID) ?? ""
            activeSOFAName = CinemaShaderCatalog.sofaPath().map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
            let route = CoreAudioProbe.resolveRoute(mode: audioMode, preferredDeviceName: preferredAudioDevice)
            if let dev = route.device, let eq = AutoEQStore.profile(forDeviceUID: dev.uid) {
                activeAutoEQName = "\(eq.name) (\(eq.bandCount) bands)"
            } else {
                activeAutoEQName = ""
            }
            token = Vault.read("tmdb")
            omdb = Vault.read("omdb")
            client = defaults.string(forKey: "client") ?? ""
            lanDiscovery.start()
            Task {
                library.cloudSyncStatus = await CloudSyncManager.shared.statusLabel()
                speakerEngineStatus = await CoreMLActiveSpeakerEngine.shared.statusLabel()
            }
        }
        .sheet(isPresented: $calibrationOpen) {
            SMPTECalibrationView()
        }
        .onDisappear {
            lanDiscovery.stop()
            _ = save()
        }
    }
}

@MainActor
final class MavloAppDelegate: NSObject, NSApplicationDelegate {
    static weak var sharedLibrary: Library?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in Self.sharedLibrary?.lockPrivateFolders() }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for win in sender.windows {
            for sheet in win.sheets {
                win.endSheet(sheet)
            }
        }
        Self.sharedLibrary?.playback?.close()
        NightShiftGuard.shared.restore()
        DockLiquidIcon.clear()
        return .terminateNow
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let library = Self.sharedLibrary else { return nil }
        let menu = NSMenu(title: "Mavlo")
        if let active = library.playback {
            let playItem = NSMenuItem(
                title: active.paused ? "Resume Playback" : "Pause Playback",
                action: #selector(toggleActivePlayback),
                keyEquivalent: ""
            )
            playItem.target = self
            menu.addItem(playItem)
            menu.addItem(.separator())
        }
        let recents = library.recentFilms(limit: 3)
        if !recents.isEmpty {
            let header = NSMenuItem(title: "Quick Resume", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for film in recents {
                let name = library.info[film.id]?.title ?? library.info[film.id]?.name ?? film.title
                let prog = Int((library.progress[film.id] ?? 0).rounded())
                let suffix = prog >= 95 ? " · Watched" : (prog > 0 ? " · \(prog)%" : "")
                let item = NSMenuItem(title: "\(name)\(suffix)", action: #selector(resumeRecent(_:)), keyEquivalent: "")
                item.representedObject = film.id
                item.target = self
                menu.addItem(item)
            }
        }
        return menu.items.isEmpty ? nil : menu
    }

    @objc private func toggleActivePlayback() {
        Self.sharedLibrary?.playback?.togglePlayPause()
    }

    @objc private func resumeRecent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let library = Self.sharedLibrary,
              let film = library.films.first(where: { $0.id == id }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let current = library.playback, current.film != film {
            current.close()
        }
        if !library.playing {
            library.play(film)
        }
    }
}

@main
struct Mavlo: App {
    @NSApplicationDelegateAdaptor(MavloAppDelegate.self) private var appDelegate
    @StateObject private var library = Library()
    @State private var splashVisible = true
    @State private var openURLSheetOpen = false
    @State private var streamURLInput = ""
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ZStack {
                if let playback = library.playback {
                    Screening(player: playback).id(playback.film.id)
                } else {
                    Home(library: library)
                }
                if splashVisible {
                    LaunchSplashView(isReady: library.initialScanDone) { splashVisible = false }
                        .zIndex(10)
                }
            }
            .frame(minWidth: 800, minHeight: 500)
            .navigationTitle("")
            .background(WindowTitleHider().allowsHitTesting(false))
            .task {
                MavloAppDelegate.sharedLibrary = library
                try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                if !library.initialScanDone { library.scan() }
            }
            .onChange(of: scenePhase) { _, phase in if phase == .active { library.rescanIfNeeded() } }
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String { library.openFromSpotlight(id: id) }
            }
            .onOpenURL { url in
                if url.isFileURL { library.openDropped(urls: [url]) }
                else if url.scheme?.lowercased() == "mavlo" { library.openDeepLink(url: url) }
                else { library.playStream(url: url) }
            }
            .dropDestination(for: URL.self) { urls, _ in library.openDropped(urls: urls); return !urls.isEmpty }
            .alert("Open Stream or Video URL", isPresented: $openURLSheetOpen) {
                TextField("https://… (Direct stream, HLS, or YouTube)", text: $streamURLInput)
                Button("Play") {
                    let trimmed = streamURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let url = URL(string: trimmed) {
                        library.playStream(url: url)
                    }
                    streamURLInput = ""
                }
                Button("Cancel", role: .cancel) { streamURLInput = "" }
            } message: {
                Text("Plays direct video/HLS URLs, or YouTube & web links automatically when yt-dlp is installed.")
            }
        }
        .defaultSize(width: 1200, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Movies or Folders…") { library.browse() }.keyboardShortcut("o", modifiers: .command)
                Button("Open Stream or URL…") { openURLSheetOpen = true }.keyboardShortcut("u", modifiers: .command)
                Button("Rescan Library") { library.scan() }.keyboardShortcut("r", modifiers: .command)
                if !library.privateFolders.isEmpty {
                    Button("Lock Private Folders") { library.panicLockPrivateFolders() }
                        .keyboardShortcut("l", modifiers: [.command, .shift])
                }
            }
        }
        Settings { Preferences(library: library, trakt: library.trakt) }
    }
}
