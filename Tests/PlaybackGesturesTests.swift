import Foundation

@main
struct PlaybackGesturesTests {
    static func main() {
        var gesture = PlaybackScrollGesture()
        precondition(gesture.update(x: 10, y: 0, precise: true, momentum: false, phase: .began,
                                    horizontal: .scrub, vertical: .volume) == .scrub(4.5))
        precondition(gesture.update(x: 3, y: 30, precise: true, momentum: false, phase: .changed,
                                    horizontal: .scrub, vertical: .volume) == .scrub(1.35))
        precondition(gesture.update(x: 0, y: 0, precise: true, momentum: false, phase: .ended,
                                    horizontal: .scrub, vertical: .volume) == .finishScrub(commit: true))
        precondition(gesture.update(x: 40, y: 0, precise: true, momentum: true, phase: .unphased,
                                    horizontal: .scrub, vertical: .volume) == nil)
        precondition(gesture.finish(commit: false) == nil)
        precondition(gesture.update(x: -10, y: 0, precise: true, momentum: false, phase: .unphased,
                                    horizontal: .scrub, vertical: .volume) == .seek(-4.5))
        precondition(gesture.update(x: 10, y: 0, precise: true, momentum: false, phase: .unphased,
                                    horizontal: .scrub, vertical: .volume, invertedFromDevice: true) == .seek(-4.5))
        precondition(gesture.update(x: -10, y: 0, precise: true, momentum: false, phase: .unphased,
                                    horizontal: .scrub, vertical: .volume, invertedFromDevice: true) == .seek(4.5))

        precondition(gesture.update(x: 0, y: 20, precise: true, momentum: false, phase: .began,
                                    horizontal: .scrub, vertical: .volume) == .volume(7))
        precondition(gesture.update(x: 0, y: -20, precise: true, momentum: false, phase: .began,
                                    horizontal: .scrub, vertical: .volume, invertedFromDevice: true) == .volume(7))
        precondition(gesture.update(x: 0, y: 20, precise: true, momentum: false, phase: .changed,
                                    horizontal: .scrub, vertical: .volume, invertedFromDevice: true) == .volume(-7))
        precondition(gesture.update(x: 0, y: -20, precise: true, momentum: false, phase: .changed,
                                    horizontal: .scrub, vertical: .volume) == .volume(-7))
        precondition(gesture.update(x: 0, y: 2, precise: false, momentum: false, phase: .unphased,
                                    horizontal: .disabled, vertical: .disabled) == .volume(7))
        _ = gesture.finish(commit: false)
        precondition(gesture.update(x: 20, y: 1, precise: true, momentum: false, phase: .began,
                                    horizontal: .disabled, vertical: .volume) == nil)

        precondition(gesture.update(x: -10, y: 0, precise: true, momentum: false, phase: .began,
                                    horizontal: .seek, vertical: .volume) == .consume)
        precondition(gesture.update(x: -10, y: 0, precise: true, momentum: false, phase: .changed,
                                    horizontal: .seek, vertical: .volume) == .seek(-10))
        precondition(gesture.update(x: -40, y: 0, precise: true, momentum: false, phase: .changed,
                                    horizontal: .seek, vertical: .volume) == .consume)
        _ = gesture.finish(commit: true)
        precondition(gesture.update(x: 0, y: -25, precise: true, momentum: false, phase: .began,
                                    horizontal: .scrub, vertical: .seek) == .seek(-10))

        _ = gesture.finish(commit: false)
        _ = gesture.update(x: 10, y: 0, precise: true, momentum: false, phase: .began,
                           horizontal: .scrub, vertical: .volume)
        precondition(gesture.update(x: 0, y: 0, precise: true, momentum: false, phase: .cancelled,
                                    horizontal: .scrub, vertical: .volume) == .finishScrub(commit: false))
        precondition(LibraryBackSwipe.right.directedDistance(80) == 80)
        precondition(LibraryBackSwipe.left.directedDistance(-80) == 80)
        precondition(LibraryBackSwipe.disabled.directedDistance(80) == 0)
        print("Playback gesture checks passed")
    }
}
