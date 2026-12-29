import Foundation

struct CinemaPreset: Codable, Equatable {
    var mode: TheaterPictureMode
    var matchFrameRate = true
    var motionSmoothing = false
    var blackoutOtherScreens = true
    var nativeHDR = true
    var upscale = false
    var displayName: String?

    static func recommended(_ mode: TheaterPictureMode) -> Self {
        CinemaPreset(mode: mode, blackoutOtherScreens: mode != .laptop, nativeHDR: !mode.forcesSDR)
    }

    static func global(from prefs: UserDefaults) -> Self {
        // The global room control is independent of the setting that forces SDR.
        return CinemaPreset(mode: .automatic,
                            matchFrameRate: prefs.object(forKey: "matchRefreshRate") as? Bool ?? true,
                            motionSmoothing: prefs.bool(forKey: "motionSmoothing"),
                            blackoutOtherScreens: prefs.object(forKey: "blackoutOtherScreens") as? Bool ?? true,
                            nativeHDR: prefs.object(forKey: "enableNativeAppleHDR") as? Bool ?? true,
                            upscale: prefs.bool(forKey: "enableCinemaUpscaling"))
    }

    func allowsEDR(potential: Double, current: Double) -> Bool {
        !mode.forcesSDR && (potential >= 1.4 || current >= 1.4)
    }

    func usesProjectorToneMapping(detectedProjector: Bool) -> Bool {
        mode.forcesSDR || detectedProjector
    }

    func smoothingEnabled(bitstream: Bool) -> Bool {
        motionSmoothing && !bitstream
    }
}

struct CinemaPresetStore: Codable, Equatable {
    static let storageKey = "cinemaPresetsByDisplay"
    private(set) var presets: [String: CinemaPreset] = [:]

    init(data: Data? = nil) {
        if let data, let saved = try? JSONDecoder().decode(Self.self, from: data) {
            self = saved
        }
    }

    func preset(for key: String?) -> CinemaPreset? {
        key.flatMap { presets[$0] }
    }

    mutating func save(_ preset: CinemaPreset, for key: String) {
        guard !key.isEmpty else { return }
        presets[key] = preset
    }

    mutating func remove(for key: String) { presets.removeValue(forKey: key) }

    var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    static func load(from prefs: UserDefaults) -> Self { Self(data: prefs.data(forKey: storageKey)) }
}
