import Foundation

/// Crop stable symmetric letterbox regions and widen when picture fills the frame.
struct LiveLetterbox {
    static let filter = "@mavlo-letterbox:lavfi=[cropdetect=limit=0.094:round=2:skip=0:reset=1]"
    private(set) var inset = 0
    private var candidate = 0
    private var candidateSince: Date?

    mutating func seed(_ value: Int) {
        inset = max(0, value)
        candidate = inset
        candidateSince = nil
    }

    mutating func reset() { self = Self() }

    mutating func observe(top: Int, bottom: Int, height: Int, at now: Date) -> Int {
        let minimum = max(6, height / 90)
        let tolerance = max(4, height / 200)
        let smaller = min(top, bottom)
        let proposed = smaller >= minimum && smaller <= height / 4 &&
            abs(top - bottom) <= tolerance ? smaller - smaller % 2 : 0

        if proposed < inset {
            inset = proposed
            candidate = proposed
            candidateSince = nil
        } else if proposed <= inset + tolerance {
            candidate = inset
            candidateSince = nil
        } else if abs(proposed - candidate) > tolerance || candidateSince == nil {
            candidate = proposed
            candidateSince = now
        } else {
            candidate = min(candidate, proposed)
            if let since = candidateSince, now.timeIntervalSince(since) >= 0.65 {
                inset = candidate
                candidateSince = nil
            }
        }
        return inset
    }
}
