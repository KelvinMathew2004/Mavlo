import Foundation

@main
struct PiPSubtitleSizingTests {
    static func main() {
        let screen = CGSize(width: 1440, height: 900)
        for aspect in [4.0/3.0, 16.0/9.0, 2.39] {
            let referenceHeight = min(screen.height, screen.width / aspect)
            let scale = PiPSubtitleSizing.scale(baseSize: 28, screenSize: screen, aspect: aspect)
            let quarter = PiPSubtitleSizing.pointSize(baseSize: 28, scale: scale, videoHeight: referenceHeight / 4)
            let half = PiPSubtitleSizing.pointSize(baseSize: 28, scale: scale, videoHeight: referenceHeight / 2)
            precondition(quarter == CGFloat(SubtitlePresets.minimumSize))
            precondition(half == CGFloat(SubtitlePresets.minimumSize))
            let threeQuarter = PiPSubtitleSizing.pointSize(baseSize: 28, scale: scale, videoHeight: referenceHeight * 0.75)
            precondition(abs(threeQuarter - 21) < 0.001)
            precondition(PiPSubtitleSizing.pointSize(baseSize: 28, scale: scale, videoHeight: referenceHeight * 2) == 28)
        }
        print("PiP subtitles scale proportionally with a readable minimum and are capped at fullscreen size")
    }
}
