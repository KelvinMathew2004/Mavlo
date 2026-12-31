import CoreGraphics
import Foundation
@main
struct LiveCropCheck {
    static func main() {
        var live = BarDetector()
        let start = Date()
        precondition(live.observe(top: 138, bottom: 138, height: 1080, at: start) == 0)
        precondition(live.observe(top: 138, bottom: 138, height: 1080, at: start.addingTimeInterval(0.7)) == 138)
        precondition(live.observe(top: 0, bottom: 0, height: 1080, at: start.addingTimeInterval(0.8)) == 0)
        precondition(live.observe(top: 138, bottom: 138, height: 1080, at: start.addingTimeInterval(1)) == 0)
        precondition(live.observe(top: 138, bottom: 138, height: 1080, at: start.addingTimeInterval(1.7)) == 138)
        // Dark picture edges and black frames from Society of the Snow.
        live.seed(164)
        for (index, edges) in [(164, 306), (489, 164), (1079, 1079), (163, 163)].enumerated() {
            precondition(live.observe(top: edges.0, bottom: edges.1, height: 1080,
                                      at: start.addingTimeInterval(Double(index + 2))) == 164)
        }
        precondition(BarDetector.measuredInset(top: 164, bottom: 306, height: 1080) == nil)
        precondition(BarDetector.measuredInset(top: 1079, bottom: 1079, height: 1080) == nil)
        precondition(live.observe(top: 0, bottom: 164, height: 1080, at: start.addingTimeInterval(6)) == 164)
        precondition(live.observe(top: 0, bottom: 164, height: 1080, at: start.addingTimeInterval(6.3)) == 0)
        live.seed(164)
        precondition(live.observe(top: 0, bottom: 0, height: 1080, at: start.addingTimeInterval(7)) == 0)
        live.reset()
        precondition(live.inset == 0)
        var crop = LiveLetterbox()
        func sample(_ side: Int, _ vertical: Int, _ t: Double) -> VideoInsets {
            crop.observe(left: side, right: side, top: vertical, bottom: vertical,
                         width: 1920, height: 1080, at: start.addingTimeInterval(t))
        }
        precondition(sample(149, 0, 0) == .zero)
        precondition(sample(149, 0, 1).mpvCrop(width: 1920, height: 1080) == "1620x1080+150+0")
        let sideBars = VideoInsets(horizontal: 150, vertical: 0)
        let letterbox = VideoInsets(horizontal: 0, vertical: 22)
        let viewport = CGSize(width: 640, height: 420)
        let sideRect = VideoInsets.pictureRect(in: viewport, aspect: 4.0 / 3)
        precondition(abs(sideRect.origin.x - 40) < 0.001 && abs(sideRect.height - 420) < 0.001)
        precondition(sample(0, 21, 2) == sideBars)
        precondition(sample(0, 21, 2.12) == letterbox)
        precondition(crop.observe(left: 0, right: 0, top: 21, bottom: 21,
                                  width: 1920, height: 1080, at: start.addingTimeInterval(3),
                                  expected: [sideBars]) == letterbox)
        precondition(crop.observe(left: 149, right: 149, top: 0, bottom: 0,
                                  width: 1920, height: 1080, at: start.addingTimeInterval(3.12),
                                  expected: [sideBars]) == sideBars)
        precondition(crop.observe(left: 0, right: 0, top: 21, bottom: 21,
                                  width: 1920, height: 1080, at: start.addingTimeInterval(3.24),
                                  expected: [letterbox]) == letterbox)
        _ = sample(80, 21, 4)
        precondition(sample(80, 21, 5) == VideoInsets(horizontal: 80, vertical: 22))
        precondition(sample(0, 0, 6) == .zero)
        print("PASS: live crop settles, expands, and switches axes in one step with or without cached hints")
    }
}
