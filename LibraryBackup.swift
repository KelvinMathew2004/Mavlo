import CoreFoundation
import Foundation

struct LibraryBackup: Codable {
    static let currentVersion = 1
    static let maximumBytes = 32 * 1024 * 1024

    struct Source: Codable, Equatable {
        let id: UUID
        let kind: String
        let name: String
        let endpoint: String
        var cloudAccount: String? = nil
    }

    struct Profile: Codable {
        let id: String
        let name: String
        let avatarPreset: String?
        let maturity: String
    }

    enum Value: Codable, Equatable {
        case flag(Bool)
        case number(Double)
        case text(String)
        case bytes(Data)

        init?(stored: Any) {
            if let value = stored as? NSNumber {
                if CFGetTypeID(value) == CFBooleanGetTypeID() { self = .flag(value.boolValue) }
                else { self = .number(value.doubleValue) }
            } else if let value = stored as? String {
                self = .text(value)
            } else if let value = stored as? Data {
                self = .bytes(value)
            } else {
                return nil
            }
        }

        var stored: Any {
            switch self {
            case .flag(let value): return value
            case .number(let value): return value
            case .text(let value): return value
            case .bytes(let value): return value
            }
        }
    }

    let version: Int
    let createdAt: Date
    let folders: [String]
    let privateFolders: [String]
    let sources: [Source]
    let profiles: [Profile]
    let values: [String: Value]

    enum Invalid: LocalizedError {
        case format, tooLarge
        var errorDescription: String? {
            switch self {
            case .format: return "This backup format is unsupported or the backup is damaged."
            case .tooLarge: return "This backup exceeds the supported file size."
            }
        }
    }

    private static let flags: Set<String> = [
        "matchRefreshRate", "motionSmoothing", "enableNativeAppleHDR", "enableGpuNext",
        "enableCinemaUpscaling", "enableIVTC", "blackoutOtherScreens", "enableSkipSegments",
        "autoSkipIntro", "autoplayNextEpisode", "autoSkipCredits", "autoSkipMovieCredits", "autoPiPOnBackground",
        "autoFetchMissingSubs", "autoTranslateMissingSubs", "keepBlackBars", "disableAmbient", "disableAutoSyncSubs",
        "enableSpatialAudio", "enableDACIntegerMode", "enableLoudnessNorm", "subBackdrop", "subAlwaysBottom",
        "cleanSDHSubs", "hideSubs", "smartForcedSubs", "keepPlaybackControlsVisible",
        "winterSnowEnabled", "rateOpenLetterboxd", "rateOpenIMDb"
    ]
    private static let texts: Set<String> = [
        "hdrBrightness", "audioMode", "headphoneSpatialMode", "remoteStreamQuality",
        "audioLanguage", "language", "subPlacementMode", "subFontDesign", "subColorPreset",
        "trackpadHorizontalAction", "trackpadVerticalAction", "trackpadPinchAction",
        "playbackDoubleClickAction", "libraryBackSwipe", "mavloAccentChoice", "playbackHUDMode"
    ]
    private static let numbers: [String: ClosedRange<Double>] = [
        "size": 8...150, "ambientBrightness": 0...2, "ambientSpread": 0...2,
        "subPosPercentPicture": 0...100, "subPosPercentScreen": 0...100, "lpcmLfeBoost": -24...24, "dialogueBoost": 0...6
    ]
    private static let watchPattern = #"^(?:prof\.([0-9a-f]{8})\.)?(resume|watched|lastWatched|rating)\.([0-9a-f]{64}|tmdb\.mv\.\d+|tmdb\.tv\.\d+\.S\d+E\d+)$"#

    private static let watchRegex = try! NSRegularExpression(pattern: watchPattern)

    static func watchEntry(_ key: String) -> (profile: String, field: String, identity: String)? {
        guard let match = watchRegex.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)),
              let field = Range(match.range(at: 2), in: key),
              let identity = Range(match.range(at: 3), in: key) else { return nil }
        let profile = Range(match.range(at: 1), in: key).map { String(key[$0]) } ?? "default"
        return (profile, String(key[field]), String(key[identity]))
    }

    static func accepts(_ value: Value, for key: String) -> Bool {
        if let watch = watchEntry(key) {
            switch (watch.field, value) {
            case ("watched", .flag): return true
            case ("resume", .number(let n)): return (0...100).contains(n)
            case ("rating", .number(let n)): return (0...10).contains(n) && n.rounded() == n
            case ("lastWatched", .number(let n)): return (0...10_000_000_000).contains(n)
            default: return false
            }
        }
        switch value {
        case .flag:
            return flags.contains(key) || key.range(of: #"^movieEditionIndependent\.[0-9a-f]{64}$"#, options: .regularExpression) != nil
        case .text(let value):
            if key.range(of: #"^movieEditionName\.[0-9a-f]{64}$"#, options: .regularExpression) != nil {
                return !value.isEmpty && value == MovieEditionPreferences.cleanedName(value)
            }
            return texts.contains(key) && value.count <= 120
        case .bytes(let value):
            if key == "playbackShortcutOverrides" { return value.count <= 16 * 1024 }
            if key == "playbackHUDLayout" { return value.count <= 4096 }
            if key.range(of: #"^playbackPlaylists\.(default|[0-9a-f]{8})$"#, options: .regularExpression) != nil {
                return value.count <= 2 * 1024 * 1024
            }
            if key.range(of: #"^subtitlePresets\.(default|[0-9a-f]{8})$"#, options: .regularExpression) != nil {
                return SubtitlePresets.decode(value) != nil
            }
            return key.range(of: #"^library(Collections|SmartFilters|HomeLayout)\.(default|[0-9a-f]{8})$"#, options: .regularExpression) != nil
                && value.count <= maximumBytes
        case .number(let value):
            if key.range(of: #"^movieEditionPreferred\.(default|[0-9a-f]{8})\.[0-9a-f]{64}$"#, options: .regularExpression) != nil {
                return (0...10_000_000_000).contains(value)
            }
            if key.range(of: #"^tmdbMatch\.[0-9a-f]{64}$"#, options: .regularExpression) != nil {
                return (1...Double(Int32.max)).contains(value) && value.rounded() == value
            }
            return numbers[key]?.contains(value) ?? false
        }
    }

    static func cleanEndpoint(_ input: String, kind: String) -> String? {
        guard !["Google Drive", "Dropbox", "OneDrive"].contains(kind) else { return nil }
        let hasScheme = input.contains("://")
        guard let url = URLComponents(string: hasScheme ? input : "http://" + input),
              let host = url.host, !host.isEmpty else { return nil }
        let supported = kind == "SMB Share" ? ["smb"] : ["http", "https"]
        guard supported.contains(url.scheme?.lowercased() ?? "") else { return nil }
        // Signed playlist links and URL credentials must be re-entered separately.
        guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        return url.url?.absoluteString
    }

    static func isLocalPath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("\0") && path != "/"
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw Invalid.tooLarge }
        guard let backup = try? JSONDecoder().decode(Self.self, from: data),
              backup.version == currentVersion else { throw Invalid.format }
        return backup
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw Invalid.tooLarge }
        return data
    }

    func valuesToRestore(existing: [String: Any], profileIDs: Set<String>) -> [String: Value] {
        values.filter { key, value in
            guard Self.accepts(value, for: key) else { return false }
            if key.hasPrefix("libraryCollections.") || key.hasPrefix("librarySmartFilters.") || key.hasPrefix("libraryHomeLayout.") || key.hasPrefix("subtitlePresets.") || key.hasPrefix("playbackPlaylists.") {
                let profileID = key.split(separator: ".").last.map(String.init) ?? ""
                return profileIDs.contains(profileID) && existing[key] == nil
            }
            if key.hasPrefix("movieEditionPreferred.") {
                let parts = key.split(separator: ".")
                guard parts.count == 3, profileIDs.contains(String(parts[1])) else { return false }
                return existing[key] == nil
            }
            if key.hasPrefix("movieEditionName.") || key.hasPrefix("movieEditionIndependent.") {
                return existing[key] == nil
            }
            guard let watch = Self.watchEntry(key) else {
                return !key.hasPrefix("tmdbMatch.") || existing[key] == nil
            }
            guard profileIDs.contains(watch.profile) else { return false }
            let prefix = watch.profile == "default" ? "" : "prof.\(watch.profile)."
            let dateKey = prefix + "lastWatched." + watch.identity
            let currentTime = (existing[dateKey] as? NSNumber)?.doubleValue ?? 0
            if case .number(let backupTime) = values[dateKey], Self.accepts(.number(backupTime), for: dateKey) {
                return backupTime > currentTime || (backupTime == currentTime && existing[key] == nil)
            }
            return existing[key] == nil && (watch.field == "rating" || currentTime == 0)
        }
    }
}

extension LibraryBackup {
    // Only global controls. Exclude accounts, profile data, media paths and history.
    private static let preferenceKeys = flags.union(texts).union(numbers.keys)
        .union(["playbackHUDLayout", "playbackShortcutOverrides"])
    private static var preferenceFile: URL {
        URL.applicationSupportDirectory.appending(path: "Mavlo/Preferences.json")
    }

    static func savePreferences(store: UserDefaults = .standard, file: URL? = nil) {
        let url = file ?? preferenceFile
        var values = [String: Value]()
        for key in preferenceKeys {
            if let raw = store.object(forKey: key), let value = Value(stored: raw), accepts(value, for: key) {
                values[key] = value
            }
        }
        guard !values.isEmpty, let data = try? JSONEncoder().encode(values) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    static func recoverPreferences(store: UserDefaults = .standard, file: URL? = nil) {
        guard !preferenceKeys.contains(where: { store.object(forKey: $0) != nil }),
              let data = try? Data(contentsOf: file ?? preferenceFile),
              let values = try? JSONDecoder().decode([String: Value].self, from: data) else { return }
        for (key, value) in values where preferenceKeys.contains(key) && accepts(value, for: key) {
            store.set(value.stored, forKey: key)
        }
    }
}
