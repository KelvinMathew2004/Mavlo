import Foundation
@main
struct LiveCropCheck {
    static func main() {
        var live = LiveLetterbox()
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
        precondition(LiveLetterbox.measuredInset(top: 164, bottom: 306, height: 1080) == nil)
        precondition(LiveLetterbox.measuredInset(top: 1079, bottom: 1079, height: 1080) == nil)
        precondition(live.observe(top: 0, bottom: 164, height: 1080, at: start.addingTimeInterval(6)) == 164)
        precondition(live.observe(top: 0, bottom: 164, height: 1080, at: start.addingTimeInterval(6.3)) == 0)
        live.seed(164)
        precondition(live.observe(top: 0, bottom: 0, height: 1080, at: start.addingTimeInterval(7)) == 0)
        live.reset()
        precondition(live.inset == 0)
        print("PASS: live crop settles, expands immediately, recrops and resets on seek")
    }
}
