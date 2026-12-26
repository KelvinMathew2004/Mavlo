import Foundation

enum HorizontalTrackpadAction: String, CaseIterable, Identifiable {
    static let storageKey = "trackpadHorizontalAction"
    case scrub, seek, disabled
    var id: String { rawValue }
    var label: String {
        switch self {
        case .scrub: return "Scrub with Preview"
        case .seek: return "Skip 10 Seconds"
        case .disabled: return "Off"
        }
    }
}

enum VerticalTrackpadAction: String, CaseIterable, Identifiable {
    static let storageKey = "trackpadVerticalAction"
    case volume, seek, disabled
    var id: String { rawValue }
    var label: String {
        switch self {
        case .volume: return "Volume"
        case .seek: return "Skip 10 Seconds"
        case .disabled: return "Off"
        }
    }
}

enum TrackpadPinchAction: String, CaseIterable, Identifiable {
    static let storageKey = "trackpadPinchAction"
    case pictureZoom, fullScreen, disabled
    var id: String { rawValue }
    var label: String {
        switch self {
        case .pictureZoom: return "Zoom to Fill / Fit"
        case .fullScreen: return "Toggle Full Screen"
        case .disabled: return "Off"
        }
    }
}

enum PlaybackDoubleClickAction: String, CaseIterable, Identifiable {
    static let storageKey = "playbackDoubleClickAction"
    case fullScreen, pictureInPicture, playPause, disabled
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fullScreen: return "Toggle Full Screen"
        case .pictureInPicture: return "Picture in Picture"
        case .playPause: return "Play or Pause"
        case .disabled: return "Off"
        }
    }
}

enum LibraryBackSwipe: String, CaseIterable, Identifiable {
    static let storageKey = "libraryBackSwipe"
    case right, left, disabled
    var id: String { rawValue }
    var label: String {
        switch self {
        case .right: return "Swipe Right"
        case .left: return "Swipe Left"
        case .disabled: return "Off"
        }
    }

    func directedDistance(_ rightward: Double) -> Double {
        switch self {
        case .right: return rightward
        case .left: return -rightward
        case .disabled: return 0
        }
    }
}

struct PlaybackScrollGesture {
    enum Phase { case began, changed, ended, cancelled, unphased }
    enum Effect: Equatable {
        case volume(Double)
        case scrub(Double)
        case finishScrub(commit: Bool)
        case seek(Double)
        case consume
    }

    private enum Axis { case horizontal, vertical }
    private var axis: Axis?
    private var scrubbing = false
    private var stepped = false
    private var accumulated = 0.0

    mutating func finish(commit: Bool) -> Effect? {
        let effect: Effect? = scrubbing ? .finishScrub(commit: commit) : nil
        axis = nil
        scrubbing = false
        stepped = false
        accumulated = 0
        return effect
    }

    mutating func update(x: Double, y: Double, precise: Bool, momentum: Bool, phase: Phase,
                         horizontal: HorizontalTrackpadAction, vertical: VerticalTrackpadAction,
                         invertedFromDevice: Bool = false) -> Effect? {
        if momentum { return nil }
        if phase == .ended || phase == .cancelled { return finish(commit: phase == .ended) }
        if phase == .began { _ = finish(commit: false) }
        guard x.isFinite, y.isFinite else { return nil }
        if !precise {
            return abs(y) > abs(x) * 1.4 ? .volume(y * 3.5) : nil
        }

        let chosenAxis: Axis
        if let axis, phase != .unphased {
            chosenAxis = axis
        } else if abs(x) > abs(y) * 1.4, abs(x) > 0.4, horizontal != .disabled {
            chosenAxis = .horizontal
        } else if abs(y) > abs(x) * 1.4, vertical != .disabled {
            chosenAxis = .vertical
        } else {
            return nil
        }
        if phase != .unphased { axis = chosenAxis }

        // Use physical finger direction for trackpad scrubbing, regardless of Natural Scrolling.
        let horizontalMotion = invertedFromDevice ? -x : x
        switch chosenAxis {
        case .horizontal where horizontal == .scrub:
            if phase == .unphased { return .seek(horizontalMotion * 0.45) }
            scrubbing = true
            return .scrub(horizontalMotion * 0.45)
        case .vertical where vertical == .volume:
            // Volume follows finger motion independent of Natural Scrolling.
            return .volume((invertedFromDevice ? -y : y) * 0.35)
        case .horizontal where horizontal == .seek:
            return step(delta: horizontalMotion, phase: phase)
        case .vertical where vertical == .seek:
            return step(delta: y, phase: phase)
        default:
            return nil
        }
    }

    private mutating func step(delta: Double, phase: Phase) -> Effect {
        if phase == .unphased { return abs(delta) >= 18 ? .seek(delta < 0 ? -10 : 10) : .consume }
        guard !stepped else { return .consume }
        accumulated += delta
        if abs(accumulated) < 18 { return .consume }
        stepped = true
        return .seek(accumulated < 0 ? -10 : 10)
    }
}
