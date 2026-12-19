import AppKit
import AVKit
import CoreVideo
import Foundation
import os

private struct DolbyFixtureFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Validate the app's metadata analyzer and embedded Metal/OpenGL surface with
/// FFmpeg's public FATE fixtures. Native display color accuracy needs separate measurement.
@main
struct DolbyVisionFixtureTests {
    @MainActor static func main() {
        guard CommandLine.arguments.count == 6 else { exit(2) }
        let paths = Array(CommandLine.arguments.dropFirst())
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
            fputs("Dolby Vision fixture exceeded its time limit\n", stderr)
            exit(1)
        }
        let app = NSApplication.shared
        let background = ProcessInfo.processInfo.environment["MAVLO_FIXTURE_BACKGROUND"] == "1"
        app.setActivationPolicy(background ? .accessory : .regular)
        Task { @MainActor in
            do {
                try await run(paths, background: background)
                exit(0)
            } catch {
                fputs("Dolby Vision fixture: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }

    @MainActor private static func run(_ paths: [String], background: Bool) async throws {
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 640, height: 360),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Mavlo Dolby Vision Fixture"
        let host = SurfaceHostView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = host
        if background {
            window.ignoresMouseEvents = true
            window.orderBack(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        defer { window.close() }
        for (path, expected) in zip(paths, [5, 7, 7, 8, 8]) {
            let name = URL(fileURLWithPath: path).lastPathComponent
            guard let metadata = await DynamicHDRAnalyzer.shared.inspectStaticMetadata(mediaPath: path),
                  metadata.dvProfile == expected, metadata.hasDV_RPU else {
                throw DolbyFixtureFailure("Incorrect source metadata for \(name)")
            }
            print("PASS: \(name) detected as Dolby Vision profile \(expected)")

            let movie = MovieView()
            host.attach(movie)
            let rendered = OSAllocatedUnfairLock(initialState: (width: 0, height: 0))
            defer {
                movie.setPiPFrameHandler(nil)
                movie.shutdown()
                movie.removeFromSuperview()
            }
            let started = await movie.start(path, options: ["vo": "libmpv", "config": "no", "osc": "no", "ao": "null",
                                                           "pause": "yes", "keep-open": "yes", "hwdec": "no",
                                                           "target-prim": "bt.709", "target-trc": "srgb", "tone-mapping": "spline"],
                                            audioDevice: nil, enableBitstream: false)
            guard started else { throw DolbyFixtureFailure("MovieView could not start \(name)") }
            movie.setPiPFrameHandler { buffer in
                rendered.withLock { $0 = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)) }
            }
            let deadline = Date().addingTimeInterval(8)
            while rendered.withLock({ $0.width == 0 }) {
                guard Date() < deadline else { throw DolbyFixtureFailure("No rendered frame for \(name)") }
                movie.renderNextFrame {}
                try await Task.sleep(for: .milliseconds(50))
            }
            let size = rendered.withLock { $0 }
            guard size.width > 0 && size.height > 0 else { throw DolbyFixtureFailure("Empty frame for \(name)") }
            print("PASS: \(name) rendered \(size.width)×\(size.height) frame with SDR target")
        }
    }
}
