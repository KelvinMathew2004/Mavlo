import AppKit
import ColorSync

enum CinemaDisplayIdentity {
    /// CoreGraphics assigns display UUIDs independent of the current resolution or refresh rate.
    static func key(for displayID: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    static func preset(for displayID: CGDirectDisplayID, defaults: UserDefaults = .standard) -> CinemaPreset? {
        CinemaPresetStore.load(from: defaults).preset(for: key(for: displayID))
    }
}
