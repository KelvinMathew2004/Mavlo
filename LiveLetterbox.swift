import CoreGraphics
import Foundation

struct VideoInsets: Codable, Equatable, Sendable {
    let horizontal: Int
    let vertical: Int
    static let zero = VideoInsets(horizontal: 0, vertical: 0)
    var isZero: Bool { self == .zero }

    static func pictureRect(in size: CGSize, aspect: Double) -> CGRect {
        let ratio = max(0.3, CGFloat(aspect))
        let width = min(size.width, size.height * ratio)
        let height = width / ratio
        let x = (size.width - width) / 2
        let y = (size.height - height) / 2
        return CGRect(x: x, y: y, width: width, height: height)
    }

    func mpvCrop(width: Int, height: Int) -> String? {
        guard width > 0, height > 0, horizontal >= 0, vertical >= 0,
              horizontal <= width / 4, vertical <= height / 4 else { return nil }
        return "\(width - horizontal * 2)x\(height - vertical * 2)+\(horizontal)+\(vertical)"
    }
}

struct LiveLetterbox {
    static let filter = "@mavlo-letterbox:lavfi=[cropdetect@mavlo=limit=0.094:round=2:skip=0:reset=1]"
    private var x = BarDetector()
    private var y = BarDetector()
    private var axisSwitch: (insets: VideoInsets, since: Date)?

    private var current: VideoInsets { VideoInsets(horizontal: x.inset, vertical: y.inset) }

    mutating func seed(_ insets: VideoInsets) {
        axisSwitch = nil
        x.seed(insets.horizontal)
        y.seed(insets.vertical)
    }

    mutating func reset() { self = Self() }

    mutating func discardSample() {
        axisSwitch = nil
        x.discardSample()
        y.discardSample()
    }

    mutating func observe(left: Int, right: Int, top: Int, bottom: Int,
                          width: Int, height: Int, at now: Date, expected: [VideoInsets] = []) -> VideoInsets {
        if let horizontal = BarDetector.measuredInset(top: left, bottom: right, height: width),
           let vertical = BarDetector.measuredInset(top: top, bottom: bottom, height: height) {
            let measured = VideoInsets(horizontal: horizontal, vertical: vertical)
            // Cached keyframes can identify the next crop, but the current
            // frame must confirm it. A keyframe timestamp can lag the cut.
            if measured != current, expected.contains(where: {
                agrees($0, with: measured, width: width, height: height)
            }) {
                seed(measured)
                return measured
            }

            let changesAxis = (x.inset == 0 && y.inset > 0 && horizontal > 0 && vertical == 0)
                || (x.inset > 0 && y.inset == 0 && horizontal == 0 && vertical > 0)
            if changesAxis {
                if let axisSwitch, agrees(axisSwitch.insets, with: measured, width: width, height: height) {
                    if now.timeIntervalSince(axisSwitch.since) >= 0.10 { seed(measured) }
                } else {
                    discardSample()
                    axisSwitch = (measured, now)
                }
                return current
            }
        }
        axisSwitch = nil
        return VideoInsets(horizontal: x.observe(top: left, bottom: right, height: width, at: now),
                           vertical: y.observe(top: top, bottom: bottom, height: height, at: now))
    }

    private func agrees(_ a: VideoInsets, with b: VideoInsets, width: Int, height: Int) -> Bool {
        func matches(_ lhs: Int, _ rhs: Int, dimension: Int) -> Bool {
            (lhs == 0) == (rhs == 0) && abs(lhs - rhs) <= max(4, dimension / 200)
        }
        return matches(a.horizontal, b.horizontal, dimension: width)
            && matches(a.vertical, b.vertical, dimension: height)
    }
}

/// Track edges independently so expanding one axis never waits for the other to settle.
struct BarDetector {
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
        return smaller >= max(6, height / 90) ? smaller + smaller % 2 : 0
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
