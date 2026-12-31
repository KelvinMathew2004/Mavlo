import Foundation

/// Each Mac owns one file. Independent revisions preserve edits to unrelated controls.
enum CloudPreferences {
    typealias Value = LibraryBackup.Value
    typealias Snapshot = [String: Value]
    typealias Journal = [String: Revision]
    static let journalKey = "preferenceSyncRevisions.v1"
    static let keys: Set<String> = [
        "mavloAccentChoice", "winterSnowEnabled", "rateOpenLetterboxd", "rateOpenIMDb",
        "playbackHUDMode", "playbackHUDLayout", "playbackShortcutOverrides", "keepPlaybackControlsVisible",
        "trackpadHorizontalAction", "trackpadVerticalAction", "trackpadPinchAction",
        "playbackDoubleClickAction", "libraryBackSwipe", "enableSkipSegments", "autoSkipIntro",
        "autoplayNextEpisode", "autoSkipCredits", "autoSkipMovieCredits", "autoPiPOnBackground",
        "keepBlackBars", "disableAmbient", "ambientBrightness", "ambientSpread",
        "audioLanguage", "language", "size", "subPlacementMode", "subPosPercentPicture",
        "subPosPercentScreen", "subBackdrop", "subAlwaysBottom", "cleanSDHSubs", "subFontDesign", "subColorPreset",
        "hideSubs", "smartForcedSubs", "autoFetchMissingSubs", "autoTranslateMissingSubs",
        "disableAutoSyncSubs", "remoteStreamQuality"
    ]

    struct Revision: Codable, Equatable {
        let value: Value? // nil resets the setting to the app default
        let time: TimeInterval
        let device: String
    }

    static func snapshot(_ store: UserDefaults) -> Snapshot {
        var result = Snapshot()
        for key in keys {
            if let raw = store.object(forKey: key), let value = Value(stored: raw),
               LibraryBackup.accepts(value, for: key) { result[key] = value }
        }
        return result
    }

    static func merge(_ incoming: Journal, into result: inout Journal) {
        for (key, revision) in incoming where keys.contains(key) {
            guard UUID(uuidString: revision.device) != nil, revision.time >= 0,
                  revision.time <= Date().timeIntervalSince1970 + 300,
                  revision.value.map({ LibraryBackup.accepts($0, for: key) }) ?? true else { continue }
            if let old = result[key], (old.time, old.device) >= (revision.time, revision.device) { continue }
            result[key] = revision
        }
    }

    static func exchange(_ snapshot: Snapshot, prior: Data?, device: String, directory: URL,
                         now: TimeInterval = Date().timeIntervalSince1970) throws -> Journal {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let decoder = JSONDecoder()
        var result = Journal()
        if let prior, let local = try? decoder.decode(Journal.self, from: prior) { merge(local, into: &result) }
        // Record edits against the last applied values before reading remote changes.
        let baseline = result
        for key in keys where snapshot[key] != baseline[key]?.value && prior != nil {
            result[key] = Revision(value: snapshot[key], time: now, device: device)
        }
        let own = directory.appendingPathComponent(device + ".json")
        var published = Journal()
        for file in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where file.pathExtension == "json" && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
            var error: NSError?
            NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &error) { url in
                guard let bytes = try? Data(contentsOf: url), bytes.count <= 128 * 1024,
                      let entries = try? decoder.decode(Journal.self, from: bytes) else { return }
                if file.lastPathComponent == own.lastPathComponent { published = entries }
                merge(entries, into: &result)
            }
            if let error { throw error }
        }
        // A new installation seeds only keys for which iCloud has no value.
        for (key, value) in snapshot where result[key] == nil {
            result[key] = Revision(value: value, time: now, device: device)
        }
        var mine = Journal()
        merge(published, into: &mine)
        merge(result.filter { $0.value.device == device }, into: &mine)
        if mine != published {
            let data = try JSONEncoder().encode(mine)
            var error: NSError?
            var failure: Error?
            NSFileCoordinator().coordinate(writingItemAt: own, options: .forReplacing, error: &error) { url in
                do { try data.write(to: url, options: .atomic) } catch { failure = error }
            }
            if let error { throw error }
            if let failure { throw failure }
        }
        return result
    }
}
