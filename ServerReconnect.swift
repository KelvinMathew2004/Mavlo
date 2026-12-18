import Foundation

struct ServerReconnect {
    private static let delays: [Duration] = [.seconds(1), .seconds(3), .seconds(7)]
    private var attempts = 0

    mutating func nextDelay() -> Duration? {
        guard attempts < Self.delays.count else { return nil }
        defer { attempts += 1 }
        return Self.delays[attempts]
    }

    mutating func reset() {
        attempts = 0
    }

    static func isPrematureEnd(position: Double, duration: Double) -> Bool {
        position.isFinite && duration.isFinite && position > 0
            && duration - position > max(12, duration * 0.01)
    }

    static func loadArguments(path: String, position: Double, paused: Bool) -> [String] {
        let safePosition = position.isFinite ? max(0, position) : 0
        let time = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), safePosition)
        return ["loadfile", path, "replace", "-1", "start=\(time),pause=\(paused ? "yes" : "no")"]
    }

    // libavformat handles interrupted byte ranges internally. The player can reload
    // at the last playback position after those bounded transport retries run out.
    static let httpOptions =
        "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_on_http_error=5xx,reconnect_delay_max=5,reconnect_delay_total_max=12,reconnect_max_retries=2"
}
