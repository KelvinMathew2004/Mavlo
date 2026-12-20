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

        pill
            .fill(Color.white.opacity(disabled ? 0.45 : 0.98))
            .shadow(color: .black.opacity(hovering || dragging ? 0.42 : 0.30), radius: hovering || dragging ? 4 : 3, y: 1.2)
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
    var accessibilityTitle = "Adjustment"
    var accessibilityUnit = ""
    var onChange: ((Double) -> Void)? = nil

    @State private var hovering = false
    @State private var dragging = false
    @FocusState private var keyboardFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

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
        let next = range.lowerBound + ratio * (range.upperBound - range.lowerBound)
        commit(next, snap: true)
    }

    private func commit(_ value: Double, snap: Bool = false) {
        guard !disabled else { return }
        var next = value
        if snap, !stops.isEmpty {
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
        if abs(next - self.value) > 1e-6 {
            self.value = next
            onChange?(next)
        }
    }

    private func adjust(_ direction: Int) {
        commit(AccessibilityValues.adjusted(value, in: range,
            step: step ?? max(0.01, (range.upperBound - range.lowerBound) / 100), direction: direction))
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let pill = Capsule()
            let active = hovering || dragging || keyboardFocused
            let h = active && !disabled ? trackHeight + 1.5 : trackHeight
            let usable = max(1, w - thumbWidth)
            let thumbX = thumbWidth / 2 + usable * fraction
            let fillW = max(h, thumbX)

            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    pill.fill(Color.white.opacity(disabled ? 0.10 : (contrast == .increased ? 0.30 : (active ? 0.22 : 0.16))))
                    if fillW > 0 {
                        LiquidFill(leadingGlow: !disabled)
                            .opacity(disabled ? 0.35 : 1.0)
                            .frame(width: fillW)
                            .shadow(color: amber.opacity(disabled ? 0 : 0.45), radius: 4, x: 1)
                    }
                }
                .frame(height: h)
                .clipShape(pill)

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
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
        }
        .frame(height: compact ? 18 : 22)
        .opacity(disabled ? 0.55 : 1.0)
        .focusable(!disabled)
        .focusEffectDisabled()
        .focused($keyboardFocused)
        .onKeyPress(.leftArrow) { adjust(-1); return .handled }
        .onKeyPress(.rightArrow) { adjust(1); return .handled }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { value }, set: { commit($0) }), in: range,
                   step: step ?? max(0.01, (range.upperBound - range.lowerBound) / 100)) {
                Text(accessibilityTitle)
            }
            .accessibilityValue("\(value.formatted(.number.precision(.fractionLength(0...2))))\(accessibilityUnit)")
            .disabled(disabled)
        }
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

/// High-resolution smooth curved liquid surface used to fill the hollow glass Mavlo play-triangle tube.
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
        let clamped = max(0, min(1.12, progress))
        let baseY = rect.height * (1.0 - clamped)
        let topDamp = 1.0 - min(1.0, max(0.0, (clamped - 0.84) / 0.20))
        let botDamp = min(1.0, clamped / 0.12)
        let waveAmp = amplitude * topDamp * botDamp
        let steps = 96

        var pts = [CGPoint]()
        pts.reserveCapacity(steps + 1)
        for i in 0...steps {
            let norm = CGFloat(i) / CGFloat(steps)
            let x = rect.width * norm
            let y = baseY
                + sin(norm * .pi * 2.3 + phase) * waveAmp
                + cos(norm * .pi * 4.1 - phase * 1.25) * (waveAmp * 0.36)
            pts.append(CGPoint(x: x, y: y))
        }

        var path = Path()
        path.move(to: CGPoint(x: 0, y: rect.height))
        path.addLine(to: pts[0])
        for i in 1..<pts.count {
            let prev = pts[i - 1]
            let cur = pts[i]
            let mid = CGPoint(x: (prev.x + cur.x) * 0.5, y: (prev.y + cur.y) * 0.5)
            path.addQuadCurve(to: mid, control: prev)
        }
        if let last = pts.last { path.addLine(to: last) }
        path.addLine(to: CGPoint(x: rect.width, y: rect.height))
        path.closeSubpath()
        return path
    }
}

/// Smooth 120fps Mavlo launch screen with dual-depth rising liquid inside the hollow play-triangle tube.
private struct LaunchSplashView: View {
    let isReady: Bool
    let onFinished: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var startDate = Date()
    @State private var revealStarted = false
    @State private var bgOpacity: Double = 1.0
    @State private var logoScale: CGFloat = 0.88
    @State private var logoOpacity: Double = 1.0

    private func triggerRevealIfReady() {
        guard !revealStarted, isReady else { return }
        let elapsed = Date().timeIntervalSince(startDate)
        guard elapsed >= 1.95 else { return }
        revealStarted = true
        withAnimation(.easeInOut(duration: 0.48)) {
            bgOpacity = 0.0
        }
        withAnimation(.easeIn(duration: 0.42)) {
            logoScale = 1.14
            logoOpacity = 0.0
        }
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            onFinished()
        }
    }

    private func smoothEaseInOut(_ t: Double) -> Double {
        let c = min(1.0, max(0.0, t))
        return c < 0.5 ? (4.0 * c * c * c) : (1.0 - pow(-2.0 * c + 2.0, 3.0) / 2.0)
    }

    var body: some View {
        let isDark = (colorScheme == .dark)
        TimelineView(.animation) { timeline in
            let elapsed = max(0, timeline.date.timeIntervalSince(startDate))
            let easedFill = smoothEaseInOut(elapsed / 1.65)
            let fillLevel = CGFloat(easedFill * 1.10)
            let phase = CGFloat(elapsed * 4.4)
            let activeScale: CGFloat = revealStarted ? logoScale : (0.88 + 0.12 * CGFloat(easedFill))

            let logoSize: CGFloat = 216
            let tubeWidth: CGFloat = logoSize * 0.148
            let tubeStyle = StrokeStyle(lineWidth: tubeWidth, lineCap: .round, lineJoin: .round)
            let liquidStyle = StrokeStyle(lineWidth: tubeWidth * 0.90, lineCap: .round, lineJoin: .round)

            ZStack {
                (isDark ? Color(red: 0.098, green: 0.100, blue: 0.108) : Color(nsColor: .windowBackgroundColor))
                    .ignoresSafeArea()
                    .opacity(bgOpacity)

                ZStack {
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

                    ZStack {
                        // Subtle translucent back-wave for 3D fluid parallax depth
                        Color(red: 1.00, green: 0.58, blue: 0.10)
                            .opacity(0.45)
                            .mask(LiquidWaveShape(progress: fillLevel + 0.015, phase: -phase * 0.85 + 1.4, amplitude: 7.0))

                        // Main foreground liquid surface
                        LinearGradient(
                            colors: [
                                Color(red: 0.98, green: 0.28, blue: 0.00),
                                Color(red: 1.00, green: 0.46, blue: 0.00),
                                Color(red: 1.00, green: 0.65, blue: 0.08)
                            ],
                            startPoint: .bottomLeading,
                            endPoint: .topTrailing
                        )
                        .mask(LiquidWaveShape(progress: fillLevel, phase: phase, amplitude: 8.5))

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
                            .mask(LiquidWaveShape(progress: fillLevel, phase: phase, amplitude: 8.5))

                        PlayTriangleShape()
                            .stroke(
                                Color(red: 0.62, green: 0.10, blue: 0.00).opacity(0.42),
                                style: StrokeStyle(lineWidth: tubeWidth * 0.30, lineCap: .round, lineJoin: .round)
                            )
                            .offset(x: -3.5, y: 6.0)
                            .blur(radius: 5.0)
                            .blendMode(.multiply)
                            .mask(LiquidWaveShape(progress: fillLevel, phase: phase, amplitude: 8.5))
                    }
                    .mask(PlayTriangleShape().stroke(style: liquidStyle))
                }
                .frame(width: logoSize, height: logoSize)
                .drawingGroup()
                .scaleEffect(activeScale)
                .opacity(logoOpacity)
            }
        }
        .allowsHitTesting(!revealStarted)
        .task {
            try? await Task.sleep(for: .milliseconds(1980))
            triggerRevealIfReady()
            try? await Task.sleep(for: .milliseconds(2200))
            if !revealStarted {
                revealStarted = true
                withAnimation(.easeInOut(duration: 0.35)) {
                    bgOpacity = 0.0
                    logoOpacity = 0.0
                }
                try? await Task.sleep(for: .milliseconds(380))
                onFinished()
            }
        }
        .onChange(of: isReady) { _, ready in
            if ready { triggerRevealIfReady() }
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

/// Extracts a darkened prominent cinematic color AND average brightness (0..1) from a backdrop image.
private enum BackdropColorExtractor {
    struct Palette: Sendable {
        let color: Color
        let brightness: Double
    }
    @MainActor private static var cacheMap = [String: Palette]()

    @MainActor
    static func prominentPalette(from image: NSImage, key: String, isDark: Bool) -> Palette {
        let cacheKey = "\(key)|\(isDark ? "d" : "l")"
        if let hit = cacheMap[cacheKey] { return hit }
        let fallback = Palette(color: isDark ? ink : Color(nsColor: .windowBackgroundColor), brightness: 0.35)
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return fallback }
        let w = 24, h = 14
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return fallback }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        var rSum = 0.0, gSum = 0.0, bSum = 0.0, wSum = 0.0
        var fbR = 0.0, fbG = 0.0, fbB = 0.0, fbN = 0.0
        var lumaSum = 0.0
        for i in 0..<(w * h) {
            let o = i * 4
            let r = Double(pixels[o]) / 255.0
            let g = Double(pixels[o + 1]) / 255.0
            let b = Double(pixels[o + 2]) / 255.0
            let mx = max(r, max(g, b))
            let mn = min(r, min(g, b))
            let sat = mx > 0.001 ? (mx - mn) / mx : 0.0
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            lumaSum += luma
            fbR += r; fbG += g; fbB += b; fbN += 1.0
            guard luma > 0.07 && luma < 0.90 else { continue }
            let weight = 0.22 + pow(sat, 1.55) * 3.4
            rSum += r * weight
            gSum += g * weight
            bSum += b * weight
            wSum += weight
        }

        let avgLuma = lumaSum / max(1.0, fbN)
        let avgR = wSum > 0.01 ? (rSum / wSum) : (fbR / max(1, fbN))
        let avgG = wSum > 0.01 ? (gSum / wSum) : (fbG / max(1, fbN))
        let avgB = wSum > 0.01 ? (bSum / wSum) : (fbB / max(1, fbN))

        let ns = NSColor(srgbRed: avgR, green: avgG, blue: avgB, alpha: 1.0)
        var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, alp: CGFloat = 1
        ns.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alp)

        let color: Color
        if isDark {
            let targetSat = min(0.56, max(0.14, sat * 0.76))
            let targetBri = min(0.16, max(0.085, 0.092 + Double(bri) * 0.055))
            color = Color(nsColor: NSColor(hue: hue, saturation: targetSat, brightness: targetBri, alpha: 1.0))
        } else {
            let targetSat = min(0.14, sat * 0.22)
            color = Color(nsColor: NSColor(hue: hue, saturation: targetSat, brightness: 0.94, alpha: 1.0))
        }
        let palette = Palette(color: color, brightness: avgLuma)
        cacheMap[cacheKey] = palette
        return palette
    }
}

private enum HeroBackdropCache {
    @MainActor private static var images = [String: NSImage]()
    @MainActor static func get(_ key: String) -> NSImage? { images[key] }
    @MainActor static func set(_ image: NSImage, for key: String) {
        if images.count > 24 { images.removeAll() }
        images[key] = image
    }
}

private struct HeroBackdrop: View {
    let film: Film
    let remote: String?
    var onColorExtracted: ((Color, Double) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var current: NSImage?
    @State private var previous: NSImage?
    @State private var loadedKey: String
    @State private var morph: CGFloat = 1

    private var targetKey: String { "\(film.id)|\(remote ?? "")" }

    init(film: Film, remote: String?, onColorExtracted: ((Color, Double) -> Void)? = nil) {
        self.film = film
        self.remote = remote
        self.onColorExtracted = onColorExtracted
        let key = "\(film.id)|\(remote ?? "")"
        if let cached = HeroBackdropCache.get(key) {
            _current = State(initialValue: cached)
            _loadedKey = State(initialValue: key)
        } else {
            _current = State(initialValue: nil)
            _loadedKey = State(initialValue: "")
        }
    }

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
            if key == loadedKey, let img = current {
                let pal = BackdropColorExtractor.prominentPalette(from: img, key: key, isDark: colorScheme == .dark)
                onColorExtracted?(pal.color, pal.brightness)
                return
            }
            if let mem = HeroBackdropCache.get(key) {
                loadedKey = key
                let pal = BackdropColorExtractor.prominentPalette(from: mem, key: key, isDark: colorScheme == .dark)
                onColorExtracted?(pal.color, pal.brightness)
                if current == nil {
                    current = mem; morph = 1
                } else {
                    previous = current; current = mem; morph = 0
                    withAnimation(.easeOut(duration: 0.34)) { morph = 1 }
                }
                return
            }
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
            HeroBackdropCache.set(next, for: key)
            loadedKey = key
            let pal = BackdropColorExtractor.prominentPalette(from: next, key: key, isDark: colorScheme == .dark)
            onColorExtracted?(pal.color, pal.brightness)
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
        .onChange(of: colorScheme) { _, _ in
            if let img = current, !loadedKey.isEmpty {
                let pal = BackdropColorExtractor.prominentPalette(from: img, key: loadedKey, isDark: colorScheme == .dark)
                onColorExtracted?(pal.color, pal.brightness)
            }
        }
    }
}

/// Caches alpha-trimmed PNG title logos so invisible transparent borders never distort sizing or spacing.
private enum TrimmedTitleLogoCache {
    @MainActor private static var cacheMap = [String: NSImage]()

    @MainActor
    static func cached(_ key: String) -> NSImage? { cacheMap[key] }

    @MainActor
    static func store(_ img: NSImage, for key: String) { cacheMap[key] = img }

    static func trimTransparentPadding(from data: Data) -> NSImage? {
        guard let nsImg = NSImage(data: data),
              let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = cg.width
        let h = cg.height
        guard w > 4, h > 4 else { return nsImg }

        let bpr = w * 4
        var pixels = [UInt8](repeating: 0, count: h * bpr)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nsImg }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            let row = y * bpr
            for x in 0..<w {
                if pixels[row + x * 4 + 3] > 8 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nsImg }
        let pad = 2
        let rx = max(0, minX - pad)
        let ry = max(0, minY - pad)
        let rw = min(w - rx, (maxX - minX + 1) + pad * 2)
        let rh = min(h - ry, (maxY - minY + 1) + pad * 2)
        if rw >= w - 4 && rh >= h - 4 { return nsImg }
        guard let cropped = cg.cropping(to: CGRect(x: rx, y: ry, width: rw, height: rh)) else { return nsImg }
        return NSImage(cgImage: cropped, size: NSSize(width: rw, height: rh))
    }
}

private struct TitleLogo: View {
    let path: String?
    let title: String

    @State private var trimmedImage: NSImage?
    @State private var loading = false
    @State private var failed = false

    init(path: String?, title: String) {
        self.path = path
        self.title = title
        if let path, !path.isEmpty {
            let resolved = path.lowercased().hasSuffix(".svg") ? String(path.dropLast(4)) + ".png" : path
            _trimmedImage = State(initialValue: TrimmedTitleLogoCache.cached(resolved))
        } else {
            _trimmedImage = State(initialValue: nil)
        }
    }

    private var resolvedPath: String? {
        guard let path, !path.isEmpty else { return nil }
        return path.lowercased().hasSuffix(".svg") ? String(path.dropLast(4)) + ".png" : path
    }

    private var text: some View {
        Text(title)
            .font(.system(size: 48, weight: .bold)).tracking(-1.2)
            .lineLimit(2).minimumScaleFactor(0.55)
    }

    var body: some View {
        Group {
            if let img = trimmedImage {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 440, maxHeight: 112, alignment: .bottomLeading)
                    .shadow(color: .black.opacity(0.65), radius: 10, y: 3)
                    .accessibilityLabel(title)
            } else if loading && resolvedPath != nil && !failed {
                LiquidShimmer(cornerRadius: 12)
                    .frame(width: 240, height: 64)
                    .opacity(0.6)
            } else {
                text
            }
        }
        .task(id: resolvedPath ?? title) {
            failed = false
            guard let key = resolvedPath else {
                trimmedImage = nil
                loading = false
                return
            }
            if let cached = TrimmedTitleLogoCache.cached(key) {
                trimmedImage = cached
                loading = false
                return
            }
            loading = true
            let loadedData: Data? = await {
                if key.hasPrefix("file://"), let u = URL(string: key) {
                    return try? Data(contentsOf: u)
                }
                guard let req = ArtworkRequests.request(key, size: "w500") else { return nil }
                if let cachedResp = ArtworkRequests.session.configuration.urlCache?.cachedResponse(for: req) {
                    return cachedResp.data
                }
                if let (data, resp) = try? await ArtworkRequests.session.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200 {
                    return data
                }
                return nil
            }()
            guard !Task.isCancelled else { return }
            if let data = loadedData {
                let processed = await Task.detached(priority: .userInitiated) {
                    TrimmedTitleLogoCache.trimTransparentPadding(from: data)
                }.value
                guard !Task.isCancelled else { return }
                if let processed {
                    TrimmedTitleLogoCache.store(processed, for: key)
                    trimmedImage = processed
                    loading = false
                    return
                }
            }
            trimmedImage = nil
            loading = false
            failed = true
        }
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
                        } else if frame == nil {
                            LiquidShimmer(cornerRadius: 0)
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
    var showLabels: Bool = false
    var onHoverChange: ((Bool) -> Void)? = nil
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var keyboardFocused: Bool
    @State private var hovering = false

    private var title: String { hit?.title ?? hit?.name ?? film.title }
    private var year: String { String((hit?.release_date ?? hit?.first_air_date ?? film.year).prefix(4)) }
    private var hasPoster: Bool { !(hit?.poster_path ?? "").isEmpty }
    private var fraction: CGFloat { CGFloat(min(1, max(0, progress / 100))) }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                Art(film: film, remote: hit?.poster_path)
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .overlay(alignment: .bottomLeading) {
                        if !showLabels && !hasPoster {
                            LinearGradient(colors: [.clear, .black.opacity(0.84)], startPoint: .top, endPoint: .bottom)
                                .frame(height: 64)
                                .overlay(alignment: .bottomLeading) {
                                    Text(title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(2)
                                        .padding(.horizontal, 9)
                                        .padding(.bottom, fraction > 0 ? 15 : 8)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 11))
                                .allowsHitTesting(false)
                        }
                    }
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
                            .strokeBorder(selected ? amber : borderBase.opacity(keyboardFocused || contrast == .increased ? 0.9 : (hovering ? 0.34 : 0.12)), lineWidth: selected || keyboardFocused ? 2 : 1)
                    }
                    .scaleEffect(hovering && !reduceMotion ? 1.02 : 1.0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)

                if showLabels {
                    Text(title)
                        .font(.subheadline.weight(selected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !year.isEmpty {
                        Text(year)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in hovering = h; onHoverChange?(h) }
        .help(year.isEmpty ? title : "\(title) (\(year))")
        .focused($keyboardFocused)
        .accessibilityLabel([title, year, film.episode != nil ? film.label : "", badgeText ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityValue(AccessibilityValues.progress(progress))
        .accessibilityAddTraits(selected ? .isSelected : [])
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
                            if library.canDownload(ep), OfflineDownloads.shared.entry(serverID: ep.remoteServerID, itemID: ep.remoteItemID) == nil {
                                Button { library.downloadForOffline(ep) } label: {
                                    Label("Download for Offline", systemImage: "arrow.down.circle")
                                }
                            }
                            Divider()
                            Button(role: .destructive) {
                                pendingDelete = [ep]
                                deletePromptOpen = true
                            } label: {
                                Label(ep.isRemote ? "Hide from Library" : "Move Episode to Trash…", systemImage: "trash")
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
            pendingDelete.contains(where: \.isRemote)
                ? "Hide selected server episodes from Mavlo? Local files in the selection will move to Trash."
                : pendingDelete.count > 1
                ? "Move all \(pendingDelete.count) episodes of \"\(showTitle)\" to Trash?"
                : "Move \(pendingDelete.first?.label ?? "this episode") to Trash?",
            isPresented: $deletePromptOpen,
            titleVisibility: .visible
        ) {
            Button(pendingDelete.contains(where: \.isRemote) ? "Confirm" : (pendingDelete.count > 1 ? "Move Show to Trash" : "Move to Trash"), role: .destructive) {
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
    var onHoverChange: ((Bool) -> Void)? = nil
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
        .onHover { h in hovering = h; onHoverChange?(h) }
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
                            Button { commit(halfVal) } label: { Color.clear.contentShape(Rectangle()) }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Rate \(halfVal) out of 10")
                                .onHover { if $0 { hoverRating = halfVal } }
                            Button { commit(fullVal) } label: { Color.clear.contentShape(Rectangle()) }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Rate \(fullVal) out of 10")
                                .onHover { if $0 { hoverRating = fullVal } }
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
        if active.isCataloguePlaceholder { return "Offline" }
        if isShow {
            return episodes.count > 1 ? "\(episodes.count) eps" : active.label
        }
        if episodes.count > 1 { return "\(episodes.count) Versions" }
        return active.isBluRayDisc ? "Blu-ray" : nil
    }
}

private struct OfflineLibrarySheet: View {
    @ObservedObject var library: Library
    @ObservedObject var downloads: OfflineDownloads
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage = ""
    @State private var reauthorizing = Set<UUID>()
    @State private var fetchingSubtitles = Set<UUID>()
    private let gigabytes: Int64 = 1_000_000_000

    var body: some View {
        let visible = downloads.entries.filter { library.canViewOfflineTitle($0.title) }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Downloads").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Text("\(ByteCountFormatter.string(fromByteCount: downloads.usedBytes, countStyle: .file)) used")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("Storage Limit", selection: Binding(
                    get: { downloads.limit ?? 0 },
                    set: { downloads.setLimit($0 > 0 ? $0 : nil) }
                )) {
                    Text("Unlimited").tag(Int64(0))
                    ForEach([10, 25, 50, 100, 250], id: \.self) { amount in
                        Text("\(amount) GB").tag(Int64(amount) * gigabytes)
                    }
                }
                .fixedSize()
            }
            if visible.isEmpty {
                ContentUnavailableView("No Downloads Yet", systemImage: "arrow.down.circle",
                                       description: Text("Choose Download for Offline in a Plex, Jellyfin, Emby, or WebDAV title’s menu."))
            } else {
                List(visible) { entry in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.title.title).font(.headline)
                            Text(entry.title.subtitle).foregroundStyle(.secondary)
                            status(entry)
                        }
                        Spacer()
                        actions(entry)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.plain)
            }
            if !errorMessage.isEmpty {
                Text(errorMessage).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 530, height: 390)
    }

    @ViewBuilder
    private func status(_ entry: OfflineDownloads.Entry) -> some View {
        switch entry.phase {
        case .downloading(let fraction):
            if let fraction { ProgressView(value: fraction) }
            else { ProgressView().controlSize(.small) }
        case .paused:
            let bytes = downloads.partialBytes(entry.id)
            Text(bytes > 0 ? "Paused · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) saved" : "Paused")
                .font(.caption).foregroundStyle(.secondary)
        case .failed(let message): Text(message).font(.caption).foregroundStyle(.secondary)
        case .ready:
            let size = ByteCountFormatter.string(fromByteCount: entry.title.bytes, countStyle: .file)
            let count = downloads.sidecars[entry.id]?.count ?? 0
            Text(count == 0 ? size : "\(size) · \(count) external subtitle tracks")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func actions(_ entry: OfflineDownloads.Entry) -> some View {
        switch entry.phase {
        case .downloading:
            Button("Pause") { downloads.pause(entry.id) }
        case .paused:
            Button("Resume") { authorizeRetry(entry) }.disabled(reauthorizing.contains(entry.id))
        case .failed:
            Button("Retry") { authorizeRetry(entry) }.disabled(reauthorizing.contains(entry.id))
        case .ready:
            Button {
                fetchSubtitles(entry)
            } label: {
                Image(systemName: "captions.bubble")
            }
            .help("Download external subtitles")
            .accessibilityLabel("Download external subtitles")
            .disabled(fetchingSubtitles.contains(entry.id))
            if let film = library.offlineFilm(entry.title) {
                Button("Play") {
                    dismiss()
                    library.play(film)
                }.disabled(library.playing)
            }
        }
        Button(role: .destructive) {
            do { try downloads.remove(entry.id) }
            catch { errorMessage = "Couldn’t remove the offline file." }
        } label: {
            Image(systemName: "trash")
        }
        .help("Remove download")
        .accessibilityLabel("Remove download")
        .disabled(library.playing)
    }

    private func fetchSubtitles(_ entry: OfflineDownloads.Entry) {
        guard fetchingSubtitles.insert(entry.id).inserted else { return }
        errorMessage = ""
        Task {
            defer { fetchingSubtitles.remove(entry.id) }
            do {
                let count = try await library.downloadOfflineSubtitles(entry.title)
                if count == 0 { errorMessage = "No supported external subtitles were found." }
            } catch {
                errorMessage = error is URLError ? "Couldn’t download subtitles from the server." : error.localizedDescription
            }
        }
    }

    private func authorizeRetry(_ entry: OfflineDownloads.Entry) {
        guard reauthorizing.insert(entry.id).inserted else { return }
        Task {
            await library.retryOfflineDownload(entry.title)
            reauthorizing.remove(entry.id)
        }
    }
}

private struct ServerAvailabilityLabel: View {
    @ObservedObject var library: Library
    @ObservedObject private var downloads = OfflineDownloads.shared
    let film: Film

    var body: some View {
        if let entry = downloads.entry(serverID: film.remoteServerID, itemID: film.remoteItemID),
           entry.phase == .ready, library.canViewOfflineTitle(entry.title) {
            Label("Downloaded", systemImage: "arrow.down.circle.fill")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
        } else if library.isServerOffline(film) {
            Label("Server offline", systemImage: "wifi.slash")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
    }
}

private struct MovieEditionNameSheet: View {
    @ObservedObject var library: Library
    let film: Film
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Name Edition").font(.title2.bold())
            TextField("Edition (e.g. Director’s Cut)", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            Text("Leave blank to use the original filename.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 370)
        .onAppear { name = library.editionName(for: film) ?? "" }
    }

    private func save() {
        library.renameEdition(film, name: name)
        dismiss()
    }
}

private struct ShowMatchPreview: View {
    let film: Film
    let match: Match
    let episodes: [Film]
    let currentMatchIDs: [String: Int]
    let onCancel: () -> Void
    let onSingle: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Apply to \(match.name ?? match.title ?? film.title)?").font(.headline)
            Text("Review the episodes that will receive this TMDB match. Existing manual matches will be replaced.")
                .foregroundStyle(.secondary)
            List(episodes) { episode in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(episode.label).font(.headline)
                        Spacer()
                        if let id = currentMatchIDs[episode.id], id != match.id {
                            Text("Will change match").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(episode.isRemote ? (episode.sourceName ?? episode.title) : episode.url.lastPathComponent)
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }
            .listStyle(.plain)
            HStack {
                Button("Back", action: onCancel)
                Spacer()
                Button("This Episode Only", action: onSingle)
                Button("Apply to \(episodes.count) Episodes", action: onConfirm)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct MetadataMatchSheet: View {
    @ObservedObject var library: Library
    let film: Film
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [Match] = []
    @State private var searching = false
    @State private var saving = false
    @State private var didSearch = false
    @State private var issue: String?
    @State private var operation: Task<Void, Never>?
    @State private var pendingShowMatch: Match?
    @State private var pendingEpisodes: [Film] = []

    private var pinnedID: Int? { Artwork.manualMatchID(for: film) }
    private var currentID: Int? { library.info[film.id]?.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Match Metadata").font(.title2.bold())
                    Text(film.title).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                TextField(film.episode == nil ? "Movie title" : "TV show title", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(search)
                Button("Search", action: search)
                    .disabled(saving || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if searching || saving {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let pendingShowMatch {
                ShowMatchPreview(
                    film: film, match: pendingShowMatch, episodes: pendingEpisodes,
                    currentMatchIDs: Dictionary(uniqueKeysWithValues: pendingEpisodes.compactMap { episode in
                        (Artwork.manualMatchID(for: episode) ?? library.info[episode.id]?.id).map { (episode.id, $0) }
                    }),
                    onCancel: { self.pendingShowMatch = nil; pendingEpisodes = [] },
                    onSingle: { apply(pendingShowMatch) },
                    onConfirm: { apply(pendingShowMatch, entireShow: true) }
                )
            } else if let issue {
                ContentUnavailableView("Couldn’t Complete the Match", systemImage: "exclamationmark.circle", description: Text(issue))
            } else if results.isEmpty {
                ContentUnavailableView(didSearch ? "No Matches Found" : "Find the Right Title",
                                       systemImage: "magnifyingglass",
                                       description: Text(didSearch ? "Try a shorter title or another spelling." : "Search TMDB and select the result for this file."))
            } else {
                List(results, id: \.id) { result in
                    Button {
                        let episodes = library.showMatchEpisodes(for: film)
                        if episodes.count > 1 {
                            pendingEpisodes = episodes
                            pendingShowMatch = result
                        } else {
                            apply(result)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 5).fill(.quaternary)
                                if let poster = result.poster_path, !poster.isEmpty,
                                   let request = ArtworkRequests.request(poster, size: "w185") {
                                    AsyncImage(request: request) { phase in
                                        phase.image?.resizable().scaledToFit()
                                    }
                                }
                            }
                            .frame(width: 38, height: 56)
                            .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(result.title ?? result.name ?? "Untitled").font(.headline)
                                let year = String((result.release_date ?? result.first_air_date ?? "").prefix(4))
                                if !year.isEmpty { Text(year).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            if result.id == currentID || result.id == pinnedID {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.orange)
                                    .accessibilityLabel("Current match")
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
            }
            if pinnedID != nil, pendingShowMatch == nil {
                Button("Use Automatic Match") {
                    operation?.cancel()
                    operation = Task {
                        await library.resetMetadataMatch(for: film)
                        dismiss()
                    }
                }
                .disabled(saving)
            }
        }
        .padding(20)
        .frame(width: 510, height: 420)
        .onAppear {
            query = film.title
            search()
        }
        .onDisappear { operation?.cancel() }
    }

    private func search() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, !saving else { return }
        operation?.cancel()
        pendingShowMatch = nil
        pendingEpisodes = []
        searching = true
        issue = nil
        operation = Task {
            do {
                let matches = try await Artwork.shared.searchMatches(query: term, movie: film.episode == nil, token: Vault.read("tmdb"))
                guard !Task.isCancelled else { return }
                results = matches
                didSearch = true
            } catch {
                guard !Task.isCancelled else { return }
                issue = error.localizedDescription
            }
            searching = false
        }
    }

    private func apply(_ match: Match, entireShow: Bool = false) {
        let confirmed = pendingEpisodes
        pendingShowMatch = nil
        pendingEpisodes = []
        saving = true
        operation = Task {
            do {
                if entireShow {
                    try await library.setShowMetadataMatch(match, for: film, confirmedEpisodes: confirmed)
                } else {
                    try await library.setMetadataMatch(match, for: film)
                }
                dismiss()
            } catch {
                issue = error.localizedDescription
                saving = false
            }
        }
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
                                                    LiquidShimmer(cornerRadius: 10)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
            guard isNew, !reduceMotion else { return }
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
    @State private var ringProgress: CGFloat = 0

    var body: some View {
        let blob = WatchStatsStore.shared.current
        let allowed = library.films.filter { library.isAllowedForActiveProfile($0) }
        let watchedFilms = allowed.filter { library.isWatched($0) }
        let completedCount = max(blob.completedShortKeys.count, watchedFilms.count)
        let hours = blob.totalSeconds / 3600.0
        let yearKey = String(Calendar.current.component(.year, from: Date()))
        let thisYear = blob.yearlyCompleted[yearKey] ?? 0
        let completionFrac = allowed.isEmpty ? 0.0 : min(1.0, Double(watchedFilms.count) / Double(allowed.count))
        let completionPct = Int((completionFrac * 100.0).rounded())

        let topGenres: [(String, Int)] = {
            var counts = [String: Int]()
            let pool = watchedFilms.isEmpty ? allowed : watchedFilms
            for f in pool {
                for g in (library.info[f.id]?.genreNames ?? []) { counts[g, default: 0] += 1 }
            }
            return counts.sorted { $0.value > $1.value }.prefix(4).map { ($0.key, $0.value) }
        }()

        let topDirectors: [(String, Int)] = {
            var counts = [String: Int]()
            for f in allowed {
                if let d = library.info[f.id]?.director, !d.isEmpty { counts[d, default: 0] += 1 }
            }
            return counts.sorted { $0.value > $1.value }.prefix(4).map { ($0.key, $0.value) }
        }()

        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                ProfileAvatarCircle(profile: library.activeProfile, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(library.activeProfile.name)
                        .font(.title2.bold())
                    Text("Viewing Summary")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 14) {
                // Cinema completion ring card
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .stroke(Color.primary.opacity(0.10), lineWidth: 8)
                        Circle()
                            .trim(from: 0, to: ringProgress)
                            .stroke(
                                LinearGradient(
                                    colors: [Color(red: 0.96, green: 0.34, blue: 0.02), amber, Color(red: 1.0, green: 0.72, blue: 0.24)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                style: StrokeStyle(lineWidth: 8, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                        Text("\(completionPct)%")
                            .font(.subheadline.bold().monospacedDigit())
                    }
                    .frame(width: 62, height: 62)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Library Explored")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("\(watchedFilms.count) of \(allowed.count)")
                            .font(.title3.bold().monospacedDigit())
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.08), lineWidth: 1))

                statTile(
                    icon: "clock.fill",
                    title: "Time Watched",
                    value: hours >= 1 ? String(format: "%.1f hrs", hours) : "\(Int((blob.totalSeconds / 60).rounded())) min"
                )
                statTile(
                    icon: "checkmark.seal.fill",
                    title: "Finished (\(yearKey))",
                    value: "\(completedCount) · \(thisYear) yr"
                )
            }

            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Favorite Genres", systemImage: "film.stack")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if topGenres.isEmpty {
                        Text("Watch a few titles to see your taste profile")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        let maxG = max(1, topGenres.first?.1 ?? 1)
                        ForEach(topGenres, id: \.0) { name, count in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(name).font(.subheadline.weight(.medium))
                                    Spacer()
                                    Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                GeometryReader { g in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(.primary.opacity(0.08))
                                        LiquidFill(leadingGlow: false)
                                            .frame(width: max(10, g.size.width * CGFloat(count) / CGFloat(maxG)))
                                            .clipShape(Capsule())
                                    }
                                }
                                .frame(height: 5)
                            }
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))

                VStack(alignment: .leading, spacing: 10) {
                    Label("Top Filmmakers", systemImage: "megaphone.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if topDirectors.isEmpty {
                        Text("Filmmakers appear once library titles are matched")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        ForEach(topDirectors, id: \.0) { name, count in
                            HStack {
                                Text(name).font(.subheadline.weight(.medium)).lineLimit(1)
                                Spacer()
                                Text("\(count) \(count == 1 ? "title" : "titles")")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.primary.opacity(0.06), in: Capsule())
                            }
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))
            }

            if blob.totalSeconds > 0 || !blob.completedShortKeys.isEmpty {
                HStack {
                    Spacer()
                    Button("Reset Watch Stats", role: .destructive) {
                        WatchStatsStore.shared.reset()
                        dismiss()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(22)
        .frame(width: 580)
        .tint(.orange)
        .onAppear {
            withAnimation(.spring(response: 0.72, dampingFraction: 0.82)) {
                ringProgress = CGFloat(completionFrac)
            }
        }
    }

    private func statTile(icon: String, title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(amber)
            Text(value)
                .font(.title3.bold().monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.08), lineWidth: 1))
    }
}

/// Dedicated full-page detail view for Movies and TV Shows (matched OR unmatched local files).
/// Crisp Apple TV-style mirrored Double-D vector emblem for Dolby Vision & Dolby Atmos badges.
private struct DolbyDoubleDShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width
        let h = rect.height
        let gap = max(0.8, w * 0.08)
        let halfW = (w - gap) * 0.5
        let r = h * 0.5

        // Left D (curved side facing right)
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: max(0, halfW - r * 0.55), y: 0))
        p.addCurve(
            to: CGPoint(x: max(0, halfW - r * 0.55), y: h),
            control1: CGPoint(x: halfW + r * 0.15, y: 0),
            control2: CGPoint(x: halfW + r * 0.15, y: h)
        )
        p.addLine(to: CGPoint(x: 0, y: h))
        p.closeSubpath()

        // Right mirrored D (curved side facing left)
        let rx = halfW + gap
        p.move(to: CGPoint(x: w, y: 0))
        p.addLine(to: CGPoint(x: min(w, rx + r * 0.55), y: 0))
        p.addCurve(
            to: CGPoint(x: min(w, rx + r * 0.55), y: h),
            control1: CGPoint(x: rx - r * 0.15, y: 0),
            control2: CGPoint(x: rx - r * 0.15, y: h)
        )
        p.addLine(to: CGPoint(x: w, y: h))
        p.closeSubpath()
        return p
    }
}

/// Compact Apple TV-style monochrome badges for Certification, 4K/HD, Dolby Vision/HDR, and Short Audio Quality.
private struct CinemaSpecBadges: View {
    let certification: String?
    let tech: MediaTechInfo?

    private var shortAudioBadge: (isDolby: Bool, label: String)? {
        guard let raw = tech?.audioSummary, !raw.isEmpty else { return nil }
        let l = raw.lowercased()
        if l.contains("atmos") { return (true, "ATMOS") }
        if l.contains("truehd") {
            let ch = l.contains("7.1") ? "7.1" : (l.contains("5.1") ? "5.1" : "")
            return (true, ch.isEmpty ? "TrueHD" : "TrueHD \(ch)")
        }
        if l.contains("dts-hd") { return (false, "DTS-HD") }
        if l.contains("dts") { return (false, "DTS") }
        if l.contains("dolby") || l.contains("dd+") {
            let ch = l.contains("7.1") ? "7.1" : (l.contains("5.1") ? "5.1" : "AUDIO")
            return (true, ch)
        }
        if l.contains("flac") { return (false, "FLAC") }
        if l.contains("7.1") { return (false, "7.1") }
        if l.contains("5.1") { return (false, "5.1") }
        return (false, raw)
    }

    var body: some View {
        HStack(spacing: 6) {
            if let cert = certification, !cert.isEmpty {
                Text(cert)
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.3)
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(.white.opacity(0.62), lineWidth: 1))
            }

            if let res = tech?.resolution, !res.isEmpty {
                let badgeText = res == "4K" ? "4K" : (res == "1080p" || res == "720p" ? "HD" : res)
                Text(badgeText)
                    .font(.system(size: 10, weight: .heavy, design: .rounded))
                    .tracking(0.2)
                    .foregroundStyle(.black.opacity(0.88))
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.90), in: RoundedRectangle(cornerRadius: 3.5))
            }

            if let hdr = tech?.hdrBadge, !hdr.isEmpty {
                if hdr.lowercased().contains("dolby") {
                    HStack(spacing: 3.5) {
                        DolbyDoubleDShape()
                            .fill(.white.opacity(0.94))
                            .frame(width: 11, height: 8)
                        Text("VISION")
                            .font(.system(size: 9.5, weight: .bold))
                            .tracking(0.4)
                    }
                    .foregroundStyle(.white.opacity(0.94))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 3.5))
                    .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(.white.opacity(0.30), lineWidth: 0.75))
                } else {
                    Text(hdr.uppercased())
                        .font(.system(size: 9.5, weight: .bold))
                        .tracking(0.3)
                        .foregroundStyle(.white.opacity(0.94))
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 3.5))
                        .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(.white.opacity(0.30), lineWidth: 0.75))
                }
            }

            if let aud = shortAudioBadge {
                HStack(spacing: 3.5) {
                    if aud.isDolby {
                        DolbyDoubleDShape()
                            .fill(.white.opacity(0.94))
                            .frame(width: 11, height: 8)
                    } else {
                        Image(systemName: "waveform")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    Text(aud.label)
                        .font(.system(size: 9.5, weight: .bold))
                        .tracking(0.3)
                }
                .foregroundStyle(.white.opacity(0.94))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 3.5))
                .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(.white.opacity(0.30), lineWidth: 0.75))
            }
        }
    }
}

private struct MediaDetailPage: View {
    @AppStorage(LibraryBackSwipe.storageKey) private var libraryBackSwipe = LibraryBackSwipe.right
    @ObservedObject var library: Library
    let film: Film
    let heroNamespace: Namespace.ID
    let useMatchedTransition: Bool
    var initialBgColor: Color? = nil
    let onBack: () -> Void
    let onOpenFilm: (Film) -> Void
    let onFilterPerson: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var ratingOpen = false
    @State private var artworkPickerOpen = false
    @State private var collectionPickerOpen = false
    @State private var integrityFilm: Film?
    @State private var metadataMatchOpen = false
    @State private var editionNameOpen = false
    @State private var durationSeconds: Double?
    @State private var techInfo: MediaTechInfo?
    @State private var versionInfo = [String: MediaTechInfo]()
    @State private var loadingTech = true
    @State private var selectedSeason: Int = 1
    @State private var seasonDetails = [Int: EpisodeDetails]()
    @State private var loadingSeason = false
    @State private var queuedFeedback = false
    @State private var detailBgColor: Color?
    @State private var detailContentRevealed = false
    @State private var pendingDelete: [Film] = []
    @State private var deletePromptOpen = false

    private var baseCanvasColor: Color {
        colorScheme == .dark ? ink : Color(nsColor: .windowBackgroundColor)
    }
    private var canvasColor: Color {
        detailBgColor ?? initialBgColor ?? baseCanvasColor
    }

    private var match: Match? { library.info[film.id] }
    private var isShow: Bool { film.episode != nil }

    private var showEpisodes: [Film] {
        guard isShow else { return [] }
        let key = film.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return library.films
            .filter { $0.episode != nil && $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key }
            .sorted {
                if ($0.season ?? 0) != ($1.season ?? 0) { return ($0.season ?? 0) < ($1.season ?? 0) }
                return ($0.episode ?? 0) < ($1.episode ?? 0)
            }
    }

    private var seasons: [Int] {
        Array(Set(showEpisodes.compactMap(\.season))).sorted()
    }

    private var currentSeasonEpisodes: [Film] {
        showEpisodes
            .filter { ($0.season ?? 1) == selectedSeason }
            .sorted { ($0.episode ?? 0) < ($1.episode ?? 0) }
    }

    private var primaryPlayFilm: Film {
        guard isShow, !showEpisodes.isEmpty else { return film }
        if let inProg = showEpisodes.first(where: { let p = library.progress[$0.id] ?? 0; return p > 0 && p < 95 }) { return inProg }
        if let unwatched = showEpisodes.first(where: { !library.isWatched($0) }) { return unwatched }
        return film
    }

    private var versions: [Film] { library.movieVersions(for: film) }

    private func versionMenuTitle(_ version: Film) -> String {
        let name = library.editionName(for: version)
            ?? (version.isRemote ? (version.sourceName ?? version.label) : version.url.deletingPathExtension().lastPathComponent)
        var details = [name]
        if library.preferredEdition(in: versions)?.id == version.id { details.append("Preferred") }
        let position = library.progress[version.id] ?? 0
        if position > 0, position < 95 { details.append("\(Int(position))%") }
        else if library.isWatched(version) { details.append("Watched") }
        if let info = version.id == film.id ? techInfo : versionInfo[version.id] {
            details.append(contentsOf: [info.resolution, info.hdrBadge, info.audioSummary, info.formattedSize])
        }
        return details.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var collectionMovies: [Film] {
        guard !isShow, let cid = match?.collection_id else { return [] }
        return library.films
            .filter { $0.episode == nil && library.info[$0.id]?.collection_id == cid && library.isAllowedForActiveProfile($0) }
            .sorted {
                let d0 = library.info[$0.id]?.release_date ?? $0.year
                let d1 = library.info[$1.id]?.release_date ?? $1.year
                return d0 < d1
            }
    }

    private var similarInLibrary: [Film] {
        let allowed = library.films.filter { $0 != film && library.isAllowedForActiveProfile($0) }
        var seenKeys = Set<String>()
        func dedupe(_ list: [Film]) -> [Film] {
            list.filter { f in
                let k = f.episode != nil ? "s::\(f.title.lowercased())" : "m::\(library.info[f.id]?.id ?? 0)::\(f.title.lowercased())"
                return seenKeys.insert(k).inserted
            }
        }
        if let recIDs = match?.recommendation_ids, !recIDs.isEmpty {
            let recSet = Set(recIDs)
            let direct = allowed.filter { f in
                if let id = library.info[f.id]?.id { return recSet.contains(id) }
                return false
            }
            if direct.count >= 2 { return Array(dedupe(direct).prefix(10)) }
        }
        let myGenres = Set(match?.genreNames ?? [])
        let myDir = match?.director?.lowercased()
        let scored = allowed.map { other -> (Film, Int) in
            var sc = 0
            let om = library.info[other.id]
            if let myDir, let od = om?.director?.lowercased(), od == myDir { sc += 5 }
            sc += Set(om?.genreNames ?? []).intersection(myGenres).count * 2
            if (other.episode == nil) == (film.episode == nil) { sc += 1 }
            return (other, sc)
        }
        .filter { $0.1 > 0 }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
        return Array(dedupe(scored).prefix(10))
    }

    private var castList: [(name: String, role: String, photo: String?)] {
        var list = [(String, String, String?)]()
        if let dir = match?.director, !dir.isEmpty {
            list.append((dir, isShow ? "Creator" : "Director", match?.director_profile_path))
        }
        if let members = match?.cast_members, !members.isEmpty {
            for m in members {
                list.append((m.name, m.character ?? "", m.profile_path))
            }
        } else if let plain = match?.cast {
            for name in plain { list.append((name, "", nil)) }
        }
        return list
    }

    private func formatUSD(_ amount: Int64) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = "USD"
        f.currencySymbol = "$"
        f.maximumFractionDigits = 0
        return f.string(from: NSNumber(value: amount)) ?? "$\(amount)"
    }

    private func formatRuntime(_ seconds: Double) -> String {
        let mins = Int((seconds / 60.0).rounded())
        guard mins > 0 else { return "" }
        let h = mins / 60
        let m = mins % 60
        if h > 0 && m > 0 { return "\(h)h \(m)m" }
        return h > 0 ? "\(h)h" : "\(m)m"
    }

    private func endsAtString(_ seconds: Double) -> String {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f.string(from: Date().addingTimeInterval(seconds))
    }

    private func formatReleaseDate(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let inFmt = DateFormatter()
        inFmt.dateFormat = "yyyy-MM-dd"
        if let dt = inFmt.date(from: raw) {
            let out = DateFormatter()
            out.dateStyle = .medium
            out.timeStyle = .none
            return out.string(from: dt)
        }
        return raw
    }

    private func displayLanguage(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        return Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code.uppercased()
    }

    private func factCard(runtimeSec: Double?) -> some View {
        let rows: [(String, String)] = {
            var r = [(String, String)]()
            if let sec = runtimeSec, sec > 60 {
                r.append(("Runtime", "\(formatRuntime(sec)) · Ends \(endsAtString(sec))"))
            }
            if let lang = displayLanguage(match?.original_language) {
                r.append(("Language", lang))
            }
            if let rel = formatReleaseDate(match?.release_date ?? match?.first_air_date) {
                r.append(("Release Date", rel))
            }
            if let b = match?.budget, b > 0 {
                r.append(("Budget", formatUSD(b)))
            }
            if let rev = match?.revenue, rev > 0 {
                r.append(("Box Office", formatUSD(rev)))
            }
            if r.isEmpty, let tech = techInfo {
                if !tech.resolution.isEmpty { r.append(("Resolution", [tech.resolution, tech.hdrBadge].filter { !$0.isEmpty }.joined(separator: " "))) }
                if !tech.audioSummary.isEmpty { r.append(("Audio", tech.audioSummary)) }
                if !tech.formattedSize.isEmpty { r.append(("File Size", tech.formattedSize)) }
            }
            return r
        }()

        let studios = match?.studios ?? []
        return VStack(alignment: .leading, spacing: 12) {
            if !rows.isEmpty {
                VStack(spacing: 8) {
                    ForEach(rows, id: \.0) { label, val in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(label)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.62))
                            Spacer(minLength: 8)
                            Text(val)
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.94))
                                .multilineTextAlignment(.trailing)
                        }
                        if label != rows.last?.0 {
                            Divider().overlay(.white.opacity(0.10))
                        }
                    }
                }
                .padding(14)
                .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 16))
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
            }

            if !studios.isEmpty {
                HStack(spacing: 16) {
                    ForEach(studios) { studio in
                        if let lp = studio.logo_path, let req = ArtworkRequests.request(lp, size: "w185") {
                            AsyncImage(request: req) { phase in
                                if let img = phase.image {
                                    img.resizable()
                                        .renderingMode(.template)
                                        .scaledToFit()
                                        .foregroundStyle(.white.opacity(0.84))
                                        .frame(maxWidth: 88, maxHeight: 24)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 6)
            }
        }
        .frame(width: 286)
    }

    var body: some View {
        let target = primaryPlayFilm
        let pos = library.progress[target.id] ?? 0
        let resume = pos > 0 && pos < 95
        let watched = library.isWatched(target)
        let rewatch = watched && !resume
        let buttonMode: ResumeProgressButton.FillMode = resume ? .progress(pos) : (rewatch ? .full : .empty)
        let primaryLabel = isShow
            ? (resume ? "Resume \(target.label)" : (rewatch ? "Rewatch \(target.label)" : "Play \(target.label)"))
            : (resume ? "Resume" : (rewatch ? "Rewatch" : "Play"))
        let runtimeSec = durationSeconds ?? {
            let stored = defaults.double(forKey: "duration." + target.key)
            return stored > 0 ? stored : target.remoteDuration
        }()
        let yearStr = String((match?.release_date ?? match?.first_air_date ?? film.year).prefix(4))

        ZStack(alignment: .topLeading) {
            ScrollView {
                VStack(alignment: .leading, spacing: 30) {
                    // Full-bleed Hero Banner
                    ZStack(alignment: .bottomLeading) {
                        let heroVeil = colorScheme == .dark ? canvasColor : Color.black
                        GeometryReader { bgGeo in
                            let bdHeight = max(540, bgGeo.size.width * 0.5625)
                            HeroBackdrop(film: film, remote: match?.backdrop_path) { col, _ in
                                withAnimation(.easeInOut(duration: 0.45)) { detailBgColor = col }
                            }
                            .frame(width: bgGeo.size.width, height: bdHeight, alignment: .top)
                            .overlay(LinearGradient(colors: [heroVeil.opacity(colorScheme == .dark ? 0.80 : 0.66), .clear], startPoint: .leading, endPoint: .trailing))
                            .overlay(LinearGradient(stops: [
                                .init(color: heroVeil.opacity(0.22), location: 0.0),
                                .init(color: .clear, location: 0.24),
                                .init(color: canvasColor.opacity(colorScheme == .dark ? 0.60 : 0.42), location: 0.58),
                                .init(color: canvasColor, location: 0.88)
                            ], startPoint: .top, endPoint: .bottom))
                            .offset(y: -40)
                            .matchedGeometryEffect(
                                id: useMatchedTransition ? "hero-backdrop-\(film.id)" : "detail-idle-bd-\(film.id)",
                                in: heroNamespace,
                                properties: .frame
                            )
                        }
                        .frame(height: 510)
                        .clipped()

                        HStack(alignment: .bottom, spacing: 28) {
                            VStack(alignment: .leading, spacing: 14) {
                                TitleLogo(path: match?.logo_path, title: match?.title ?? match?.name ?? film.title)
                                    .matchedGeometryEffect(id: useMatchedTransition ? "hero-logo-\(film.id)" : "detail-idle-logo-\(film.id)", in: heroNamespace)
                                    .padding(.bottom, 10)

                                HStack(spacing: 8) {
                                    if let genres = match?.genreNames, !genres.isEmpty {
                                        Text(genres.joined(separator: " · "))
                                    }
                                    if !yearStr.isEmpty {
                                        Text("·").foregroundStyle(.white.opacity(0.45))
                                        Text(yearStr)
                                    }
                                    CinemaSpecBadges(certification: match?.certification, tech: techInfo)
                                }
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.86))

                                if let tag = match?.tagline, !tag.isEmpty {
                                    Text("“\(tag)”")
                                        .font(.subheadline.italic())
                                        .foregroundStyle(.white.opacity(0.72))
                                }

                                if let ov = match?.overview, !ov.isEmpty {
                                    Text(ov)
                                        .font(.system(size: 15.5))
                                        .lineSpacing(3.5)
                                        .foregroundStyle(.white.opacity(0.90))
                                        .frame(maxWidth: 660, alignment: .leading)
                                        .textSelection(.enabled)
                                } else if library.unmatchedIDs.contains(film.id) {
                                    Text("Local video · \(film.url.lastPathComponent)")
                                        .font(.subheadline)
                                        .foregroundStyle(.white.opacity(0.70))
                                }

                                ServerAvailabilityLabel(library: library, film: target)

                                HStack(spacing: 12) {
                                    ResumeProgressButton(title: primaryLabel, mode: buttonMode) {
                                        library.play(target, restart: rewatch)
                                    }
                                    .matchedGeometryEffect(id: useMatchedTransition ? "hero-play-\(film.id)" : "detail-idle-play-\(film.id)", in: heroNamespace)

                                    if versions.count > 1 || library.editionName(for: film) != nil {
                                        Menu {
                                            ForEach(versions) { ver in
                                                Button {
                                                    onOpenFilm(ver)
                                                } label: {
                                                    if ver.id == film.id {
                                                        Label(versionMenuTitle(ver), systemImage: "checkmark")
                                                    } else {
                                                        Text(versionMenuTitle(ver))
                                                    }
                                                }
                                            }
                                            if library.canChangeMetadataMatch || !library.isGuestProfile {
                                                Divider()
                                                if library.canChangeMetadataMatch {
                                                    Button("Name This Edition…") { editionNameOpen = true }
                                                }
                                                if !library.isGuestProfile {
                                                    if library.preferredEdition(in: versions)?.id == film.id {
                                                        Button("Use Automatic Version") { library.setPreferredEdition(film, preferred: false) }
                                                    } else {
                                                        Button("Prefer This Version") { library.setPreferredEdition(film, preferred: true) }
                                                    }
                                                }
                                            }
                                        } label: {
                                            Label(library.editionName(for: film) ?? "\(versions.count) Versions", systemImage: "square.on.square")
                                                .lineLimit(1)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 12)
                                                .frame(minHeight: 36)
                                                .glassEffect(.regular.interactive(), in: Capsule())
                                        }
                                        .menuStyle(.borderlessButton)
                                        .menuIndicator(.hidden)
                                        .fixedSize()
                                        }

                                    if resume {
                                        Button { library.play(target, restart: true) } label: {
                                            Image(systemName: "arrow.counterclockwise").frame(width: 24, height: 24)
                                        }
                                        .help("Restart from beginning")
                                        }

                                    Button { ratingOpen.toggle() } label: {
                                        Image(systemName: library.rating > 0 ? "star.fill" : "star").frame(width: 24, height: 24)
                                    }
                                    .matchedGeometryEffect(id: useMatchedTransition ? "hero-rate-\(film.id)" : "detail-idle-rate-\(film.id)", in: heroNamespace)
                                    .help("Rate")
                                    .popover(isPresented: $ratingOpen) {
                                        RatingPopover(library: library, film: target, match: match, isPresented: $ratingOpen)
                                    }

                                    Button {
                                        library.enqueueNext(target)
                                        withAnimation(.smooth(duration: 0.22)) { queuedFeedback = true }
                                        Task {
                                            try? await Task.sleep(for: .milliseconds(1400))
                                            withAnimation(.smooth(duration: 0.22)) { queuedFeedback = false }
                                        }
                                    } label: {
                                        Image(systemName: queuedFeedback ? "checkmark" : "text.insert")
                                            .foregroundStyle(queuedFeedback ? amber : .white)
                                            .contentTransition(.symbolEffect(.replace))
                                            .frame(width: 24, height: 24)
                                    }
                                    .help(queuedFeedback ? "Added to Up Next" : "Add to Play Next")

                                    GlassIconMenuButton(systemImage: "ellipsis", tintColor: .white, helpText: "More options") {
                                        var items = [NativeMenuEntry]()
                                        items.append(.item(watched ? "Mark as Unwatched" : "Mark as Watched",
                                                           symbol: watched ? "eye.slash" : "checkmark.circle") {
                                            library.toggleWatched(for: target)
                                        })
                                        items.append(.item("Play with External Subtitle…", symbol: "captions.bubble") {
                                            let panel = NSOpenPanel()
                                            panel.allowedContentTypes = ["srt", "ass", "ssa", "vtt", "sub", "idx", "sup"].compactMap { UTType(filenameExtension: $0) }
                                            if panel.runModal() == .OK { library.play(target, subtitle: panel.url) }
                                        })
                                        if library.integrityTarget(for: target) != nil {
                                            items.append(.item("Check File Integrity…", symbol: "checkmark.shield") {
                                                integrityFilm = library.integrityTarget(for: target)
                                            })
                                        }
                                        if !target.isRemote {
                                            items.append(.item("Reveal in Finder", symbol: "folder") {
                                                NSWorkspace.shared.activateFileViewerSelecting([target.bdmvRoot ?? target.dvdRoot ?? target.url])
                                            })
                                        }
                                        if library.canDownload(target), OfflineDownloads.shared.entry(serverID: target.remoteServerID, itemID: target.remoteItemID) == nil {
                                            items.append(.item("Download for Offline", symbol: "arrow.down.circle") { library.downloadForOffline(target) })
                                        }
                                        let collectionFilms = isShow ? [film] : versions + [film]
                                        let members = library.collectionKeys(for: collectionFilms)
                                        if !members.isEmpty {
                                            let favorite = library.collections.contains(members: members, inNamed: "Favorites")
                                            let queued = library.collections.contains(members: members, inNamed: "Watchlist")
                                            items.append(.item(favorite ? "Remove from Favorites" : "Add to Favorites",
                                                symbol: favorite ? "heart.slash" : "heart") {
                                                library.toggleNamedCollection("Favorites", films: collectionFilms)
                                            })
                                            items.append(.item(queued ? "Remove from Watchlist" : "Add to Watchlist",
                                                symbol: queued ? "bookmark.slash" : "bookmark") {
                                                library.toggleNamedCollection("Watchlist", films: collectionFilms)
                                            })
                                        }
                                        items.append(.item("Add to Collections…", symbol: "square.stack") { collectionPickerOpen = true })
                                        items.append(.item("Refresh Artwork & Info", symbol: "arrow.clockwise") { library.refreshMetadata(for: film) })
                                        if library.canChangeMetadataMatch {
                                            items.append(.item("Match Metadata…", symbol: "magnifyingglass") { metadataMatchOpen = true })
                                        }
                                        if (match?.id ?? 0) > 0 {
                                            items.append(.item("Choose Artwork…", symbol: "photo.on.rectangle.angled") { artworkPickerOpen = true })
                                        }
                                        if pos > 0 || watched {
                                            items.append(.item("Reset Watch Progress", symbol: "arrow.counterclockwise") { library.resetProgress(for: target) })
                                        }
                                        items.append(.separator)
                                        items.append(.item(target.isRemote ? "Hide from Library" : "Move to Trash…", symbol: "trash", destructive: true) {
                                            pendingDelete = isShow ? showEpisodes : [film]
                                            deletePromptOpen = true
                                        })
                                        return items
                                    }
                                    .matchedGeometryEffect(id: useMatchedTransition ? "hero-more-\(film.id)" : "detail-idle-more-\(film.id)", in: heroNamespace)

                                    if let match {
                                        RatingStrip(match: match, movie: !isShow, generation: library.generation)
                                            .matchedGeometryEffect(id: useMatchedTransition ? "hero-ratings-\(film.id)" : "detail-idle-ratings-\(film.id)", in: heroNamespace)
                                    }
                                    if library.rating > 0 {
                                        Label(String(library.rating), systemImage: "star.fill")
                                            .foregroundStyle(amber)
                                            .matchedGeometryEffect(id: useMatchedTransition ? "hero-myrating-\(film.id)" : "detail-idle-myrating-\(film.id)", in: heroNamespace)
                                    }
                                }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.circle)
                                .controlSize(.large)
                                .tint(nil)
                                .padding(.top, 4)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            factCard(runtimeSec: runtimeSec)
                                .opacity(detailContentRevealed ? 1 : 0)
                                .offset(y: detailContentRevealed ? 0 : 22)
                        }
                        .padding(.horizontal, 40)
                        .padding(.bottom, 22)
                    }

                    // 1. TV Episodes Section with Season Dropdown & Official TMDB Stills
                    if isShow && !showEpisodes.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("Episodes").font(.title3.bold())
                                if seasons.count > 1 {
                                    Menu {
                                        ForEach(seasons, id: \.self) { sNum in
                                            Button("Season \(sNum)") { selectedSeason = sNum }
                                        }
                                    } label: {
                                        HStack(spacing: 5) {
                                            Text("Season \(selectedSeason)")
                                            Image(systemName: "chevron.down").font(.caption2)
                                        }
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 5)
                                        .glassEffect(.regular.interactive(), in: Capsule())
                                    }
                                    .menuStyle(.borderlessButton)
                                    .fixedSize()
                                } else if let only = seasons.first {
                                    Text("Season \(only)").font(.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if loadingSeason { MavloLoader(size: 18) }
                            }

                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 16) {
                                    ForEach(currentSeasonEpisodes) { ep in
                                        let epNum = ep.episode ?? 0
                                        let epMeta = seasonDetails[epNum]
                                        let epProg = library.progress[ep.id] ?? 0
                                        let epWatched = library.isWatched(ep)
                                        Button {
                                            library.play(ep)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 8) {
                                                ZStack(alignment: .bottomLeading) {
                                                    if let still = epMeta?.still_path, let req = ArtworkRequests.request(still, size: "w300") {
                                                        AsyncImage(request: req) { phase in
                                                            if let img = phase.image {
                                                                img.resizable().scaledToFill()
                                                            } else {
                                                                LiquidShimmer(cornerRadius: 10)
                                                            }
                                                        }
                                                    } else {
                                                        Art(film: ep, remote: nil, wide: true)
                                                    }
                                                    if epProg > 0 {
                                                        GeometryReader { g in
                                                            ZStack(alignment: .leading) {
                                                                Capsule().fill(.black.opacity(0.6))
                                                                LiquidFill(leadingGlow: false)
                                                                    .frame(width: g.size.width * min(1, epProg / 100.0))
                                                            }
                                                            .clipShape(Capsule())
                                                        }
                                                        .frame(height: 4)
                                                        .padding(8)
                                                    }
                                                }
                                                .frame(width: 244, height: 138)
                                                .clipShape(RoundedRectangle(cornerRadius: 11))
                                                .overlay(alignment: .topTrailing) {
                                                    if epWatched {
                                                        Image(systemName: "checkmark.circle.fill")
                                                            .foregroundStyle(amber)
                                                            .padding(7)
                                                    }
                                                }
                                                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.12), lineWidth: 1))

                                                HStack {
                                                    Text("E\(epNum) · \(epMeta?.name ?? ep.url.deletingPathExtension().lastPathComponent)")
                                                        .font(.subheadline.weight(.semibold))
                                                        .foregroundStyle(.primary)
                                                        .lineLimit(1)
                                                    Spacer()
                                                    if let rt = epMeta?.runtime, rt > 0 {
                                                        Text("\(rt)m").font(.caption).foregroundStyle(.secondary)
                                                    }
                                                }
                                                if let epOv = epMeta?.overview, !epOv.isEmpty {
                                                    Text(epOv)
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(2)
                                                }
                                            }
                                            .frame(width: 244, alignment: .leading)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .contextMenu {
                                            Button(epWatched ? "Mark as Unwatched" : "Mark as Watched") { library.toggleWatched(for: ep) }
                                            if epProg > 0 { Button("Reset Progress") { library.resetProgress(for: ep) } }
                                            if !ep.isRemote {
                                                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([ep.url]) }
                                            }
                                        }
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(.horizontal, 40)
                    }

                    // 2. Collection / Franchise Ahead (Movies)
                    if collectionMovies.count >= 2 {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(match?.collection_name ?? "In This Collection")
                                .font(.title3.bold())
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 16) {
                                    ForEach(collectionMovies) { item in
                                        let p = library.isWatched(item) ? 100.0 : (library.progress[item.id] ?? 0)
                                        LibraryTile(
                                            film: item,
                                            hit: library.info[item.id],
                                            selected: item == film,
                                            progress: p,
                                            badgeText: item == film ? "Viewing" : nil
                                        ) {
                                            if item != film { onOpenFilm(item) }
                                        }
                                        .frame(width: 142)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(.horizontal, 40)
                    }

                    // 3. Cast & Crew with Circular Headshots
                    if !castList.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Cast & Crew").font(.title3.bold())
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 18) {
                                    ForEach(Array(castList.enumerated()), id: \.offset) { _, person in
                                        Button {
                                            onFilterPerson(person.name)
                                        } label: {
                                            VStack(spacing: 7) {
                                                Group {
                                                    if let pp = person.photo, let req = ArtworkRequests.request(pp, size: "w185") {
                                                        AsyncImage(request: req) { phase in
                                                            if let img = phase.image {
                                                                img.resizable().scaledToFill()
                                                            } else {
                                                                LiquidShimmer(cornerRadius: 42)
                                                            }
                                                        }
                                                    } else {
                                                        ZStack {
                                                            Color.primary.opacity(0.08)
                                                            Text(String(person.name.prefix(1)))
                                                                .font(.title2.bold())
                                                                .foregroundStyle(.secondary)
                                                        }
                                                    }
                                                }
                                                .frame(width: 82, height: 82)
                                                .clipShape(Circle())
                                                .overlay(Circle().strokeBorder(.primary.opacity(0.14), lineWidth: 1))

                                                Text(person.name)
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                if !person.role.isEmpty {
                                                    Text(person.role)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                }
                                            }
                                            .frame(width: 92)
                                        }
                                        .buttonStyle(.plain)
                                        .help("Filter library by \(person.name)")
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(.horizontal, 40)
                    }

                    // 4. Trailers
                    if let trailers = match?.trailers, !trailers.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Trailers").font(.title3.bold())
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 16) {
                                    ForEach(trailers) { tr in
                                        Button {
                                            if let u = URL(string: "https://www.youtube.com/watch?v=\(tr.key)") {
                                                NSWorkspace.shared.open(u)
                                            }
                                        } label: {
                                            VStack(alignment: .leading, spacing: 6) {
                                                ZStack {
                                                    if let thumbURL = URL(string: "https://i.ytimg.com/vi/\(tr.key)/hqdefault.jpg") {
                                                        AsyncImage(url: thumbURL) { phase in
                                                            if let img = phase.image {
                                                                img.resizable().scaledToFill()
                                                            } else {
                                                                LiquidShimmer(cornerRadius: 11)
                                                            }
                                                        }
                                                    }
                                                    Image(systemName: "play.fill")
                                                        .font(.title3)
                                                        .foregroundStyle(.white)
                                                        .frame(width: 44, height: 44)
                                                        .glassEffect(.regular, in: Circle())
                                                }
                                                .frame(width: 236, height: 132)
                                                .clipShape(RoundedRectangle(cornerRadius: 11))
                                                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.12), lineWidth: 1))

                                                Text(tr.name)
                                                    .font(.caption.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                            }
                                            .frame(width: 236, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(.horizontal, 40)
                    }

                    // 5. Extras or Blu-ray Playlists
                    if !film.extras.isEmpty || (film.isBluRayDisc && film.bluRayTitles.count > 1) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(film.isBluRayDisc ? "Disc Titles & Extras" : "Bonus Extras").font(.title3.bold())
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 12) {
                                    if film.isBluRayDisc {
                                        ForEach(film.bluRayTitles) { bd in
                                            Button {
                                                library.play(film, restart: !bd.isMainFeature, bluRayTitle: bd)
                                            } label: {
                                                HStack(spacing: 10) {
                                                    Image(systemName: bd.isMainFeature ? "opticaldisc.fill" : "film")
                                                        .foregroundStyle(bd.isMainFeature ? amber : .secondary)
                                                    Text(bd.name).font(.subheadline.weight(.medium))
                                                }
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 10)
                                                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    ForEach(film.extras, id: \.self) { ex in
                                        Button {
                                            library.play(Film(ex), restart: true)
                                        } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: "film.stack").foregroundStyle(amber)
                                                Text(ex.deletingPathExtension().lastPathComponent).font(.subheadline.weight(.medium)).lineLimit(1)
                                            }
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 10)
                                            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 40)
                    }

                    // 6. You Might Also Like (Matched to Your Library)
                    if !similarInLibrary.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("You Might Also Like").font(.title3.bold())
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 16) {
                                    ForEach(similarInLibrary) { item in
                                        let p = library.isWatched(item) ? 100.0 : (library.progress[item.id] ?? 0)
                                        LibraryTile(
                                            film: item,
                                            hit: library.info[item.id],
                                            selected: false,
                                            progress: p,
                                            badgeText: item.episode != nil ? "TV" : nil
                                        ) {
                                            onOpenFilm(item)
                                        }
                                        .frame(width: 142)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(.horizontal, 40)
                    }

                    // 7. Subtle Technical File Specs Bar (works for matched & unmatched local files)
                    if film.url.isFileURL {
                        HStack(spacing: 12) {
                            if let tech = techInfo {
                                Text(tech.fileName)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(tech.summaryParts.joined(separator: "  ·  "))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else if loadingTech {
                                LiquidShimmer(cornerRadius: 6).frame(width: 240, height: 14)
                                Spacer()
                                LiquidShimmer(cornerRadius: 6).frame(width: 260, height: 14)
                            }
                        }
                        .padding(.horizontal, 40)
                        .padding(.top, 4)
                    }
                }
                .padding(.bottom, 42)
            }

        }
        .background(canvasColor)
        .ignoresSafeArea(.container, edges: .top)
        .onExitCommand(perform: onBack)
        .background(SwipeBackGestureMonitor(direction: libraryBackSwipe, onBack: onBack).allowsHitTesting(false))
        .sheet(item: $integrityFilm) { target in
            MediaIntegrityView(url: target.url, duration: target.id == film.id ? durationSeconds : target.remoteDuration)
        }
        .sheet(isPresented: $collectionPickerOpen) {
            CollectionEditor(library: library, memberKeys: library.collectionKeys(for: isShow ? [film] : versions + [film]), onOpen: { _ in })
        }
        .sheet(isPresented: $metadataMatchOpen) {
            MetadataMatchSheet(library: library, film: film)
        }
        .sheet(isPresented: $editionNameOpen) {
            MovieEditionNameSheet(library: library, film: film)
        }
        .sheet(isPresented: $artworkPickerOpen) {
            ArtworkPickerSheet(library: library, film: film)
        }
        .confirmationDialog(
            film.isRemote ? "Hide \"\(film.title)\" from Mavlo?"
                : "Move \"\(match?.title ?? match?.name ?? film.title)\" to Trash?",
            isPresented: $deletePromptOpen,
            titleVisibility: .visible
        ) {
            Button(film.isRemote ? "Hide" : "Move to Trash", role: .destructive) {
                library.deleteFilms(pendingDelete)
                pendingDelete = []
                onBack()
            }
            Button("Cancel", role: .cancel) { pendingDelete = [] }
        }
        .onAppear {
            detailContentRevealed = false
            withAnimation(.spring(response: 0.42, dampingFraction: 0.88).delay(0.025)) {
                detailContentRevealed = true
            }
        }
        .task(id: film.id) {
            library.select(film)
            selectedSeason = film.season ?? seasons.first ?? 1
            await library.metadata(film)
            if let sec = await Artwork.shared.duration(target), !Task.isCancelled {
                durationSeconds = sec
            }
            loadingTech = true
            techInfo = await MediaTechProbe.shared.probe(target)
            loadingTech = false
        }
        .task(id: versions.map(\.id)) {
            guard versions.count > 1 else { versionInfo.removeAll(); return }
            for version in versions where version.id != film.id && !version.isRemote {
                guard !Task.isCancelled else { return }
                let details = await MediaTechProbe.shared.probe(version)
                guard !Task.isCancelled else { return }
                versionInfo[version.id] = details
            }
        }
        .task(id: "\(film.id)-\(selectedSeason)-\(match?.id ?? 0)") {
            guard isShow, let showID = match?.id, showID > 0 else { return }
            loadingSeason = true
            seasonDetails = await Artwork.shared.seasonEpisodes(showID: showID, season: selectedSeason, token: Vault.read("tmdb"))
            loadingSeason = false
        }
    }
}


private struct HomeShelf: Identifiable {
    let id: String
    let title: String
    let groups: [LibraryGroup]
}

private struct HomeShelfScroller<Featured: View, Row: View>: View {
    let shelves: [HomeShelf]
    @ViewBuilder let featured: () -> Featured
    @ViewBuilder let shelf: (HomeShelf) -> Row

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                featured()
                ForEach(shelves) { item in
                    shelf(item)
                }
            }
            .padding(.top, 94)
            .padding(.bottom, 32)
        }
    }
}

struct Home: View {
    @ObservedObject var library: Library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    private var canvasColor: Color {
        colorScheme == .dark ? ink : Color(nsColor: .windowBackgroundColor)
    }

    @State private var ratingOpen = false
    @State private var artworkPickerFilm: Film?
    @State private var downloadsOpen = false
    @State private var collectionsOpen = false
    @State private var collectionMembershipKeys: Set<String>?
    @State private var activeCollectionID: UUID?

    private var activeCollection: CustomCollection? {
        library.collections.items.first { $0.id == activeCollectionID }
    }

    private let offlineDownloads = OfflineDownloads.shared
    @State private var metadataMatchFilm: Film?
    @State private var queueOpen = false
    @State private var addProfileOpen = false
    @State private var statsOpen = false
    @State private var newProfileName = ""
    @Namespace private var heroNamespace
    @Namespace private var tabBarNamespace
    @State private var detailFilm: Film?
    @State private var animateHeroTransition = false

    private func openDetail(_ film: Film, fromSelectedHome: Bool = false) {
        let shouldAnimate = fromSelectedHome && filter == "Home" && detailFilm == nil
        animateHeroTransition = shouldAnimate
        library.select(film)
        if shouldAnimate {
            withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                detailFilm = film
            }
        } else {
            withAnimation(.easeOut(duration: 0.22)) {
                detailFilm = film
            }
        }
    }

    private func closeDetail() {
        if animateHeroTransition && filter == "Home" {
            withAnimation(.spring(response: 0.44, dampingFraction: 0.88)) {
                detailFilm = nil
            }
        } else {
            withAnimation(.easeInOut(duration: 0.20)) {
                detailFilm = nil
            }
        }
    }
    @State private var pendingDelete: [Film] = []
    @State private var pendingDeleteTitle = ""
    @State private var deletePromptOpen = false
    @State private var filter = "Home"
    @State private var sortBy = "title"
    @State private var search = ""
    @State private var durations = [String: Double]()
    @State private var knownFilmIDs = Set<String>()
    @State private var newlyAddedIDs = Set<String>()
    @State private var seededKnownIDs = false
    @State private var preloadTask: Task<Void, Never>?
    @State private var homeSnowBox = SnowLedgeBox()
    @State private var snowEnabled: Bool = WinterSnowOverlay.isWinterDate
    @State private var moviesBackdropID: String?
    @State private var tvBackdropID: String?
    @State private var homeBgColor: Color?
    @State private var moviesBgColor: Color?
    @State private var moviesBgBrightness: Double = 0.35
    @State private var tvBgColor: Color?
    @State private var tvBgBrightness: Double = 0.35
    @State private var personFilter: String?
    @State private var libraryCriteria = LibraryFilterCriteria()
    @State private var smartFiltersOpen = false
    @State private var appliedSmartFilterID: UUID?
    @State private var hoveredHeroBtn: String?
    @State private var hoveredTileID: String?
    @State private var profileFlipAngle: Double = 0

    private var generation: Int { library.generation }

    private func prepareTabBackdropsIfNeeded(from list: [Film]) {
        let movies = list.filter { $0.episode == nil && library.isAllowedForActiveProfile($0) }
        if moviesBackdropID == nil || !movies.contains(where: { $0.id == moviesBackdropID }) {
            let withBD = movies.filter { !(library.info[$0.id]?.backdrop_path ?? "").isEmpty }
            if let pick = withBD.randomElement() ?? movies.first {
                moviesBackdropID = pick.id
            }
        }
        let shows = list.filter { $0.episode != nil && library.isAllowedForActiveProfile($0) }
        if tvBackdropID == nil || !shows.contains(where: { $0.id == tvBackdropID }) {
            let withBD = shows.filter { !(library.info[$0.id]?.backdrop_path ?? "").isEmpty }
            if let pick = withBD.randomElement() ?? shows.first {
                tvBackdropID = pick.id
            }
        }
    }

    private func preloadLibraryAssets(_ list: [Film]) {
        preloadTask?.cancel()
        prepareTabBackdropsIfNeeded(from: list)
        // Deduplicate TV shows so we don't redundantly fetch the same show artwork 20 times
        var seenShows = Set<String>()
        var targets = [Film]()
        for f in list {
            if f.episode != nil {
                let k = f.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if seenShows.insert(k).inserted { targets.append(f) }
            } else {
                targets.append(f)
            }
        }
        let batch = Array(targets.prefix(60))
        preloadTask = Task(priority: .utility) {
            // Phase 1: Ensure TMDB metadata for every title is ready before user switches to Movies/TV
            for film in batch {
                if Task.isCancelled { return }
                await library.metadata(film)
            }
            if Task.isCancelled { return }
            prepareTabBackdropsIfNeeded(from: list)

            // Phase 2: Concurrently warm posters (w342), backdrops (w1280), trimmed logos (w500), durations & ratings
            for film in batch {
                if Task.isCancelled { return }
                if durations[film.id] == nil, let sec = await Artwork.shared.duration(film), !Task.isCancelled {
                    durations[film.id] = sec
                }
                guard let hit = library.info[film.id] else { continue }
                _ = await RatingLookup.ratings(id: hit.id, movie: film.episode == nil)
                let session = ArtworkRequests.session
                let cache = session.configuration.urlCache

                if let poster = hit.poster_path, !poster.hasPrefix("file://"),
                   let req = ArtworkRequests.request(poster, wide: false),
                   cache?.cachedResponse(for: req) == nil {
                    _ = try? await session.data(for: req)
                }
                if let bd = hit.backdrop_path, !bd.hasPrefix("file://"),
                   let req = ArtworkRequests.request(bd, wide: true),
                   cache?.cachedResponse(for: req) == nil {
                    _ = try? await session.data(for: req)
                }
                if let lg = hit.logo_path, !lg.hasPrefix("file://") {
                    let resolved = lg.lowercased().hasSuffix(".svg") ? String(lg.dropLast(4)) + ".png" : lg
                    if TrimmedTitleLogoCache.cached(resolved) == nil,
                       let req = ArtworkRequests.request(resolved, size: "w500") {
                        let data: Data? = {
                            if let c = cache?.cachedResponse(for: req) { return c.data }
                            return nil
                        }()
                        let raw: Data?
                        if let data { raw = data }
                        else if let (d, r) = try? await session.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 { raw = d }
                        else { raw = nil }
                        if let raw, let trimmed = await Task.detached(priority: .utility, operation: {
                            TrimmedTitleLogoCache.trimTransparentPadding(from: raw)
                        }).value {
                            TrimmedTitleLogoCache.store(trimmed, for: resolved)
                        }
                    }
                }
            }
        }
    }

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
                if watched { return false }; matchedSmart = true
            } else if token == "watched" || token == "finished" {
                if !watched { return false }; matchedSmart = true
            } else if token == "short" {
                if durSec <= 0 || durSec > 6300 { return false }; matchedSmart = true
            } else if token == "long" {
                if durSec < 8100 { return false }; matchedSmart = true
            } else if token == "4k" || token == "uhd" {
                if !film.url.lastPathComponent.lowercased().contains("2160") && !film.url.lastPathComponent.lowercased().contains("4k") { return false }
                matchedSmart = true
            } else if token == "top" || token == "best" || token == "rated" {
                if (match?.vote_average ?? 0) < 7.5 { return false }; matchedSmart = true
            } else if token == "continue" || token == "resume" {
                if prog <= 0 || prog >= 95 { return false }; matchedSmart = true
            } else if token.count == 4, Int(token) != nil {
                if year != token { return false }; matchedSmart = true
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

    private var allowedFilms: [Film] {
        library.films.filter { library.isAllowedForActiveProfile($0) }
    }

    private var searchedAllowed: [Film] {
        allowedFilms.filter { matchesSearch($0, query: search) }
    }

    private func groupFilms(_ source: [Film]) -> [LibraryGroup] {
        var result = [LibraryGroup]()
        var showBuckets = [String: [Film]]()
        var showOrder = [String]()
        var movieBuckets = [String: [Film]]()
        var movieOrder = [String]()
        let movieVersionGroups = library.movieVersionGroups()

        for film in source {
            if film.episode != nil {
                let key = film.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if showBuckets[key] == nil { showOrder.append(key) }
                showBuckets[key, default: []].append(film)
            } else {
                let key = movieVersionGroups[film.id] ?? film.id
                if movieBuckets[key] == nil { movieOrder.append(key) }
                movieBuckets[key, default: []].append(film)
            }
        }

        for key in movieOrder {
            guard let versions = movieBuckets[key], !versions.isEmpty else { continue }
            let active = library.preferredEdition(in: versions)
                ?? (library.selected.flatMap { sel in versions.first { $0 == sel } }) ?? versions[0]
            result.append(LibraryGroup(id: versions.count == 1 ? versions[0].id : "ver::\(key)", isShow: false, episodes: versions, active: active))
        }

        for key in showOrder {
            guard let eps = showBuckets[key], !eps.isEmpty else { continue }
            let sorted = eps.sorted {
                if ($0.season ?? 0) != ($1.season ?? 0) { return ($0.season ?? 0) < ($1.season ?? 0) }
                return ($0.episode ?? 0) < ($1.episode ?? 0)
            }
            let active: Film
            if let sel = library.selected, sorted.contains(sel) { active = sel }
            else if let inProg = sorted.first(where: { let p = library.progress[$0.id] ?? 0; return p > 0 && p < 95 }) { active = inProg }
            else if let unwatched = sorted.first(where: { !library.isWatched($0) }) { active = unwatched }
            else { active = sorted[0] }
            result.append(LibraryGroup(id: "show::\(key)", isShow: true, episodes: sorted, active: active))
        }
        return result
    }

    private func sortGroups(_ groups: [LibraryGroup], by order: String? = nil) -> [LibraryGroup] {
        groups.sorted { a, b in
            switch order ?? sortBy {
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
                func qRank(_ f: Film) -> Int {
                    let n = (f.bdmvRoot ?? f.url).lastPathComponent.lowercased()
                    var score = n.contains("2160") || n.contains("4k") || n.contains("uhd") ? 400 : (n.contains("1080") ? 200 : 100)
                    if f.isBluRayDisc || n.contains("remux") { score += 40 }
                    if n.contains("dovi") || n.contains("dv.") || n.contains("dolby") { score += 25 }
                    else if n.contains("hdr") { score += 15 }
                    return score
                }
                let qa = qRank(a.active), qb = qRank(b.active)
                if qa != qb { return qa > qb }
            default:
                break
            }
            return a.active.title.localizedStandardCompare(b.active.title) == .orderedAscending
        }
    }

    /// Home Tab: strictly unfiltered continuous horizontal stream = Continue Watching -> Start Watching.
    private var homeStream: (continueItems: [LibraryGroup], startItems: [LibraryGroup]) {
        let all = groupFilms(allowedFilms)
        let cont = all
            .filter { g in g.episodes.contains { let p = library.progress[$0.id] ?? 0; return p > 0 && p < 95 } }
            .map { group in
                guard !group.isShow, let inProgress = group.episodes
                    .filter({ let p = library.progress[$0.id] ?? 0; return p > 0 && p < 95 })
                    .max(by: { library.lastWatchedDate(for: $0) < library.lastWatchedDate(for: $1) })
                else { return group }
                return LibraryGroup(id: group.id, isShow: false, episodes: group.episodes, active: inProgress)
            }
            .sorted { a, b in
                let la = a.episodes.map { library.lastWatchedDate(for: $0) }.max() ?? 0
                let lb = b.episodes.map { library.lastWatchedDate(for: $0) }.max() ?? 0
                return la > lb
            }
        let contIDs = Set(cont.map(\.id))

        // Build personal taste profile from watched genres & directors
        var genreWeight = [String: Double]()
        var directorWeight = [String: Double]()
        for f in allowedFilms where library.isWatched(f) {
            if let m = library.info[f.id] {
                for g in m.genreNames { genreWeight[g, default: 0] += 1.0 }
                if let d = m.director { directorWeight[d, default: 0] += 2.5 }
            }
        }

        let startCandidates = all.filter { !contIDs.contains($0.id) }
        var startScores = [String: Double](minimumCapacity: startCandidates.count)
        let now = Date()
        for g in startCandidates {
            let f = g.active
            let m = library.info[f.id]
            var score = 0.0
            if !library.isWatched(f) { score += 20.0 }
            if let id = m?.id, library.traktWatchlistTMDB.contains(.init(tmdb: id, isMovie: f.episode == nil)) { score += 14.0 }
            if let m {
                score += (m.vote_average ?? 0) * 1.4
                for gName in m.genreNames { score += (genreWeight[gName] ?? 0) * 2.2 }
                if let dir = m.director { score += (directorWeight[dir] ?? 0) * 2.5 }
            } else {
                score += 8.0
            }
            let ageDays = max(0, now.timeIntervalSince(f.addedDate) / 86400.0)
            if ageDays < 14 { score += max(0, 6.0 - ageDays * 0.4) }
            startScores[g.id] = score
        }
        let start = startCandidates.sorted { a, b in
            let sa = startScores[a.id] ?? 0
            let sb = startScores[b.id] ?? 0
            if abs(sa - sb) > 0.05 { return sa > sb }
            return a.active.addedDate > b.active.addedDate
        }
        return (cont, start)
    }

    private var movieGroups: [LibraryGroup] {
        sortGroups(groupFilms(searchedAllowed.filter { $0.episode == nil }))
    }

    private var tvGroups: [LibraryGroup] {
        sortGroups(groupFilms(searchedAllowed.filter { $0.episode != nil }))
    }

    private var availableLibraryGenres: [String] {
        var counts = [String: Int]()
        for f in allowedFilms {
            for g in (library.info[f.id]?.genreNames ?? []) {
                counts[g, default: 0] += 1
            }
        }
        return counts.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            return a.key.localizedStandardCompare(b.key) == .orderedAscending
        }.map(\.key)
    }

    private func cachedTechInfo(for film: Film) -> MediaTechInfo? {
        guard let data = defaults.data(forKey: "techinfo." + film.key) else { return nil }
        return try? JSONDecoder().decode(MediaTechInfo.self, from: data)
    }

    private func filmMatchesFormat(_ film: Film, format: String) -> Bool {
        if format == "all" { return true }
        let name = (film.bdmvRoot ?? film.url).lastPathComponent.lowercased()
        let tech = cachedTechInfo(for: film)
        switch format {
        case "4k":
            if tech?.resolution == "4K" { return true }
            return name.contains("2160") || name.contains("4k") || name.contains("uhd")
        case "hdr":
            if let hdr = tech?.hdrBadge, !hdr.isEmpty { return true }
            return name.contains("hdr") || name.contains("dovi") || name.contains(".dv.") || name.contains("dolby.vision") || name.contains("dolby vision")
        case "atmos":
            if tech?.audioSummary.lowercased().contains("atmos") == true { return true }
            return name.contains("atmos")
        case "surround":
            if let aud = tech?.audioSummary.lowercased(),
               aud.contains("5.1") || aud.contains("7.1") || aud.contains("atmos") || aud.contains("truehd") || aud.contains("dts") {
                return true
            }
            return name.contains("5.1") || name.contains("7.1") || name.contains("ddp") || name.contains("dts") || name.contains("truehd") || name.contains("atmos")
        case "bluray":
            return film.isBluRayDisc || name.contains("bluray") || name.contains("blu-ray") || name.contains("remux")
        default:
            return true
        }
    }

    private var libraryFilterSnapshot: LibraryFilterSnapshot {
        LibraryFilterSnapshot(criteria: libraryCriteria, search: search, person: personFilter, sort: sortBy)
    }

    private func applySmartFilter(_ preset: SmartLibraryFilter) {
        libraryCriteria = preset.filters.criteria
        search = preset.filters.search
        personFilter = preset.filters.person
        sortBy = preset.filters.sort
        activeCollectionID = nil
        appliedSmartFilterID = preset.id
        filter = "Library"
    }

    private var libraryFilteredFilms: [Film] {
        filteredLibrary(using: libraryFilterSnapshot, members: activeCollection?.members)
    }

    private func filteredLibrary(using snapshot: LibraryFilterSnapshot, members: Set<String>? = nil) -> [Film] {
        allowedFilms.filter { film in
            if let members, !members.contains(film.collectionKey) { return false }
            let match = library.info[film.id]
            let criteria = snapshot.criteria
            guard criteria.includes(
                isTV: film.episode != nil,
                watched: library.isWatched(film),
                progress: library.progress[film.id] ?? 0,
                genres: match?.genreNames ?? [],
                formatMatches: filmMatchesFormat(film, format: criteria.format),
                year: Int(String((match?.release_date ?? match?.first_air_date ?? film.year).prefix(4))) ?? 0,
                rating: match?.vote_average ?? 0,
                personalRating: library.personalRating(for: film),
                duration: filterDuration(for: film)
            ) else { return false }

            if let person = snapshot.person?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !person.isEmpty {
                let director = match?.director?.lowercased().contains(person) == true
                let cast = match?.cast?.contains { $0.lowercased().contains(person) } == true
                    || match?.cast_members?.contains { $0.name.lowercased().contains(person) } == true
                if !director && !cast { return false }
            }
            return matchesSearch(film, query: snapshot.search)
        }
    }

    private func filterDuration(for film: Film) -> Double {
        if let duration = durations[film.id] { return duration }
        let stored = defaults.double(forKey: "duration." + film.key)
        return stored > 0 ? stored : (film.remoteDuration ?? 0)
    }

    private var allLibraryGroups: [LibraryGroup] {
        sortGroups(groupFilms(libraryFilteredFilms))
    }

    private var activeTabGroups: [LibraryGroup] {
        switch filter {
        case "Home":
            if library.homeLayout.usesCustomSections {
                var seen = Set<String>()
                let custom = customHomeShelves.flatMap(\.groups).filter { seen.insert($0.id).inserted }
                if !custom.isEmpty || !library.homeLayout.showsFeaturedTitle { return custom }
            }
            let st = homeStream
            return st.continueItems + st.startItems
        case "Movies": return movieGroups
        case "TV": return tvGroups
        default: return allLibraryGroups
        }
    }

    private func activeHeroFilm() -> Film? {
        featuredFilm(in: activeTabGroups)
    }

    private func featuredFilm(in pool: [LibraryGroup]) -> Film? {
        if let sel = library.selected, pool.contains(where: { $0.active == sel || $0.episodes.contains(sel) }) {
            return sel
        }
        return pool.first?.active
    }

    private func pickSurprise() {
        let pool = activeTabGroups.map(\.active).filter { $0 != library.selected }
        let unwatched = pool.filter { !library.isWatched($0) }
        if let choice = (unwatched.isEmpty ? pool : unwatched).randomElement() {
            library.select(choice)
        }
    }

    private func stepSelection(by delta: Int) {
        let groups = activeTabGroups
        guard !groups.isEmpty else { return }
        let idx = groups.firstIndex { g in
            g.active == library.selected || (library.selected != nil && g.episodes.contains(library.selected!))
        } ?? 0
        let next = min(groups.count - 1, max(0, idx + delta))
        library.select(groups[next].active)
    }

    private func formatDuration(_ seconds: Double) -> String? {
        let totalMinutes = Int((seconds / 60).rounded())
        guard totalMinutes > 0 else { return nil }
        let h = totalMinutes / 60, m = totalMinutes % 60
        if h > 0 && m > 0 { return "\(h)h \(m)m" }
        return h > 0 ? "\(h)h" : "\(m)m"
    }

    private func heroMeta(for film: Film, match: Match?) -> String {
        var parts = [String]()
        if film.isBluRayDisc { parts.append("Blu-ray") }
        if let genres = match?.genreNames, !genres.isEmpty { parts.append(genres.joined(separator: ", ")) }
        let prefix = String((match?.release_date ?? match?.first_air_date ?? film.year).prefix(4))
        if !prefix.isEmpty { parts.append(prefix) }
        let stored = defaults.double(forKey: "duration." + film.key)
        let seconds = durations[film.id] ?? (stored > 0 ? stored : film.remoteDuration)
        if let seconds, let formatted = formatDuration(seconds) { parts.append(formatted) }
        return parts.joined(separator: "  ·  ")
    }

    @ViewBuilder
    private func tileContextMenu(for group: LibraryGroup) -> some View {
        let film = group.active
        let tileWatched = library.isWatched(film)
        Button { openDetail(film) } label: {
            Label("View Details", systemImage: "info.circle")
        }
        Button { library.play(film) } label: {
            Label((library.progress[film.id] ?? 0) > 0 ? "Resume" : "Play", systemImage: "play.fill")
        }
        Button { library.enqueueNext(film) } label: {
            Label("Play Next", systemImage: "text.insert")
        }
        Button { library.toggleWatched(for: film) } label: {
            Label(tileWatched ? "Mark as Unwatched" : "Mark as Watched",
                  systemImage: tileWatched ? "eye.slash" : "checkmark.circle")
        }
        if !film.isRemote {
            Button { NSWorkspace.shared.activateFileViewerSelecting([film.bdmvRoot ?? film.dvdRoot ?? film.url]) } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }
        }
        if library.canDownload(film), offlineDownloads.entry(serverID: film.remoteServerID, itemID: film.remoteItemID) == nil {
            Button { library.downloadForOffline(film) } label: {
                Label("Download for Offline", systemImage: "arrow.down.circle")
            }
        }
        Button { collectionMembershipKeys = library.collectionKeys(for: group.episodes) } label: {
            Label("Add to Collections…", systemImage: "square.stack")
        }
        Button { library.refreshMetadata(for: film) } label: {
            Label("Refresh Artwork & Info", systemImage: "arrow.clockwise")
        }
        if library.canChangeMetadataMatch {
            Button { metadataMatchFilm = film } label: {
                Label("Match Metadata…", systemImage: "magnifyingglass")
            }
        }
        if (library.info[film.id]?.id ?? 0) > 0 {
            Button { artworkPickerFilm = film } label: {
                Label("Choose Artwork…", systemImage: "photo.on.rectangle.angled")
            }
        }
        Divider()
        Button(role: .destructive) {
            pendingDelete = group.episodes
            let name = library.info[film.id]?.title ?? library.info[film.id]?.name ?? film.title
            pendingDeleteTitle = group.isShow && group.episodes.count > 1 ? "\(name) (\(group.episodes.count) episodes)" : name
            deletePromptOpen = true
        } label: {
            Label(film.isRemote ? "Hide from Library" : "Move to Trash…", systemImage: "trash")
        }
    }

    private func hero(_ film: Film, compact: Bool = false) -> some View {
        let match = library.info[film.id]
        let position = library.progress[film.id] ?? 0
        let resume = position > 0 && position < 95
        let watched = library.isWatched(film)
        let rewatch = watched && !resume
        let meta = heroMeta(for: film, match: match)
        let primaryLabel = film.episode != nil
            ? (resume ? "Resume \(film.label)" : (rewatch ? "Rewatch \(film.label)" : "Play \(film.label)"))
            : (resume ? "Resume" : (rewatch ? "Rewatch" : "Play"))
        let buttonMode: ResumeProgressButton.FillMode = resume ? .progress(position) : (rewatch ? .full : .empty)

        return VStack(alignment: .leading, spacing: compact ? 12 : 16) {
            Button { openDetail(film, fromSelectedHome: true) } label: {
                TitleLogo(path: match?.logo_path, title: match?.title ?? match?.name ?? film.title)
            }
            .buttonStyle(.plain)
            .matchedGeometryEffect(id: "hero-logo-\(film.id)", in: heroNamespace)
            .padding(.bottom, compact ? 10 : 18)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    if film.episode != nil {
                        Text(film.label).foregroundStyle(amber)
                        if !meta.isEmpty { Text("·").foregroundStyle(.white.opacity(0.45)) }
                    }
                    if !meta.isEmpty { Text(meta).foregroundStyle(.white.opacity(0.78)) }
                }
                .font(.subheadline.weight(.medium))
                .shadow(color: .black.opacity(0.7), radius: 4, y: 1)

                if let overview = match?.overview, !overview.isEmpty {
                    Button { openDetail(film, fromSelectedHome: true) } label: {
                        Text(overview)
                            .font(.system(size: compact ? 16 : 17.5))
                            .lineSpacing(3)
                            .lineLimit(2)
                            .foregroundStyle(.white.opacity(0.90))
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: 640, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .help("Open full details")
                }
            }

            HStack(spacing: 12) {
                ResumeProgressButton(title: primaryLabel, mode: buttonMode, onHoverChange: { h in
                    hoveredHeroBtn = h ? "btn-play" : (hoveredHeroBtn == "btn-play" ? nil : hoveredHeroBtn)
                }) {
                    library.play(film, restart: rewatch)
                }
                .matchedGeometryEffect(id: "hero-play-\(film.id)", in: heroNamespace)
                .snowCatcher(id: "btn-play", cornerRadius: 18, isHovered: hoveredHeroBtn == "btn-play", hoverScale: 1.02)

                Button { openDetail(film, fromSelectedHome: true) } label: {
                    Image(systemName: "info.circle").frame(width: 24, height: 24)
                }
                .scaleEffect(hoveredHeroBtn == "btn-details" ? 1.05 : 1.0)
                .animation(.easeOut(duration: 0.14), value: hoveredHeroBtn == "btn-details")
                .onHover { h in hoveredHeroBtn = h ? "btn-details" : (hoveredHeroBtn == "btn-details" ? nil : hoveredHeroBtn) }
                .snowCatcher(id: "btn-details", cornerRadius: 18, isHovered: hoveredHeroBtn == "btn-details", hoverScale: 1.05)
                .help("Details")

                Button { ratingOpen.toggle() } label: {
                    Image(systemName: library.rating > 0 ? "star.fill" : "star").frame(width: 24, height: 24)
                }
                .scaleEffect(hoveredHeroBtn == "btn-rate" ? 1.05 : 1.0)
                .animation(.easeOut(duration: 0.14), value: hoveredHeroBtn == "btn-rate")
                .onHover { h in hoveredHeroBtn = h ? "btn-rate" : (hoveredHeroBtn == "btn-rate" ? nil : hoveredHeroBtn) }
                .matchedGeometryEffect(id: "hero-rate-\(film.id)", in: heroNamespace)
                .snowCatcher(id: "btn-rate", cornerRadius: 18, isHovered: hoveredHeroBtn == "btn-rate", hoverScale: 1.05)
                .help("Rate")
                .popover(isPresented: $ratingOpen) {
                    RatingPopover(library: library, film: film, match: match, isPresented: $ratingOpen)
                }

                GlassIconMenuButton(systemImage: "ellipsis", tintColor: .white, helpText: "More options") {
                    var items = [NativeMenuEntry]()
                    items.append(.item("View Details", symbol: "info.circle") { openDetail(film, fromSelectedHome: true) })
                    items.append(.item("Play Next", symbol: "text.insert") { library.enqueueNext(film) })
                    items.append(.item(watched ? "Mark as Unwatched" : "Mark as Watched",
                                       symbol: watched ? "eye.slash" : "checkmark.circle") {
                        library.toggleWatched(for: film)
                    })
                    if !film.isRemote {
                        items.append(.item("Reveal in Finder", symbol: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([film.bdmvRoot ?? film.dvdRoot ?? film.url])
                        })
                    }
                    items.append(.item("Add to Collections…", symbol: "square.stack") {
                        collectionMembershipKeys = library.collectionKeys(for: [film])
                    })
                    items.append(.item("Refresh Artwork & Info", symbol: "arrow.clockwise") { library.refreshMetadata(for: film) })
                    if library.canChangeMetadataMatch {
                        items.append(.item("Match Metadata…", symbol: "magnifyingglass") { metadataMatchFilm = film })
                    }
                    if (match?.id ?? 0) > 0 {
                        items.append(.item("Choose Artwork…", symbol: "photo.on.rectangle.angled") { artworkPickerFilm = film })
                    }
                    items.append(.separator)
                    items.append(.item(film.isRemote ? "Hide from Library" : "Move to Trash…", symbol: "trash", destructive: true) {
                        pendingDelete = [film]
                        pendingDeleteTitle = match?.title ?? match?.name ?? film.title
                        deletePromptOpen = true
                    })
                    return items
                } onHoverChange: { h in
                    hoveredHeroBtn = h ? "btn-more" : (hoveredHeroBtn == "btn-more" ? nil : hoveredHeroBtn)
                }
                .scaleEffect(hoveredHeroBtn == "btn-more" ? 1.05 : 1.0)
                .animation(.easeOut(duration: 0.14), value: hoveredHeroBtn == "btn-more")
                .matchedGeometryEffect(id: "hero-more-\(film.id)", in: heroNamespace)
                .snowCatcher(id: "btn-more", cornerRadius: 18, isHovered: hoveredHeroBtn == "btn-more", hoverScale: 1.05)

                if let match {
                    RatingStrip(match: match, movie: film.episode == nil, generation: generation)
                        .matchedGeometryEffect(id: "hero-ratings-\(film.id)", in: heroNamespace)
                }
                if library.rating > 0 {
                    Label(String(library.rating), systemImage: "star.fill")
                        .foregroundStyle(amber)
                        .matchedGeometryEffect(id: "hero-myrating-\(film.id)", in: heroNamespace)
                }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .tint(nil)
            .font(.headline)
            .padding(.top, 4)
        }
        .frame(maxWidth: 820, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 40)
        .padding(.bottom, compact ? 20 : 28)
        .animation(.spring(response: 0.36, dampingFraction: 0.82), value: film.id)
        .task(id: film.id + String(generation)) {
            await library.metadata(film)
            if durations[film.id] == nil, let seconds = await Artwork.shared.duration(film), !Task.isCancelled {
                durations[film.id] = seconds
            }
        }
    }

    private func horizontalRow(title: String, groups: [LibraryGroup], cardWidth: CGFloat = 152, openOnTap: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3.bold())
                .padding(.horizontal, 40)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(groups) { group in
                        let film = group.active
                        let tileWatched = library.isWatched(film)
                        let rawP = library.progress[film.id] ?? 0
                        let p = (tileWatched && !(rawP > 0 && rawP < 95)) ? 100.0 : rawP
                        LibraryTile(
                            film: film,
                            hit: library.info[film.id],
                            selected: !openOnTap && (library.selected == film || (library.selected != nil && group.episodes.contains(library.selected!))),
                            progress: p,
                            badgeText: group.badgeText
                        ) {
                            if openOnTap {
                                openDetail(film)
                            } else if library.selected == film {
                                openDetail(film, fromSelectedHome: true)
                            } else {
                                library.select(film)
                            }
                        }
                        .frame(width: cardWidth)
                        .id("\(title)::\(group.id)")
                        .modifier(LiquidTileRevealModifier(isNew: newlyAddedIDs.contains(film.id)))
                        .contextMenu { tileContextMenu(for: group) }
                        .task(id: "\(group.id)-\(film.id)-\(generation)") {
                            if library.info[film.id] == nil { await library.metadata(film) }
                        }
                    }
                }
                .padding(.horizontal, 40)
                .padding(.vertical, 4)
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            if !library.initialScanDone {
                Color.clear
            } else if library.films.isEmpty {
                Button("Add movies or folders", action: library.browse)
                    .buttonStyle(.borderedProminent).tint(amber).foregroundStyle(.black).controlSize(.large)
            } else {
                Text(!search.isEmpty ? "No matching titles" : (library.activeProfile.effectiveMaturity != .all ? "No titles match this profile's age rating" : "Nothing here yet"))
                    .font(.title2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var customHomeShelves: [HomeShelf] {
        let stream = homeStream
        return library.homeLayout.sections.flatMap { section -> [HomeShelf] in
            switch section {
            case .continueWatching:
                return [HomeShelf(id: section.rawValue, title: section.label, groups: stream.continueItems)]
            case .startWatching:
                return [HomeShelf(id: section.rawValue, title: section.label, groups: stream.startItems)]
            case .recentlyAdded:
                let recent = sortGroups(groupFilms(allowedFilms), by: "recent")
                return [HomeShelf(id: section.rawValue, title: section.label, groups: Array(recent.prefix(16)))]
            case .collections:
                let titles = allowedFilms.map { ($0, $0.collectionKey) }
                return library.collections.items.map { collection in
                    let members = titles.filter { collection.members.contains($0.1) }.map { $0.0 }
                    let groups = sortGroups(groupFilms(members), by: "title")
                    return HomeShelf(id: "collection-" + collection.id.uuidString, title: collection.name,
                                     groups: Array(groups.prefix(16)))
                }
            case .smartFilters:
                return library.smartFilters.items.map { preset in
                    let groups = sortGroups(groupFilms(filteredLibrary(using: preset.filters)), by: preset.filters.sort)
                    return HomeShelf(id: "filter-" + preset.id.uuidString, title: preset.name,
                                     groups: Array(groups.prefix(16)))
                }
            }
        }.filter { !$0.groups.isEmpty }
    }

    private var customHomeContent: some View {
        let shelves = customHomeShelves
        let groups = shelves.flatMap(\.groups)
        let stream = groups.isEmpty ? homeStream : (continueItems: [], startItems: [])
        let featured = library.homeLayout.showsFeaturedTitle
            ? featuredFilm(in: groups.isEmpty ? stream.continueItems + stream.startItems : groups)
            : nil
        return Group {
            if shelves.isEmpty && featured == nil {
                if allowedFilms.isEmpty { emptyStateView }
                else {
                    VStack(spacing: 10) {
                        Text("No Home Sections to Show").font(.title2)
                        SettingsLink { Text("Open Settings") }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                HomeShelfScroller(shelves: shelves) {
                    if let featured { hero(featured, compact: true) }
                } shelf: { item in
                    horizontalRow(title: item.title, groups: item.groups, cardWidth: 148)
                }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    // Tab 1: Home — Full-bleed Hero + Single Continuous Poster Strip (Divider only, no text headers)
    private var homeTabContent: some View {
        GeometryReader { rect in
            let st = homeStream
            let combined = st.continueItems + st.startItems
            ZStack {
                if combined.isEmpty {
                    emptyStateView
                } else if let heroFilm = activeHeroFilm() {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        hero(heroFilm)

                        let shelfH = min(286, max(206, rect.size.height * 0.35))
                        let cardW = floor((shelfH - 28) / 1.5)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .center, spacing: 16) {
                                ForEach(st.continueItems) { group in
                                    homeTile(group: group, width: cardW)
                                }
                                if !st.continueItems.isEmpty && !st.startItems.isEmpty {
                                    Capsule()
                                        .fill(Color.primary.opacity(0.22))
                                        .frame(width: 2, height: cardW * 1.15)
                                        .padding(.horizontal, 6)
                                }
                                ForEach(st.startItems) { group in
                                    homeTile(group: group, width: cardW)
                                }
                            }
                            .padding(.horizontal, 40)
                            .padding(.vertical, 8)
                            .animation(.spring(response: 0.52, dampingFraction: 0.82), value: combined.map(\.id))
                        }
                        .frame(height: shelfH)
                        .padding(.bottom, 12)
                    }
                    .frame(width: rect.size.width, height: rect.size.height)
                    .background(alignment: .top) {
                        let bg = homeBgColor ?? canvasColor
                        let bdHeight = max(540, rect.size.width * 0.5625)
                        heroBackdropLayer(for: heroFilm, fadeTo: bg) { col, _ in
                            withAnimation(.easeInOut(duration: 0.45)) { homeBgColor = col }
                        }
                        .frame(width: rect.size.width, height: bdHeight, alignment: .top)
                        .matchedGeometryEffect(id: "hero-backdrop-\(heroFilm.id)", in: heroNamespace, properties: .frame)
                    }

                    WinterSnowOverlay(ledgeBox: homeSnowBox, enabled: snowEnabled && !reduceMotion)
                }
            }
            .coordinateSpace(name: "mavloSnowSpace")
            .onPreferenceChange(SnowCatcherPreferenceKey.self) { ledges in
                if !ledges.isEmpty { homeSnowBox.ledges = ledges }
            }
        }
        .background(homeBgColor ?? canvasColor)
        .ignoresSafeArea(.container, edges: .top)
    }

    private func homeTile(group: LibraryGroup, width: CGFloat) -> some View {
        let film = group.active
        let isSelected = library.selected == film || (library.selected != nil && group.episodes.contains(library.selected!))
        let tileWatched = library.isWatched(film)
        let rawProgress = library.progress[film.id] ?? 0
        let tileProgress = (tileWatched && !(rawProgress > 0 && rawProgress < 95)) ? 100.0 : rawProgress
        return LibraryTile(
            film: film,
            hit: library.info[film.id],
            selected: isSelected,
            progress: tileProgress,
            badgeText: group.badgeText,
            showLabels: false,
            onHoverChange: { h in
                hoveredTileID = h ? group.id : (hoveredTileID == group.id ? nil : hoveredTileID)
            }
        ) {
            if isSelected {
                openDetail(film, fromSelectedHome: true)
            } else {
                library.select(film)
            }
        }
        .frame(width: width)
        .snowCatcher(id: "tile-\(group.id)", cornerRadius: 11, isScrolling: true, isHovered: hoveredTileID == group.id, hoverScale: 1.02)
        .modifier(LiquidTileRevealModifier(isNew: newlyAddedIDs.contains(film.id)))
        .contextMenu { tileContextMenu(for: group) }
        .task(id: "\(group.id)-\(film.id)-\(generation)") {
            if library.info[film.id] == nil { await library.metadata(film) }
        }
    }

    // Tab 2: Movies — Pure Curated Rows over a Tall Random Movie Backdrop + Darkened Prominent Color
    private var moviesTabContent: some View {
        let groups = movieGroups
        let bg = moviesBgColor ?? canvasColor
        return GeometryReader { rect in
        ZStack(alignment: .top) {
            if groups.isEmpty {
                emptyStateView
            } else {
                let bgFilm = groups.first(where: { $0.active.id == moviesBackdropID })?.active ?? groups[0].active
                let recent = groups.sorted { a, b in
                    if a.active.addedDate != b.active.addedDate { return a.active.addedDate > b.active.addedDate }
                    return a.active.title.localizedStandardCompare(b.active.title) == .orderedAscending
                }
                let topRated = groups
                    .filter { (library.info[$0.active.id]?.vote_average ?? 0) >= 7.0 }
                    .sorted { a, b in
                        let ra = library.info[a.active.id]?.vote_average ?? 0
                        let rb = library.info[b.active.id]?.vote_average ?? 0
                        if abs(ra - rb) > 0.01 { return ra > rb }
                        return a.active.title.localizedStandardCompare(b.active.title) == .orderedAscending
                    }
                let unmatched = groups.filter { library.info[$0.active.id] == nil }

                let collections: [(name: String, items: [LibraryGroup])] = {
                    var map = [Int: (String, [LibraryGroup])]()
                    for g in groups {
                        if let m = library.info[g.active.id], let cid = m.collection_id, let cname = m.collection_name {
                            var entry = map[cid] ?? (cname, [])
                            entry.1.append(g)
                            map[cid] = entry
                        }
                    }
                    return map.values
                        .filter { $0.1.count >= 2 }
                        .map { (name, items) in
                            let ordered = items.sorted {
                                let d0 = library.info[$0.active.id]?.release_date ?? $0.active.year
                                let d1 = library.info[$1.active.id]?.release_date ?? $1.active.year
                                return d0 < d1
                            }
                            return (name, ordered)
                        }
                        .sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
                }()

                let genreRows: [(String, [LibraryGroup])] = {
                    var buckets = [String: [LibraryGroup]]()
                    for g in groups {
                        for gName in (library.info[g.active.id]?.genreNames ?? []) {
                            buckets[gName, default: []].append(g)
                        }
                    }
                    return buckets
                        .filter { $0.value.count >= 2 }
                        .sorted { a, b in
                            if a.value.count != b.value.count { return a.value.count > b.value.count }
                            return a.key.localizedStandardCompare(b.key) == .orderedAscending
                        }
                        .prefix(6)
                        .map { ($0.key, $0.value.sorted { $0.active.title.localizedStandardCompare($1.active.title) == .orderedAscending }) }
                }()

                heroBackdropLayer(for: bgFilm, fadeTo: bg, immersive: true, brightness: moviesBgBrightness) { col, bri in
                    withAnimation(.easeInOut(duration: 0.45)) {
                        moviesBgColor = col
                        moviesBgBrightness = bri
                    }
                }
                .frame(width: rect.size.width, height: max(520, rect.size.height * 0.72))
                .allowsHitTesting(false)

                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        if !recent.isEmpty {
                            horizontalRow(title: "Recently Added", groups: Array(recent.prefix(16)))
                        }
                        ForEach(collections, id: \.name) { col in
                            horizontalRow(title: col.name, groups: col.items)
                        }
                        if topRated.count >= 2 {
                            horizontalRow(title: "Critically Acclaimed", groups: Array(topRated.prefix(16)))
                        }
                        ForEach(genreRows, id: \.0) { genreName, items in
                            horizontalRow(title: genreName, groups: items)
                        }
                        if !unmatched.isEmpty {
                            horizontalRow(title: "Local Videos", groups: unmatched)
                        }
                    }
                    .padding(.top, 108)
                    .padding(.bottom, 42)
                }
            }
        }
        }
        .onAppear {
            if moviesBackdropID == nil, let pick = groups.filter({ library.info[$0.active.id]?.backdrop_path != nil }).randomElement() ?? groups.randomElement() {
                moviesBackdropID = pick.active.id
            }
        }
        .background(bg)
        .ignoresSafeArea(.container, edges: .top)
    }

    // Tab 3: TV Shows — Pure Curated Rows over a Tall Random Show Backdrop + Darkened Prominent Color
    private var tvTabContent: some View {
        let groups = tvGroups
        let bg = tvBgColor ?? canvasColor
        return GeometryReader { rect in
        ZStack(alignment: .top) {
            if groups.isEmpty {
                emptyStateView
            } else {
                let bgFilm = groups.first(where: { $0.active.id == tvBackdropID })?.active ?? groups[0].active
                let cont = groups.filter { g in g.episodes.contains { let p = library.progress[$0.id] ?? 0; return p > 0 && p < 95 } }
                let recent = groups.sorted { a, b in
                    if a.active.addedDate != b.active.addedDate { return a.active.addedDate > b.active.addedDate }
                    return a.active.title.localizedStandardCompare(b.active.title) == .orderedAscending
                }
                let topRated = groups
                    .filter { (library.info[$0.active.id]?.vote_average ?? 0) >= 7.0 }
                    .sorted { a, b in
                        let ra = library.info[a.active.id]?.vote_average ?? 0
                        let rb = library.info[b.active.id]?.vote_average ?? 0
                        if abs(ra - rb) > 0.01 { return ra > rb }
                        return a.active.title.localizedStandardCompare(b.active.title) == .orderedAscending
                    }
                let genreRows: [(String, [LibraryGroup])] = {
                    var buckets = [String: [LibraryGroup]]()
                    for g in groups {
                        for gName in (library.info[g.active.id]?.genreNames ?? []) {
                            buckets[gName, default: []].append(g)
                        }
                    }
                    return buckets
                        .filter { $0.value.count >= 2 }
                        .sorted { a, b in
                            if a.value.count != b.value.count { return a.value.count > b.value.count }
                            return a.key.localizedStandardCompare(b.key) == .orderedAscending
                        }
                        .prefix(5)
                        .map { ($0.key, $0.value.sorted { $0.active.title.localizedStandardCompare($1.active.title) == .orderedAscending }) }
                }()

                heroBackdropLayer(for: bgFilm, fadeTo: bg, immersive: true, brightness: tvBgBrightness) { col, bri in
                    withAnimation(.easeInOut(duration: 0.45)) {
                        tvBgColor = col
                        tvBgBrightness = bri
                    }
                }
                .frame(width: rect.size.width, height: max(520, rect.size.height * 0.72))
                .allowsHitTesting(false)

                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        if !cont.isEmpty { horizontalRow(title: "Continue Series", groups: cont) }
                        if !recent.isEmpty { horizontalRow(title: "Recently Added", groups: Array(recent.prefix(16))) }
                        if topRated.count >= 2 { horizontalRow(title: "Top Rated Series", groups: Array(topRated.prefix(16))) }
                        ForEach(genreRows, id: \.0) { gName, items in
                            horizontalRow(title: gName, groups: items)
                        }
                    }
                    .padding(.top, 108)
                    .padding(.bottom, 42)
                }
            }
        }
        }
        .onAppear {
            if tvBackdropID == nil, let pick = groups.filter({ library.info[$0.active.id]?.backdrop_path != nil }).randomElement() ?? groups.randomElement() {
                tvBackdropID = pick.active.id
            }
        }
        .background(bg)
        .ignoresSafeArea(.container, edges: .top)
    }

    // Tab 4: Library — Complete Full Grid with Popular Multi-Category Filters
    private var hasActiveLibraryFilters: Bool {
        let hasPerson = !(personFilter?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasSearch = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasPerson || hasSearch
            || libraryCriteria.type != "all"
            || libraryCriteria.watch != "all"
            || libraryCriteria.genre != "all"
            || libraryCriteria.format != "all"
            || libraryCriteria.decade != "all"
            || libraryCriteria.rating != "all"
            || libraryCriteria.runtime != "all"
    }

    private func resetAllLibraryFilters() {
        withAnimation(.easeOut(duration: 0.18)) {
            personFilter = nil
            search = ""
            libraryCriteria = LibraryFilterCriteria()
            appliedSmartFilterID = nil
        }
    }

    private func libraryFilterPill(label: String, icon: String, active: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(active ? amber : Color.primary.opacity(0.72))
            Text(label)
                .font(.system(size: 12, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? Color.primary : Color.primary.opacity(0.86))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(active ? amber.opacity(0.90) : Color.secondary.opacity(0.75))
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 7)
        .glassEffect(
            active ? .regular.tint(amber.opacity(0.28)).interactive() : .regular.interactive(),
            in: Capsule()
        )
    }

    private var libraryFilterToolbar: some View {
        let genres = availableLibraryGenres
        let typeLabel = libraryCriteria.type == "movies" ? "Movies" : (libraryCriteria.type == "tv" ? "TV Shows" : "Type")
        let watchLabel: String = {
            switch libraryCriteria.watch {
            case "unwatched": return "Unwatched"
            case "inProgress": return "In Progress"
            case "watched": return "Watched"
            default: return "Status"
            }
        }()
        let formatLabel: String = {
            switch libraryCriteria.format {
            case "4k": return "4K UHD"
            case "hdr": return "HDR / DV"
            case "atmos": return "Dolby Atmos"
            case "surround": return "5.1 / 7.1"
            case "bluray": return "Blu-ray"
            default: return "Quality"
            }
        }()
        let decadeLabel: String = {
            switch libraryCriteria.decade {
            case "2020s", "2010s", "2000s", "1990s": return libraryCriteria.decade
            case "classic": return "Pre-1990"
            default: return "Decade"
            }
        }()
        let ratingLabel: String = {
            switch libraryCriteria.rating {
            case "8plus": return "8.0+ Top Rated"
            case "7plus": return "7.0+ Great"
            case "myRated": return "My Rated"
            default: return "Rating"
            }
        }()
        let runtimeLabel: String = {
            switch libraryCriteria.runtime {
            case "short": return "Short (<90m)"
            case "standard": return "90–140m"
            case "epic": return "Epic (140m+)"
            default: return "Runtime"
            }
        }()

        return ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                ForEach(library.smartFilters.items) { preset in
                    Button(preset.name) { applySmartFilter(preset) }
                }
                if !library.smartFilters.items.isEmpty { Divider() }
                Button("Manage Smart Filters…") { smartFiltersOpen = true }
            } label: {
                let active = library.smartFilters.items.first { $0.id == appliedSmartFilterID && $0.filters == libraryFilterSnapshot }
                libraryFilterPill(label: active?.name ?? "Smart Filters", icon: "line.3.horizontal.decrease.circle", active: active != nil)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Menu {
                    Picker("Type", selection: $libraryCriteria.type) {
                        Text("All Titles").tag("all")
                        Text("Movies").tag("movies")
                        Text("TV Shows").tag("tv")
                    }.pickerStyle(.inline)
                } label: {
                    libraryFilterPill(label: typeLabel, icon: "film.stack", active: libraryCriteria.type != "all")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Menu {
                    Picker("Watch Status", selection: $libraryCriteria.watch) {
                        Text("All").tag("all")
                        Text("Unwatched").tag("unwatched")
                        Text("In Progress").tag("inProgress")
                        Text("Watched").tag("watched")
                    }.pickerStyle(.inline)
                } label: {
                    libraryFilterPill(label: watchLabel, icon: "eye", active: libraryCriteria.watch != "all")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                if !genres.isEmpty {
                    Menu {
                        Picker("Genre", selection: $libraryCriteria.genre) {
                            Text("All Genres").tag("all")
                            ForEach(genres, id: \.self) { g in
                                Text(g).tag(g)
                            }
                        }.pickerStyle(.inline)
                    } label: {
                        libraryFilterPill(label: libraryCriteria.genre == "all" ? "Genre" : libraryCriteria.genre, icon: "theatermasks", active: libraryCriteria.genre != "all")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }

                Menu {
                    Picker("Quality & Audio", selection: $libraryCriteria.format) {
                        Text("All Formats").tag("all")
                        Text("4K UHD").tag("4k")
                        Text("HDR / Dolby Vision").tag("hdr")
                        Text("Dolby Atmos").tag("atmos")
                        Text("5.1 / 7.1 Surround").tag("surround")
                        Text("Blu-ray & Remux").tag("bluray")
                    }.pickerStyle(.inline)
                } label: {
                    libraryFilterPill(label: formatLabel, icon: "sparkles.tv", active: libraryCriteria.format != "all")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Menu {
                    Picker("Decade", selection: $libraryCriteria.decade) {
                        Text("All Years").tag("all")
                        Text("2020s").tag("2020s")
                        Text("2010s").tag("2010s")
                        Text("2000s").tag("2000s")
                        Text("1990s").tag("1990s")
                        Text("Classic (Pre-1990)").tag("classic")
                    }.pickerStyle(.inline)
                } label: {
                    libraryFilterPill(label: decadeLabel, icon: "calendar", active: libraryCriteria.decade != "all")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Menu {
                    Picker("Rating", selection: $libraryCriteria.rating) {
                        Text("Any Rating").tag("all")
                        Text("Top Rated (8.0+)").tag("8plus")
                        Text("Great (7.0+)").tag("7plus")
                        Text("Rated by Me").tag("myRated")
                    }.pickerStyle(.inline)
                } label: {
                    libraryFilterPill(label: ratingLabel, icon: "star", active: libraryCriteria.rating != "all")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Menu {
                    Picker("Runtime", selection: $libraryCriteria.runtime) {
                        Text("Any Length").tag("all")
                        Text("Short (< 90 min)").tag("short")
                        Text("Standard (90–140 min)").tag("standard")
                        Text("Epic (140+ min)").tag("epic")
                    }.pickerStyle(.inline)
                } label: {
                    libraryFilterPill(label: runtimeLabel, icon: "clock", active: libraryCriteria.runtime != "all")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                if let pf = personFilter, !pf.isEmpty {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) { personFilter = nil }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "person.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(amber)
                            Text(pf).font(.system(size: 12, weight: .semibold))
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .glassEffect(.regular.tint(amber.opacity(0.28)).interactive(), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Remove person filter")
                }

                let cleanSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanSearch.isEmpty {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) { search = "" }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .semibold)).foregroundStyle(amber)
                            Text(cleanSearch).font(.system(size: 12, weight: .semibold))
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .glassEffect(.regular.tint(amber.opacity(0.28)).interactive(), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Clear search filter")
                }

                if hasActiveLibraryFilters {
                    Button(action: resetAllLibraryFilters) {
                        HStack(spacing: 5) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                            Text("Clear Filters")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(amber)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .glassEffect(.regular.tint(amber.opacity(0.22)).interactive(), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 6)
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: hasActiveLibraryFilters)
        }
    }

    @ViewBuilder
    private var activeFiltersBar: some View {
        libraryFilterToolbar
    }

    private var libraryGridContent: some View {
        GeometryReader { rect in
            let groups = allLibraryGroups
            let horizontalPadding: CGFloat = 40
            let cardW: CGFloat = 158
            let minGap: CGFloat = 18
            let avail = max(cardW, rect.size.width - horizontalPadding * 2)
            let colsCount = max(1, Int(floor((avail + minGap) / (cardW + minGap))))
            let dynGap: CGFloat = colsCount > 1
                ? max(minGap, (avail - CGFloat(colsCount) * cardW) / CGFloat(colsCount - 1))
                : minGap
            let gridColumns = Array(repeating: GridItem(.fixed(cardW), spacing: dynGap, alignment: .top), count: colsCount)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(activeCollection?.name ?? "All Titles").font(.title2.bold())
                        Text("(\(groups.count))").font(.title3).foregroundStyle(.secondary)
                        Spacer()
                        if !library.unreachableServerIDs.isEmpty {
                            Button("Retry Sources", systemImage: "arrow.clockwise", action: library.scan)
                                .help("Reconnect to unavailable media servers")
                        }
                        if activeCollection != nil {
                            Button("All Titles", systemImage: "square.grid.2x2") { activeCollectionID = nil }
                        }
                        Button("Collections", systemImage: "square.stack") { collectionsOpen = true }
                        Button("Downloads", systemImage: "arrow.down.circle") { downloadsOpen = true }
                    }
                    .padding(.top, 64)

                    activeFiltersBar

                    if groups.isEmpty {
                        VStack(spacing: 12) {
                            Spacer(minLength: 80)
                            Text(hasActiveLibraryFilters ? "No titles match your active filters" : (activeCollection != nil ? "No available titles in this collection" : "Nothing in your library yet"))
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            if hasActiveLibraryFilters {
                                Button(action: resetAllLibraryFilters) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 11, weight: .bold))
                                        Text("Clear Filters")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 9)
                                    .glassEffect(.regular.tint(amber.opacity(0.28)).interactive(), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 24) {
                            ForEach(groups) { group in
                                let film = group.active
                                let tileWatched = library.isWatched(film)
                                let rawP = library.progress[film.id] ?? 0
                                let tileP = (tileWatched && !(rawP > 0 && rawP < 95)) ? 100.0 : rawP
                                LibraryTile(
                                    film: film,
                                    hit: library.info[film.id],
                                    selected: false,
                                    progress: tileP,
                                    badgeText: group.badgeText
                                ) {
                                    openDetail(film)
                                }
                                .modifier(LiquidTileRevealModifier(isNew: newlyAddedIDs.contains(film.id)))
                                .contextMenu { tileContextMenu(for: group) }
                                .task(id: "\(group.id)-\(film.id)-\(generation)") {
                                    if library.info[film.id] == nil { await library.metadata(film) }
                                }
                            }
                        }
                        .animation(.spring(response: 0.52, dampingFraction: 0.82), value: groups.map(\.id))
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.bottom, 36)
            }
        }
        .background(canvasColor)
        .ignoresSafeArea(.container, edges: .top)
    }

    private func heroBackdropLayer(for film: Film,
                                   fadeTo: Color,
                                   immersive: Bool = false,
                                   brightness: Double = 0.35,
                                   onColor: ((Color, Double) -> Void)? = nil) -> some View {
        let heroVeil = colorScheme == .dark ? fadeTo : Color.black
        let brightExcess = max(0.0, brightness - 0.32)
        let immersiveBlur: CGFloat = immersive ? CGFloat(14.0 + min(14.0, brightExcess * 32.0)) : 0.0
        let immersiveDarken: Double = immersive ? min(0.72, 0.40 + brightExcess * 0.65) : 0.0
        return HeroBackdrop(film: film, remote: library.info[film.id]?.backdrop_path, onColorExtracted: onColor)
            .scaleEffect(immersive ? 1.08 : 1.0)
            .blur(radius: immersiveBlur)
            .clipped()
            .overlay(immersive ? Color.black.opacity(immersiveDarken) : Color.clear)
            .overlay(LinearGradient(
                colors: [heroVeil.opacity(immersive ? 0.34 : (colorScheme == .dark ? 0.80 : 0.66)), .clear],
                startPoint: .leading,
                endPoint: .trailing
            ))
            .overlay(LinearGradient(stops: immersive ? [
                .init(color: heroVeil.opacity(0.36), location: 0.0),
                .init(color: .clear, location: 0.24),
                .init(color: fadeTo.opacity(0.50), location: 0.60),
                .init(color: fadeTo.opacity(0.90), location: 0.85),
                .init(color: fadeTo, location: 1.0)
            ] : [
                .init(color: heroVeil.opacity(0.22), location: 0.0),
                .init(color: .clear, location: 0.24),
                .init(color: fadeTo.opacity(colorScheme == .dark ? 0.58 : 0.40), location: 0.58),
                .init(color: fadeTo, location: 0.84)
            ], startPoint: .top, endPoint: .bottom))
            .allowsHitTesting(false)
    }

    private var topTabBar: some View {
        HStack(spacing: 2) {
            ForEach(["Home", "Movies", "TV", "Library"], id: \.self) { tab in
                let isSelected = filter == tab
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                        filter = tab
                    }
                } label: {
                    Text(tab)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.76))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.primary.opacity(0.16))
                                    .matchedGeometryEffect(id: "mavlo-tab-selection", in: tabBarNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .glassEffect(.regular, in: Capsule())
    }

    var body: some View {
        let activeBackdropBg: Color = {
            if detailFilm != nil { return homeBgColor ?? canvasColor }
            switch filter {
            case "Home": return homeBgColor ?? canvasColor
            case "Movies": return moviesBgColor ?? canvasColor
            case "TV": return tvBgColor ?? canvasColor
            default: return canvasColor
            }
        }()
        ZStack {
            activeBackdropBg.ignoresSafeArea()

            // Persistent Home backdrop underlay eliminates 1-frame AppKit NSTabView rebuild black flashes in both directions.
            if filter == "Home", !library.homeLayout.usesCustomSections || library.homeLayout.showsFeaturedTitle,
               let heroFilm = detailFilm ?? activeHeroFilm() {
                GeometryReader { bgGeo in
                    let bg = homeBgColor ?? canvasColor
                    let bdHeight = max(540, bgGeo.size.width * 0.5625)
                    heroBackdropLayer(for: heroFilm, fadeTo: bg)
                        .frame(width: bgGeo.size.width, height: bdHeight, alignment: .top)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            if let openFilm = detailFilm {
                MediaDetailPage(
                    library: library,
                    film: openFilm,
                    heroNamespace: heroNamespace,
                    useMatchedTransition: animateHeroTransition,
                    initialBgColor: filter == "Home" ? homeBgColor : (filter == "Movies" ? moviesBgColor : (filter == "TV" ? tvBgColor : nil)),
                    onBack: { closeDetail() },
                    onOpenFilm: { next in openDetail(next) },
                    onFilterPerson: { person in
                        personFilter = person
                        search = ""
                        filter = "Library"
                        closeDetail()
                    }
                )
                .id(openFilm.id)
                .zIndex(2)
                .transition(.opacity)
            } else {
                Group {
                    switch filter {
                    case "Movies": moviesTabContent
                    case "TV": tvTabContent
                    case "Library": libraryGridContent
                    default:
                        if library.homeLayout.usesCustomSections { customHomeContent }
                        else { homeTabContent }
                    }
                }
                .zIndex(1)
                .transition(.opacity)
            }
        }
        .transaction { if reduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        .asyncImageURLSession(ArtworkRequests.session)
        .navigationTitle("")
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar {
            if detailFilm != nil {
                ToolbarItem(placement: .navigation) {
                    Button(action: closeDetail) {
                        Label("Back", systemImage: "chevron.left")
                    }
                    .help("Back")
                }
                ToolbarItem(placement: .principal) {
                    Color.clear.frame(width: 1, height: 36)
                }
            } else {
                ToolbarItem(placement: .principal) {
                    topTabBar
                }
                .sharedBackgroundVisibility(.hidden)
            }
            if detailFilm == nil && (!allowedFilms.isEmpty || !search.isEmpty) {
                ToolbarItemGroup(placement: .primaryAction) {
                    if filter == "Library" || filter == "Movies" || filter == "TV" {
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
                        .help("Sort titles")
                    }

                    if filter == "Home" && WinterSnowOverlay.isWinterDate {
                        Button {
                            snowEnabled.toggle()
                        } label: {
                            Image(systemName: "snowflake")
                                .foregroundStyle(snowEnabled ? amber : .secondary)
                        }
                        .help(snowEnabled ? "Pause winter snow" : "Turn on winter snow")
                    }

                    if filter == "Home" {
                        Button(action: pickSurprise) {
                            Image(systemName: "shuffle")
                        }
                        .help("Pick a random unwatched title")
                    }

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
                                    let qTitle: String = library.info[qFilm.id]?.title ?? qFilm.title
                                    HStack(spacing: 8) {
                                        Button {
                                            queueOpen = false
                                            library.play(qFilm)
                                        } label: {
                                            Text(qTitle)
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
                        Button { statsOpen = true } label: {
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

                ToolbarItem(placement: .primaryAction) {
                    MavloSearchField(query: $search).frame(width: 204)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .onKeyPress(.leftArrow) {
            guard detailFilm == nil else { return .ignored }
            stepSelection(by: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard detailFilm == nil else { return .ignored }
            stepSelection(by: 1)
            return .handled
        }
        .onAppear {
            if library.initialScanDone && !seededKnownIDs {
                knownFilmIDs = Set(library.films.map(\.id))
                seededKnownIDs = true
            }
            if !library.films.isEmpty { preloadLibraryAssets(library.films) }
        }
        .onChange(of: library.initialScanDone) { _, done in
            if done && !seededKnownIDs {
                knownFilmIDs = Set(library.films.map(\.id))
                seededKnownIDs = true
            }
            if done && !library.films.isEmpty { preloadLibraryAssets(library.films) }
        }
        .onChange(of: library.films) { _, updated in
            let nextIDs = Set(updated.map(\.id))
            guard seededKnownIDs else {
                if library.initialScanDone { knownFilmIDs = nextIDs; seededKnownIDs = true }
                return
            }
            let added = nextIDs.subtracting(knownFilmIDs)
            knownFilmIDs = nextIDs
            if !added.isEmpty {
                newlyAddedIDs.formUnion(added)
                preloadLibraryAssets(updated.filter { added.contains($0.id) } + updated)
                Task {
                    try? await Task.sleep(for: .milliseconds(1400))
                    newlyAddedIDs.subtract(added)
                }
            }
        }
        .onChange(of: search) { _, q in
            let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if detailFilm != nil { detailFilm = nil }
                if filter == "Home" { filter = "Library" }
            }
        }
        .sheet(isPresented: $smartFiltersOpen) {
            SmartFilterEditor(library: library, snapshot: libraryFilterSnapshot, apply: applySmartFilter)
        }
        .sheet(isPresented: $collectionsOpen) {
            CollectionEditor(library: library, memberKeys: nil) { id in
                resetAllLibraryFilters()
                activeCollectionID = id
                filter = "Library"
            }
        }
        .sheet(isPresented: Binding(get: { collectionMembershipKeys != nil },
                                    set: { if !$0 { collectionMembershipKeys = nil } })) {
            CollectionEditor(library: library, memberKeys: collectionMembershipKeys ?? [], onOpen: { _ in })
        }
        .onChange(of: library.activeProfileID) { _, _ in
            activeCollectionID = nil
            if appliedSmartFilterID != nil { resetAllLibraryFilters() }
            smartFiltersOpen = false
            collectionMembershipKeys = nil
            collectionsOpen = false
        }
        .sheet(isPresented: $downloadsOpen) {
            OfflineLibrarySheet(library: library, downloads: offlineDownloads)
        }
        .sheet(item: $metadataMatchFilm) { target in
            MetadataMatchSheet(library: library, film: target)
        }
        .sheet(item: $artworkPickerFilm) { target in
            ArtworkPickerSheet(library: library, film: target)
        }
        .sheet(isPresented: $statsOpen) {
            WatchStatsSheet(library: library)
        }
        .alert("Server Offline", isPresented: Binding(
            get: { library.offlinePlaybackNotice != nil },
            set: { if !$0 { library.offlinePlaybackNotice = nil } }
        )) {
            Button("Retry Sources") { library.scan() }
            Button("OK", role: .cancel) {}
        } message: {
            Text(library.offlinePlaybackNotice ?? "")
        }
        .alert("New Viewer Profile", isPresented: $addProfileOpen) {
            TextField("Name", text: $newProfileName)
            Button("Create") { library.addProfile(name: newProfileName) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Keeps watch history, ratings, age filter, subtitles, and Trakt separate per viewer.")
        }
        .confirmationDialog(
            pendingDelete.first?.isRemote == true
                ? "Hide \"\(pendingDeleteTitle)\" from Mavlo?"
                : "Move \"\(pendingDeleteTitle)\" to Trash?",
            isPresented: $deletePromptOpen,
            titleVisibility: .visible
        ) {
            Button(pendingDelete.first?.isRemote == true ? "Hide" : "Move to Trash", role: .destructive) {
                library.deleteFilms(pendingDelete)
                pendingDelete = []
            }
            Button("Cancel", role: .cancel) { pendingDelete = [] }
        } message: {
            Text(pendingDelete.first?.isRemote == true
                 ? "Your server file and watch progress are preserved. Restore hidden titles in Settings."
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
    @AppStorage("autoTranslateMissingSubs") var autoTranslateMissingSubs = true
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
    @AppStorage("remoteStreamQuality") var remoteStreamQuality = "original"
    @AppStorage("audioLanguage") var audioLanguage = "eng,en"
    @AppStorage("language") var language = "eng,en"
    @AppStorage("size") var size = 28
    @AppStorage("subPlacementMode") var subPlacementMode = "screen"
    @AppStorage("subPosPercentPicture") var subPosPicture = 4.0
    @AppStorage("subPosPercentScreen") var subPosScreen = 5.0
    @AppStorage("subBackdrop") var subBackdrop = false
    @AppStorage("cleanSDHSubs") var cleanSDHSubs = false
    @AppStorage("subFontDesign") var subFontDesign = "sans"
    @AppStorage("subColorPreset") var subColorPreset = "white"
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
    @State private var newServerWatchUser = ""
    @State private var editingServerID: UUID?
    @State private var savingCloudSource = false
    @State private var sourceSaveError: String?
    @State private var testingServers = Set<UUID>()
    @State private var serverChecks: [UUID: (MediaServer, ServerConnectionCheck)] = [:]
    @State private var pendingLibraryBackup: LibraryBackup?
    @State private var backupMessage: String?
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
                if trakt.connected { try trakt.disconnect() }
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

    private var preferredAudioLanguages: [PreferredLanguage] {
        PreferredLanguage.orderedPreferences(for: audioLanguage)
    }

    private func toggleAudioLanguage(_ item: PreferredLanguage) {
        if item.codes == "auto" { audioLanguage = "auto"; return }
        var selected = preferredAudioLanguages
        if let index = selected.firstIndex(of: item) { selected.remove(at: index) }
        else { selected.append(item) }
        audioLanguage = selected.isEmpty ? "auto" : selected.map(\.codes).joined(separator: ",")
    }

    private var audioLanguageMenu: some View {
        LabeledContent("Preferred languages") {
            Menu {
                ForEach(PreferredLanguage.all) { item in
                    Button {
                        toggleAudioLanguage(item)
                    } label: {
                        if preferredAudioLanguages.contains(item) || (item.codes == "auto" && preferredAudioLanguages.isEmpty) {
                            Label(item.name, systemImage: "checkmark")
                        } else { Text(item.name) }
                    }
                }
            } label: {
                Text(preferredAudioLanguages.isEmpty ? "Original / Auto" : preferredAudioLanguages.map(\.name).joined(separator: ", "))
                    .lineLimit(2)
            }
            .help("Original language takes priority when selected. Other preferred languages follow the listed order.")
        }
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
            TheaterSetupSection()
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
                    subtitle: "Keeps playing in PiP when you switch apps or hide the player. Returns when you refocus the playback window.",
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
                        LiquidSlider(value: $ambientBrightness, range: 0.15...1.50, accessibilityTitle: "Ambient brightness")
                        Text("\(Int((ambientBrightness * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                    HStack(spacing: 12) {
                        Text("Spread")
                        LiquidSlider(value: $ambientSpread, range: 0.25...1.60, accessibilityTitle: "Ambient spread")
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
                        Text("\(dev.name) (\(dev.transport))")
                            .tag(preferredAudioDevice == dev.name ? dev.name : dev.uid)
                    }
                    if preferredAudioDevice != "auto",
                       !audioDevices.contains(where: { $0.uid == preferredAudioDevice || $0.name == preferredAudioDevice }) {
                        Text("Previously Selected (Unavailable)").tag(preferredAudioDevice)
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
                audioLanguageMenu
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
                        stops: [28], accessibilityTitle: "Subtitle size", accessibilityUnit: " pt"
                    )
                    Text("\(size) pt")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .trailing)
                }
                HStack(spacing: 12) {
                    Text(subPlacementMode == "picture" ? "Height in picture" : "Height")
                    LiquidSlider(
                        value: activeSubPosBinding,
                        range: 0...100,
                        step: 1,
                        stops: [subPlacementMode == "picture" ? 4.0 : 5.0], accessibilityTitle: "Subtitle height", accessibilityUnit: "%"
                    )
                    Text("\(Int(activeSubPosPercent.rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .trailing)
                }
                Picker("Font style", selection: $subFontDesign) {
                    Text("Sans").tag("sans")
                    Text("Serif").tag("serif")
                    Text("Rounded").tag("rounded")
                }
                .pickerStyle(.segmented)
                Picker("Text color", selection: $subColorPreset) {
                    Text("Crisp White").tag("white")
                    Text("Cinema Yellow").tag("yellow")
                    Text("Soft Ivory").tag("ivory")
                }
                .pickerStyle(.segmented)
                Toggle("Readable dark backdrop", isOn: $subBackdrop)
                optionToggle(
                    "Hide non-dialogue sound cues (SDH)",
                    subtitle: "Strips [music playing], (sighs), and sound descriptions while keeping spoken dialogue.",
                    isOn: $cleanSDHSubs
                )
                Toggle("Auto-download missing subtitles", isOn: $autoFetchMissingSubs)
                optionToggle(
                    "Translate missing languages",
                    subtitle: "When OpenSubtitles has no preferred language, translate available text using installed Apple translation languages.",
                    isOn: $autoTranslateMissingSubs
                )
                .disabled(!autoFetchMissingSubs)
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
                        ? "Follows whoever is speaking on screen (\(speakerEngineStatus.isEmpty ? "Vision + Audio-Visual Sync" : speakerEngineStatus)). Shares the same Height (0% bottom to 100% top) as Default mode whenever a speaker is off-screen or closer to the fallback position."
                        : (subPlacementMode == "picture"
                            ? "Positioned inside the movie frame from 0% (bottom) to 100% (top)."
                            : "Shared across Default and Speaker modes from 0% (bottom of screen) to 100% (top of screen).")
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

                        Picker("Age Rating", selection: Binding(
                            get: { prof.effectiveMaturity },
                            set: { library.setProfileMaturity(prof.id, limit: $0) }
                        )) {
                            ForEach(MaturityLimit.allCases) { limit in
                                Text(limit.shortBadge).tag(limit)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 68)
                        .help("Age maturity filter for \(prof.name)")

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
                Text("Each profile keeps its own age rating filter, watch history, ratings, Watch Stats, subtitle preferences, and Trakt account.")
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
                ForEach(library.cloudConflicts) { conflict in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(conflict.title).font(.headline)
                        Text("Choose which watch state to keep.").font(.caption).foregroundStyle(.secondary)
                        ForEach(conflict.candidates, id: \.identity) { record in
                            Button {
                                library.resolveCloudConflict(conflict, using: record)
                            } label: {
                                let location = conflict.localIdentity == record.identity ? "This Mac" : "Other Mac"
                                let status = record.watched ? "Watched" : "\(Int(record.progress))% watched"
                                HStack {
                                    Text(location + " · " + status)
                                    Spacer()
                                    Text(Date(timeIntervalSinceReferenceDate: record.updatedAt), style: .relative)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(!enableCloudSync || library.playing)
                        }
                    }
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
                    if library.isGuestProfile {
                        Text("Trakt is disabled in Guest profile.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if trakt.connected {
                        Button("Disconnect Trakt") {
                            do { try trakt.disconnect() }
                            catch { self.error = error.localizedDescription }
                        }

                    } else {
                        Button("Connect Trakt (\(library.activeProfile.name))") {
                            client = client.trimmingCharacters(in: .whitespacesAndNewlines)
                            if save() {
                                Task {
                                    await trakt.connect(authentication)
                                    if trakt.connected { await library.syncTraktAutomatically() }
                                }
                            }
                        }
                        .disabled(trakt.connecting || client.isEmpty)
                    }
                    Spacer()
                    Link("Register app", destination: URL(string: "https://trakt.tv/oauth/applications")!)
                        .font(.caption)
                }
                if !trakt.watchStatus.isEmpty {
                    Text(trakt.watchStatus).font(.caption).foregroundStyle(.secondary)

                }
                if !trakt.status.isEmpty {
                    Text(trakt.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                } else if !client.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !trakt.connected {
                    Text("Not connected — click Connect Trakt (or Restore from previous build… below) to enable watch tracking.")
                        .font(.caption)
                        .foregroundStyle(.orange)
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
                            trakt.refreshConnectionState()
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

    private func exportLibraryBackup() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Mavlo Library Backup.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try library.makeLibraryBackup().encoded().write(to: url, options: .atomic)
            backupMessage = "Library backup saved."
        } catch {
            backupMessage = error.localizedDescription
        }
    }

    private func chooseLibraryBackup() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard bytes <= LibraryBackup.maximumBytes else { throw LibraryBackup.Invalid.tooLarge }
            pendingLibraryBackup = try LibraryBackup.decode(Data(contentsOf: url))
        } catch {
            backupMessage = error.localizedDescription
        }
    }

    private var sourceKindsForForm: [MediaServer.Kind] {
        guard let id = editingServerID, let current = library.servers.first(where: { $0.id == id }) else {
            return MediaServer.Kind.allCases
        }
        return current.kind.isCloudFolder ? [current.kind] : MediaServer.Kind.allCases.filter { !$0.isCloudFolder }
    }

    private func clearServerForm() {
        editingServerID = nil
        newServerName = ""
        newServerURL = ""
        newServerKey = ""
        newServerWatchUser = ""
        sourceSaveError = nil
    }

    private var libraryTab: some View {
        let needsKey = newServerKind == .jellyfin || newServerKind == .emby || newServerKind == .plex || newServerKind.isCloudFolder
        return Form {
            HomeLayoutSettings(library: library)
            if library.canChangeMetadataMatch {
                Section("Library Backup") {
                    HStack {
                        Button("Export Backup…", action: exportLibraryBackup)
                        Button("Restore Backup…", action: chooseLibraryBackup)
                            .disabled(library.playing)
                    }
                    Text("Includes folder paths, server addresses, playback preferences, matches, and watch history. Media and sign-in credentials stay on this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let backupMessage { Text(backupMessage).font(.caption).foregroundStyle(.secondary) }
                }
                .confirmationDialog("Restore this Mavlo library backup?", isPresented: Binding(
                    get: { pendingLibraryBackup != nil },
                    set: { if !$0 { pendingLibraryBackup = nil } }
                ), titleVisibility: .visible, presenting: pendingLibraryBackup) { backup in
                    Button("Restore Library") {
                        do {
                            try library.restoreLibrary(backup)
                            backupMessage = "Library restored. Reconnect any servers and reselect folders Mavlo can’t access."
                        } catch {
                            backupMessage = error.localizedDescription
                        }
                        pendingLibraryBackup = nil
                    }
                } message: { backup in
                    Text("Merge \(backup.folders.count) folders and \(backup.sources.count) servers, import newer watch history, and apply the saved playback preferences.")
                }
            }
            if !(defaults.stringArray(forKey: "hiddenServerTitles") ?? []).isEmpty {
                Button("Restore Hidden Server Titles", action: library.restoreHiddenServerTitles)
            }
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
                                if let (tested, result) = serverChecks[server.id], tested == server {
                                    Text(result.message)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if testingServers.contains(server.id) {
                                ProgressView().controlSize(.small)
                            } else {
                                Button("Test") {
                                    testingServers.insert(server.id)
                                    Task {
                                        let result = await MediaServerClient.shared.checkConnection(to: server)
                                        if library.servers.contains(server) { serverChecks[server.id] = (server, result) }
                                        testingServers.remove(server.id)
                                    }
                                }
                                .help("Test the source connection and catalogue")
                            }
                            Button("Edit") {
                                editingServerID = server.id
                                newServerKind = server.kind
                                newServerName = server.name
                                newServerURL = server.baseURL
                                newServerKey = server.kind.isCloudFolder ? "" : server.apiKey
                                newServerWatchUser = server.watchUserID ?? ""
                                sourceSaveError = nil
                            }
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
                    ForEach(sourceKindsForForm, id: \.self) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .disabled(savingCloudSource || (editingServerID != nil && newServerKind.isCloudFolder))
                TextField(newServerKind.sourceAddressLabel, text: $newServerURL)
                SecureField(newServerKind.sourceCredentialLabel, text: $newServerKey)
                if newServerKind.isCloudFolder {
                    Text("Browse this folder and download titles for playback. Replace the access token when it expires.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let sourceSaveError {
                    Text(sourceSaveError).font(.caption).foregroundStyle(.red)
                }
                if newServerKind == .jellyfin || newServerKind == .emby {
                    TextField("Watch Sync User ID (optional)", text: $newServerWatchUser)
                        .help("Enter the server user ID when the API key is not tied to a user sign-in.")
                }
                TextField("Label (optional)", text: $newServerName)
                Button(editingServerID == nil ? "Add Source" : "Save Source") {
                    let userID = newServerWatchUser.trimmingCharacters(in: .whitespacesAndNewlines)
                    let server = MediaServer(
                        id: editingServerID ?? UUID(),
                        kind: newServerKind,
                        name: newServerName.trimmingCharacters(in: .whitespacesAndNewlines),
                        baseURL: newServerURL.trimmingCharacters(in: .whitespacesAndNewlines),
                        apiKey: newServerKey.trimmingCharacters(in: .whitespacesAndNewlines),
                        watchUserID: userID.isEmpty || (newServerKind != .emby && newServerKind != .jellyfin) ? nil : userID
                    )
                    sourceSaveError = nil
                    let editing = editingServerID != nil
                    if server.kind.isCloudFolder {
                        savingCloudSource = true
                        Task {
                            defer { savingCloudSource = false }
                            do {
                                try await library.saveCloudSource(server, editing: editing)
                                clearServerForm()
                            } catch let error as APIError {
                                sourceSaveError = error.localizedDescription
                            } catch {
                                sourceSaveError = "Couldn’t verify the cloud account. Check the access token and try again."
                            }
                        }
                    } else {
                        if editing { library.updateServer(server) }
                        else { library.addServer(server) }
                        clearServerForm()
                    }
                }
                .disabled(savingCloudSource || newServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          (newServerKind.isCloudFolder && !CloudFolderSource.validFolder(
                            newServerURL.trimmingCharacters(in: .whitespacesAndNewlines), kind: newServerKind)) ||
                          (needsKey && newServerKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ||
                          ((newServerKind == .jellyfin || newServerKind == .emby) &&
                           !newServerWatchUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                           newServerWatchUser.trimmingCharacters(in: .whitespacesAndNewlines)
                            .range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) == nil))
                if editingServerID != nil {
                    Button("Cancel Editing", action: clearServerForm)
                        .disabled(savingCloudSource)
                }
                if library.servers.contains(where: { $0.kind == .plex || $0.kind == .jellyfin || $0.kind == .emby }) {
                    Picker("Default remote stream quality", selection: $remoteStreamQuality) {
                        ForEach(RemoteStreamQuality.allCases) { q in
                            Text(q.label).tag(q.rawValue)
                        }
                    }
                }
            } header: {
                Text("Media Sources")
            }

        }
        .formStyle(.grouped)
    }

    var body: some View {
        TabView {
            Tab("Picture", systemImage: "sparkles.tv") { pictureTab }
            Tab("Audio & Subs", systemImage: "waveform") { audioSubtitlesTab }
            Tab("Accounts", systemImage: "person.crop.circle") { accountsTab }
            Tab("Library", systemImage: "folder") { libraryTab }
            Tab("Controls", systemImage: "keyboard") {
                PlaybackShortcutsSettings()
            }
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
        Letterbox.stopScansForAppTermination()
        Self.sharedLibrary?.directMovieSharePlay.stop()
        Self.sharedLibrary?.playback?.close()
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

#if !MAVLO_SERVER_COMPATIBILITY_TESTS
@main
#endif
struct Mavlo: App {
    @NSApplicationDelegateAdaptor(MavloAppDelegate.self) private var appDelegate
    @StateObject private var library = Library()
    @StateObject private var releaseUpdater = ReleaseUpdater()
    @State private var updatesOpen = false
    @State private var splashVisible = true
    @AppStorage("offeredFirstLaunchTheaterSetup") private var offeredTheaterSetup = false
    @State private var theaterOfferOpen = false
    @State private var theaterSetupOpen = false
    @State private var openURLSheetOpen = false
    @State private var joinMovieStreamInput = ""
    @State private var joinMovieStreamOpen = false

    @State private var streamURLInput = ""
    @State private var playbackQueueOpen = false
    @State private var playbackJumpOpen = false
    @State private var playbackJumpInput = ""
    @State private var playbackJumpTarget: ObjectIdentifier?
    @State private var mediaExportFilm: Film?
    @Environment(\.scenePhase) private var scenePhase

    private func openPlaybackFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .video] + extensions.union(PlaylistFile.extensions)
            .compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK else { return }
        library.openDropped(urls: panel.urls)
    }

    private func presentAutomaticUpdateIfPossible() {
        guard scenePhase == .active, !library.playing, !updatesOpen,
              UserDefaults.standard.bool(forKey: ReleaseUpdater.automaticKey),
              releaseUpdater.automaticOffer != nil else { return }
        releaseUpdater.acknowledgeOffer()
        updatesOpen = true
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                if let playback = library.playback {
                    Screening(player: playback).id(ObjectIdentifier(playback))
                } else {
                    Home(library: library)
                }
                if splashVisible {
                    LaunchSplashView(isReady: library.initialScanDone) {
                        splashVisible = false
                        guard !offeredTheaterSetup else { return }
                        offeredTheaterSetup = true
                        theaterOfferOpen = library.roots.isEmpty && library.servers.isEmpty && !library.playing
                    }
                        .zIndex(10)
                }
            }
            .frame(minWidth: 800, minHeight: 500)
            .navigationTitle("")
            .background(WindowTitleHider().allowsHitTesting(false))
            .task {
                MavloAppDelegate.sharedLibrary = library
                library.listenForDirectMovieShares()
                try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                if !library.initialScanDone { library.scan() }
            }
            .task {
                while !Task.isCancelled {
                    await releaseUpdater.checkIfDue()
                    try? await Task.sleep(for: .seconds(3600))
                }
            }
            .task {
                while !Task.isCancelled {
                    await library.syncTraktAutomatically()
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    library.rescanIfNeeded()
                    Task { await library.syncTraktAutomatically() }
                    Task { await releaseUpdater.checkIfDue() }
                    presentAutomaticUpdateIfPossible()
                }
            }
            .onChange(of: releaseUpdater.automaticOffer) { _, _ in presentAutomaticUpdateIfPossible() }
            .onChange(of: library.playing) { _, playing in
                if !playing { presentAutomaticUpdateIfPossible() }
            }
            .alert("Set Up Home Theater?", isPresented: $theaterOfferOpen) {
                Button("Set Up") { theaterSetupOpen = true }
                Button("Later", role: .cancel) { }
            } message: {
                Text("Review the connected display and audio output, or open the assistant later in Settings.")
            }
            .sheet(isPresented: $theaterSetupOpen) { TheaterSetupView() }
            .sheet(isPresented: $playbackQueueOpen) { PlaybackQueueView(library: library) }
            .sheet(item: $mediaExportFilm) { film in MediaExportView(source: film.url) }
            .alert("Jump to Time", isPresented: $playbackJumpOpen) {
                TextField("Time", text: $playbackJumpInput)
                Button("Jump") {
                    guard let seconds = PlaybackTimeEntry.seconds(playbackJumpInput),
                          let playback = library.playback, ObjectIdentifier(playback) == playbackJumpTarget else { return }
                    playback.seek(to: seconds)
                }
                .disabled(PlaybackTimeEntry.seconds(playbackJumpInput) == nil)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enter seconds, minutes:seconds, or hours:minutes:seconds.")
            }
            .sheet(isPresented: $updatesOpen) {
                ReleaseUpdateView(updater: releaseUpdater)
            }
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String { library.openFromSpotlight(id: id) }
            }
            .onOpenURL { url in
                if url.isFileURL { library.openDropped(urls: [url]) }
                else if url.scheme?.lowercased() == "mavlo" {
                    if url.host == "movie-stream" { prepareMovieStreamInvite(url.absoluteString) }
                    else { library.openDeepLink(url: url) }
                }
                else { library.playStream(url: url) }
            }
            .dropDestination(for: URL.self) { urls, _ in library.openDropped(urls: urls); return !urls.isEmpty }
            .alert("Paste Movie Invite", isPresented: $joinMovieStreamOpen) {
                TextField("Mavlo invite link", text: $joinMovieStreamInput)
                Button("Continue") {
                    prepareMovieStreamInvite(joinMovieStreamInput)
                    joinMovieStreamInput = ""
                }
                Button("Cancel", role: .cancel) { joinMovieStreamInput = "" }
            }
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
            PlaybackMenuCommands(library: library, showQueue: { playbackQueueOpen = true }, showTimeEntry: {
                guard let playback = library.playback else { return }
                playbackJumpTarget = ObjectIdentifier(playback)
                playbackJumpInput = ""
                playbackJumpOpen = true
            }, showExport: {
                guard let film = library.playback?.film else { return }
                mediaExportFilm = library.integrityTarget(for: film)
            })
            CommandGroup(after: .help) {
                Button("Play Audio Sync Test") { Task { await library.playAudioSyncTest() } }
                    .disabled(library.playing || library.preparingAudioSyncTest)
                Button("Export Redacted Crash Summary…") {
                    CrashReportExportPanel.export()
                }
                Button("Export Playback Diagnostics…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "Mavlo-Diagnostics.json"
                    panel.allowedContentTypes = [.json]
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    do {
                        let data = try DiagnosticExport.report(cache: cache,
                            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
                        try data.write(to: url, options: .atomic)
                    } catch { NSApp.presentError(error) }
                }
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    updatesOpen = true
                    Task { await releaseUpdater.check() }
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("Open Files…") { openPlaybackFiles() }.keyboardShortcut("o", modifiers: .command)
                Button("Add Movies or Folders…") { library.browse() }.keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Open Stream or URL…") { openURLSheetOpen = true }.keyboardShortcut("u", modifiers: .command)
                Button("Join Shared Movie…") { joinMovieStreamOpen = true }.disabled(library.playing)
                Button("Rescan Library") { library.scan() }.keyboardShortcut("r", modifiers: .command)
                if !library.privateFolders.isEmpty {
                    Button("Lock Private Folders") { library.panicLockPrivateFolders() }
                        .keyboardShortcut("l", modifiers: [.command, .shift])
                }
            }
        }
        Settings { Preferences(library: library, trakt: library.trakt) }
    }

    private func prepareMovieStreamInvite(_ text: String) {
        guard !library.playing else {
            NSApp.presentError(MovieStreamGuest.ConnectionError.unavailable)
            return
        }
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let invite = MovieStreamInvite(url: url) else {
            let alert = NSAlert()
            alert.messageText = "Invalid Movie Invite"
            alert.informativeText = "Ask the host to copy a fresh invite from Share Movie."
            alert.runModal()
            return
        }
        Task { @MainActor in
            await Task.yield()
            let alert = NSAlert()
            alert.messageText = "Join Shared Movie?"
            alert.informativeText = "Connect to the Mac at \(invite.host) and follow the host’s playback."
            alert.addButton(withTitle: "Join")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            do { try await library.joinMovieStream(invite) }
            catch { NSApp.presentError(MovieStreamGuest.ConnectionError.unavailable) }
        }
    }
}
