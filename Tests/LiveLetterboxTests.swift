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
        live.reset()
        precondition(live.inset == 0)
        print("PASS: live crop settles, expands immediately, recrops and resets on seek")
    }
}
