import AppKit
import AVKit
import Foundation

private struct FixtureFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Run the production MovieView and PiPController in an independent test window.
@main
struct PiPFixtureTests {
    @MainActor static func main() {
        guard CommandLine.arguments.count == 2 else { exit(2) }
        let path = CommandLine.arguments[1]
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            fputs("PiP fixture exceeded its time limit\n", stderr)
            exit(1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do {
                try await run(path: path)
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

    @MainActor private static func verifyViewport(_ controller: PiPController, host: SurfaceHostView) async throws {
        guard controller.debugWindowSource != "fallback" else { return }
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
        print("Native PiP window \(id), render size \(controller.lastRenderSize)")
    }

    @MainActor private static func verifyVisibleVideo(_ controller: PiPController, label: String) throws {
        guard ProcessInfo.processInfo.environment["MAVLO_PIP_VISUAL_TEST"] == "1",
              let id = controller.viewportWindowID else { return }
        let directory = ProcessInfo.processInfo.environment["MAVLO_PIP_VISUAL_DIR"] ?? NSTemporaryDirectory()
        let imageURL = URL(fileURLWithPath: directory).appendingPathComponent("mavlo-pip-\(label).png")
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                  kCGNullWindowID) as? [[String: Any]] ?? []
        let bounds = windows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == id })?[kCGWindowBounds as String] as? NSDictionary
        guard let bounds, let rect = CGRect(dictionaryRepresentation: bounds) else {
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
        for row in 1...8 {
            for column in 1...8 {
                let x = bitmap.pixelsWide * column / 9
                let y = bitmap.pixelsHigh * row / 9
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                total += 1
                if color.greenComponent > color.redComponent + 0.15 &&
                    color.greenComponent > color.blueComponent + 0.15 { green += 1 }
            }
        }
        guard total == 64, green >= 44 else {
            throw FixtureFailure("PiP image coverage is too small: \(green)/\(total) green interior samples")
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
        var transitions = [Bool]()
        var unwantedPauses = 0
        for cycle in 1...3 {
            controller.enter(movieView: movie, aspect: 16.0 / 9, paused: false,
                             duration: 12, onTogglePlayPause: {}, onPause: { unwantedPauses += 1 }, onStateChange: { transitions.append($0) })
            try await waitFor("Cycle \(cycle) did not enter PiP") { controller.active }
            guard transitions.last == true else { throw FixtureFailure("Missing PiP entry callback") }
            print("PiP cycle \(cycle) source: \(controller.debugWindowSource)")
            try await verifyViewport(controller, host: host)
            try await Task.sleep(for: .milliseconds(700))
            try verifyVisibleVideo(controller, label: "cycle-\(cycle)")
            if cycle == 1, let id = controller.viewportWindowID,
               let floatingWindow = NSApp.windows.first(where: { $0.windowNumber == Int(id) }) {
                let oldSize = controller.lastRenderSize
                var enlarged = floatingWindow.frame
                let factor = enlarged.width > 400 ? 0.72 : 1.35
                enlarged.size = CGSize(width: enlarged.width * factor, height: enlarged.height * factor)
                floatingWindow.setFrame(enlarged, display: true)
                try await waitFor("Native PiP window did not resize") { abs(controller.lastRenderSize.width - oldSize.width) > 10 }
                try await verifyViewport(controller, host: host)
                try await Task.sleep(for: .milliseconds(700))
                try verifyVisibleVideo(controller, label: "resized")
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
        print("PiP fixture finished on a \(window.backingScaleFactor)x display")
    }
}
