import Foundation

@main struct CinemaPresetsTests {
    static func main() throws {
        let suite = "MavloDisplayTests." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(true, forKey: "motionSmoothing")
        let projector = CinemaPreset.recommended(.projectorDark)
        let bright = CinemaPreset.recommended(.projectorBright)
        let laptop = CinemaPreset.recommended(.laptop)
        let oled = CinemaPreset.recommended(.hdrTelevision)
        precondition(!projector.allowsEDR(potential: 8, current: 4))
        precondition(!bright.allowsEDR(potential: 8, current: 4))
        precondition(projector.usesProjectorToneMapping(detectedProjector: false))
        precondition(laptop.allowsEDR(potential: 2.5, current: 1))
        precondition(oled.allowsEDR(potential: 1, current: 1.8))
        precondition(!oled.allowsEDR(potential: 1, current: 1))
        precondition(CinemaPreset.global(from: prefs).smoothingEnabled(bitstream: false))
        precondition(!CinemaPreset.global(from: prefs).smoothingEnabled(bitstream: true))
        var store = CinemaPresetStore()
        store.save(projector, for: "projector-uuid")
        store.save(laptop, for: "laptop-uuid")
        prefs.set(store.data, forKey: CinemaPresetStore.storageKey)
        var restored = CinemaPresetStore.load(from: prefs)
        precondition(restored.preset(for: "projector-uuid") == projector)
        precondition(restored.preset(for: "laptop-uuid") == laptop)
        precondition(restored.preset(for: "other") == nil)
        precondition(restored.preset(for: nil) == nil)
        restored.save(bright, for: "projector-uuid")
        precondition(restored.preset(for: "laptop-uuid") == laptop)
        restored.remove(for: "projector-uuid")
        precondition(restored.preset(for: "projector-uuid") == nil)
        precondition(CinemaPresetStore(data: Data("invalid".utf8)).presets.isEmpty)
        precondition(prefs.bool(forKey: "motionSmoothing"))
        let legacy = Data(#"{"presets":{"display":{"matchFrameRate":true,"motionSmoothing":false,"nativeHDR":false,"mode":"projectorBright","blackoutOtherScreens":true,"upscale":false}}}"#.utf8)
        var oldStore = CinemaPresetStore(data: legacy)
        precondition(oldStore.preset(for: "display") == bright)
        var named = bright
        named.displayName = "EPSON PJ"
        oldStore.save(named, for: "display")
        precondition(CinemaPresetStore(data: oldStore.data).preset(for: "display") == named)
        print("Cinema preset checks passed")
    }
}
