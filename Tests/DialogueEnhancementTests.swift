import Foundation

@main
struct DialogueEnhancementTests {
    static func main() {
        precondition(DialogueEnhancement.amount(.nan) == 4.5)
        precondition(DialogueEnhancement.amount(100) == 6)
        precondition(DialogueEnhancement.filters(layout: "stereo", channels: 2, strength: 0).isEmpty)
        let side = DialogueEnhancement.filters(layout: "5.1(side)", channels: 6, strength: 6)
        precondition(side == ["pan=5.1(side)|FL=0.5012*FL|FR=0.5012*FR|FC=FC|LFE=0.5012*LFE|SL=0.5012*SL|SR=0.5012*SR"])
        let fallback = DialogueEnhancement.filters(layout: "unknown", channels: 6, strength: 4.5)
        precondition(fallback.first?.contains("equalizer=") == true)
        print("Dialogue enhancement tests passed")
        if CommandLine.arguments.count > 1 {
            let layout = CommandLine.arguments[1]
            let channels = Int(CommandLine.arguments[2])!
            print(DialogueEnhancement.filters(layout: layout, channels: channels, strength: 6).joined(separator: ","))
        }
    }
}
