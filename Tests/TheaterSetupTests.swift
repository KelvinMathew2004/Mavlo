import Foundation

@main struct TheaterSetupTests {
    static func main() {
        let suite = "MavloTheaterTest." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        precondition(TheaterPictureMode.recommended(displayClass: "Projector") == .projectorDark)
        precondition(TheaterPictureMode.recommended(displayClass: "OLED TV") == .hdrTelevision)
        precondition(TheaterPictureMode.recommended(displayClass: "XDR") == .laptop)
        prefs.set("bitstream", forKey: "audioMode")
        TheaterPictureMode.projectorBright.applyDefaults(to: prefs)
        precondition(prefs.string(forKey: "hdrBrightness") == "bright")
        precondition(prefs.bool(forKey: "matchRefreshRate"))
        precondition(!prefs.bool(forKey: "motionSmoothing"))
        precondition(prefs.string(forKey: "audioMode") == "bitstream")
        let stereo = TheaterAudioCapabilities(isHDMI: true, acceptsBitstream: false, ddPlusAtmos: false, trueHDAtmos: false, pcmChannels: 2)
        precondition(stereo.reportedFormats == ["2-channel PCM"])
        let receiver = TheaterAudioCapabilities(isHDMI: true, acceptsBitstream: true, ddPlusAtmos: true, trueHDAtmos: true, pcmChannels: 8)
        precondition(receiver.reportedFormats.count == 3)
        precondition(receiver.guidance.contains("receiver"))
        print("Theater setup checks passed")
    }
}
