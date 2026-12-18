import Foundation

enum AccessibilityValues {
    static func adjusted(_ value: Double, in range: ClosedRange<Double>, step: Double, direction: Int) -> Double {
        guard value.isFinite, step.isFinite, step > 0 else { return range.lowerBound }
        let next = value + Double(direction) * step
        return min(range.upperBound, max(range.lowerBound, next))
    }

    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int32.max) else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func progress(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "Unwatched" }
        if value >= 99.5 { return "Watched" }
        return "\(Int(min(100, value).rounded()))% watched"
    }
}
