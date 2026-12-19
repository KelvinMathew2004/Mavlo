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
        var transitions = [Bool]()
        var unwantedPauses = 0
        for cycle in 1...3 {
            controller.enter(movieView: movie, aspect: 16.0 / 9, paused: true,
                             duration: 12, onTogglePlayPause: {}, onPause: { unwantedPauses += 1 }, onStateChange: { transitions.append($0) })
            try await waitFor("Cycle \(cycle) did not enter PiP") { controller.active }
            guard transitions.last == true else { throw FixtureFailure("Missing PiP entry callback") }
            print("PiP cycle \(cycle) source: \(controller.debugWindowSource)")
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
