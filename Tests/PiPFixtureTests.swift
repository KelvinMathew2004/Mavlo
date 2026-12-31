import AppKit
import AVKit
import Foundation
import os

private struct FixtureFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Run the production MovieView and PiPController in an independent test window.
@main
struct PiPFixtureTests {
    @MainActor static func main() {
        guard CommandLine.arguments.count >= 2 else { exit(2) }
        let paths = Array(CommandLine.arguments.dropFirst())
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
            fputs("PiP fixture exceeded its time limit\n", stderr)
            exit(1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do {
                for path in paths { try await run(path: path) }
                if let audioPath = ProcessInfo.processInfo.environment["MAVLO_PIP_AUDIO_FIXTURE"] {
                    try await verifySpatialAudio(path: audioPath)
                }
                exit(0)
            } catch {
                fputs("PiP fixture: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }

    @MainActor private static func waitFor(_ message: String, timeout: TimeInterval = 8,
                                           condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw FixtureFailure(message) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @MainActor private static func verifySpatialAudio(path: String) async throws {
        let engine = SpatialAudioEngine()
        let failures = OSAllocatedUnfairLock(initialState: 0)
        defer { engine.stop() }
        let started = CACurrentMediaTime()
        engine.start(mediaPath: path, audioFFIndex: 0, sourceChannels: 6, codec: "flac",
                     startSeconds: 0, paused: false, volume: 0,
                     onReady: { _ in }, onFailure: { failures.withLock { $0 += 1 } })
        try await waitFor("Spatial audio clock did not advance") { (engine.currentAudioTime() ?? 0) > 0.35 }
        // A clock can advance normally yet remain seconds behind the movie.
        // Exercise the fallback window against independent elapsed time.
        for _ in 0..<65 {
            let video = CACurrentMediaTime() - started
            engine.syncToVideoTime(floor(video * 24) / 24 - 0.04, paused: false)
            if video > 2.5 {
                guard let audio = engine.currentAudioTime(), abs(audio - video) < 0.085,
                      failures.withLock({ $0 }) == 0 else {
                    throw FixtureFailure("Spatial Audio lost the video clock during startup")
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        engine.seek(to: 3)
        try await waitFor("Spatial audio clock did not advance after seeking") { (3.35...5.5).contains(engine.currentAudioTime() ?? 0) }
        engine.setPaused(true, at: engine.currentAudioTime() ?? 3.35)
        try await Task.sleep(for: .milliseconds(200))
        let paused = engine.currentAudioTime() ?? 0
        engine.syncToVideoTime(paused, paused: false)
        try await Task.sleep(for: .milliseconds(200))
        guard abs((engine.currentAudioTime() ?? -1) - paused) < 0.03 else {
            throw FixtureFailure("Spatial Audio clock kept advancing while paused")
        }
        engine.setPaused(false, at: paused)
        engine.syncToVideoTime(paused, paused: true)
        try await waitFor("Spatial audio did not resume after a stale paused clock sample") { (engine.currentAudioTime() ?? 0) > paused + 0.35 }
        print("PASS: silent multichannel Spatial Audio starts, seeks, pauses and resumes")
        let deadline = Date().addingTimeInterval(7)
        while failures.withLock({ $0 }) == 0 && Date() < deadline {
            guard let clock = engine.currentAudioTime() else { break }
            engine.syncToVideoTime(clock + 0.24, paused: false)
            try await Task.sleep(for: .milliseconds(100))
        }
        guard failures.withLock({ $0 }) == 1 else {
            throw FixtureFailure("Sustained Spatial Audio lag did not trigger the shared-output fallback")
        }
        print("PASS: sustained renderer lag triggers one audio fallback")
    }

    @MainActor private static func verifyViewport(_ controller: PiPController, host: SurfaceHostView) async throws {
        if controller.debugWindowSource == "fallback" {
            try await waitFor("Floating video does not fill the panel") {
                guard let id = controller.viewportWindowID,
                      let window = NSApp.windows.first(where: { $0.windowNumber == Int(id) }),
                      let content = window.contentView,
                      let movie = host.movieView, movie.superview === content else { return false }
                return abs(movie.frame.width - content.bounds.width) < 1
                    && abs(movie.frame.height - content.bounds.height) < 1
            }
            return
        }
        do {
            try await waitFor("Native PiP window was not identified") { controller.viewportWindowID != nil }
        } catch {
            for window in NSApp.windows {
                print("AppKit window \(window.windowNumber), visible \(window.isVisible), level \(window.level.rawValue), size \(window.frame.size)")
            }
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] ?? []
            for info in windows {
                let owner = info[kCGWindowOwnerName as String] as? String ?? ""
                let pid = info[kCGWindowOwnerPID as String] as? pid_t
                if pid == ProcessInfo.processInfo.processIdentifier || owner.localizedCaseInsensitiveContains("pip") {
                    print("WindowServer \(owner) id \(info[kCGWindowNumber as String] ?? "") size \(info[kCGWindowBounds as String] ?? "")")
                }
            }
            throw error
        }
        let id = controller.viewportWindowID!
        try await waitFor("Native PiP layer does not match its window geometry") {
            if let window = NSApp.windows.first(where: { $0.windowNumber == Int(id) }),
               let size = window.contentView?.bounds.size {
                let actual = host.pipLayerHost.displayLayer.bounds.size
                return abs(actual.width - size.width) < 2 && abs(actual.height - size.height) < 2
            }
            guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                           kCGNullWindowID) as? [[String: Any]],
                  let window = windows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == id }),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { return false }
            let actual = host.pipLayerHost.displayLayer.bounds.size
            return abs(actual.width - rect.width) < 2 && abs(actual.height - rect.height) < 2
        }
        guard host.pipLayerHost.displayLayer.position == .zero,
              host.pipLayerHost.displayLayer.anchorPoint == .zero else {
            throw FixtureFailure("Native PiP display layer lost its viewport origin")
        }
        guard host.pipLayerHost.layer === host.pipLayerHost.displayLayer,
              abs(host.pipLayerHost.frame.width - host.pipLayerHost.displayLayer.bounds.width) < 2,
              abs(host.pipLayerHost.frame.height - host.pipLayerHost.displayLayer.bounds.height) < 2 else {
            throw FixtureFailure("Native PiP has a mismatched source layer rectangle")
        }
        print("Native PiP window \(id), render size \(controller.lastRenderSize)")
    }

    @MainActor private static func verifyVisibleVideo(_ controller: PiPController, label: String,
                                                        subtitleAtTop: Bool? = nil) throws {
        guard ProcessInfo.processInfo.environment["MAVLO_PIP_VISUAL_TEST"] == "1",
              let id = controller.viewportWindowID else { return }
        let directory = ProcessInfo.processInfo.environment["MAVLO_PIP_VISUAL_DIR"] ?? NSTemporaryDirectory()
        let imageURL = URL(fileURLWithPath: directory).appendingPathComponent("mavlo-pip-\(label).png")
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                  kCGNullWindowID) as? [[String: Any]] ?? []
        let bounds = windows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == id })?[kCGWindowBounds as String] as? NSDictionary
        let captureRect: CGRect?
        if let bounds, let rect = CGRect(dictionaryRepresentation: bounds) {
            captureRect = rect
        } else if let window = NSApp.windows.first(where: { $0.windowNumber == Int(id) }),
                  let primaryScreen = NSScreen.screens.first {
            let frame = window.frame
            captureRect = CGRect(x: frame.minX, y: primaryScreen.frame.maxY - frame.maxY,
                                 width: frame.width, height: frame.height)
        } else { captureRect = nil }
        guard let rect = captureRect else {
            print("Visible PiP capture unavailable; viewport geometry still checked")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        // Capture only the tracked fixture's screen rectangle. Native AVKit
        // composites its video separately from the window backing store.
        let region = [rect.minX, rect.minY, rect.width, rect.height].map { String(Int($0.rounded())) }.joined(separator: ",")
        process.arguments = ["-x", "-R", region, imageURL.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let imageData = try? Data(contentsOf: imageURL),
              let bitmap = NSBitmapImageRep(data: imageData) else {
            print("Visible PiP capture unavailable; viewport geometry still checked")
            return
        }
        var green = 0
        var total = 0
        var greenByQuadrant = [0, 0, 0, 0]
        for row in 1...8 {
            for column in 1...8 {
                let x = bitmap.pixelsWide * column / 9
                let y = bitmap.pixelsHigh * row / 9
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                total += 1
                if color.greenComponent > color.redComponent + 0.15 &&
                    color.greenComponent > color.blueComponent + 0.15 {
                    green += 1
                    greenByQuadrant[(row > 4 ? 2 : 0) + (column > 4 ? 1 : 0)] += 1
                }
            }
        }
        // A 4:3 or 2.37:1 image occupies six of eight sample columns or rows in 16:9 PiP.
        let fitted = label == "side-bars" || label == "letterbox"
        guard total == 64, green >= (fitted ? 48 : 50), greenByQuadrant.allSatisfy({ $0 >= 11 }) else {
            throw FixtureFailure("PiP image coverage is too small: \(green)/\(total) green interior samples, quadrant totals \(greenByQuadrant)")
        }
        if let subtitleAtTop {
            // White glyphs on a solid green fixture make both position and a
            // position-only change of the same text observable in the final window.
            var white = [0, 0]
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
                for x in stride(from: bitmap.pixelsWide / 3, to: 2 * bitmap.pixelsWide / 3, by: 2) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                          min(color.redComponent, color.greenComponent, color.blueComponent) > 0.85 else { continue }
                    if y < bitmap.pixelsHigh / 3 { white[0] += 1 }
                    if y > 2 * bitmap.pixelsHigh / 3 { white[1] += 1 }
                }
            }
            guard white[subtitleAtTop ? 0 : 1] > 10, white[subtitleAtTop ? 1 : 0] < 10 else {
                throw FixtureFailure("PiP subtitle in wrong region, top/bottom samples \(white)")
            }
        }
        print("PASS: visible video coverage \(green)/\(total) at \(bitmap.pixelsWide)×\(bitmap.pixelsHigh)")
    }

    @MainActor private static func run(path: String) async throws {
        let frame = NSRect(x: 120, y: 120, width: 640, height: 360)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Mavlo PiP Fixture"
        let host = SurfaceHostView(frame: window.contentRect(forFrameRect: window.frame))
        let movie = MovieView()
        window.contentView = host
        host.attach(movie)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let controller = PiPController()
        defer {
            controller.exit(immediate: true)
            movie.shutdown()
            window.close()
        }
        let started = await movie.start(path, options: ["vo": "libmpv", "config": "no", "osc": "no", "ao": "null",
                                                        "mavlo-auto-crop": "yes",
                                                        "pause": "yes", "keep-open": "yes"], audioDevice: nil, enableBitstream: false)
        guard started else { throw FixtureFailure("MovieView could not open fixture") }
        try await waitFor("No decoded fixture video") { !movie.read("video-params/w").isEmpty }
        // The current libmpv removed the legacy track-change events. A dynamically
        // loaded subtitle must notify the native picker through property observation.
        while !movie.poll().isEmpty {}
        let subtitle = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("fixture.srt")
        try "1\n00:00:00,000 --> 00:00:10,000\nFixture subtitle\n".write(to: subtitle, atomically: true, encoding: .utf8)
        movie.send(["sub-add", subtitle.path, "select", "English", "eng"])
        var sawTrackEvent = false
        try await waitFor("Dynamically loaded subtitle did not notify or become selected") {
            while true {
                let event = movie.poll()
                if event.isEmpty { break }
                if event == "tracks-changed" || event == "track-switched" { sawTrackEvent = true }
            }
            let sid = movie.read("sid")
            return sawTrackEvent && !sid.isEmpty && sid != "no"
                && (Int(movie.read("track-list/count")) ?? 0) >= 2
        }
        print("PASS: dynamic subtitle selection refresh event")
        movie.send(["set", "sid", "no"])
        movie.send(["set", "pause", "no"])
        try await waitFor("Generated test video did not begin playing") {
            (Double(movie.read("time-pos")) ?? 0) > 0.25
        }
        let width = Double(movie.read("video-params/dw")) ?? Double(movie.read("video-params/w")) ?? 16
        let height = Double(movie.read("video-params/dh")) ?? Double(movie.read("video-params/h")) ?? 9
        let aspect = width / height
        movie.setSpeakerTrackingEnabled(true)
        var transitions = [Bool]()
        var unwantedPauses = 0
        for cycle in 1...3 {
            var entryAspect = aspect
            if width == 640, height == 360, cycle > 1 {
                // Re-enter while a different crop is already active.
                entryAspect = cycle == 2 ? 1.5 : aspect
                movie.send(["set", "pause", "no"])
                movie.send(["set", "mavlo-crop-map", cycle == 2 ? "640,360,18;0,50,0,50,0" : "640,360,18;0,0,0,0,0"])
                movie.send(["seek", "0.5", "absolute+exact"])
                try await waitFor("Crop did not settle before PiP entry") {
                    abs((Double(movie.read("video-out-params/aspect")) ?? 0) - entryAspect) < 0.001
                }
            }
            controller.enter(movieView: movie, aspect: entryAspect, paused: false,
                             duration: 12, onTogglePlayPause: {}, onPause: { unwantedPauses += 1 }, onStateChange: { transitions.append($0) })
            try await waitFor("Cycle \(cycle) did not enter PiP") { controller.active }
            guard transitions.last == true else { throw FixtureFailure("Missing PiP entry callback") }
            if AVPictureInPictureController.isPictureInPictureSupported(), controller.debugWindowSource == "fallback" {
                throw FixtureFailure("Expected native PiP but got Mavlo's fallback panel")
            }
            print("PiP cycle \(cycle) source: \(controller.debugWindowSource)")
            try await verifyViewport(controller, host: host)
            try await Task.sleep(for: .milliseconds(700))
            try verifyVisibleVideo(controller, label: "\(width)x\(height)-cycle-\(cycle)")
            let viewport = controller.lastRenderSize
            guard abs(viewport.width / viewport.height - entryAspect) < 0.05 else {
                throw FixtureFailure("PiP did not open at the active aspect \(entryAspect)")
            }
            if cycle == 1, width == 640, height == 360 {
                for (crop, nextAspect, name) in [("640,360,18;0,80,0,80,0", 4.0 / 3, "side-bars"),
                                                 ("640,360,18;0,0,45,0,45", 640.0 / 270, "letterbox"),
                                                 ("640,360,18;0,0,0,0,0", aspect, "full-frame")] {
                    movie.send(["set", "mavlo-crop-map", crop])
                    movie.send(["seek", "0.5", "absolute+exact"])
                    try await waitFor("The fixture did not switch aspect for \(name)") {
                        abs((Double(movie.read("video-out-params/aspect")) ?? 0) - nextAspect) < 0.001
                    }
                    controller.update(paused: false, aspect: nextAspect, duration: 12)
                    try await Task.sleep(for: .milliseconds(500))
                    try await verifyViewport(controller, host: host)
                    try verifyVisibleVideo(controller, label: name)
                }
                movie.send(["set", "pause", "yes"])
                try await waitFor("Fixture did not pause") { movie.read("pause") == "yes" }
                for top in [true, false] {
                    controller.updateSubtitle("Test subtitle", italic: false, backdrop: true, position: top ? 0.95 : 0.05)
                    try await Task.sleep(for: .milliseconds(350))
                    try verifyVisibleVideo(controller, label: top ? "top" : "bottom", subtitleAtTop: top)
                }
                controller.updateSubtitle("", italic: false, backdrop: false)
                movie.send(["set", "pause", "no"])
            }
            if cycle == 1, let id = controller.viewportWindowID,
               let floatingWindow = NSApp.windows.first(where: { $0.windowNumber == Int(id) }) {
                let original = floatingWindow.frame
                for factor in [1.50, 0.75, 1.35] {
                    movie.setLiveResizing(true)
                    let oldSize = controller.lastRenderSize
                    var resized = original
                    resized.size.width *= factor
                    resized.size.height *= factor
                    floatingWindow.setFrame(resized, display: true)
                    try await waitFor("Native PiP window did not resize") {
                        abs(controller.lastRenderSize.width - oldSize.width) > 10
                    }
                    try await verifyViewport(controller, host: host)
                    movie.setLiveResizing(false)
                    try await waitFor("No complete rendered frame after resizing") {
                        guard let image = movie.copyCurrentVideoSnapshot() else { return false }
                        let bitmap = NSBitmapImageRep(cgImage: image)
                        return [0.22, 0.78].allSatisfy { x in
                            [0.3, 0.7].allSatisfy { y in
                                guard let color = bitmap.colorAt(x: Int(Double(bitmap.pixelsWide) * x),
                                                                y: Int(Double(bitmap.pixelsHigh) * y))?.usingColorSpace(.deviceRGB) else { return false }
                                return color.greenComponent > color.redComponent + 0.15
                                    && color.greenComponent > color.blueComponent + 0.15
                            }
                        }
                    }
                    // AppKit frame setter does not resize AVKit remote compositor.
                }
            }
            controller.update(paused: false, aspect: 4.0 / 3, time: 1, duration: 12)
            controller.update(paused: true, aspect: 16.0 / 9, time: 2, duration: 12)
            controller.updateSubtitle("Test subtitle", italic: false, backdrop: true)
            try await Task.sleep(for: .milliseconds(300))
            controller.exit(activateWindow: cycle != 2, immediate: cycle == 2)
            try await waitFor("Cycle \(cycle) did not restore the player") {
                !controller.active && movie.superview === host && transitions.last == false
            }
            try await Task.sleep(for: .milliseconds(350))
            print("PASS: PiP entry and restoration cycle \(cycle)")
        }
        guard transitions == [true, false, true, false, true, false] else {
            throw FixtureFailure("Unexpected PiP callbacks: \(transitions)")
        }
        guard unwantedPauses == 0 else { throw FixtureFailure("Programmatic return paused playback") }
        print("PASS: \(Int(width))×\(Int(height)) source, three resizes and three PiP cycles on a \(window.backingScaleFactor)x display")
    }
}
