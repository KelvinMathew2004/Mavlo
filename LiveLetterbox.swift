import Foundation

/// Crop stable symmetric letterbox regions and widen when picture fills the frame.
struct LiveLetterbox {
    static let filter = "@mavlo-letterbox:lavfi=[cropdetect=limit=0.094:round=2:skip=0:reset=1]"
    private(set) var inset = 0
    private var candidate = 0
    private var candidateSince: Date?

    mutating func seed(_ value: Int) {
        inset = max(0, value)
        discardSample()
    }

    mutating func reset() { self = Self() }

    mutating func discardSample() {
        candidate = inset
        candidateSince = nil
    }

    private static func tolerance(height: Int) -> Int { max(4, height / 200) }

    /// An asymmetric or fully dark frame does not identify a new picture boundary.
    static func measuredInset(top: Int, bottom: Int, height: Int) -> Int? {
        guard top >= 0, bottom >= 0, top < height, bottom < height - top,
              abs(top - bottom) <= tolerance(height: height) else { return nil }
        let smaller = min(top, bottom)
        guard smaller <= height / 4 else { return nil }
        return smaller >= max(6, height / 90) ? smaller - smaller % 2 : 0
    }

    mutating func observe(top: Int, bottom: Int, height: Int, at now: Date) -> Int {
        let tolerance = Self.tolerance(height: height)
        let measured = Self.measuredInset(top: top, bottom: bottom, height: height)
        // Widen immediately when both edges agree. A single outward edge can
        // still reveal an expanded scene, but it needs to persist briefly.
        let proposed: Int
        let settleTime: TimeInterval
        if let measured {
            if measured < inset - tolerance {
                seed(measured)
                return inset
            }
            proposed = measured
            settleTime = 0.65
        } else {
            let edge = min(top, bottom)
            guard edge >= 0, edge < inset - tolerance else {
                discardSample()
                return inset
            }
            proposed = edge >= max(6, height / 90) ? edge - edge % 2 : 0
            settleTime = 0.20
        }

        if abs(proposed - inset) <= tolerance {
            discardSample()
        } else if let since = candidateSince, abs(proposed - candidate) <= tolerance,
                  (proposed < inset) == (candidate < inset) {
            candidate = min(candidate, proposed)
            if now.timeIntervalSince(since) >= settleTime { seed(candidate) }
        } else {
            candidate = proposed
            candidateSince = now
        }
        return inset
    }
}
