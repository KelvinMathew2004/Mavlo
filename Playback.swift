import Accelerate
import AVFoundation
import MediaPlayer
import ShazamKit
import SwiftUI
import UniformTypeIdentifiers

/// Container view that hosts `MovieView` so it can be cleanly reparented into native
/// macOS Picture-in-Picture (`PIP.framework`) and restored back to the main window.
final class SurfaceHostView: NSView {
    weak var movieView: MovieView?

    func attach(_ view: MovieView) {
        movieView = view
        if view.superview !== self {
            view.removeFromSuperview()
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
    }

    override func layout() {
        super.layout()
        if let movieView, movieView.superview === self {
            movieView.frame = bounds
        }
    }
}

struct MovieSurface: NSViewRepresentable {
    let surface: MovieView
    let inPiP: Bool

    func makeNSView(context: Context) -> SurfaceHostView {
        let host = SurfaceHostView(frame: .zero)
        if !inPiP { host.attach(surface) }
        return host
    }

    func updateNSView(_ host: SurfaceHostView, context: Context) {
        if !inPiP && surface.superview !== host {
            host.attach(surface)
        }
    }
}

/// Manages native macOS Picture-in-Picture via system `PIP.framework` (`PIPViewController`),
/// with a native floating `NSPanel` fallback if the system controller is unavailable.
@MainActor
final class PiPController: NSObject {
    private static var loadedFramework = false
    private var pipVC: NSViewController?
    private var contentVC: NSViewController?
    private var fallbackPanel: NSPanel?
    private weak var hostView: SurfaceHostView?
    private weak var movieView: MovieView?
    private var onTogglePlayPause: (() -> Void)?
    private var onStateChange: ((Bool) -> Void)?

    private(set) var active = false

    func enter(movieView: MovieView,
               aspect: Double,
               paused: Bool,
               onTogglePlayPause: @escaping () -> Void,
               onStateChange: @escaping (Bool) -> Void) {
        guard !active else { return }
        self.movieView = movieView
        self.hostView = movieView.superview as? SurfaceHostView
        self.onTogglePlayPause = onTogglePlayPause
        self.onStateChange = onStateChange

        let safeAspect = max(0.5, min(3.5, aspect))
        let ratio = NSSize(width: safeAspect * 100.0, height: 100.0)

        if !Self.loadedFramework {
            Self.loadedFramework = Bundle(path: "/System/Library/PrivateFrameworks/PIP.framework")?.load() ?? false
        }

        if let pipClass = NSClassFromString("PIPViewController") as? NSViewController.Type {
            let pip = pipClass.init()
            let presentSel = NSSelectorFromString("presentViewControllerAsPictureInPicture:")
            if pip.responds(to: presentSel) {
                let container = NSViewController()
                let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 480 / safeAspect))
                movieView.removeFromSuperview()
                movieView.frame = wrapper.bounds
                movieView.autoresizingMask = [.width, .height]
                wrapper.addSubview(movieView)
                container.view = wrapper

                pip.setValue(self, forKey: "delegate")
                pip.setValue(NSValue(size: ratio), forKey: "aspectRatio")
                pip.setValue(!paused, forKey: "playing")
                if let win = hostView?.window {
                    pip.setValue(win, forKey: "replacementWindow")
                    pip.setValue(NSValue(rect: hostView?.frame ?? win.contentLayoutRect), forKey: "replacementRect")
                }

                self.pipVC = pip
                self.contentVC = container
                self.active = true
                onStateChange(true)
                _ = pip.perform(presentSel, with: container)
                return
            }
        }

        let width: CGFloat = 460
        let height = max(180, width / CGFloat(safeAspect))
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(x: screenFrame.maxX - width - 24, y: screenFrame.minY + 24)
        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.aspectRatio = ratio
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .black
        panel.delegate = self

        movieView.removeFromSuperview()
        movieView.frame = panel.contentView?.bounds ?? NSRect(x: 0, y: 0, width: width, height: height)
        movieView.autoresizingMask = [.width, .height]
        panel.contentView?.addSubview(movieView)
        panel.orderFrontRegardless()

        self.fallbackPanel = panel
        self.active = true
        onStateChange(true)
    }

    func update(paused: Bool, aspect: Double) {
        guard active else { return }
        let safeAspect = max(0.5, min(3.5, aspect))
        let ratio = NSSize(width: safeAspect * 100.0, height: 100.0)
        if let pipVC {
            pipVC.setValue(!paused, forKey: "playing")
            pipVC.setValue(NSValue(size: ratio), forKey: "aspectRatio")
        }
        fallbackPanel?.aspectRatio = ratio
    }

    func exit() {
        guard active else { return }
        if let pipVC, let contentVC {
            let dismissSel = NSSelectorFromString("dismissViewController:")
            if pipVC.responds(to: dismissSel) {
                _ = pipVC.perform(dismissSel, with: contentVC)
            }
        }
        finishExit()
    }

    private func finishExit() {
        guard active else { return }
        active = false
        fallbackPanel?.delegate = nil
        fallbackPanel?.orderOut(nil)
        fallbackPanel = nil
        pipVC = nil
        contentVC = nil
        if let hostView, let movieView {
            hostView.attach(movieView)
        }
        onStateChange?(false)
    }

    @objc func pipShouldClose(_ pip: AnyObject) -> Bool { true }
    @objc func pipDidClose(_ pip: AnyObject) { finishExit() }
    @objc func pipActionPlay(_ pip: AnyObject) { onTogglePlayPause?() }
    @objc func pipActionPause(_ pip: AnyObject) { onTogglePlayPause?() }
    @objc func pipActionStop(_ pip: AnyObject) { finishExit() }
}

extension PiPController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        finishExit()
    }
}

/// Detects the true cinema output display (including when a MacBook is mirrored to an HDMI projector)
/// and matches its refresh rate to 23.976 / 24p to eliminate 3:2 pulldown judder.
@MainActor
final class DisplaySync {
    private var originalDisplay: CGDirectDisplayID?
    private var originalMode: CGDisplayMode?

    struct OutputProfile {
        let displayID: CGDirectDisplayID
        let screen: NSScreen?
        let isExternal: Bool
        let isMirroredToExternal: Bool
        let supportsP3: Bool
        let edrHeadroom: Double
    }

    static func displayID(for screen: NSScreen?) -> CGDirectDisplayID? {
        guard let num = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return CGDirectDisplayID(num.uint32Value)
    }

    /// Resolves the actual viewing target: if the current screen is mirrored to an external HDMI
    /// projector/TV (e.g., EPSON PJ), inspects and adapts to that external display instead of the MacBook panel.
    static func resolveOutput(for windowScreen: NSScreen?) -> OutputProfile {
        let fallbackScreen = windowScreen ?? NSScreen.main
        let primaryID = displayID(for: fallbackScreen) ?? CGMainDisplayID()
        var targetID = primaryID
        var mirroredExternal = false

        if CGDisplayIsInMirrorSet(primaryID) != 0 {
            var online = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            if CGGetOnlineDisplayList(16, &online, &count) == .success {
                for i in 0..<Int(count) {
                    let cand = online[i]
                    if CGDisplayIsInMirrorSet(cand) != 0 && CGDisplayIsBuiltin(cand) == 0 {
                        targetID = cand
                        mirroredExternal = true
                        break
                    }
                }
            }
        }

        let matchedScreen = NSScreen.screens.first { displayID(for: $0) == targetID } ?? fallbackScreen
        let isExternal = CGDisplayIsBuiltin(targetID) == 0
        let supportsP3: Bool = {
            if let cg = matchedScreen?.colorSpace?.cgColorSpace {
                return cg.isWideGamutRGB
            }
            return false
        }()
        let potentialEDR = Double(matchedScreen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0)
        let currentEDR = Double(matchedScreen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
        let headroom = max(potentialEDR, currentEDR)

        return OutputProfile(
            displayID: targetID,
            screen: matchedScreen,
            isExternal: isExternal,
            isMirroredToExternal: mirroredExternal,
            supportsP3: supportsP3,
            edrHeadroom: headroom
        )
    }

    func match(fps: Double, on screen: NSScreen?, fullScreen: Bool) {
        let profile = Self.resolveOutput(for: screen)
        guard profile.isExternal || fullScreen else { return }
        let id = profile.displayID
        guard let current = CGDisplayCopyDisplayMode(id) else { return }
        let currentHz = current.refreshRate
        if currentHz > 0, isGoodMultiple(displayHz: currentHz, videoFPS: fps) { return }

        guard let modes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode] else { return }
        let sameRes = modes.filter {
            $0.width == current.width && $0.height == current.height &&
            $0.pixelWidth == current.pixelWidth && $0.pixelHeight == current.pixelHeight &&
            $0.refreshRate > 0
        }
        guard let best = sameRes
            .filter({ isGoodMultiple(displayHz: $0.refreshRate, videoFPS: fps) })
            .min(by: { abs($0.refreshRate - fps) < abs($1.refreshRate - fps) }) else { return }

        if originalMode == nil {
            originalDisplay = id
            originalMode = current
        }
        CGDisplaySetDisplayMode(id, best, nil)
    }

    func restore() {
        if let id = originalDisplay, let mode = originalMode {
            CGDisplaySetDisplayMode(id, mode, nil)
        }
        originalDisplay = nil
        originalMode = nil
    }

    private func isGoodMultiple(displayHz: Double, videoFPS: Double) -> Bool {
        guard videoFPS >= 20, displayHz >= 20 else { return false }
        for mult in [1.0, 2.0, 3.0, 4.0, 5.0] {
            if abs(displayHz - videoFPS * mult) <= 0.15 { return true }
        }
        return false
    }
}

/// Fades secondary monitors to pure black during full-screen cinema playback so stray screen light
/// never washes out a dark projector room.
@MainActor
final class ScreenBlackout {
    private var curtains = [NSWindow]()

    func update(enabled: Bool, activeWindow: NSWindow?) {
        clear()
        guard enabled,
              let activeWindow,
              activeWindow.styleMask.contains(.fullScreen),
              let activeScreen = activeWindow.screen,
              NSScreen.screens.count > 1 else { return }

        for screen in NSScreen.screens where screen != activeScreen {
            let curtain = NSWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false,
                screen: screen
            )
            curtain.backgroundColor = .black
            curtain.isOpaque = true
            curtain.hasShadow = false
            curtain.ignoresMouseEvents = true
            curtain.level = .screenSaver
            curtain.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            curtain.alphaValue = 0
            curtain.orderFrontRegardless()
            curtains.append(curtain)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                curtain.animator().alphaValue = 1
            }
        }
    }

    func clear() {
        for win in curtains { win.orderOut(nil) }
        curtains.removeAll()
    }
}

/// Integrates Defuse with macOS hardware media keys, AirPods play/pause, and Control Center Now Playing.
@MainActor
final class NowPlayingController {
    private var tokens = [Any]()

    func attach(title: String,
                onPlay: @escaping () -> Void,
                onPause: @escaping () -> Void,
                onToggle: @escaping () -> Void,
                onSkipForward: @escaping () -> Void,
                onSkipBackward: @escaping () -> Void,
                onSeek: @escaping (Double) -> Void) {
        detach()
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        center.changePlaybackPositionCommand.isEnabled = true

        tokens.append(center.playCommand.addTarget { _ in onPlay(); return .success })
        tokens.append(center.pauseCommand.addTarget { _ in onPause(); return .success })
        tokens.append(center.togglePlayPauseCommand.addTarget { _ in onToggle(); return .success })
        tokens.append(center.skipForwardCommand.addTarget { _ in onSkipForward(); return .success })
        tokens.append(center.skipBackwardCommand.addTarget { _ in onSkipBackward(); return .success })
        tokens.append(center.changePlaybackPositionCommand.addTarget { event in
            guard let pos = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            onSeek(pos.positionTime)
            return .success
        })

        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue
        ]
        MPNowPlayingInfoCenter.default().playbackState = .playing
    }

    func update(time: Double, duration: Double, paused: Bool) {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        info[MPNowPlayingInfoPropertyPlaybackRate] = paused ? 0.0 : 1.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = paused ? .paused : .playing
    }

    func detach() {
        let center = MPRemoteCommandCenter.shared()
        for t in tokens {
            center.playCommand.removeTarget(t)
            center.pauseCommand.removeTarget(t)
            center.togglePlayPauseCommand.removeTarget(t)
            center.skipForwardCommand.removeTarget(t)
            center.skipBackwardCommand.removeTarget(t)
            center.changePlaybackPositionCommand.removeTarget(t)
        }
        tokens.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }
}

struct Track: Identifiable, Equatable {
    let id: String
    let title: String
    let kind: String
    let lang: String
    let rawTitle: String
    let codec: String
    let isImage: Bool
}

struct ChapterMark: Identifiable, Equatable {
    let id: Int
    let title: String
    let time: Double
}

struct SkipSegment: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case recap = "Skip Recap"
        case intro = "Skip Intro"
        case credits = "Skip Credits"
    }
    let id: String
    let kind: Kind
    let start: Double
    let end: Double
}

struct OnlineSubtitle: Identifiable, Equatable, Sendable {
    let id: String
    let lang: String
    let displayLang: String
    let url: URL
}

/// Formats ISO language codes & codec tags into clean, human-readable cinema labels.
private enum TrackFormatter {
    static func languageName(for raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "und", trimmed.lowercased() != "unk" else { return nil }
        let normalized = trimmed.replacingOccurrences(of: "_", with: "-")
        if let localized = Locale.current.localizedString(forIdentifier: normalized), !localized.isEmpty {
            return localized.prefix(1).uppercased() + localized.dropFirst()
        }
        let primary = normalized.split(separator: "-").first.map(String.init) ?? normalized
        if let localized = Locale.current.localizedString(forLanguageCode: primary), !localized.isEmpty {
            return localized.prefix(1).uppercased() + localized.dropFirst()
        }
        return nil
    }

    static func audioFormat(codec: String, channels: Int, title: String) -> String? {
        let c = codec.lowercased()
        let t = title.lowercased()
        let atmos = t.contains("atmos")
        let dtsX = t.contains("dts:x") || t.contains("dts-x") || t.contains("dtsx")

        let base: String
        switch c {
        case "truehd": base = atmos ? "TrueHD Atmos" : "TrueHD"
        case "eac3": base = atmos ? "Dolby Digital+ Atmos" : "Dolby Digital+"
        case "ac3": base = "Dolby Digital"
        case "dts":
            if dtsX { base = "DTS:X" }
            else if t.contains("hd") || t.contains("ma") { base = "DTS-HD MA" }
            else { base = "DTS" }
        case "flac": base = "FLAC"
        case "alac": base = "ALAC"
        case "aac": base = "AAC"
        case "opus": base = "Opus"
        case "mp3": base = "MP3"
        default:
            if c.hasPrefix("pcm_") { base = "PCM" }
            else if c.isEmpty { base = "" }
            else { base = c.uppercased() }
        }

        let ch: String
        switch channels {
        case 8: ch = "7.1"
        case 6: ch = "5.1"
        case 2: ch = "2.0"
        case 1: ch = "Mono"
        default: ch = channels > 0 ? "\(channels)ch" : ""
        }

        let combined = [base, ch].filter { !$0.isEmpty }.joined(separator: " ")
        return combined.isEmpty ? nil : combined
    }

    static func audioLabel(lang: String, title: String, codec: String, channels: Int, fallbackID: String) -> String {
        let language = languageName(for: lang)
        let format = audioFormat(codec: codec, channels: channels, title: title)
        let lowerTitle = title.lowercased()
        var qualifiers = [String]()
        if lowerTitle.contains("commentary") { qualifiers.append("Commentary") }
        if lowerTitle.contains("descriptive") || lowerTitle.contains("audio description") { qualifiers.append("AD") }

        var parts = [String]()
        if let language {
            parts.append(language)
        } else if !title.isEmpty {
            parts.append(title)
        } else {
            parts.append("Track \(fallbackID)")
        }
        if let format { parts.append(format) }
        parts.append(contentsOf: qualifiers)
        return parts.joined(separator: " · ")
    }

    static func subtitleLabel(lang: String, title: String, forced: Bool, fallbackID: String) -> String {
        let language = languageName(for: lang)
        let lowerTitle = title.lowercased()
        var qualifiers = [String]()
        if forced || lowerTitle.contains("forced") { qualifiers.append("Forced") }
        if lowerTitle.contains("sdh") || lowerTitle.contains("hearing") { qualifiers.append("SDH") }
        if lowerTitle.contains("commentary") { qualifiers.append("Commentary") }
        if lowerTitle.contains("signs") || lowerTitle.contains("songs") { qualifiers.append("Signs & Songs") }

        var parts = [String]()
        if let language {
            parts.append(language)
        } else if !title.isEmpty {
            parts.append(title)
        } else {
            parts.append("Track \(fallbackID)")
        }
        parts.append(contentsOf: qualifiers)
        return parts.joined(separator: " · ")
    }
}

/// Fast keyframe thumbnail strip + cache for instant hover scrubbing previews (with optional letterbox crop).
actor ThumbnailPreviewer {
    static let shared = ThumbnailPreviewer()
    private var memory = [String: Data]()
    private var order = [String]()
    private var prewarmedKeys = Set<String>()
    private var stepSeconds = [String: Double]()
    private let limit = 160

    private func cacheKey(filmKey: String, cropInset: Int) -> String {
        "\(filmKey)-\(cropInset)"
    }

    private func store(_ data: Data, key: String) {
        if memory[key] == nil {
            order.append(key)
        }
        memory[key] = data
        if order.count > limit, let oldest = order.first {
            order.removeFirst()
            memory.removeValue(forKey: oldest)
        }
    }

    func prewarm(for film: Film, duration: Double, cropInset: Int, cropHeight: Int) async {
        guard film.url.isFileURL, duration > 15 else { return }
        let cKey = cacheKey(filmKey: film.key, cropInset: cropInset)
        guard !prewarmedKeys.contains(cKey) else { return }
        prewarmedKeys.insert(cKey)

        let count = 72.0
        let step = max(5.0, (duration / count).rounded())
        stepSeconds[cKey] = step

        let dir = cache.appendingPathComponent("thumbs-\(cKey)", isDirectory: true)
        let fm = FileManager.default
        if let existing = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
           existing.count >= 20 {
            for file in existing where file.pathExtension == "jpg" {
                if let idx = Int(file.deletingPathExtension().lastPathComponent),
                   let data = try? Data(contentsOf: file), !data.isEmpty {
                    let sec = Int(Double(max(0, idx - 1)) * step)
                    store(data, key: "\(cKey)-\(sec)")
                }
            }
            return
        }

        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var vfParts = [String]()
        if cropInset > 0 && cropHeight > cropInset * 2 {
            vfParts.append("crop=iw:\(cropHeight - 2 * cropInset):0:\(cropInset)")
        }
        vfParts.append("fps=1/\(Int(step))")
        vfParts.append("scale=320:-2:flags=fast_bilinear")

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .utility
        task.arguments = [
            "-nostdin", "-v", "error", "-an", "-sn", "-dn",
            "-skip_frame", "nokey",
            "-i", film.id,
            "-vf", vfParts.joined(separator: ","),
            "-q:v", "6", "-y",
            dir.appendingPathComponent("%04d.jpg").path
        ]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return }
        task.waitUntilExit()
        guard !Task.isCancelled else { return }

        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "jpg" {
                if let idx = Int(file.deletingPathExtension().lastPathComponent),
                   let data = try? Data(contentsOf: file), !data.isEmpty {
                    let sec = Int(Double(max(0, idx - 1)) * step)
                    store(data, key: "\(cKey)-\(sec)")
                }
            }
        }
    }

    func thumbnail(for film: Film, at seconds: Double, cropInset: Int, cropHeight: Int) async -> Data? {
        guard film.url.isFileURL else { return nil }
        let cKey = cacheKey(filmKey: film.key, cropInset: cropInset)
        if let step = stepSeconds[cKey], step > 0 {
            let snapped = max(0, Int((seconds / step).rounded()) * Int(step))
            if let hit = memory["\(cKey)-\(snapped)"] { return hit }
            let prev = max(0, snapped - Int(step))
            if let hit = memory["\(cKey)-\(prev)"] { return hit }
        }

        let bucket = max(0, Int((seconds / 5.0).rounded()) * 5)
        let key = "\(cKey)-exact-\(bucket)"
        if let hit = memory[key] { return hit }
        guard !Task.isCancelled else { return nil }

        var vfParts = [String]()
        if cropInset > 0 && cropHeight > cropInset * 2 {
            vfParts.append("crop=iw:\(cropHeight - 2 * cropInset):0:\(cropInset)")
        }
        vfParts.append("scale=320:-2:flags=fast_bilinear")

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .userInitiated
        task.arguments = [
            "-nostdin", "-v", "error", "-an", "-sn", "-dn",
            "-ss", String(bucket), "-i", film.id,
            "-frames:v", "1", "-vf", vfParts.joined(separator: ","),
            "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", "6", "-"
        ]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard !Task.isCancelled, task.terminationStatus == 0, !data.isEmpty else { return nil }

        store(data, key: key)
        return data
    }
}

/// Identifies the song currently playing in the movie using Apple's native ShazamKit framework.
struct IdentifiedSong: Equatable, Sendable {
    let title: String
    let artist: String
    let artworkURL: URL?
    let webURL: URL?
}

private final class ShazamDelegateBridge: NSObject, SHSessionDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<Result<IdentifiedSong?, Error>, Never>?
    private let lock = NSLock()

    init(continuation: CheckedContinuation<Result<IdentifiedSong?, Error>, Never>) {
        self.continuation = continuation
    }

    private func finish(_ result: Result<IdentifiedSong?, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: result)
    }

    func session(_ session: SHSession, didFind match: SHMatch) {
        if let item = match.mediaItems.first {
            let song = IdentifiedSong(
                title: item.title ?? "Unknown Track",
                artist: item.artist ?? "",
                artworkURL: item.artworkURL,
                webURL: item.appleMusicURL ?? item.webURL
            )
            finish(.success(song))
        } else {
            finish(.success(nil))
        }
    }

    func session(_ session: SHSession, didNotFindMatchFor signature: SHSignature, error: Error?) {
        if let error {
            finish(.failure(error))
        } else {
            finish(.success(nil))
        }
    }
}

actor SongIdentifier {
    static let shared = SongIdentifier()

    func identify(mediaPath: String, audioFFIndex: Int?, at seconds: Double) async -> (song: IdentifiedSong?, message: String) {
        let sampleRate = 44100.0
        let start = max(0.0, seconds - 4.0)
        let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .userInitiated
        task.arguments = [
            "-nostdin", "-v", "error",
            "-ss", String(format: "%.2f", start), "-t", "10",
            "-i", mediaPath, "-map", map, "-vn", "-sn", "-dn",
            "-ac", "1", "-ar", String(Int(sampleRate)), "-f", "f32le", "-"
        ]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return (nil, "Could not sample audio track.") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, data.count >= 44100 * 4 * 3 else {
            return (nil, "Not enough audio to identify song.")
        }

        let frameCount = data.count / MemoryLayout<Float>.size
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channel = buffer.floatChannelData?[0] else {
            return (nil, "Audio buffer initialization failed.")
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { raw in
            if let base = raw.bindMemory(to: Float.self).baseAddress {
                channel.update(from: base, count: frameCount)
            }
        }

        let generator = SHSignatureGenerator()
        do {
            try generator.append(buffer, at: nil)
        } catch {
            return (nil, "Could not fingerprint audio.")
        }
        let signature = generator.signature()

        let session = SHSession()
        let result: Result<IdentifiedSong?, Error> = await withCheckedContinuation { cont in
            let bridge = ShazamDelegateBridge(continuation: cont)
            session.delegate = bridge
            session.match(signature)
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                _ = bridge
                bridge.session(session, didNotFindMatchFor: signature, error: nil)
            }
        }

        switch result {
        case .success(let song):
            if let song { return (song, "") }
            return (nil, "No song recognized in this scene.")
        case .failure(let error):
            let desc = error.localizedDescription
            if desc.lowercased().contains("entitlement") || desc.lowercased().contains("token") || desc.lowercased().contains("developer") {
                return (nil, "ShazamKit needs an Apple Developer Team ID in Xcode to match songs.")
            }
            return (nil, "Shazam couldn't match this scene.")
        }
    }
}

/// Fetches free, zero-key Intro/Recap/Credits timestamps from TheIntroDB & IntroDB,
/// merged with instant offline MKV chapter heuristics.
enum SegmentLookup {
    private struct TheIntroDBResponse: Decodable {
        struct Seg: Decodable { let start_ms: Double?; let end_ms: Double? }
        let intro: [Seg]?
        let recap: [Seg]?
        let credits: [Seg]?
    }
    private struct IntroDBResponse: Decodable {
        let start_sec: Double?
        let end_sec: Double?
    }

    static func fetch(imdbID: String?, tmdbID: Int?, season: Int?, episode: Int?,
                      chapters: [ChapterMark], duration: Double) async -> [SkipSegment] {
        var found = [SkipSegment]()

        if let tmdbID {
            var comps = URLComponents(string: "https://api.theintrodb.org/v1/media")!
            var items = [URLQueryItem(name: "tmdb_id", value: String(tmdbID))]
            if let season, let episode {
                items.append(URLQueryItem(name: "season", value: String(season)))
                items.append(URLQueryItem(name: "episode", value: String(episode)))
            }
            comps.queryItems = items
            if let url = comps.url,
               let (data, resp) = try? await URLSession.shared.data(from: url),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let decoded = try? JSONDecoder().decode(TheIntroDBResponse.self, from: data) {
                for (i, s) in (decoded.recap ?? []).enumerated() {
                    if let a = s.start_ms, let b = s.end_ms, b > a + 3000 {
                        found.append(SkipSegment(id: "tidb-recap-\(i)", kind: .recap, start: a / 1000, end: b / 1000))
                    }
                }
                for (i, s) in (decoded.intro ?? []).enumerated() {
                    if let a = s.start_ms, let b = s.end_ms, b > a + 3000 {
                        found.append(SkipSegment(id: "tidb-intro-\(i)", kind: .intro, start: a / 1000, end: b / 1000))
                    }
                }
                for (i, s) in (decoded.credits ?? []).enumerated() {
                    if let a = s.start_ms, a > 60_000 {
                        let b = (s.end_ms ?? (duration * 1000)) / 1000
                        found.append(SkipSegment(id: "tidb-credits-\(i)", kind: .credits, start: a / 1000, end: max(a / 1000 + 5, b)))
                    }
                }
            }
        }

        if !found.contains(where: { $0.kind == .intro }),
           let imdbID, let season, let episode,
           let url = URL(string: "https://api.introdb.app/intro?imdb_id=\(imdbID)&season=\(season)&episode=\(episode)"),
           let (data, resp) = try? await URLSession.shared.data(from: url),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let decoded = try? JSONDecoder().decode(IntroDBResponse.self, from: data),
           let a = decoded.start_sec, let b = decoded.end_sec, b > a + 3 {
            found.append(SkipSegment(id: "idb-intro", kind: .intro, start: a, end: b))
        }

        for (idx, ch) in chapters.enumerated() {
            let lower = ch.title.lowercased()
            let nextTime = idx + 1 < chapters.count ? chapters[idx + 1].time : duration
            guard nextTime > ch.time + 5 else { continue }
            if !found.contains(where: { $0.kind == .recap }),
               lower.contains("recap") || lower.contains("previously") {
                found.append(SkipSegment(id: "ch-recap-\(idx)", kind: .recap, start: ch.time, end: nextTime))
            } else if !found.contains(where: { $0.kind == .intro }),
                      (lower.contains("intro") || lower.contains("opening") || lower == "op" || lower.contains("title sequence")),
                      nextTime - ch.time <= 210 {
                found.append(SkipSegment(id: "ch-intro-\(idx)", kind: .intro, start: ch.time, end: nextTime))
            } else if !found.contains(where: { $0.kind == .credits }),
                      (lower.contains("credit") || lower.contains("ending") || lower.contains("outro")),
                      ch.time > duration * 0.65 {
                found.append(SkipSegment(id: "ch-credits-\(idx)", kind: .credits, start: ch.time, end: nextTime))
            }
        }
        return found
    }
}

/// Free, zero-API-key OpenSubtitles v3 search and download (ordered by popularity within preferred languages).
enum OnlineSubtitleClient {
    private struct Response: Decodable {
        struct Item: Decodable { let id: String; let url: String; let lang: String }
        let subtitles: [Item]?
    }

    static func search(imdbID: String, season: Int?, episode: Int?, preferredLangs: [String]) async -> [OnlineSubtitle] {
        let type = (season != nil && episode != nil) ? "series" : "movie"
        let idPath = (season != nil && episode != nil) ? "\(imdbID):\(season!):\(episode!)" : imdbID
        guard let url = URL(string: "https://opensubtitles-v3.strem.io/subtitles/\(type)/\(idPath).json"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(Response.self, from: data) else { return [] }

        let items = (decoded.subtitles ?? []).compactMap { item -> OnlineSubtitle? in
            guard let subURL = URL(string: item.url) else { return nil }
            let name = TrackFormatter.languageName(for: item.lang) ?? item.lang.uppercased()
            return OnlineSubtitle(id: item.id, lang: item.lang.lowercased(), displayLang: name, url: subURL)
        }

        // Preserve OpenSubtitles popularity ordering within preferred languages first, then others.
        let prefs = Set(preferredLangs.map { $0.lowercased() })
        let preferred = items.filter { prefs.contains($0.lang) || prefs.contains(String($0.lang.prefix(2))) }
        let others = items.filter { !(prefs.contains($0.lang) || prefs.contains(String($0.lang.prefix(2)))) }
        return preferred + others
    }

    static func download(_ sub: OnlineSubtitle, filmKey: String) async -> URL? {
        guard let (data, resp) = try? await URLSession.shared.data(from: sub.url),
              (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return nil }
        let safeID = sub.id.filter { $0.isLetter || $0.isNumber }
        let dest = cache.appendingPathComponent("osub-\(filmKey)-\(safeID).srt")
        do {
            try data.write(to: dest, options: .atomic)
            return dest
        } catch { return nil }
    }
}

/// Aligns text subtitle cues to spoken dialogue in the audio track using
/// multi-window speech-band energy envelope cross-correlation (up to ±60 s offset).
actor SubtitleSync {
    static let shared = SubtitleSync()
    private let binHz = 10.0

    func estimateDelay(mediaPath: String, audioFFIndex: Int?, subtitlePath: String?,
                       subtitleFFIndex: Int?, duration: Double) async -> Double? {
        guard duration > 45 else { return nil }
        let cues: [(Double, Double)]
        if let subtitlePath {
            cues = parseCues(from: URL(fileURLWithPath: subtitlePath))
        } else if let subtitleFFIndex {
            guard let extracted = extractSubtitle(mediaPath: mediaPath, streamIndex: subtitleFFIndex) else { return nil }
            defer { try? FileManager.default.removeItem(at: extracted) }
            cues = parseCues(from: extracted)
        } else {
            return nil
        }
        guard cues.count >= 15 else { return nil }

        let windowLen = min(600.0, max(120.0, duration - 40.0))
        let candidateFractions = [0.15, 0.35, 0.55]
        let windowStart: Double = candidateFractions
            .map { min(max(20.0, duration * $0), max(20.0, duration - windowLen - 15.0)) }
            .max(by: { a, b in
                let countA = cues.filter { $0.0 >= a && $0.0 <= a + windowLen }.count
                let countB = cues.filter { $0.0 >= b && $0.0 <= b + windowLen }.count
                return countA < countB
            }) ?? max(20.0, duration * 0.15)
        guard windowLen >= 120, !Task.isCancelled else { return nil }

        guard let audioEnv = extractSpeechEnvelope(mediaPath: mediaPath, audioFFIndex: audioFFIndex,
                                                   start: windowStart, length: windowLen) else { return nil }
        guard !Task.isCancelled else { return nil }

        let subEnv = buildSubtitleEnvelope(cues: cues, start: windowStart, count: audioEnv.count)
        let activeBins = subEnv.reduce(0) { $0 + ($1 > 0.5 ? 1 : 0) }
        guard activeBins >= 35 else { return nil }

        return bestLag(audio: audioEnv, subs: subEnv, maxLagBins: Int(60.0 * binHz))
    }

    private func extractSubtitle(mediaPath: String, streamIndex: Int) -> URL? {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("defuse-sync-\(UUID().uuidString).srt")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .utility
        task.arguments = ["-nostdin", "-v", "error", "-y", "-i", mediaPath,
                          "-map", "0:\(streamIndex)", "-c:s", "srt", temp.path]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run(); task.waitUntilExit() } catch { return nil }
        guard task.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: temp)
            return nil
        }
        return temp
    }

    private func parseCues(from url: URL) -> [(Double, Double)] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        var cues = [(Double, Double)]()
        let ext = url.pathExtension.lowercased()
        if ext == "ass" || ext == "ssa" {
            for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("Dialogue:") {
                let parts = line.dropFirst(9).split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
                if parts.count >= 3,
                   let s = parseTimestamp(String(parts[1])),
                   let e = parseTimestamp(String(parts[2])), e > s {
                    cues.append((s, min(e, s + 12)))
                }
            }
        } else {
            for line in text.split(whereSeparator: \.isNewline) where line.contains("-->") {
                let parts = line.components(separatedBy: "-->")
                if parts.count == 2,
                   let s = parseTimestamp(parts[0]),
                   let e = parseTimestamp(parts[1].split(separator: " ").first.map(String.init) ?? parts[1]),
                   e > s {
                    cues.append((s, min(e, s + 12)))
                }
            }
        }
        return cues
    }

    private func parseTimestamp(_ raw: String) -> Double? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":")
        guard parts.count == 3 || parts.count == 2 else { return nil }
        if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) {
            return h * 3600 + m * 60 + s
        }
        if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
            return m * 60 + s
        }
        return nil
    }

    private func extractSpeechEnvelope(mediaPath: String, audioFFIndex: Int?, start: Double, length: Double) -> [Float]? {
        let sampleRate = 4000
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .utility
        let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"
        task.arguments = ["-nostdin", "-v", "error", "-ss", String(format: "%.2f", start),
                          "-t", String(format: "%.2f", length), "-i", mediaPath,
                          "-map", map, "-vn", "-sn", "-dn",
                          "-af", "highpass=f=250,lowpass=f=3500,acompressor=threshold=-28dB:ratio=4:attack=10:release=150",
                          "-ac", "1", "-ar", String(sampleRate), "-f", "f32le", "-"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, data.count >= sampleRate * 30 else { return nil }

        let samplesPerBin = Int(Double(sampleRate) / binHz)
        let sampleCount = data.count / MemoryLayout<Float>.size
        let binCount = sampleCount / samplesPerBin
        guard binCount >= 400 else { return nil }

        var env = [Float](repeating: 0, count: binCount)
        data.withUnsafeBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            var absBuf = [Float](repeating: 0, count: samplesPerBin)
            for b in 0..<binCount {
                let offset = b * samplesPerBin
                vDSP_vabs(floats.baseAddress! + offset, 1, &absBuf, 1, vDSP_Length(samplesPerBin))
                var mean: Float = 0
                vDSP_meanv(absBuf, 1, &mean, vDSP_Length(samplesPerBin))
                env[b] = log1pf(mean * 60.0)
            }
        }
        let sorted = env.sorted()
        let floorVal = sorted[Int(Double(sorted.count) * 0.35)]
        let ceilVal = max(floorVal + 0.05, sorted[Int(Double(sorted.count) * 0.90)])
        return env.map { min(1.0, max(0.0, ($0 - floorVal) / (ceilVal - floorVal))) }
    }

    private func buildSubtitleEnvelope(cues: [(Double, Double)], start: Double, count: Int) -> [Float] {
        var env = [Float](repeating: 0, count: count)
        for (s, e) in cues {
            let b0 = max(0, Int(((s - start) * binHz).rounded(.down)))
            let b1 = min(count - 1, Int(((e - start) * binHz).rounded(.up)))
            if b0 <= b1 {
                for b in b0...b1 { env[b] = 1.0 }
            }
        }
        return env
    }

    private func bestLag(audio: [Float], subs: [Float], maxLagBins: Int) -> Double? {
        let n = min(audio.count, subs.count)
        let lagLimit = min(maxLagBins, n / 4)
        guard lagLimit > 10 else { return nil }

        func normalize(_ x: [Float]) -> [Float] {
            var mean: Float = 0
            vDSP_meanv(x, 1, &mean, vDSP_Length(n))
            var centered = [Float](repeating: 0, count: n)
            var neg = -mean
            vDSP_vsadd(x, 1, &neg, &centered, 1, vDSP_Length(n))
            var sqSum: Float = 0
            vDSP_svesq(centered, 1, &sqSum, vDSP_Length(n))
            let denom = sqrt(sqSum)
            guard denom > 1e-6 else { return centered }
            var inv = 1.0 / denom
            var out = [Float](repeating: 0, count: n)
            vDSP_vsmul(centered, 1, &inv, &out, 1, vDSP_Length(n))
            return out
        }

        let a = normalize(audio)
        let s = normalize(subs)

        var scores = [Double]()
        scores.reserveCapacity(lagLimit * 2 + 1)
        var bestScore = -Double.infinity
        var bestLagBin = 0

        a.withUnsafeBufferPointer { aPtr in
            s.withUnsafeBufferPointer { sPtr in
                for lag in -lagLimit...lagLimit {
                    let count = n - abs(lag)
                    let aStart = lag >= 0 ? lag : 0
                    let sStart = lag >= 0 ? 0 : -lag
                    var dot: Float = 0
                    vDSP_dotpr(aPtr.baseAddress! + aStart, 1, sPtr.baseAddress! + sStart, 1, &dot, vDSP_Length(count))
                    let score = Double(dot) * (Double(n) / Double(count))
                    scores.append(score)
                    if score > bestScore {
                        bestScore = score
                        bestLagBin = lag
                    }
                }
            }
        }

        let mean = scores.reduce(0, +) / Double(scores.count)
        let variance = scores.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(scores.count)
        let zScore = variance > 1e-9 ? (bestScore - mean) / sqrt(variance) : 0
        guard bestScore >= 0.055, zScore >= 2.7 else { return nil }
        return Double(bestLagBin) / binHz
    }
}

@MainActor
final class Playback: ObservableObject {
    let surface = MovieView()
    let film: Film
    let match: Match?
    let nextEpisode: Film?
    private let offset: Double
    private let subtitle: URL?
    private let onPlayNext: ((Film) -> Void)?
    private let report: (String, Double) -> Void
    private let displaySync = DisplaySync()
    private let screenBlackout = ScreenBlackout()
    private let nowPlaying = NowPlayingController()
    private let pipController = PiPController()
    private var sleepActivity: NSObjectProtocol?
    private var started = false
    private var letterboxStarted = false
    private var letterboxVerified = false
    private var preCroppedHeight: Int?
    private var preCroppedInset: Int = 0
    private var syncedTrack: String?
    private var pendingSeek: (target: Double, until: Date)?
    private var syncTask: Task<Void, Never>?
    private var letterboxTask: Task<Void, Never>?
    private var segmentTask: Task<Void, Never>?
    private var onlineSubTask: Task<Void, Never>?
    private var autoSubTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var shazamTask: Task<Void, Never>?
    private var debandChecked = false
    private var segmentsLoaded = false
    private var autoSubChecked = false
    private var refreshSynced = false
    private var audioPreferenceApplied = false
    private var prewarmStarted = false
    private var finished = false
    private var savedAt = Date.distantPast
    @Published var preparingMessage: String?
    @Published var ready = false
    @Published var cropped = false
    @Published var cropInset = 0
    @Published var cropHeight = 0
    @Published var paused = false
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var volume = 100.0
    @Published var speed = 1.0
    @Published var audioDelay = 0.0
    @Published var audioProfile = "normal"
    @Published var fillFrame = false
    @Published var inPiP = false
    @Published var shazamBusy = false
    @Published var identifiedSong: IdentifiedSong?
    @Published var tracks: [Track] = []
    @Published var chapterMarks: [ChapterMark] = []
    @Published var segments: [SkipSegment] = []
    @Published var dismissedSegments = Set<String>()
    @Published var onlineSubtitles: [OnlineSubtitle] = []
    @Published var searchingOnlineSubs = false
    @Published var onlineSubMessage = ""
    @Published var showSpecs = false
    @Published var streamSpecs = ""
    @Published var audio = ""
    @Published var captions = ""
    @Published var subsVisible = true
    @Published var subtitleText = ""
    @Published var videoAspect = 16.0 / 9.0
    @Published var ambientEnabled = !defaults.bool(forKey: "disableAmbient")
    @Published var bitstream = false
    @Published var chapters = false
    @Published var subDelay = 0.0
    @Published var syncing = false
    @Published var syncStatus = ""

    static let speedPresets: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]

    init(film: Film,
         match: Match? = nil,
         nextEpisode: Film? = nil,
         offset: Double,
         subtitle: URL?,
         onPlayNext: ((Film) -> Void)? = nil,
         report: @escaping (String, Double) -> Void) {
        self.film = film
        self.match = match
        self.nextEpisode = nextEpisode
        self.offset = offset
        self.subtitle = subtitle
        self.onPlayNext = onPlayNext
        self.report = report
    }

    private var percent: Double {
        duration > 0 ? min(100, max(0, time * 100 / duration)) : offset
    }

    var activeSegment: SkipSegment? {
        guard defaults.object(forKey: "enableSkipSegments") as? Bool ?? true else { return nil }
        return segments.first { seg in
            !dismissedSegments.contains(seg.id) && time >= seg.start && time < seg.end - 1.5
        }
    }

    var showNextEpisodePill: Bool {
        guard nextEpisode != nil, duration > 120 else { return false }
        if activeSegment?.kind == .credits { return true }
        return duration - time <= 45
    }

    private var currentTrackIsImageSub: Bool {
        tracks.first { $0.kind == "sub" && $0.id == captions }?.isImage ?? false
    }

    private func preferredLanguages(forKey key: String) -> [String] {
        let raw = defaults.string(forKey: key) ?? "eng,en"
        let tokens = raw
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        var out = [String]()
        for token in (tokens.isEmpty ? ["eng", "en"] : tokens) {
            if !out.contains(token) { out.append(token) }
            if token == "eng" || token == "en" {
                for alias in ["eng", "en", "en-us", "en-gb"] where !out.contains(alias) { out.append(alias) }
            }
        }
        return out
    }

    private func applyMpvSubtitleStyle() {
        let size = defaults.object(forKey: "size") as? Int ?? 28
        let heightPt = defaults.object(forKey: "subHeight") as? Int ?? 24
        surface.send(["set", "sub-font-size", String(size)])
        surface.send(["set", "sub-margin-y", String(max(0, heightPt))])
        let pos = max(62, min(100, 99 - Int(Double(heightPt) * 0.14)))
        surface.send(["set", "sub-pos", String(pos)])
    }

    func updateSubtitleHeight(_ heightPt: Int) {
        surface.send(["set", "sub-margin-y", String(max(0, heightPt))])
        let pos = max(62, min(100, 99 - Int(Double(heightPt) * 0.14)))
        surface.send(["set", "sub-pos", String(pos)])
    }

    func run() async {
        let keepBars = defaults.bool(forKey: "keepBlackBars")
        let ambientBrightness = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let ambientSpread = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(ambientEnabled, brightness: ambientBrightness, spread: ambientSpread)

        var initialVF: String?
        if !keepBars && film.url.isFileURL {
            if let cached = await Letterbox.shared.cached(for: film) {
                letterboxVerified = true
                if cached.inset > 0 && cached.inset <= cached.height / 4 {
                    preCroppedHeight = cached.height
                    preCroppedInset = cached.inset
                    cropHeight = cached.height
                    cropInset = cached.inset
                    initialVF = "@letterbox:lavfi=[crop=iw:\(cached.height - 2 * cached.inset):0:\(cached.inset)]"
                    cropped = true
                }
            } else {
                preparingMessage = "Analyzing aspect ratio…"
                if let quick = await Letterbox.shared.quickPrepare(for: film) {
                    letterboxVerified = quick.verified
                    if quick.inset > 0 && quick.inset <= quick.height / 4 {
                        preCroppedHeight = quick.height
                        preCroppedInset = quick.inset
                        cropHeight = quick.height
                        cropInset = quick.inset
                        initialVF = "@letterbox:lavfi=[crop=iw:\(quick.height - 2 * quick.inset):0:\(quick.inset)]"
                        cropped = true
                    }
                }
                preparingMessage = nil
            }
        }
        guard !Task.isCancelled && !finished else { return }

        // Automatically adapt to the real cinema display—including when mirrored to an HDMI projector.
        let winScreen = surface.window?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let output = DisplaySync.resolveOutput(for: winScreen)
        let enableEDR = !output.isExternal && output.edrHeadroom >= 1.4
        surface.setEDREnabled(enableEDR)

        let hdrBrightness = defaults.string(forKey: "hdrBrightness") ?? "auto"
        let targetPeak: Int = {
            switch hdrBrightness {
            case "dim": return 80
            case "bright": return 180
            default:
                if output.isExternal {
                    return output.edrHeadroom >= 1.5 ? 200 : 100
                }
                return output.edrHeadroom >= 1.5 ? 400 : 160
            }
        }()

        let usePCM = defaults.bool(forKey: "pcm")
        let motionSmoothing = defaults.bool(forKey: "motionSmoothing")
        let subSize = defaults.object(forKey: "size") as? Int ?? 28
        let subHeight = defaults.object(forKey: "subHeight") as? Int ?? 24
        let alang = preferredLanguages(forKey: "audioLanguage").joined(separator: ",")
        let slang = preferredLanguages(forKey: "language").joined(separator: ",")
        let hideSubs = subtitle == nil && defaults.bool(forKey: "hideSubs")
        subsVisible = !hideSubs

        var options: [String: String] = [
            "vo": "libmpv", "hwdec": "videotoolbox-copy", "osc": "no", "config": "no",
            "keepaspect": "yes", "keepaspect-window": "no",
            // Reference cinema scaling, 16-bit internal precision & pure 24p cadence (motion smoothing off by default)
            "scale": "ewa_lanczossharp", "cscale": "ewa_lanczossharp", "dscale": "mitchell",
            "correct-downscaling": "yes", "linear-downscaling": "yes", "sigmoid-upscaling": "yes",
            "fbo-format": "rgba16hf", "dither-depth": "auto", "dither": "fruit",
            "interpolation": motionSmoothing ? "yes" : "no",
            "tscale": "oversample",
            // Display-aware gamut, gamma & dynamic HDR10 tone mapping
            "target-prim": output.isExternal
                ? (output.supportsP3 ? "dci-p3" : "bt.709")
                : (output.supportsP3 ? "display-p3" : "bt.709"),
            "target-trc": output.isExternal ? "bt.1886" : "srgb",
            "target-peak": String(targetPeak),
            "tone-mapping": "bt.2390",
            "hdr-compute-peak": "yes",
            "hdr-peak-percentile": "99.9",
            "gamut-mapping-mode": "perceptual",
            // Smooth 4K UHD remux / stream buffering & lossless cinema / Spatial Audio PCM
            "cache": "yes", "demuxer-max-bytes": "256MiB", "demuxer-readahead-secs": "30",
            "audio-channels": "auto-safe", "audio-normalize-downmix": "no",
            "ad-lavc-downmix": "no", "volume-max": "100",
            "audio-stream-silence": "yes",
            "video-sync": (usePCM || motionSmoothing) ? "display-resample" : "audio",
            // Subtitle defaults
            "sub-auto": "fuzzy", "sub-codepage": "auto", "sub-fix-timing": "yes",
            "demuxer-mkv-subtitle-preroll": "yes", "sub-ass-override": "scale",
            "sub-font": "Helvetica Neue", "sub-bold": "no",
            "sub-color": "#FFFFFFFF", "sub-border-color": "#B8000000", "sub-border-size": "1.6",
            "sub-shadow-color": "#80000000", "sub-shadow-offset": "1.2",
            "sub-use-margins": "no", "sub-margin-y": String(max(0, subHeight)), "sub-align-y": "bottom",
            "sub-file-paths": "Subs:Subtitles:subs:subtitles",
            "sub-font-size": String(subSize),
            "alang": alang,
            "slang": slang,
            "sub-visibility": "no",
            "log-file": cache.appendingPathComponent("playback.log").path
        ]
        if let initialVF { options["vf"] = initialVF }
        if offset > 0 && offset < 95 { options["start"] = "\(offset)%" }
        if hideSubs { options["sid"] = "no" }
        guard !finished else { return }
        guard surface.start(film.id, options: options) else { close(error: true); return }

        nowPlaying.attach(
            title: match?.title ?? match?.name ?? film.title,
            onPlay: { [weak self] in self?.surface.send(["set", "pause", "no"]) },
            onPause: { [weak self] in self?.surface.send(["set", "pause", "yes"]) },
            onToggle: { [weak self] in self?.surface.send(["cycle", "pause"]) },
            onSkipForward: { [weak self] in self?.surface.send(["seek", "10"]) },
            onSkipBackward: { [weak self] in self?.surface.send(["seek", "-10"]) },
            onSeek: { [weak self] target in self?.seek(to: target) }
        )

        while !Task.isCancelled && !finished {
            tick()
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    func seek(to target: Double) {
        let clamped = max(0, min(max(0, duration), target))
        pendingSeek = (clamped, Date().addingTimeInterval(0.9))
        time = clamped
        surface.send(["seek", String(clamped), "absolute"])
    }

    func setSpeed(_ value: Double) {
        let clamped = max(0.5, min(2.5, (value * 20).rounded() / 20))
        speed = clamped
        surface.send(["set", "speed", String(clamped)])
        showSyncStatus(String(format: "Speed %.2g×", clamped))
    }

    func setAudioProfile(_ profile: String) {
        audioProfile = profile
        guard !bitstream else { return }
        switch profile {
        case "dialogue":
            surface.send(["set", "af", "lavfi=[highpass=f=120,equalizer=f=2400:width_type=q:width=1.2:g=4.5,acompressor=threshold=-20dB:ratio=2.5:attack=15:release=180]"])
            showSyncStatus("Audio: Dialogue Boost")
        case "night":
            surface.send(["set", "af", "lavfi=[dynaudnorm=f=150:g=15:p=0.9]"])
            showSyncStatus("Audio: Night Mode")
        default:
            surface.send(["set", "af", ""])
            showSyncStatus("Audio: Cinema")
        }
    }

    func adjustAudioDelay(by delta: Double) {
        audioDelay = ((audioDelay + delta) * 1000).rounded() / 1000
        defaults.set(audioDelay, forKey: "audiodelay." + film.key)
        surface.send(["set", "audio-delay", String(format: "%.3f", audioDelay)])
    }

    func resetAudioDelay() {
        audioDelay = 0
        defaults.removeObject(forKey: "audiodelay." + film.key)
        surface.send(["set", "audio-delay", "0"])
    }

    func toggleSpecs() {
        showSpecs.toggle()
        if showSpecs { refreshSpecs() }
    }

    func togglePiP() {
        if inPiP {
            pipController.exit()
        } else {
            pipController.enter(
                movieView: surface,
                aspect: videoAspect,
                paused: paused,
                onTogglePlayPause: { [weak self] in self?.surface.send(["cycle", "pause"]) },
                onStateChange: { [weak self] isActive in self?.inPiP = isActive }
            )
        }
    }

    func toggleFillFrame() {
        fillFrame.toggle()
        surface.send(["set", "panscan", fillFrame ? "1.0" : "0.0"])
        let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let s = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(!fillFrame && ambientEnabled, brightness: b, spread: s)
        showSyncStatus(fillFrame ? "Zoom to Fill" : "Original Aspect Ratio")
    }

    func takeScreenshot() {
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let safeTitle = (match?.title ?? match?.name ?? film.title)
            .replacingOccurrences(of: "[^A-Za-z0-9 _-]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stamp = Int(time)
        let file = desktop.appendingPathComponent("\(safeTitle.isEmpty ? "Defuse" : safeTitle) \(stamp)s.png")
        surface.send(["screenshot-to-file", file.path, "video"])
        showSyncStatus("Screenshot saved to Desktop")
    }

    func skipActiveSegment() {
        guard let seg = activeSegment else { return }
        dismissedSegments.insert(seg.id)
        seek(to: seg.end)
    }

    func playNextEpisode(_ next: Film) {
        onPlayNext?(next)
    }

    func loadExternalSubtitle(_ url: URL) {
        subsVisible = true
        surface.send(["sub-add", url.path, "select"])
        syncedTrack = nil
        resetSubDelay()
        showSyncStatus("Loaded " + url.lastPathComponent)
    }

    func searchOnlineSubtitles() {
        guard !searchingOnlineSubs else { return }
        onlineSubTask?.cancel()
        searchingOnlineSubs = true
        onlineSubMessage = "Searching OpenSubtitles…"
        let matchID = match?.id
        let isMovie = film.episode == nil
        let season = film.season
        let episode = film.episode
        let prefs = preferredLanguages(forKey: "language")

        onlineSubTask = Task(priority: .userInitiated) { [weak self] in
            var imdbID: String?
            if let matchID {
                if let cached = RatingLookup.cached(id: matchID, movie: isMovie)?.scores.imdbID {
                    imdbID = cached
                } else {
                    imdbID = await RatingLookup.ratings(id: matchID, movie: isMovie).imdbID
                }
            }
            guard let self, !Task.isCancelled, !finished else { return }
            guard let imdbID else {
                searchingOnlineSubs = false
                onlineSubMessage = "No IMDb match found for this title."
                return
            }
            let results = await OnlineSubtitleClient.search(imdbID: imdbID, season: season, episode: episode, preferredLangs: prefs)
            guard !Task.isCancelled, !finished else { return }
            searchingOnlineSubs = false
            onlineSubtitles = results
            onlineSubMessage = results.isEmpty ? "No online subtitles found." : "Found \(results.count) subtitles"
        }
    }

    func loadOnlineSubtitle(_ sub: OnlineSubtitle) {
        let key = film.key
        showSyncStatus("Downloading \(sub.displayLang) subtitles…")
        Task(priority: .userInitiated) { [weak self] in
            guard let file = await OnlineSubtitleClient.download(sub, filmKey: key) else {
                self?.showSyncStatus("Subtitle download failed")
                return
            }
            guard let self, !finished else { return }
            subsVisible = true
            surface.send(["sub-add", file.path, "select"])
            syncedTrack = nil
            resetSubDelay()
            showSyncStatus("Loaded \(sub.displayLang) subtitles")
        }
    }

    /// Automatically fetches the most popular preferred-language subtitle when a movie/episode has none.
    private func maybeAutoFetchMissingSubtitles() {
        guard !autoSubChecked else { return }
        autoSubChecked = true
        guard subtitle == nil,
              !defaults.bool(forKey: "hideSubs"),
              defaults.object(forKey: "autoFetchMissingSubs") as? Bool ?? true,
              defaults.string(forKey: "sub." + film.key) != "no" else { return }

        let prefs = preferredLanguages(forKey: "language")
        let subTracks = tracks.filter { $0.kind == "sub" }
        let hasPreferred = subTracks.contains { track in
            let l = track.lang.lowercased()
            let base = l.split(separator: "-").first.map(String.init) ?? l
            return prefs.contains(l) || prefs.contains(base)
        }
        guard !hasPreferred else { return }

        let matchID = match?.id
        let isMovie = film.episode == nil
        let season = film.season
        let episode = film.episode
        let key = film.key

        autoSubTask = Task(priority: .utility) { [weak self] in
            var imdbID: String?
            if let matchID {
                if let cached = RatingLookup.cached(id: matchID, movie: isMovie)?.scores.imdbID {
                    imdbID = cached
                } else {
                    imdbID = await RatingLookup.ratings(id: matchID, movie: isMovie).imdbID
                }
            }
            guard let self, let imdbID, !Task.isCancelled, !finished else { return }
            let results = await OnlineSubtitleClient.search(imdbID: imdbID, season: season, episode: episode, preferredLangs: prefs)
            let prefSet = Set(prefs)
            guard let best = results.first(where: { prefSet.contains($0.lang) || prefSet.contains(String($0.lang.prefix(2))) }),
                  !Task.isCancelled, !finished else { return }
            guard let file = await OnlineSubtitleClient.download(best, filmKey: key),
                  !Task.isCancelled, !finished else { return }
            subsVisible = true
            surface.send(["sub-add", file.path, "select"])
            syncedTrack = nil
            resetSubDelay()
            showSyncStatus("Auto-loaded \(best.displayLang) subtitles")
        }
    }

    func identifySong() {
        guard !shazamBusy, film.url.isFileURL else {
            if !film.url.isFileURL { showSyncStatus("Song ID works with local files") }
            return
        }
        shazamTask?.cancel()
        shazamBusy = true
        identifiedSong = nil
        showSyncStatus("Listening for song…")
        var audioFFIndex: Int?
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let key = "track-list/\(i)/"
            if surface.read(key + "type") == "audio", surface.read(key + "selected") == "yes" {
                audioFFIndex = Int(surface.read(key + "ff-index"))
                break
            }
        }
        let path = film.id
        let at = time
        shazamTask = Task(priority: .userInitiated) { [weak self] in
            let res = await SongIdentifier.shared.identify(mediaPath: path, audioFFIndex: audioFFIndex, at: at)
            guard let self, !Task.isCancelled, !finished else { return }
            shazamBusy = false
            if let song = res.song {
                syncStatus = ""
                identifiedSong = song
                try? await Task.sleep(for: .seconds(9))
                if !Task.isCancelled && identifiedSong == song {
                    identifiedSong = nil
                }
            } else {
                showSyncStatus(res.message)
            }
        }
    }

    private func refreshSpecs() {
        let w = Int(surface.read("video-params/w")) ?? 0
        let h = Int(surface.read("video-params/h")) ?? 0
        let res = w >= 3800 ? "4K" : (w >= 1900 ? "1080p" : (h > 0 ? "\(h)p" : ""))
        let codec = surface.read("video-codec-name").uppercased()
        let primaries = surface.read("video-params/primaries").lowercased()
        let gamma = surface.read("video-params/gamma").lowercased()
        let hdr: String = {
            if surface.read("video-params/dolby-vision") == "yes" { return "Dolby Vision" }
            if gamma == "pq" { return "HDR10" }
            if gamma == "hlg" { return "HLG" }
            if primaries.contains("2020") { return "HDR" }
            return "SDR"
        }()
        let fps = Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0
        let fpsStr = fps > 0 ? String(format: "%.3g fps", fps) : ""
        let activeAudio = tracks.first { $0.kind == "audio" && $0.id == audio }?.title ?? ""
        let mode = bitstream ? "HDMI Bitstream" : "PCM"
        streamSpecs = [res, hdr, codec, fpsStr, activeAudio, mode]
            .filter { !$0.isEmpty }
            .joined(separator: "  ·  ")
    }

    private func updateSleepAssertion(active: Bool) {
        if active && sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiatedAllowingIdleSystemSleep],
                reason: "Defuse cinema playback"
            )
        } else if !active, let token = sleepActivity {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivity = nil
        }
    }

    func updateAmbient(brightness: Double, spread: Double) {
        surface.setAmbientEnabled(!fillFrame && ambientEnabled, brightness: brightness, spread: spread)
    }

    func toggleAmbient(brightness: Double, spread: Double) {
        ambientEnabled.toggle()
        surface.setAmbientEnabled(!fillFrame && ambientEnabled, brightness: brightness, spread: spread)
    }

    func toggleSubtitleVisibility() {
        subsVisible.toggle()
        if !subsVisible { subtitleText = "" }
        syncNativeSubVisibility()
    }

    func cycleSubtitleTrack() {
        let subTracks = tracks.filter { $0.kind == "sub" }
        guard !subTracks.isEmpty else { return }
        if !subsVisible || captions == "no" || captions.isEmpty {
            choose("sid", subTracks[0].id)
        } else if let idx = subTracks.firstIndex(where: { $0.id == captions }), idx + 1 < subTracks.count {
            choose("sid", subTracks[idx + 1].id)
        } else {
            choose("sid", "no")
        }
    }

    func cycleAudioTrack() {
        let audioTracks = tracks.filter { $0.kind == "audio" }
        guard audioTracks.count > 1 else { return }
        let nextIndex = (audioTracks.firstIndex(where: { $0.id == audio }).map { $0 + 1 } ?? 0) % audioTracks.count
        choose("aid", audioTracks[nextIndex].id)
    }

    private func syncNativeSubVisibility() {
        let showInMpv = subsVisible && currentTrackIsImageSub && captions != "no" && !captions.isEmpty
        surface.send(["set", "sub-visibility", showInMpv ? "yes" : "no"])
    }

    private func tick() {
        while true {
            let event = surface.poll()
            if event.isEmpty { break }
            switch event {
            case "file-loaded":
                chapters = (Int(surface.read("chapters")) ?? 0) > 0
                refreshChapters()
                if let subtitle {
                    subsVisible = true
                    surface.send(["sub-add", subtitle.path, "select"])
                }
                refreshTracks()
                applyPreferredAudio()
                applySavedSubtitleAndAudioDelay()
                applyMpvSubtitleStyle()
                syncNativeSubVisibility()
                maybeAutoFetchMissingSubtitles()
                readVideoAspect()
            case "tracks-changed", "track-switched":
                refreshTracks()
                syncNativeSubVisibility()
                maybeAutoSync()
                if showSpecs { refreshSpecs() }
            case "video-reconfig":
                readVideoAspect()
                if showSpecs { refreshSpecs() }
            case "playback-restart":
                if !started {
                    started = true
                    readTime()
                    updateSleepAssertion(active: true)
                    report("start", percent)
                }
                if !ready { ready = true }
                readVideoAspect()
                maybeAutoSync()
            case "eof": close(completed: true); return
            case "error": close(error: true); return
            default: break
            }
        }
        guard started else { return }
        readTime()
        readVideoAspect()
        if !debandChecked { checkAutoDeband() }
        if !refreshSynced { checkRefreshRate() }
        if !segmentsLoaded && duration > 30 { loadSkipSegments() }
        if !letterboxStarted && !letterboxVerified && duration > 0 { checkLetterbox() }
        if !prewarmStarted && duration > 15 && film.url.isFileURL {
            prewarmStarted = true
            let f = film
            let dur = duration
            let inset = cropInset
            let h = cropHeight
            prewarmTask = Task(priority: .utility) {
                await ThumbnailPreviewer.shared.prewarm(for: f, duration: dur, cropInset: inset, cropHeight: h)
            }
        }
        let isPaused = surface.read("pause") == "yes"
        if isPaused != paused {
            paused = isPaused
            updateSleepAssertion(active: !paused)
            nowPlaying.update(time: time, duration: duration, paused: paused)
            pipController.update(paused: paused, aspect: videoAspect)
            report(paused ? "pause" : "start", percent)
        }
        if Date().timeIntervalSince(savedAt) >= 3 {
            savedAt = Date()
            nowPlaying.update(time: time, duration: duration, paused: paused)
            report("progress", percent)
        }
        let format = surface.read("audio-out-params/format")
        if bitstream != format.contains("spdif") {
            bitstream = format.contains("spdif")
            if showSpecs { refreshSpecs() }
        }

        if subsVisible && !currentTrackIsImageSub && captions != "no" && !captions.isEmpty {
            let text = surface.read("sub-text").trimmingCharacters(in: .whitespacesAndNewlines)
            if text != subtitleText { subtitleText = text }
        } else if !subtitleText.isEmpty {
            subtitleText = ""
        }
    }

    private func loadSkipSegments() {
        segmentsLoaded = true
        let matchID = match?.id
        let isMovie = film.episode == nil
        let season = film.season
        let episode = film.episode
        let chs = chapterMarks
        let dur = duration
        segmentTask = Task(priority: .utility) { [weak self] in
            var imdbID: String?
            if let matchID {
                if let cached = RatingLookup.cached(id: matchID, movie: isMovie)?.scores.imdbID {
                    imdbID = cached
                } else {
                    imdbID = await RatingLookup.ratings(id: matchID, movie: isMovie).imdbID
                }
            }
            let list = await SegmentLookup.fetch(imdbID: imdbID, tmdbID: matchID,
                                                 season: season, episode: episode,
                                                 chapters: chs, duration: dur)
            guard let self, !Task.isCancelled, !finished else { return }
            segments = list
        }
    }

    private func refreshChapters() {
        let count = Int(surface.read("chapter-list/count")) ?? 0
        var marks = [ChapterMark]()
        for i in 0..<count {
            let t = Double(surface.read("chapter-list/\(i)/time")) ?? 0
            let title = surface.read("chapter-list/\(i)/title")
            marks.append(ChapterMark(id: i, title: title, time: t))
        }
        chapterMarks = marks
        chapters = !marks.isEmpty
    }

    private func checkAutoDeband() {
        let fmt = surface.read("video-params/pixelformat").lowercased()
        guard !fmt.isEmpty else { return }
        debandChecked = true
        let highBitDepth = fmt.contains("10") || fmt.contains("12") || fmt.contains("16") || fmt.contains("p010")
        if !highBitDepth {
            surface.send(["set", "deband", "yes"])
            surface.send(["set", "deband-iterations", "2"])
            surface.send(["set", "deband-threshold", "32"])
            surface.send(["set", "deband-grain", "12"])
        }
    }

    private func checkRefreshRate() {
        guard defaults.object(forKey: "matchRefreshRate") as? Bool ?? true else { refreshSynced = true; return }
        let fps = Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0
        guard fps >= 20 else { return }
        refreshSynced = true
        let win = surface.window ?? NSApp.mainWindow
        let isFull = win?.styleMask.contains(.fullScreen) == true
        displaySync.match(fps: fps, on: win?.screen, fullScreen: isFull)
    }

    func updateDisplayEffects() {
        let win = surface.window ?? NSApp.mainWindow
        let blackout = defaults.object(forKey: "blackoutOtherScreens") as? Bool ?? true
        screenBlackout.update(enabled: blackout, activeWindow: win)
        if defaults.object(forKey: "matchRefreshRate") as? Bool ?? true {
            let fps = Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0
            if fps >= 20 {
                let isFull = win?.styleMask.contains(.fullScreen) == true
                displaySync.match(fps: fps, on: win?.screen, fullScreen: isFull)
            }
        }
    }

    private func applyPreferredAudio() {
        guard !audioPreferenceApplied else { return }
        let audioTracks = tracks.filter { $0.kind == "audio" }
        guard !audioTracks.isEmpty else { return }
        audioPreferenceApplied = true

        if let saved = defaults.string(forKey: "audio." + film.key),
           audioTracks.contains(where: { $0.id == saved }) {
            if audio != saved {
                surface.send(["set", "aid", saved])
                audio = saved
            }
            return
        }

        let prefs = preferredLanguages(forKey: "audioLanguage")
        func matches(_ track: Track) -> Bool {
            let lang = track.lang.lowercased()
            let title = track.rawTitle.lowercased()
            if !lang.isEmpty {
                let base = lang.split(separator: "-").first.map(String.init) ?? lang
                if prefs.contains(lang) || prefs.contains(base) { return true }
            }
            if prefs.contains("eng") || prefs.contains("en") {
                if title.contains("english") { return true }
            }
            return false
        }
        let nonCommentary = audioTracks.filter { !$0.rawTitle.lowercased().contains("commentary") }
        let chosen = nonCommentary.first(where: matches) ?? audioTracks.first(where: matches)
        if let chosen, chosen.id != audio {
            surface.send(["set", "aid", chosen.id])
            audio = chosen.id
        }
    }

    private func applySavedSubtitleAndAudioDelay() {
        let savedAudioDelay = defaults.double(forKey: "audiodelay." + film.key)
        if abs(savedAudioDelay) >= 0.005 {
            audioDelay = savedAudioDelay
            surface.send(["set", "audio-delay", String(format: "%.3f", savedAudioDelay)])
        }
        if subtitle == nil, let savedSub = defaults.string(forKey: "sub." + film.key) {
            if savedSub == "no" {
                subsVisible = false
                surface.send(["set", "sid", "no"])
                captions = "no"
            } else if tracks.contains(where: { $0.kind == "sub" && $0.id == savedSub }) {
                subsVisible = true
                surface.send(["set", "sid", savedSub])
                captions = savedSub
            }
        }
        let savedSubDelay = defaults.double(forKey: "subdelay." + film.key)
        if abs(savedSubDelay) >= 0.01 {
            subDelay = savedSubDelay
            surface.send(["set", "sub-delay", String(format: "%.2f", savedSubDelay)])
            syncedTrack = captions
        }
    }

    private func readVideoAspect() {
        if let ar = Double(surface.read("video-out-params/aspect")), ar > 0.2 {
            if abs(ar - videoAspect) > 0.005 {
                videoAspect = ar
                pipController.update(paused: paused, aspect: ar)
            }
            return
        }
        if let dw = Double(surface.read("video-out-params/dw")),
           let dh = Double(surface.read("video-out-params/dh")), dw > 0, dh > 0 {
            let ar = dw / dh
            if abs(ar - videoAspect) > 0.005 {
                videoAspect = ar
                pipController.update(paused: paused, aspect: ar)
            }
        }
    }

    private func applyCropFilter(height: Int, inset: Int) {
        if cropped { surface.send(["vf", "remove", "@letterbox"]) }
        surface.send(["vf", "add", "@letterbox:lavfi=[crop=iw:\(height - 2 * inset):0:\(inset)]"])
        cropHeight = height
        cropInset = inset
        cropped = true
    }

    private func checkLetterbox() {
        guard film.url.isFileURL, !defaults.bool(forKey: "keepBlackBars") else { letterboxStarted = true; return }
        let height = preCroppedHeight ?? Int(surface.read("video-dec-params/h")) ?? Int(surface.read("video-params/h")) ?? 0
        guard height >= 120 else { return }
        let index = Int(surface.read("current-tracks/video/ff-index"))
        letterboxStarted = true
        let currentFilm = film
        let length = duration
        letterboxTask = Task(priority: .background) { [weak self] in
            let verified = await Letterbox.shared.verifyInset(for: currentFilm, stream: index, height: height, duration: length)
            guard let self, !Task.isCancelled, !finished, !defaults.bool(forKey: "keepBlackBars") else { return }
            letterboxVerified = true
            if verified > 0 && verified <= height / 4 {
                if !cropped || abs(verified - preCroppedInset) > 2 {
                    preCroppedInset = verified
                    applyCropFilter(height: height, inset: verified)
                    let f = film
                    let dur = duration
                    Task(priority: .utility) {
                        await ThumbnailPreviewer.shared.prewarm(for: f, duration: dur, cropInset: verified, cropHeight: height)
                    }
                }
            } else if cropped {
                restoreFrame()
            }
        }
    }

    func restoreFrame() {
        guard cropped else { return }
        surface.send(["vf", "remove", "@letterbox"])
        cropInset = 0
        cropped = false
    }

    private func readTime() {
        if let seconds = Double(surface.read("time-pos")), seconds.isFinite {
            if let pending = pendingSeek {
                if abs(seconds - pending.target) < 2.5 || Date() > pending.until {
                    pendingSeek = nil
                    if seconds != time { time = seconds }
                }
            } else if seconds != time {
                time = seconds
            }
        }
        if let total = Double(surface.read("duration")), total.isFinite, total != duration {
            duration = total
            if total > 0 && defaults.double(forKey: "duration." + film.key) <= 0 {
                defaults.set(total, forKey: "duration." + film.key)
            }
        }
    }

    private func refreshTracks() {
        var list = [Track]()
        for index in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let key = "track-list/\(index)/"
            let kind = surface.read(key + "type")
            guard kind == "audio" || kind == "sub" else { continue }
            let id = surface.read(key + "id")
            let lang = surface.read(key + "lang")
            let rawTitle = surface.read(key + "title")
            let codec = surface.read(key + "codec")
            let channels = Int(surface.read(key + "demux-channel-count")) ?? 0
            let forced = surface.read(key + "forced") == "yes"
            let isImage = surface.read(key + "image") == "yes"
            let label = kind == "audio"
                ? TrackFormatter.audioLabel(lang: lang, title: rawTitle, codec: codec, channels: channels, fallbackID: id)
                : TrackFormatter.subtitleLabel(lang: lang, title: rawTitle, forced: forced, fallbackID: id)
            list.append(Track(id: id, title: label, kind: kind, lang: lang, rawTitle: rawTitle, codec: codec, isImage: isImage))
        }
        tracks = list
        audio = surface.read("aid")
        captions = surface.read("sid")
        if let delay = Double(surface.read("sub-delay")) { subDelay = delay }
    }

    func choose(_ property: String, _ id: String) {
        surface.send(["set", property, id])
        if property == "aid" {
            audio = id
            defaults.set(id, forKey: "audio." + film.key)
            if showSpecs { refreshSpecs() }
        } else {
            captions = id
            defaults.set(id, forKey: "sub." + film.key)
            subsVisible = (id != "no" && !id.isEmpty)
            if !subsVisible { subtitleText = "" }
            syncedTrack = nil
            resetSubDelay()
            syncNativeSubVisibility()
        }
    }

    func adjustSubDelay(by delta: Double) {
        subDelay = ((subDelay + delta) * 100).rounded() / 100
        defaults.set(subDelay, forKey: "subdelay." + film.key)
        surface.send(["set", "sub-delay", String(format: "%.2f", subDelay)])
    }

    func resetSubDelay() {
        subDelay = 0
        defaults.removeObject(forKey: "subdelay." + film.key)
        surface.send(["set", "sub-delay", "0"])
    }

    private func showSyncStatus(_ text: String) {
        statusTask?.cancel()
        syncStatus = text
        statusTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.syncStatus = "" }
        }
    }

    private func maybeAutoSync() {
        guard started, film.url.isFileURL, !defaults.bool(forKey: "disableAutoSyncSubs"),
              subsVisible, !captions.isEmpty, captions != "no", captions != syncedTrack else { return }
        syncSubtitles(automatic: true)
    }

    func syncSubtitles(automatic: Bool = false) {
        guard film.url.isFileURL, !captions.isEmpty, captions != "no" else { return }
        var subPath: String?
        var subFFIndex: Int?
        var audioFFIndex: Int?
        var isImageSub = false

        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let key = "track-list/\(i)/"
            let kind = surface.read(key + "type")
            let selected = surface.read(key + "selected") == "yes"
            if kind == "audio" && selected {
                audioFFIndex = Int(surface.read(key + "ff-index"))
            } else if kind == "sub" && selected {
                isImageSub = surface.read(key + "image") == "yes"
                let ext = surface.read(key + "external-filename")
                if !ext.isEmpty { subPath = ext }
                else { subFFIndex = Int(surface.read(key + "ff-index")) }
            }
        }
        guard !isImageSub, subPath != nil || subFFIndex != nil else {
            if !automatic { showSyncStatus("Auto-sync supports text subtitles (SRT/ASS/VTT).") }
            return
        }

        let trackID = captions
        syncedTrack = trackID
        syncTask?.cancel()
        syncing = true
        if !automatic { syncStatus = "Syncing subtitles to dialogue…" }
        let mediaPath = film.id
        let total = duration

        syncTask = Task(priority: .utility) { [weak self] in
            let delay = await SubtitleSync.shared.estimateDelay(
                mediaPath: mediaPath, audioFFIndex: audioFFIndex,
                subtitlePath: subPath, subtitleFFIndex: subFFIndex, duration: total
            )
            guard let self, !Task.isCancelled, !finished, captions == trackID else { return }
            syncing = false
            if let delay {
                if abs(delay) >= 0.25 {
                    let rounded = (delay * 10).rounded() / 10
                    subDelay = rounded
                    defaults.set(rounded, forKey: "subdelay." + film.key)
                    surface.send(["set", "sub-delay", String(format: "%.1f", rounded)])
                    showSyncStatus(String(format: "Subtitles synced (%+.1f s)", rounded))
                } else if !automatic {
                    showSyncStatus("Subtitles are already in sync")
                } else {
                    syncStatus = ""
                }
            } else if !automatic {
                showSyncStatus("Could not lock onto dialogue")
            } else {
                syncStatus = ""
            }
        }
    }

    func addSubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt","ass","ssa","vtt","sub","idx","sup"].compactMap { UTType(filenameExtension:$0) }
        if panel.runModal() == .OK, let url = panel.url {
            loadExternalSubtitle(url)
        }
    }

    func close(completed: Bool = false, error: Bool = false) {
        guard !finished else { return }
        finished = true
        pipController.exit()
        letterboxTask?.cancel()
        segmentTask?.cancel()
        onlineSubTask?.cancel()
        autoSubTask?.cancel()
        prewarmTask?.cancel()
        shazamTask?.cancel()
        syncTask?.cancel()
        statusTask?.cancel()
        updateSleepAssertion(active: false)
        nowPlaying.detach()
        screenBlackout.clear()
        displaySync.restore()
        let position = completed ? 100 : percent
        surface.shutdown()
        if error { report("error", position) }
        else if started { report("stop", position) }
        else { report("cancel", position) }
    }
}

/// Liquid-amber playback timeline scrubber with a native thumb, chapter ticks, and hover state reporting.
private struct LiquidScrubber: View {
    let value: Double
    let duration: Double
    let chapters: [ChapterMark]
    @Binding var drag: Double?
    @Binding var hoverPreview: (time: Double, fraction: CGFloat)?
    let onCommit: (Double) -> Void

    @State private var hovering = false

    private var shown: Double { drag ?? value }
    private var fraction: CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, shown / duration)))
    }

    @ViewBuilder
    private func chapterTicks(width: CGFloat, trackH: CGFloat) -> some View {
        if duration > 0 && !chapters.isEmpty {
            ForEach(Array(chapters.dropFirst())) { mark in
                let ratio = min(1.0, max(0.0, mark.time / duration))
                let cx = CGFloat(ratio) * width
                Rectangle()
                    .fill(Color.black.opacity(0.65))
                    .frame(width: 1.5, height: trackH)
                    .position(x: cx, y: trackH / 2)
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let pill = Capsule()
            let active = hovering || drag != nil
            let trackH: CGFloat = active ? 8 : 6
            let thumbSize: CGFloat = active ? 15 : 13
            let usable = max(1, w - thumbSize)
            let thumbX = thumbSize / 2 + usable * fraction
            let fillW = max(trackH, thumbX)

            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    pill.fill(Color.white.opacity(active ? 0.22 : 0.16))
                    if fillW > 0 {
                        LiquidFill()
                            .frame(width: fillW)
                            .shadow(color: amber.opacity(0.55), radius: 5, x: 1)
                    }
                    chapterTicks(width: w, trackH: trackH)
                }
                .frame(height: trackH)
                .clipShape(pill)
                .overlay(pill.strokeBorder(.white.opacity(active ? 0.30 : 0.14), lineWidth: 0.75))

                Circle()
                    .fill(Color.white.opacity(0.98))
                    .frame(width: thumbSize, height: thumbSize)
                    .overlay(Circle().strokeBorder(.black.opacity(0.16), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
                    .position(x: thumbX, y: geo.size.height / 2)
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    hovering = true
                    let frac = CGFloat(min(1, max(0, (loc.x - thumbSize / 2) / usable)))
                    hoverPreview = (Double(frac) * duration, frac)
                case .ended:
                    hovering = false
                    if drag == nil { hoverPreview = nil }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let frac = CGFloat(min(1, max(0, (gesture.location.x - thumbSize / 2) / usable)))
                        let target = Double(frac) * duration
                        drag = target
                        hoverPreview = (target, frac)
                    }
                    .onEnded { gesture in
                        let frac = CGFloat(min(1, max(0, (gesture.location.x - thumbSize / 2) / usable)))
                        let target = Double(frac) * duration
                        drag = nil
                        if !hovering { hoverPreview = nil }
                        onCommit(target)
                    }
            )
            .animation(.easeOut(duration: 0.12), value: active)
        }
        .frame(height: 22)
    }
}

/// Floating scrubbing preview card rendered above the glass HUD pill so it is never clipped or hidden underneath.
private struct ScrubPreviewCard: View {
    let film: Film
    let time: Double
    let cropInset: Int
    let cropHeight: Int
    let chapter: String?

    @State private var image: NSImage?

    private var bucket: Int { max(0, Int((time / 5.0).rounded()) * 5) }

    private func formatClock(_ s: Double) -> String {
        let secs = max(0, Int(s))
        return secs >= 3600
            ? String(format: "%d:%02d:%02d", secs / 3600, secs / 60 % 60, secs % 60)
            : String(format: "%d:%02d", secs / 60, secs % 60)
    }

    var body: some View {
        let cardW: CGFloat = 192
        let isLocal = film.url.isFileURL
        VStack(spacing: 5) {
            if isLocal {
                ZStack {
                    Color.black.opacity(0.85)
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: cardW, maxHeight: 112)
                    } else {
                        DefuseLoader(size: 24)
                            .frame(width: cardW, height: 96)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.75), radius: 14, y: 5)
            }

            Text(chapter.map { "\(formatClock(time)) · \($0)" } ?? formatClock(time))
                .font(.caption.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .glassEffect(.regular, in: Capsule())
                .frame(maxWidth: cardW + 32)
        }
        .fixedSize()
        .allowsHitTesting(false)
        .task(id: "\(bucket)-\(cropInset)") {
            guard isLocal else { return }
            if let data = await ThumbnailPreviewer.shared.thumbnail(
                for: film, at: Double(bucket), cropInset: cropInset, cropHeight: cropHeight
            ), !Task.isCancelled {
                image = NSImage(data: data)
            }
        }
    }
}

/// Liquid-filled action pill for Skip Intro / Recap / Credits and Next Episode countdowns.
private struct LiquidActionPill: View {
    let label: String
    let systemImage: String
    let progress: Double
    let action: () -> Void
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        let pill = Capsule()
        let clamped = CGFloat(min(1, max(0, progress)))
        HStack(spacing: 6) {
            Button(action: action) {
                Label(label, systemImage: systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                amber.opacity(0.18)
                                if clamped > 0.005 {
                                    LiquidFill(leadingGlow: clamped < 0.98)
                                        .frame(width: max(12, geo.size.width * clamped))
                                        .shadow(color: amber.opacity(0.55), radius: 6, x: 2)
                                        .animation(.linear(duration: 0.15), value: clamped)
                                }
                            }
                        }
                        .clipShape(pill)
                        .glassEffect(.regular, in: pill)
                        .overlay(pill.strokeBorder(.white.opacity(0.28), lineWidth: 0.75))
                    }
                    .contentShape(pill)
            }
            .buttonStyle(.plain)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 26, height: 26)
                        .glassEffect(.regular, in: Circle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        }
    }
}

struct Screening: View {
    @ObservedObject var player: Playback
    @AppStorage("size") private var subSize = 28
    @AppStorage("subHeight") private var subHeight = 24
    @AppStorage("ambientBrightness") private var ambientBrightness = 0.75
    @AppStorage("ambientSpread") private var ambientSpread = 0.95
    @AppStorage("autoplayNextEpisode") private var autoplayNextEpisode = true
    @State private var audioOpen = false
    @State private var ambientOpen = false
    @State private var subOpen = false
    @State private var hudVisible = true
    @State private var controlsHovered = false
    @State private var popoverHovered = false
    @State private var lastCursor: CGPoint?
    @State private var hideTask: Task<Void, Never>?
    @State private var drag: Double?
    @State private var hoverPreview: (time: Double, fraction: CGFloat)?
    @State private var nextCountdown: Double = 0
    @State private var nextCountdownDismissed = false
    @State private var countdownTask: Task<Void, Never>?
    @FocusState private var focused: Bool

    private var anyPopoverOpen: Bool { audioOpen || subOpen || ambientOpen }

    private func dismissPopovers() {
        audioOpen = false
        subOpen = false
        ambientOpen = false
        popoverHovered = false
    }

    private func setCursorHidden(_ hidden: Bool) {
        NSCursor.setHiddenUntilMouseMoves(hidden)
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        guard !player.paused, drag == nil, !controlsHovered, !popoverHovered else { return }
        hideTask = Task {
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            if !player.paused && drag == nil && !controlsHovered && !popoverHovered {
                dismissPopovers()
                withAnimation(.easeOut(duration: 0.18)) { hudVisible = false }
                setCursorHidden(true)
            }
        }
    }

    private func showHUD() {
        setCursorHidden(false)
        if !hudVisible {
            withAnimation(.easeOut(duration: 0.14)) { hudVisible = true }
        }
        scheduleAutoHide()
    }

    private func hideHUD() {
        hideTask?.cancel()
        dismissPopovers()
        withAnimation(.easeOut(duration: 0.14)) { hudVisible = false }
        if !player.paused { setCursorHidden(true) }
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
            VStack(alignment: .leading, spacing: 10) {
                Text("Audio").font(.caption).foregroundStyle(.secondary)
                if audioTracks.isEmpty {
                    Text("No audio tracks").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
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
                                    .padding(.vertical, 3)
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

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Audio Sync (Lip-Sync)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(abs(player.audioDelay) >= 0.005
                             ? String(format: "%+dms", Int((player.audioDelay * 1000).rounded()))
                             : "0ms")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    LiquidSlider(
                        value: Binding(
                            get: { player.audioDelay },
                            set: { val in
                                player.audioDelay = (val * 1000).rounded() / 1000
                                defaults.set(player.audioDelay, forKey: "audiodelay." + player.film.key)
                                player.surface.send(["set", "audio-delay", String(format: "%.3f", player.audioDelay)])
                            }
                        ),
                        range: -0.50...0.50,
                        step: 0.025,
                        stops: [0.0]
                    )
                    HStack(spacing: 6) {
                        Button("-50ms") { player.adjustAudioDelay(by: -0.05) }
                        Button("Reset") { player.resetAudioDelay() }
                        Button("+50ms") { player.adjustAudioDelay(by: 0.05) }
                    }
                    .controlSize(.small)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Playback Speed").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        ForEach(Playback.speedPresets, id: \.self) { rate in
                            let active = abs(player.speed - rate) < 0.01
                            Button(rate == 1.0 ? "1×" : String(format: "%g×", rate)) {
                                player.setSpeed(rate)
                            }
                            .buttonStyle(.bordered)
                            .tint(active ? .orange : .secondary)
                            .controlSize(.small)
                        }
                    }
                }

                if !player.bitstream {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Sound Profile").font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            ForEach([("normal", "Cinema"), ("dialogue", "Dialogue"), ("night", "Night")], id: \.0) { id, label in
                                Button(label) { player.setAudioProfile(id) }
                                    .buttonStyle(.bordered)
                                    .tint(player.audioProfile == id ? .orange : .secondary)
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(minWidth: 256, maxWidth: 320)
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

                HStack(spacing: 8) {
                    Button("Load File…") {
                        subOpen = false
                        player.addSubtitle()
                    }
                    Spacer()
                    Button(player.searchingOnlineSubs ? "Searching…" : "Search Online") {
                        player.searchOnlineSubtitles()
                    }
                    .disabled(player.searchingOnlineSubs)
                }
                .controlSize(.small)

                if !player.onlineSubMessage.isEmpty {
                    HStack(spacing: 6) {
                        if player.searchingOnlineSubs { DefuseLoader(size: 14) }
                        Text(player.onlineSubMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }

                if !player.onlineSubtitles.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(player.onlineSubtitles.prefix(24)) { sub in
                                Button {
                                    subOpen = false
                                    player.loadOnlineSubtitle(sub)
                                } label: {
                                    HStack {
                                        Text(sub.displayLang).lineLimit(1)
                                        Spacer()
                                        Image(systemName: "arrow.down.circle").foregroundStyle(.orange)
                                    }
                                    .padding(.vertical, 2)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .frame(height: min(CGFloat(min(24, player.onlineSubtitles.count)) * 26, 124))
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 274)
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
            Image(systemName: (!player.fillFrame && player.ambientEnabled) ? "light.max" : "light.min").frame(width: 28, height: 28)
        }
        .help("Ambient glow").accessibilityLabel("Ambient glow")
        .popover(isPresented: $ambientOpen) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Ambient Glow", isOn: Binding(
                    get: { player.ambientEnabled },
                    set: { enabled in
                        player.ambientEnabled = enabled
                        player.updateAmbient(brightness: ambientBrightness, spread: ambientSpread)
                    }
                ))
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Brightness")
                        Spacer()
                        Text("\(Int((ambientBrightness * 100).rounded()))%").foregroundStyle(.secondary).monospacedDigit()
                    }
                    LiquidSlider(value: $ambientBrightness, range: 0.15...1.50, stops: [0.75], disabled: !player.ambientEnabled) { val in
                        player.updateAmbient(brightness: val, spread: ambientSpread)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Spread")
                        Spacer()
                        Text("\(Int((ambientSpread * 100).rounded()))%").foregroundStyle(.secondary).monospacedDigit()
                    }
                    LiquidSlider(value: $ambientSpread, range: 0.25...1.60, stops: [0.95], disabled: !player.ambientEnabled) { val in
                        player.updateAmbient(brightness: ambientBrightness, spread: val)
                    }
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 238)
            .tint(.orange)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }

    private func chapterName(at seconds: Double) -> String? {
        guard !player.chapterMarks.isEmpty else { return nil }
        let name = player.chapterMarks.last { $0.time <= seconds }?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    private var controls: some View {
        let displayTime = drag ?? player.time
        let remaining = max(0, player.duration - displayTime)
        return VStack(spacing: 12) {
            ZStack {
                HStack(spacing: 10) {
                    command("speaker.wave.2.fill","Mute",["cycle","mute"]).disabled(player.bitstream)
                    LiquidSlider(value: $player.volume, range: 0...100, trackHeight: 5, disabled: player.bitstream) { value in
                        player.surface.send(["set","volume",String(value)])
                    }
                    .frame(width: 78)
                    audioPopoverButton
                    subtitlePopoverButton
                    Spacer(minLength: 0)
                }

                HStack(spacing: 10) {
                    if player.chapters { command("backward.end.fill","Previous chapter",["add","chapter","-1"]) }
                    command("gobackward.10","Back 10 seconds",["seek","-10"])
                    command(player.paused ? "play.fill" : "pause.fill","Play or pause",["cycle","pause"]).font(.title)
                    command("goforward.10","Forward 10 seconds",["seek","10"])
                    if player.chapters { command("forward.end.fill","Next chapter",["add","chapter","1"]) }
                }

                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    ambientPopoverButton
                    Button { player.toggleFillFrame() } label: {
                        Image(systemName: player.fillFrame ? "arrow.down.right.and.arrow.up.left" : "aspectratio")
                            .frame(width: 28, height: 28)
                    }.help("Zoom to Fill (E)")
                    Button { player.togglePiP() } label: {
                        Image(systemName: player.inPiP ? "pip.exit" : "pip.enter")
                            .frame(width: 28, height: 28)
                    }.help("Picture in Picture (P)")
                    Button {
                        player.surface.window?.toggleFullScreen(nil)
                    } label: {
                        Image(systemName:"arrow.up.left.and.arrow.down.right")
                    }.help("Full screen")
                }
            }.font(.title3).buttonStyle(.plain)

            HStack(spacing: 14) {
                Text(clock(displayTime))
                LiquidScrubber(value: player.time,
                               duration: max(1, player.duration),
                               chapters: player.chapterMarks,
                               drag: $drag,
                               hoverPreview: $hoverPreview) { target in
                    player.seek(to: target)
                }
                Text("−" + clock(remaining))
            }.monospacedDigit()
        }
        .padding(.horizontal,20).padding(.vertical,13).frame(maxWidth:690)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius:26))
        .overlay(alignment: .top) {
            if let preview = hoverPreview, player.duration > 1 {
                GeometryReader { geo in
                    let pad: CGFloat = 68
                    let span = max(1, geo.size.width - pad * 2)
                    let rawX = pad + span * preview.fraction
                    let clampedX = min(max(104, rawX), max(104, geo.size.width - 104))
                    ScrubPreviewCard(
                        film: player.film,
                        time: preview.time,
                        cropInset: player.cropInset,
                        cropHeight: player.cropHeight,
                        chapter: chapterName(at: preview.time)
                    )
                    .position(x: clampedX, y: -76)
                }
                .allowsHitTesting(false)
                .zIndex(20)
            }
        }
        .onHover { hovering in
            controlsHovered = hovering
            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
        }
    }

    private func updateNextCountdown() {
        let shouldCount = player.showNextEpisodePill && autoplayNextEpisode && !nextCountdownDismissed && !player.paused
        if shouldCount && countdownTask == nil {
            nextCountdown = 0
            countdownTask = Task {
                let total = 8.0
                let step = 0.1
                var elapsed = 0.0
                while !Task.isCancelled && elapsed < total {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                    if player.paused { continue }
                    elapsed += step
                    nextCountdown = min(1.0, elapsed / total)
                }
                guard !Task.isCancelled, !nextCountdownDismissed, let next = player.nextEpisode else { return }
                player.playNextEpisode(next)
            }
        } else if !shouldCount {
            countdownTask?.cancel()
            countdownTask = nil
            nextCountdown = 0
        }
    }

    var body: some View {
        GeometryReader { geo in
            let containerAspect = geo.size.height > 0 ? geo.size.width / geo.size.height : 16.0 / 9.0
            let visibleHeight = player.videoAspect > containerAspect
                ? geo.size.width / max(0.2, player.videoAspect)
                : geo.size.height
            let bottomInset = max(0, (geo.size.height - visibleHeight) / 2.0)
            let subtitleBottom = max(12, bottomInset + CGFloat(subHeight))

            ZStack {
                Color.black.ignoresSafeArea()
                MovieSurface(surface: player.surface, inPiP: player.inPiP)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .opacity(player.ready && !player.inPiP ? 1 : 0)
                    .animation(.easeOut(duration: 0.18), value: player.ready)

                if !player.ready && !player.inPiP {
                    VStack(spacing: 14) {
                        DefuseLoader(size: 56)
                        if let msg = player.preparingMessage, !msg.isEmpty {
                            Text(msg)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    .allowsHitTesting(false)
                }

                if player.inPiP {
                    VStack(spacing: 14) {
                        Image(systemName: "pip")
                            .font(.system(size: 38))
                            .foregroundStyle(.white.opacity(0.65))
                        Text("Playing in Picture in Picture")
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.85))
                        Button("Return to Window") { player.togglePiP() }
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .tint(.orange)
                    }
                }

                Color.clear.contentShape(Rectangle()).onTapGesture {
                    if hudVisible || anyPopoverOpen {
                        hideHUD()
                    } else {
                        showHUD()
                    }
                }

                if !player.inPiP && !player.subtitleText.isEmpty {
                    VStack {
                        Spacer()
                        Text(player.subtitleText)
                            .font(.system(size: CGFloat(subSize), weight: .medium, design: .default))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .shadow(color: .black.opacity(0.92), radius: 2, x: 0, y: 1.5)
                            .shadow(color: .black.opacity(0.75), radius: 6, x: 0, y: 2)
                            .padding(.horizontal, 48)
                            .padding(.bottom, subtitleBottom)
                    }
                    .allowsHitTesting(false)
                }

                if player.ready && !player.inPiP {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            VStack(alignment: .trailing, spacing: 10) {
                                if let seg = player.activeSegment {
                                    let segLen = max(1.0, seg.end - seg.start)
                                    let segProg = min(1.0, max(0.08, (player.time - seg.start) / segLen))
                                    LiquidActionPill(
                                        label: seg.kind.rawValue,
                                        systemImage: "forward.end.fill",
                                        progress: segProg
                                    ) {
                                        player.skipActiveSegment()
                                    } onDismiss: {
                                        player.dismissedSegments.insert(seg.id)
                                    }
                                }
                                if player.showNextEpisodePill && !nextCountdownDismissed, let next = player.nextEpisode {
                                    let secondsLeft = max(1, Int(((1.0 - nextCountdown) * 8.0).rounded(.up)))
                                    let title = autoplayNextEpisode && nextCountdown > 0
                                        ? "Next · \(next.label) (\(secondsLeft)s)"
                                        : "Next · \(next.label)"
                                    LiquidActionPill(
                                        label: title,
                                        systemImage: "play.fill",
                                        progress: autoplayNextEpisode ? nextCountdown : 1.0
                                    ) {
                                        countdownTask?.cancel()
                                        player.playNextEpisode(next)
                                    } onDismiss: {
                                        nextCountdownDismissed = true
                                        countdownTask?.cancel()
                                        countdownTask = nil
                                    }
                                }
                            }
                            .padding(.trailing, 28)
                            .padding(.bottom, hudVisible ? 124 : max(28, bottomInset + 24))
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: player.activeSegment?.id)
                    .animation(.easeOut(duration: 0.2), value: hudVisible)
                }

                if let song = player.identifiedSong {
                    VStack {
                        HStack(spacing: 10) {
                            Image(systemName: "shazam.logo.fill")
                                .font(.title3)
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(song.title).font(.callout.weight(.semibold))
                                if !song.artist.isEmpty {
                                    Text(song.artist).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if let url = song.webURL {
                                Link(destination: url) {
                                    Image(systemName: "arrow.up.right.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(.orange)
                                }
                                .buttonStyle(.plain)
                                .help("Open song")
                            }
                            Button { player.identifiedSong = nil } label: {
                                Image(systemName: "xmark")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .glassEffect(.regular, in: Capsule())
                        .padding(.top, 26)
                        Spacer()
                    }
                    .transition(.opacity)
                } else if player.showSpecs && !player.streamSpecs.isEmpty {
                    VStack {
                        Text(player.streamSpecs)
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .glassEffect(.regular, in: Capsule())
                            .padding(.top, 26)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                } else if !player.syncStatus.isEmpty || player.syncing {
                    VStack {
                        HStack(spacing: 8) {
                            if player.syncing { DefuseLoader(size: 18) }
                            Text(player.syncStatus.isEmpty ? "Syncing subtitles…" : player.syncStatus)
                                .font(.callout.weight(.medium))
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glassEffect(.regular, in: Capsule())
                        .padding(.top, 28)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }

                if hudVisible || player.paused || drag != nil {
                    VStack {
                        HStack(spacing: 10) {
                            Button { player.close() } label: { Label("Close", systemImage: "xmark") }
                                .buttonStyle(.glass).controlSize(.large).tint(nil)
                                .onHover { hovering in
                                    controlsHovered = hovering
                                    if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                                }
                            Spacer()
                            Button { player.toggleSpecs() } label: {
                                Image(systemName: player.showSpecs ? "info.circle.fill" : "info.circle")
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large).tint(nil)
                            .help("Stream Info (I)")
                            .onHover { hovering in
                                controlsHovered = hovering
                                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                            }
                            Button { player.identifySong() } label: {
                                Group {
                                    if player.shazamBusy {
                                        DefuseLoader(size: 18)
                                    } else {
                                        Image(systemName: "shazam.logo")
                                    }
                                }
                                .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large).tint(nil)
                            .disabled(player.shazamBusy)
                            .help("Identify Song with Shazam (M)")
                            .onHover { hovering in
                                controlsHovered = hovering
                                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                            }
                            Button { player.takeScreenshot() } label: {
                                Image(systemName: "camera")
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large).tint(nil)
                            .help("Save Screenshot (C)")
                            .onHover { hovering in
                                controlsHovered = hovering
                                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                            }
                        }
                        Spacer()
                        controls
                    }
                    .padding(24).padding(.top, 20)
                    .transition(.opacity)
                }
            }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .preferredColorScheme(.dark)
        .focusable().focusEffectDisabled().focused($focused)
        .onContinuousHover { phase in
            if case .active(let point) = phase {
                if let prev = lastCursor {
                    let moved = hypot(point.x - prev.x, point.y - prev.y)
                    if moved > 4 { showHUD() }
                }
                lastCursor = point
            }
        }
        .onChange(of: player.paused) { _, isPaused in
            if isPaused { showHUD() } else { scheduleAutoHide() }
            updateNextCountdown()
        }
        .onChange(of: player.showNextEpisodePill) { _, _ in updateNextCountdown() }
        .onChange(of: audioOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onChange(of: subOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onChange(of: ambientOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            player.updateDisplayEffects()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            player.updateDisplayEffects()
        }
        .onKeyPress { key in
            showHUD()
            switch key.key {
            case .space: player.surface.send(["cycle","pause"])
            case .tab: player.skipActiveSegment()
            case .escape, "q": player.close()
            case .leftArrow: player.surface.send(["seek","-10"])
            case .rightArrow: player.surface.send(["seek","10"])
            case "f": player.surface.window?.toggleFullScreen(nil)
            case "p": player.togglePiP()
            case "e": player.toggleFillFrame()
            case "c": player.takeScreenshot()
            case "m": player.identifySong()
            case "b": player.toggleAmbient(brightness: ambientBrightness, spread: ambientSpread)
            case "a": player.cycleAudioTrack()
            case "s": player.cycleSubtitleTrack()
            case "v": player.toggleSubtitleVisibility()
            case "i": player.toggleSpecs()
            case "n": if let next = player.nextEpisode { player.playNextEpisode(next) }
            case "[": player.setSpeed(player.speed - 0.25)
            case "]": player.setSpeed(player.speed + 0.25)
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
            countdownTask?.cancel()
            setCursorHidden(false)
            player.close()
        }
    }
}