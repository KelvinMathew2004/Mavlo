import CoreSpotlight
import SwiftUI
import UniformTypeIdentifiers

/// Indexes Mavlo's library in macOS Spotlight (⌘Space) and removes entries when titles are deleted.
private enum SpotlightIndexer {
    static func index(films: [Film], info: [String: Match]) {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        var items = [CSSearchableItem]()
        var seenShows = Set<String>()

        for film in films {
            let match = info[film.id]
            let isShow = film.episode != nil
            if isShow {
                let showKey = film.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard seenShows.insert(showKey).inserted else { continue }
            }
            let attrs = CSSearchableItemAttributeSet(contentType: .movie)
            attrs.title = match?.title ?? match?.name ?? film.title
            attrs.contentDescription = match?.overview
            if let genres = match?.genreNames, !genres.isEmpty {
                attrs.keywords = genres + [film.year].filter { !$0.isEmpty }
            }
            if let thumb = try? Data(contentsOf: film.frame) {
                attrs.thumbnailData = thumb
            }
            let item = CSSearchableItem(uniqueIdentifier: film.id, domainIdentifier: "com.mavlo.library", attributeSet: attrs)
            items.append(item)
        }
        CSSearchableIndex.default().indexSearchableItems(items)
    }

    static func remove(ids: [String]) {
        guard !ids.isEmpty, CSSearchableIndex.isIndexingAvailable() else { return }
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: ids)
    }
}

/// Automatically inspects connected displays (including mirrored HDMI projectors/TVs) and
/// CoreAudio/Audio MIDI devices so playback adapts to the active hardware without manual steps.
enum DisplayClass: String, Sendable {
    case projector = "Projector"
    case oledTV = "OLED TV"
    case hdrTV = "HDR TV"
    case xdrBuiltIn = "XDR"
    case sdrExternal = "External"
    case builtInSDR = "Built-In"

    @MainActor
    static func detect(displayID: CGDirectDisplayID,
                       screen: NSScreen?,
                       pixelWidth: Int,
                       pixelHeight: Int,
                       potentialEDR: Double) -> DisplayClass {
        let isExternal = CGDisplayIsBuiltin(displayID) == 0
        if !isExternal {
            return potentialEDR >= 1.5 ? .xdrBuiltIn : .builtInSDR
        }
        let name = (screen?.localizedName ?? "").lowercased()
        let projectorTokens = [
            "epson", "epson pj", "seiko", "710ui", "eb-", "eh-", "ls12000", "ls11000", "benq", "optoma", "jvc",
            "xgimi", "valerion", "formovie", "awol", "hisense laser", "hisense px", "projector", "vpl-",
            "sony vpl", "panasonic pt", "christie", "barco", "leica cine",
            "viewsonic", "anker", "nebula", "jmgo", "dangbei", "wuxga"
        ]
        if projectorTokens.contains(where: { name.contains($0) }) {
            return .projector
        }
        // Standard PNP/EDID vendor IDs for dedicated projector manufacturers (Epson 0x1613, Optoma 0x3e14, JVC 0x2ac3)
        // survive HDMI soundbar/AVR passthrough even when the display name string is generic.
        let vendorID = CGDisplayVendorNumber(displayID)
        if potentialEDR < 1.4 && (vendorID == 0x1613 || vendorID == 0x3e14 || vendorID == 0x2ac3) {
            return .projector
        }
        // Physical diagonal size in mm from EDID (> 1400mm on SDR external strongly indicates a projection screen),
        // and 1920x1200 (WUXGA) in the full EDID mode list (even when running at 1920x1080p through an HDMI soundbar)
        // reliably identifies UST/16:10 projectors.
        let mm = CGDisplayScreenSize(displayID)
        let diagMM = hypot(mm.width, mm.height)
        let hasWUXGAMode: Bool = {
            guard potentialEDR < 1.4 else { return false }
            let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
            guard let modes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] else { return false }
            return modes.contains { $0.pixelWidth == 1920 && $0.pixelHeight == 1200 }
        }()
        if potentialEDR < 1.4 && (diagMM >= 1400 || (pixelWidth == 1920 && pixelHeight == 1200) || hasWUXGAMode) {
            return .projector
        }
        let oledTokens = ["oled", "qd-oled", "lg tv", "bravia xr", "s90c", "s90d", "s95c", "s95d", "a95k", "a95l", "a80", "aw3225", "pg32ucdm", "fo32u2"]
        if oledTokens.contains(where: { name.contains($0) }) {
            return .oledTV
        }
        if potentialEDR >= 1.4 {
            return .hdrTV
        }
        return .sdrExternal
    }
}

enum AutomaticDeviceEnvironment {
    struct DisplaySnapshot: Sendable {
        let displayID: CGDirectDisplayID
        let displayName: String
        let displayClass: DisplayClass
        let isExternal: Bool
        let isMirroredToExternal: Bool
        let pixelWidth: Int
        let pixelHeight: Int
        let refreshRate: Double
        let supportsP3: Bool
        let currentEDR: Double
        let potentialEDR: Double
    }

    @MainActor
    static func currentDisplay(for windowScreen: NSScreen?) -> DisplaySnapshot {
        let fallback = windowScreen ?? NSScreen.main
        let primaryID: CGDirectDisplayID = {
            if let num = fallback?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                return CGDirectDisplayID(num.uint32Value)
            }
            return CGMainDisplayID()
        }()

        var targetID = primaryID
        var mirroredToExternal = false

        if CGDisplayIsInMirrorSet(primaryID) != 0 {
            var online = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            if CGGetOnlineDisplayList(16, &online, &count) == .success {
                for i in 0..<Int(count) {
                    let cand = online[i]
                    if CGDisplayIsInMirrorSet(cand) != 0 && CGDisplayIsBuiltin(cand) == 0 {
                        targetID = cand
                        mirroredToExternal = true
                        break
                    }
                }
            }
        }

        let matchedScreen = NSScreen.screens.first { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDirectDisplayID(num.uint32Value) == targetID
        } ?? fallback

        let activeMode = CGDisplayCopyDisplayMode(targetID)
        let pixelWidth = activeMode?.pixelWidth ?? Int(CGDisplayPixelsWide(targetID))
        let pixelHeight = activeMode?.pixelHeight ?? Int(CGDisplayPixelsHigh(targetID))
        let refreshRate = activeMode?.refreshRate ?? 60.0
        let supportsP3 = matchedScreen?.colorSpace?.cgColorSpace?.isWideGamutRGB ?? false
        let currentEDR = Double(matchedScreen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
        let potentialEDR = Double(matchedScreen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0)
        let dClass = DisplayClass.detect(
            displayID: targetID,
            screen: matchedScreen,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            potentialEDR: potentialEDR
        )

        return DisplaySnapshot(
            displayID: targetID,
            displayName: matchedScreen?.localizedName ?? dClass.rawValue,
            displayClass: dClass,
            isExternal: CGDisplayIsBuiltin(targetID) == 0,
            isMirroredToExternal: mirroredToExternal,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            refreshRate: refreshRate,
            supportsP3: supportsP3,
            currentEDR: currentEDR,
            potentialEDR: potentialEDR
        )
    }

    @MainActor
    static func summary(for windowScreen: NSScreen?) -> String {
        let disp = currentDisplay(for: windowScreen)
        let route = CoreAudioProbe.resolveRoute(
            mode: defaults.string(forKey: "audioMode") ?? "auto",
            preferredDeviceName: defaults.string(forKey: "preferredAudioDevice") ?? "auto"
        )
        let dispLabel = disp.isExternal
            ? "Video: \(disp.displayName) (\(disp.displayClass.rawValue) \(disp.pixelWidth)×\(disp.pixelHeight)\(disp.isMirroredToExternal ? " Mirrored" : ""))"
            : "Video: \(disp.displayClass.rawValue) \(disp.pixelWidth)×\(disp.pixelHeight)"
        let audioLabel = route.device.map { dev in
            route.bitstream ? "Audio: \(dev.name) · \(dev.bitstreamSummary)" : "Audio: \(dev.name) · \(dev.midiSummary)"
        } ?? "Audio: Automatic"
        return "\(dispLabel)  ·  \(audioLabel)"
    }
}

@MainActor
final class Library: ObservableObject {
    let directMovieSharePlay = DirectMovieSharePlay()

    @Published var films = [Film]() { didSet { cachedMovieVersionGroups = nil } }
    @Published var initialScanDone = false
    @Published var selected: Film?
    @Published var info = [String: Match]() { didSet { cachedMovieVersionGroups = nil } }
    @Published var progress = [String: Double]()
    @Published private var seriesRewatches = SeriesRewatch.load(
        profileID: defaults.string(forKey: "activeProfileID") ?? "default", from: defaults
    )
    @Published var playback: Playback? {
        didSet { if playback != nil { selectedCropPreloader?.cancel() } }
    }
    @Published var completionRating: Film?
    var playing: Bool { playback != nil }
    @Published private(set) var preparingAudioSyncTest = false
    @Published var message = ""
    @Published var rating = 0
    @Published var hardwareSummary = ""
    @Published var cloudSyncStatus = ""
    @Published private(set) var cloudConflicts: [CloudContinuityConflict] = []
    private var cloudRecords = (defaults.data(forKey: "cloudContinuityRecords").flatMap {
        try? JSONDecoder().decode([String: CloudFilmRecord].self, from: $0)
    }) ?? [:]
    @Published var profiles: [ViewerProfile] = ViewerProfile.loadAll()
    @Published var activeProfileID: String = defaults.string(forKey: "activeProfileID") ?? "default"
    @Published private(set) var collections = LibraryCollections.load(
        profileID: defaults.string(forKey: "activeProfileID") ?? "default", from: defaults
    )

    func editCollections(_ edit: (inout LibraryCollections) throws -> Void) rethrows {
        var updated = collections
        try edit(&updated)
        updated.save(profileID: activeProfileID, to: defaults)
        collections = updated
    }

    func toggleNamedCollection(_ name: String, films: [Film]) {
        do {
            let members = collectionKeys(for: films)
            try editCollections { try $0.toggleMembership(members, inNamed: name) }
        } catch { NSApp.presentError(error) }
    }

    func collectionKeys(for films: [Film]) -> Set<String> {
        Set(films.lazy.filter { self.isAllowedForActiveProfile($0) &&
            (self.privateFoldersUnlocked || !self.isPrivate($0)) }.map(\.collectionKey))
    }

    @Published private(set) var smartFilters = SmartLibraryFilters.load(
        profileID: defaults.string(forKey: "activeProfileID") ?? "default", from: defaults
    )

    func editSmartFilters(_ edit: (inout SmartLibraryFilters) throws -> Void) rethrows {
        var updated = smartFilters
        try edit(&updated)
        updated.save(profileID: activeProfileID, to: defaults)
        smartFilters = updated
    }

    func personalRating(for film: Film) -> Int {
        defaults.integer(forKey: pKey("rating.", film.key))
    }

    @Published private(set) var homeLayout = HomeLayout.load(
        profileID: defaults.string(forKey: "activeProfileID") ?? "default", from: defaults
    )

    func editHomeLayout(_ edit: (inout HomeLayout) -> Void) {
        var updated = homeLayout
        edit(&updated)
        updated.save(profileID: activeProfileID, to: defaults)
        homeLayout = updated
    }

    @Published private(set) var upNextQueue = [Film]() {
        didSet {
            guard let playback else { return }
            let next = nextPlaybackItem(after: playback.film)
            if playback.nextEpisode?.id != next?.id { playback.nextEpisode = next }
        }
    }
    @Published var queueRepeat: QueueRepeat = .off
    @Published private(set) var savedPlaylists = PlaybackPlaylists.load(
        defaults.string(forKey: "activeProfileID") ?? "default", from: defaults
    )
    private var playedQueue = [Film]()
    @Published var privateFolders: Set<String> = Set(defaults.stringArray(forKey: "privateFolders") ?? [])
    @Published var privateFoldersUnlocked = false
    @Published var traktWatchlistTMDB = Set<Trakt.WatchlistID>()
    @Published var unmatchedIDs = Set<String>()

    private func isPrivate(_ film: Film) -> Bool {
        film.isProtected(from: privateFolders)
    }

    func togglePrivateFolder(_ path: String) {
        if privateFolders.contains(path) {
            let profile = activeProfileID
            Task {
                guard await PrivateFolderAuth.authenticate(reason: "Remove private folder protection in Mavlo"),
                      activeProfileID == profile, privateFolders.remove(path) != nil else { return }
                defaults.set(Array(privateFolders).sorted(), forKey: "privateFolders")
                scan()
            }
        } else {
            privateFolders.insert(path)
            defaults.set(Array(privateFolders).sorted(), forKey: "privateFolders")
            LibrarySetup.save()
            panicLockPrivateFolders()
        }
    }

    func togglePrivateFoldersLock() {
        if privateFoldersUnlocked {
            lockPrivateFolders()
            return
        }
        let profile = activeProfileID
        Task {
            if await PrivateFolderAuth.authenticate(reason: "Unlock private folders in Mavlo"),
               activeProfileID == profile {
                privateFoldersUnlocked = true
                scan()
            }
        }
    }

    func lockPrivateFolders() {
        guard privateFoldersUnlocked else { return }
        panicLockPrivateFolders()
    }

    func panicLockPrivateFolders() {
        guard !privateFolders.isEmpty else { return }
        privateFoldersUnlocked = false
        if let active = playback, isPrivate(active.film) { active.close() }
        SpotlightIndexer.remove(ids: films.filter(isPrivate).map(\.id))
        films.removeAll(where: isPrivate)
        upNextQueue.removeAll(where: isPrivate)
        playedQueue.removeAll(where: isPrivate)
        if let selected, isPrivate(selected) { select(nil) }
        scan()
    }

    var activeProfile: ViewerProfile {
        profiles.first(where: { $0.id == activeProfileID }) ?? .primary
    }

    var isGuestProfile: Bool { activeProfile.isGuest }

    private func pKey(_ base: String, _ filmKey: String) -> String {
        activeProfileID == "default" ? (base + filmKey) : ("prof.\(activeProfileID)." + base + filmKey)
    }

    private let editionPreferences = MovieEditionPreferences(defaults: defaults)
    private var cachedMovieVersionGroups: [String: String]?

    func movieVersionGroups() -> [String: String] {
        if let cachedMovieVersionGroups { return cachedMovieVersionGroups }
        let groups = MovieEditionIdentity.groups(for: films.filter { $0.episode == nil }.map {
            MovieEditionIdentity(key: $0.id, title: $0.title, year: $0.year,
                                 tmdbID: info[$0.id]?.id ?? Artwork.manualMatchID(for: $0) ?? $0.remoteTMDBID)
        })
        cachedMovieVersionGroups = groups
        return groups
    }

    func movieVersions(for film: Film) -> [Film] {
        guard film.episode == nil else { return [] }
        let groups = movieVersionGroups()
        guard let group = groups[film.id] else { return [] }
        return films.filter {
            $0.episode == nil && groups[$0.id] == group && isAllowedForActiveProfile($0)
                && (privateFoldersUnlocked || !isPrivate($0))
        }
    }

    private func markIndependentMovieVersions() {
        let groups = movieVersionGroups()
        let movies = films.filter { $0.episode == nil }
        let members = Dictionary(grouping: movies, by: { groups[$0.id] ?? $0.id })
        for versions in members.values where versions.count > 1 {
            editionPreferences.markIndependent(versions.map(\.key))
        }
    }

    func editionName(for film: Film) -> String? {
        editionPreferences.name(for: film.key)
    }

    func renameEdition(_ film: Film, name: String) {
        guard canChangeMetadataMatch, film.episode == nil, films.contains(film),
              privateFoldersUnlocked || !isPrivate(film) else { return }
        editionPreferences.setName(name, for: film.key)
        generation += 1
    }

    func preferredEdition(in versions: [Film]) -> Film? {
        guard let key = editionPreferences.preferredKey(in: versions.map(\.key), profileID: activeProfileID) else { return nil }
        return versions.first { $0.key == key }
    }

    func setPreferredEdition(_ film: Film, preferred: Bool) {
        let versions = movieVersions(for: film)
        guard versions.contains(film), !isGuestProfile else { return }
        editionPreferences.setPreferred(preferred ? film.key : nil, in: versions.map(\.key), profileID: activeProfileID)
        generation += 1
    }

    private func hasIndependentProgress(_ film: Film) -> Bool {
        film.episode == nil && editionPreferences.isIndependent(film.key)
    }

    private func mediaIdentityKey(for film: Film, match: Match? = nil) -> String? {
        guard let tid = (match ?? info[film.id])?.id ?? film.remoteTMDBID, tid > 0 else { return nil }
        if let s = film.season, let e = film.episode { return "tmdb.tv.\(tid).S\(s)E\(e)" }
        return "tmdb.mv.\(tid)"
    }

    private func mirrorStateByMediaID(_ film: Film, progress pct: Double?, watched: Bool?, lastWatched: Double?, rating val: Int? = nil) {
        guard let mid = mediaIdentityKey(for: film) else { return }
        if !hasIndependentProgress(film) {
            if let pct { defaults.set(pct, forKey: pKey("resume.", mid)) }
            if let watched { defaults.set(watched, forKey: pKey("watched.", mid)) }
            if let lastWatched { defaults.set(lastWatched, forKey: pKey("lastWatched.", mid)) }
        }
        if let val {
            if val > 0 { defaults.set(val, forKey: pKey("rating.", mid)) }
            else { defaults.removeObject(forKey: pKey("rating.", mid)) }
        }
    }

    private func restoreStateFromMediaIDIfNeeded(_ film: Film, match: Match?) {
        guard let mid = mediaIdentityKey(for: film, match: match) else { return }
        let localProg = progress[film.id] ?? defaults.double(forKey: pKey("resume.", film.key))
        let localWatched = defaults.bool(forKey: pKey("watched.", film.key))
        if !hasIndependentProgress(film), !hasPendingWatchState(film), localProg <= 0.1 && !localWatched {
            let savedProg = defaults.double(forKey: pKey("resume.", mid))
            let savedWatched = defaults.bool(forKey: pKey("watched.", mid))
            let savedTS = defaults.double(forKey: pKey("lastWatched.", mid))
            if savedProg > 0.1 || savedWatched {
                progress[film.id] = savedProg
                defaults.set(savedProg, forKey: pKey("resume.", film.key))
                if savedWatched { defaults.set(true, forKey: pKey("watched.", film.key)) }
                if savedTS > 0 {
                    defaults.set(savedTS, forKey: pKey("lastWatched.", film.key))
                    defaults.set(defaults.array(forKey: pKey("traktWatchDates.", mid)),
                                 forKey: pKey("traktWatchDates.", film.key))
                }
            }
        }
        if defaults.object(forKey: pKey("rating.", film.key)) == nil {
            let savedRating = defaults.integer(forKey: pKey("rating.", mid))
            if savedRating > 0 {
                defaults.set(savedRating, forKey: pKey("rating.", film.key))
                if selected == film { rating = savedRating }
            }
        }
    }

    private static let perProfilePrefKeys = [
        "audioLanguage", "language", "subFontDesign", "subColorPreset", "cleanSDHSubs", "autoSkipCredits"
    ]

    private func savePerProfilePreferences(for profileID: String) {
        guard profileID != "guest" else { return }
        var bag = [String: Any]()
        for k in Self.perProfilePrefKeys {
            if let v = defaults.object(forKey: k) { bag[k] = v }
        }
        defaults.set(bag, forKey: "profPrefs." + profileID)
        defaults.set(upNextQueue.filter { !isPrivate($0) && ($0.url.isFileURL || $0.remoteServerID != nil) }.map(\.id),
                     forKey: "profQueue." + profileID)
    }

    private func restorePerProfilePreferences(for profileID: String) {
        if let bag = defaults.dictionary(forKey: "profPrefs." + profileID) {
            for key in Self.perProfilePrefKeys {
                if let value = bag[key] { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        let qIDs = defaults.stringArray(forKey: "profQueue." + profileID) ?? []
        upNextQueue = qIDs.compactMap { id in films.first(where: { $0.id == id && permittedInQueue($0) }) }
    }

    func setProfileMaturity(_ id: String, limit: MaturityLimit) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[idx].maturityLimit = limit
        if id == activeProfileID {
            upNextQueue.removeAll { !permittedInQueue($0) }
            playedQueue.removeAll { !permittedInQueue($0) }
        }
        ViewerProfile.saveAll(profiles)
    }

    func isAllowedForActiveProfile(_ film: Film) -> Bool {
        let limit = activeProfile.effectiveMaturity
        if limit == .all { return true }
        let hit = info[film.id]
        let certification = hit?.certification ?? film.offlineCertification
        return limit.allows(certification: certification, isUnmatched: hit == nil && certification == nil)
    }

    func switchProfile(to id: String) {
        guard profiles.contains(where: { $0.id == id }), id != activeProfileID else { return }
        playback?.close()
        completionRating = nil
        savePerProfilePreferences(for: activeProfileID)
        upNextQueue.removeAll()
        playedQueue.removeAll()
        queueRepeat = .off
        activeProfileID = id
        seriesRewatches = SeriesRewatch.load(profileID: id, from: defaults)
        savedPlaylists = PlaybackPlaylists.load(id, from: defaults)
        cloudConflicts = []
        collections = LibraryCollections.load(profileID: id, from: defaults)
        smartFilters = SmartLibraryFilters.load(profileID: id, from: defaults)
        homeLayout = HomeLayout.load(profileID: id, from: defaults)
        defaults.set(id, forKey: "activeProfileID")
        LibrarySetup.save()
        restorePerProfilePreferences(for: id)
        WatchStatsStore.shared.switchProfile(to: id)
        trakt.setProfile(id)
        if privateFoldersUnlocked { panicLockPrivateFolders() }
        if let selected, !isAllowedForActiveProfile(selected) { select(nil) }
        traktSnapshot = nil
        traktWatchlistTMDB = []
        progress = Dictionary(uniqueKeysWithValues: films.map { ($0.id, defaults.double(forKey: pKey("resume.", $0.key))) })
        rating = selected.map { defaults.integer(forKey: pKey("rating.", $0.key)) } ?? 0
        let currentFilms = films
        if !isGuestProfile {
            Task {
                if activeProfileID == "default" {
                    await syncFromCloud(library: currentFilms)
                }
                await syncFromTrakt(library: currentFilms)
            }
        }
    }

    func addProfile(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let nextPreset = ViewerProfile.presets[profiles.count % ViewerProfile.presets.count].id
        let prof = ViewerProfile(id: String(UUID().uuidString.prefix(8)).lowercased(), name: trimmed, isGuest: false, avatarSymbol: nil, avatarPresetID: nextPreset, avatarImagePath: nil)
        profiles.insert(prof, at: max(1, profiles.count - 1))
        ViewerProfile.saveAll(profiles)
        switchProfile(to: prof.id)
    }

    func renameProfile(_ id: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[idx].name = trimmed
        ViewerProfile.saveAll(profiles)
    }

    func setProfilePreset(_ id: String, presetID: String) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[idx].avatarPresetID = presetID
        profiles[idx].avatarImagePath = nil
        ViewerProfile.saveAll(profiles)
    }

    func importProfileAvatar(for id: String) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let srcURL = panel.url,
              let img = NSImage(contentsOf: srcURL) else { return }

        // Render a crisp 160x160 center-cropped square PNG in Application Support
        let dim: CGFloat = 160
        let target = NSImage(size: NSSize(width: dim, height: dim))
        target.lockFocus()
        let srcSize = img.size
        let side = min(srcSize.width, srcSize.height)
        let cropRect = NSRect(x: (srcSize.width - side) / 2, y: (srcSize.height - side) / 2, width: side, height: side)
        img.draw(in: NSRect(x: 0, y: 0, width: dim, height: dim), from: cropRect, operation: .copy, fraction: 1.0)
        target.unlockFocus()

        guard let tiff = target.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return }
        let dest = ViewerProfile.avatarsDirectory.appendingPathComponent("\(id)-\(Int(Date().timeIntervalSince1970)).png")
        do {
            try png.write(to: dest, options: .atomic)
            if let old = profiles[idx].avatarImagePath, old != dest.path {
                try? FileManager.default.removeItem(atPath: old)
            }
            profiles[idx].avatarImagePath = dest.path
            ViewerProfile.saveAll(profiles)
        } catch {}
    }

    func removeProfile(_ id: String) {
        guard id != "default" && id != "guest" else { return }
        if let old = profiles.first(where: { $0.id == id })?.avatarImagePath {
            try? FileManager.default.removeItem(atPath: old)
        }
        profiles.removeAll { $0.id == id }
        defaults.removeObject(forKey: LibraryCollections.preferenceKey(profileID: id))
        defaults.removeObject(forKey: SmartLibraryFilters.preferenceKey(profileID: id))
        defaults.removeObject(forKey: HomeLayout.preferenceKey(profileID: id))
        defaults.removeObject(forKey: SeriesRewatch.preferenceKey(profileID: id))
        defaults.removeObject(forKey: SeriesRewatch.legacyPreferenceKey(profileID: id))
        defaults.removeObject(forKey: PlaybackPlaylists.preferenceKey(id))
        ViewerProfile.saveAll(profiles)
        if activeProfileID == id { switchProfile(to: "default") }
    }

    private func permittedInQueue(_ film: Film) -> Bool {
        isAllowedForActiveProfile(film) && (privateFoldersUnlocked || !isPrivate(film))
    }

    func availableEpisode(_ film: Film) -> Bool {
        guard film.episode != nil, permittedInQueue(film) else { return false }
        if film.url.isFileURL { return true }
        guard let entry = OfflineDownloads.shared.entry(serverID: film.remoteServerID, itemID: film.remoteItemID) else { return false }
        return offlineFilm(entry.title) != nil
    }

    private func rewatchSeriesKey(_ film: Film) -> String {
        film.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func episodes(for show: Film, in source: [Film]? = nil) -> [Film] {
        let key = rewatchSeriesKey(show)
        return (source ?? films).filter {
            $0.episode != nil && rewatchSeriesKey($0) == key && permittedInQueue($0)
        }.sorted { rewatchEpisode($0) < rewatchEpisode($1) }
    }

    private func rewatchEpisode(_ film: Film) -> SeriesRewatch.Episode {
        .init(season: film.season ?? 1, number: film.episode ?? 0)
    }

    private func availableRewatchEpisodes(_ episodes: [Film]) -> [Film] {
        episodes.filter { availableEpisode($0) && playableInQueue($0) }
    }

    private func storedSeriesRewatch(_ film: Film) -> SeriesRewatch? {
        guard film.episode != nil else { return nil }
        return seriesRewatches[rewatchSeriesKey(film)]
    }

    private func seriesRewatch(_ film: Film, available: [Film]? = nil) -> SeriesRewatch? {
        guard let pass = storedSeriesRewatch(film),
              !pass.isComplete(for: (available ?? availableRewatchEpisodes(episodes(for: film))).map(rewatchEpisode))
        else { return nil }
        return pass
    }

    func isRewatchingSeries(_ film: Film) -> Bool { seriesRewatch(film) != nil }

    func episodeRewatchProgress(_ film: Film) -> Double? {
        let available = availableRewatchEpisodes(episodes(for: film))
        guard let pass = seriesRewatch(film, available: available),
              pass.scoped(available.map(rewatchEpisode)).contains(rewatchEpisode(film)) else { return nil }
        let passProgress = pass.progress(for: rewatchEpisode(film))
        return passProgress == 100 && hasPausedResume(film) ? nil : passProgress
    }

    private func saveSeriesRewatch(_ pass: SeriesRewatch?, for film: Film) {
        seriesRewatches[rewatchSeriesKey(film)] = pass
        persistSeriesRewatches()
    }

    private func persistSeriesRewatches() {
        guard !isGuestProfile, let data = try? JSONEncoder().encode(seriesRewatches) else { return }
        defaults.set(data, forKey: SeriesRewatch.preferenceKey(profileID: activeProfileID))
    }

    func endSeriesRewatch(_ film: Film) {
        guard storedSeriesRewatch(film) != nil else { return }
        saveSeriesRewatch(nil, for: film)
    }

    private func discardFinishedRewatches(in updatedLibrary: [Film], previous: [Film]) {
        guard !seriesRewatches.isEmpty else { return }
        let known = Set((updatedLibrary + previous).filter { $0.episode != nil }.map(rewatchSeriesKey))
        var active = seriesRewatches
        for (key, pass) in seriesRewatches where known.contains(key) {
            let available = availableRewatchEpisodes(updatedLibrary.filter { rewatchSeriesKey($0) == key })
            if pass.isComplete(for: available.map(rewatchEpisode)) { active.removeValue(forKey: key) }
        }
        guard active.count != seriesRewatches.count else { return }
        seriesRewatches = active
        persistSeriesRewatches()
    }

    private func rewatchTarget(_ pass: SeriesRewatch, in episodes: [Film], excluding current: Film? = nil) -> Film? {
        guard let episode = pass.next(available: episodes.map(rewatchEpisode), excluding: current.map(rewatchEpisode)) else { return nil }
        return episodes.first { rewatchEpisode($0) == episode }
    }

    func hasPausedResume(_ film: Film) -> Bool {
        EpisodeSelection.hasPausedResume(progress[film.id] ?? 0)
    }

    private func resumeActivityDate(for film: Film) -> Double {
        max(lastWatchedDate(for: film), defaults.double(forKey: pKey("resumeEditedAt.", film.key)))
    }

    func canClearResumePosition(for film: Film) -> Bool {
        if let percent = episodeRewatchProgress(film) { return EpisodeSelection.hasPausedResume(percent) }
        return isWatched(film) && hasPausedResume(film)
    }

    func clearResumePosition(for film: Film) {
        if let percent = episodeRewatchProgress(film), EpisodeSelection.hasPausedResume(percent),
           var pass = seriesRewatch(film) {
            pass.record(0, for: rewatchEpisode(film), at: Date().timeIntervalSinceReferenceDate)
            saveSeriesRewatch(pass, for: film)
        } else if isWatched(film), hasPausedResume(film) {
            progress[film.id] = 100
            defaults.set(100.0, forKey: pKey("resume.", film.key))
            defaults.removeObject(forKey: pKey("resumeEditedAt.", film.key))
            mirrorStateByMediaID(film, progress: 100, watched: true, lastWatched: nil)
            pushCloudState(for: film)
        }
    }

    enum SeriesAction: String { case play = "Play", resume = "Resume", rewatch = "Rewatch" }

    struct TitlePlaybackState {
        let action: SeriesAction
        let progress: Double
        let isComplete: Bool
        let permanentlyCompleted: Bool
        let singleResume: Film?
        let continueWatching: Bool
    }

    func titlePlaybackState(_ film: Film, episodes: [Film]) -> TitlePlaybackState {
        if film.episode == nil {
            let watched = isWatched(film)
            let paused = hasPausedResume(film)
            let complete = watched && !paused
            return .init(action: paused ? .resume : (watched ? .rewatch : .play),
                         progress: complete ? 100 : (progress[film.id] ?? 0), isComplete: complete,
                         permanentlyCompleted: watched, singleResume: paused ? film : nil, continueWatching: paused)
        }
        let regular = episodes.filter { ($0.season ?? 1) > 0 }
        let relevant = regular.isEmpty ? episodes : regular
        let available = availableRewatchEpisodes(episodes)
        let availableRegular = available.filter { ($0.season ?? 1) > 0 }
        let playable = regular.isEmpty ? available : availableRegular
        let realPercent = permanentSeriesProgress(film, episodes: relevant)
        let complete = realPercent >= 100
        if let pass = seriesRewatch(film, available: available) {
            return .init(action: .resume, progress: pass.percent(for: available.map(rewatchEpisode)), isComplete: false,
                         permanentlyCompleted: complete, singleResume: nil, continueWatching: true)
        }
        if let oneOff = playable.filter({ isWatched($0) && hasPausedResume($0) })
            .max(by: { resumeActivityDate(for: $0) < resumeActivityDate(for: $1) }) {
            return .init(action: .resume, progress: progress[oneOff.id] ?? 0, isComplete: false,
                         permanentlyCompleted: complete, singleResume: oneOff, continueWatching: true)
        }
        let started = relevant.contains { isWatched($0) || hasPausedResume($0) }
        let exhausted = !playable.isEmpty && playable.allSatisfy(isWatched)
        let unfinished = relevant.contains { !isWatched($0) }
        return .init(action: complete || exhausted ? .rewatch : (started || realPercent > 0 ? .resume : .play),
                     progress: realPercent, isComplete: complete, permanentlyCompleted: complete,
                     singleResume: nil, continueWatching: unfinished && (started || realPercent > 0))
    }

    func isSeriesFullyCompleted(_ film: Film, episodes: [Film]) -> Bool {
        titlePlaybackState(film, episodes: episodes).permanentlyCompleted
    }

    func playSeries(_ film: Film, episodes: [Film]) {
        guard !playing else { return }
        let available = availableRewatchEpisodes(episodes)
        if let pass = seriesRewatch(film, available: available), let target = rewatchTarget(pass, in: available) {
            play(target)
            return
        }
        if storedSeriesRewatch(film) != nil { endSeriesRewatch(film) }
        let state = titlePlaybackState(film, episodes: episodes)
        if state.action == .rewatch {
            startSeriesRewatch(film)
        } else if let target = state.singleResume {
            play(target)
        } else {
            play(episodeChoice(available, fallback: film).target)
        }
    }

    func startSeriesRewatch(_ film: Film, season: Int? = nil) {
        let available = availableRewatchEpisodes(episodes(for: film))
        let pass = SeriesRewatch(season: season, now: Date().timeIntervalSinceReferenceDate)
        guard let first = rewatchTarget(pass, in: available) else { return }
        play(first, restart: true, startingSeriesRewatch: pass)
    }

    func episodeChoice(_ episodes: [Film], fallback film: Film, withinSeason: Int? = nil) -> (target: Film, missing: String?) {
        if let pass = seriesRewatch(film) {
            return (rewatchTarget(pass, in: episodes) ?? episodes.first ?? film, nil)
        }
        let items = episodes.map { ep in
            EpisodeSelection.Item(season: ep.season ?? 1, number: ep.episode ?? 0,
                watched: self.isWatched(ep), progress: self.progress[ep.id] ?? 0,
                updated: self.hasPausedResume(ep) ? self.resumeActivityDate(for: ep) : self.lastWatchedDate(for: ep))
        }
        let downloaded = Set(items.map { "S\($0.season)E\($0.number)" })
        var latest: EpisodeSelection.Item?
        if let id = seriesID(film), let counts = seriesSummaries[id]?.counts {
            let canSync = !isGuestProfile && !isPrivate(film) && trakt.connected
            for (season, count) in counts where count > 0 && (withinSeason == nil || season == withinSeason) {
                for number in 1...count {
                    let key = "S\(season)E\(number)"
                    guard !downloaded.contains(key) else { continue }
                    let media = "tmdb.tv.\(id).\(key)"
                    let local = defaults.bool(forKey: pKey("watched.", media))
                        ? defaults.double(forKey: pKey("lastWatched.", media)) : 0
                    let remote = canSync ? traktSnapshot?.byEpisodeKey["\(id):\(key)"]?.watchedAt ?? 0 : 0
                    let stamp = max(local, remote)
                    if stamp > (latest?.updated ?? 0) {
                        latest = EpisodeSelection.Item(season: season, number: number, watched: true,
                                                       progress: 100, updated: stamp)
                    }
                }
            }
        }
        guard let choice = EpisodeSelection.choose(items, lastCompleted: latest, watchedRemotely: {
            self.watchedOnTrakt(film, season: $0, episode: $1)
        }) else { return (film, nil) }
        let target = episodes[choice.index]
        return (target, choice.missing.map { "S\(target.season ?? 1) E\($0) isn’t downloaded" })
    }

    @Published private var seriesSummaries: [Int: Artwork.SeriesSummary] = [:]

    private func seriesID(_ film: Film) -> Int? {
        info[film.id]?.id ?? film.remoteTMDBID
    }

    func skippedEpisodeLabel(next: Film, selected: Film) -> String? {
        guard let nextNumber = next.episode, let selectedNumber = selected.episode,
              !isWatched(next), !isWatched(selected) else { return nil }
        let id = seriesID(next)
        let counts = id.flatMap { seriesSummaries[$0]?.releasedCounts } ?? [:]
        let local = Set(episodes(for: next).filter(isWatched).map(rewatchEpisode))
        return EpisodeSelection.skippedEpisodeLabel(
            from: (next.season ?? 1, nextNumber), to: (selected.season ?? 1, selectedNumber),
            seasonCounts: counts, rewatching: isRewatchingSeries(next)) { season, number in
                let episode = SeriesRewatch.Episode(season: season, number: number)
                if local.contains(episode) || watchedOnTrakt(next, season: season, episode: number) { return true }
                return id.map { defaults.bool(forKey: pKey("watched.", "tmdb.tv.\($0).\(episode.key)")) } ?? false
            }
    }

    func knownSeasons(for film: Film) -> [Int] {
        guard let id = seriesID(film), let counts = seriesSummaries[id]?.counts else { return [] }
        return counts.keys.sorted()
    }

    func isSeasonWatched(_ season: Int, of show: Film, episodes: [Film], listedNumbers: Set<Int>) -> Bool {
        let count = seriesID(show).flatMap { seriesSummaries[$0]?.counts[season] } ?? 0
        let numbers = listedNumbers.isEmpty && count > 0 ? Set(1...count) : listedNumbers
        guard !numbers.isEmpty, numbers.count >= count else { return false }
        return numbers.allSatisfy { number in
            let copies = episodes.filter { $0.episode == number }
            if !copies.isEmpty { return copies.contains(where: isWatched) }
            return watchedOnTrakt(show, season: season, episode: number)
        }
    }

    func seasonRating(for show: Film, showID: Int?, season: Int) -> Int {
        let identity = showID.map { "tmdb.tv.\($0)" } ?? show.key
        return defaults.integer(forKey: pKey("seasonRating.", "\(identity).S\(season)"))
    }

    func rateSeason(_ season: Int, of show: Film, showID: Int?, value: Int) {
        guard (0...10).contains(value) else { return }
        let identity = showID.map { "tmdb.tv.\($0)" } ?? show.key
        let key = pKey("seasonRating.", "\(identity).S\(season)")
        objectWillChange.send()
        if value == 0 { defaults.removeObject(forKey: key) }
        else { defaults.set(value, forKey: key) }
        if !isGuestProfile, let showID { trakt.sendSeriesRating(showID: showID, season: season, rating: value) }
    }

    func loadSeriesCounts(_ film: Film) async {
        guard let id = seriesID(film), seriesSummaries[id] == nil else { return }
        let summary = await Artwork.shared.seriesSummary(showID: id, token: Vault.read("tmdb"))
        if !Task.isCancelled, let summary { seriesSummaries[id] = summary }
    }

    func remainingSeriesTime(_ film: Film, episodes: [Film], percent: Double,
                             duration: (Film) -> Double?) -> Double? {
        let state = titlePlaybackState(film, episodes: episodes)
        if let single = state.singleResume, let runtime = duration(single) ?? single.remoteDuration {
            return runtime * (1 - state.progress / 100)
        }
        let summary = seriesID(film).flatMap { seriesSummaries[$0] }
        let available = availableRewatchEpisodes(episodes)
        let pass = seriesRewatch(film, available: available)
        let scope = pass.map { Set($0.scoped(available.map(rewatchEpisode))) }
        let candidates = scope.map { keys in available.filter { keys.contains(rewatchEpisode($0)) } } ?? episodes
        var runtimes: [SeriesRewatch.Episode: Double] = [:]
        for episode in candidates {
            guard let seconds = duration(episode) ?? episode.remoteDuration, seconds.isFinite, seconds > 60 else { continue }
            runtimes[rewatchEpisode(episode)] = seconds
        }
        let typical = runtimes.isEmpty ? summary?.runtimeSeconds : runtimes.values.reduce(0, +) / Double(runtimes.count)
        let counts = scope.map { [1: $0.count] } ?? summary?.releasedCounts ?? [:]
        return EpisodeSelection.remainingSeriesTime(counts: counts, percent: percent, typicalRuntime: typical)
    }

    func seriesRating(for film: Film, match: Match?) -> Int {
        let id = match?.id ?? seriesID(film)
        let key = pKey("showRating.", seriesRatingIdentity(film, id: id))
        if let local = defaults.object(forKey: key) as? Int { return local }
        guard !isGuestProfile, !isPrivate(film), trakt.connected, let id else { return 0 }
        return traktSnapshot?.showRatings[id] ?? 0
    }

    private func seriesRatingIdentity(_ film: Film, id: Int?) -> String {
        if let id { return "tmdb.tv.\(id)" }
        return TraktHistorySync.Snapshot.normalizeTitle(film.title) + "|" + film.year
    }

    func rateSeries(_ film: Film, match: Match?, value: Int) {
        guard (0...10).contains(value) else { return }
        let id = match?.id ?? seriesID(film)
        objectWillChange.send()
        defaults.set(value, forKey: pKey("showRating.", seriesRatingIdentity(film, id: id)))
        if !isGuestProfile, !isPrivate(film), let id { trakt.sendSeriesRating(showID: id, season: nil, rating: value) }
    }

    private func permanentSeriesProgress(_ film: Film, episodes: [Film]) -> Double {
        guard let id = seriesID(film), let counts = seriesSummaries[id]?.releasedCounts, !counts.isEmpty else {
            let identities = Dictionary(grouping: episodes, by: rewatchEpisode)
            guard !identities.isEmpty else { return 0 }
            return identities.values.reduce(0.0) { result, copies in
                let percent = copies.map { isWatched($0) ? 100 : (progress[$0.id] ?? 0) }.max() ?? 0
                return result + percent
            } / Double(identities.count)
        }
        let local = episodes.map { ep in
            EpisodeSelection.Item(season: ep.season ?? 1, number: ep.episode ?? 0,
                watched: isWatched(ep), progress: progress[ep.id] ?? 0, updated: 0)
        }
        let snapshot = !isGuestProfile && !isPrivate(film) && trakt.connected ? traktSnapshot : nil
        let title = TraktHistorySync.Snapshot.normalizeTitle(info[film.id]?.name ?? film.title)
        return EpisodeSelection.seriesPercent(counts, items: local) { season, number in
            let key = "S\(season)E\(number)"
            let media = "tmdb.tv.\(id).\(key)"
            if let entry = snapshot?.byEpisodeKey["\(id):\(key)"] ?? snapshot?.byEpisodeTitleKey[title + ":" + key] {
                return entry.watched ? 100 : (entry.progress ?? 0)
            }
            return defaults.bool(forKey: pKey("watched.", media)) ? 100 : defaults.double(forKey: pKey("resume.", media))
        }
    }

    func watchedOnTrakt(_ show: Film, season: Int, episode: Int) -> Bool {
        guard !isGuestProfile, !isPrivate(show), trakt.connected, let snapshot = traktSnapshot else { return false }
        let suffix = ":S\(season)E\(episode)"
        if let id = info[show.id]?.id ?? show.remoteTMDBID, let entry = snapshot.byEpisodeKey["\(id)" + suffix] {
            return entry.watched
        }
        let title = TraktHistorySync.Snapshot.normalizeTitle(info[show.id]?.name ?? show.title)
        return snapshot.byEpisodeTitleKey[title + suffix]?.watched == true
    }

    private func playableInQueue(_ film: Film) -> Bool {
        guard permittedInQueue(film) else { return false }
        if isServerOffline(film) || film.url.scheme == "mavlo-cloud" {
            guard let entry = OfflineDownloads.shared.entry(serverID: film.remoteServerID, itemID: film.remoteItemID) else { return false }
            return offlineFilm(entry.title) != nil
        }
        return !film.url.isFileURL || FileManager.default.isReadableFile(atPath: film.url.path)
    }

    private func nextPlaybackItem(after film: Film) -> Film? {
        if let queued = upNextQueue.first(where: { $0.id != film.id && playableInQueue($0) }) { return queued }
        if film.episode != nil {
            let available = availableRewatchEpisodes(episodes(for: film))
            if let pass = seriesRewatch(film, available: available) {
                return rewatchTarget(pass, in: available, excluding: film)
            }
        }
        return nextEpisode(after: film)
    }

    func enqueueNext(_ film: Film) {
        guard permittedInQueue(film) else { return }
        upNextQueue.removeAll { $0.id == film.id }
        upNextQueue.insert(film, at: 0)
    }

    func enqueueBack(_ film: Film) {
        guard permittedInQueue(film), !upNextQueue.contains(where: { $0.id == film.id }) else { return }
        upNextQueue.append(film)
    }

    func enqueueCollection(_ list: [Film]) {
        var ids = Set(upNextQueue.map(\.id))
        upNextQueue.append(contentsOf: list.filter { permittedInQueue($0) && ids.insert($0.id).inserted })
    }

    func moveInQueue(_ film: Film, by offset: Int) {
        guard let index = upNextQueue.firstIndex(where: { $0.id == film.id }),
              upNextQueue.indices.contains(index + offset) else { return }
        upNextQueue.swapAt(index, index + offset)
    }

    func removeFromQueue(_ film: Film) {
        upNextQueue.removeAll { $0.id == film.id }
        playedQueue.removeAll { $0.id == film.id }
    }

    func shuffleQueue() { upNextQueue.shuffle() }

    func clearQueue() {
        upNextQueue.removeAll()
        playedQueue.removeAll()
    }

    private func playlistKey(_ film: Film) -> String {
        film.remoteServerID == nil ? film.key : ServerCatalogueTitle.hash(film.id)
    }

    private var eligiblePlaylistTitles: [String: Film] {
        Dictionary(films.filter { permittedInQueue($0) }.map { (playlistKey($0), $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    func enqueuePlaylist(_ playlist: SavedPlaybackPlaylist, shuffle: Bool) {
        let available = eligiblePlaylistTitles
        let titles = playlist.keys.compactMap { available[$0] }
        enqueueCollection(shuffle ? titles.shuffled() : titles)
    }

    @discardableResult
    func saveQueue(named name: String) throws -> Int {
        let available = eligiblePlaylistTitles
        let keys = upNextQueue.filter { !isPrivate($0) && ($0.url.isFileURL || $0.remoteServerID != nil) }
            .map(playlistKey).filter { available[$0] != nil }
        try savedPlaylists.create(name, keys: keys)
        savedPlaylists.save(activeProfileID, to: defaults)
        return keys.count
    }

    func renamePlaylist(_ id: UUID, name: String) throws {
        try savedPlaylists.rename(id, to: name)
        savedPlaylists.save(activeProfileID, to: defaults)
    }

    func removePlaylist(_ id: UUID) {
        savedPlaylists.remove(id)
        savedPlaylists.save(activeProfileID, to: defaults)
    }

    @discardableResult
    func importPlaylist(_ url: URL) throws -> [Film] {
        let urls = try PlaylistFile.load(url)
        let hls = urls.count == 1 && urls.first == url
        let entries = urls.compactMap { url -> Film? in
            let film: Film
            if url.isFileURL {
                guard extensions.contains(url.pathExtension.lowercased()) || hls,
                      FileManager.default.isReadableFile(atPath: url.path),
                      (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
                film = films.first(where: { $0.url == url }) ?? Film(url)
            } else {
                film = Film(remoteURL: url, title: url.lastPathComponent, sourceName: "Playlist")
            }
            return permittedInQueue(film) ? film : nil
        }
        guard !entries.isEmpty else { throw APIError(message: "No playable entries were found in the playlist.") }
        enqueueCollection(entries)
        return entries
    }

    func exportQueue(to url: URL) throws {
        let urls = upNextQueue.compactMap { film -> URL? in
            guard film.url.isFileURL, permittedInQueue(film), !isPrivate(film) else { return nil }
            return film.url
        }
        guard !urls.isEmpty else { throw APIError(message: "The queue has no local files to export.") }
        try PlaylistFile.encode(urls).write(to: url, options: .atomic)
    }

    func playQueue(_ requested: Film? = nil) {
        guard !playing else { return }
        if let target = requested ?? upNextQueue.first(where: playableInQueue) {
            play(target)
        } else {
            offlinePlaybackNotice = "No items in the queue are available to play."
        }
    }

    func playNextInQueue() {
        guard let target = upNextQueue.first(where: playableInQueue) else { return }
        playback?.close()
        play(target)
    }

    let trakt = Trakt()
    @Published var generation = 0
    @Published private(set) var roots = defaults.stringArray(forKey: "roots") ?? []
    @Published var servers: [MediaServer] = {
        guard let data = defaults.data(forKey: "mediaServers"),
              let list = try? JSONDecoder().decode([MediaServer].self, from: data) else { return [] }
        return list.map { server in
            var server = server
            if server.kind.isCloudFolder { server.apiKey = Vault.read(server.cloudCredentialKey) }
            return server
        }
    }()
    @Published private(set) var unreachableServerIDs = Set<UUID>()
    @Published var offlinePlaybackNotice: String?
    private var retainedServerCatalog = [UUID: [Film]]()
    private let serverCatalogue = ServerCatalogue()
    private let serverWatch = ServerWatchSync()

    private func watchServer(_ film: Film) -> MediaServer? {
        servers.first { $0.id == film.remoteServerID && $0.supportsWatchSync && !$0.apiKey.isEmpty }
    }

    private func hasPendingWatchState(_ film: Film) -> Bool {
        guard activeProfileID == "default", let server = watchServer(film), let item = film.remoteItemID else { return false }
        return serverWatch.hasPending(server: server, itemID: item)
    }

    private func flushServerWatch(_ server: MediaServer) {
        guard activeProfileID == "default", !unreachableServerIDs.contains(server.id) else { return }
        Task { [weak self] in
            guard let self else { return }
            await serverWatch.flush(server, current: { [weak self] in
                guard let self else { return false }
                return self.activeProfileID == "default" && self.servers.contains(server)
            }, playbackItem: { [weak self] in
                guard let film = self?.playback?.film, film.remoteServerID == server.id else { return nil }
                return film.remoteItemID
            }, applyRemote: { [weak self] change, state in
                self?.applyServerWatch(change, state: state)
            })
        }
    }

    private func applyServerWatch(_ change: ServerWatchChange, state: ServerWatchState) {
        let key = change.mediaKey
        let id = ServerCatalogueTitle.identity(serverID: change.scope.serverID, itemID: change.itemID)
        progress[id] = state.progress
        defaults.set(state.progress, forKey: pKey("resume.", key))
        defaults.set(state.watched, forKey: pKey("watched.", key))
        if let date = state.date { defaults.set(date.timeIntervalSinceReferenceDate, forKey: pKey("lastWatched.", key)) }
    }

    private func queueServerWatch(_ film: Film, event: ServerWatchChange.Event,
                                  progress: Double, duration: Double = 0,
                                  scope: ServerWatchScope? = nil, deferFlush: Bool = false) {
        guard activeProfileID == "default", let server = watchServer(film),
              scope.map({ $0 == server.watchScope }) ?? true,
              let itemID = film.remoteItemID else { return }
        let state = ServerWatchState(progress: min(100, max(0, progress)),
                                     watched: event != .reset && (event == .watched || isWatched(film)),
                                     duration: max(0, duration > 0 ? duration : (film.remoteDuration ?? 0)), date: .now)
        let change = ServerWatchChange(id: UUID(), scope: server.watchScope, itemID: itemID, mediaKey: film.key,
                                       state: state, event: event,
                                       needsMerge: isServerOffline(film) || !film.isRemote || playback?.film.offlineDownloadID != nil)
        serverWatch.enqueue(change)
        if !deferFlush { flushServerWatch(server) }
    }

    func currentServerFilm(_ film: Film) -> Film {
        guard film.remoteServerID != nil else { return film }
        return films.first(where: { $0.id == film.id }) ?? film
    }

    func isServerOffline(_ film: Film) -> Bool {
        let current = currentServerFilm(film)
        return current.isRemote && (current.isCataloguePlaceholder ||
            current.remoteServerID.map(unreachableServerIDs.contains) == true)
    }

    func canDownload(_ film: Film) -> Bool {
        let current = currentServerFilm(film)
        return current.isRemote && current.remoteItemID != nil && !isServerOffline(current)
            && servers.contains { $0.id == current.remoteServerID && $0.supportsOfflineCatalogue && ($0.kind == .webdav || !$0.apiKey.isEmpty) }
            && isAllowedForActiveProfile(current)
    }

    func downloadForOffline(_ requested: Film) {
        let film = currentServerFilm(requested)
        guard canDownload(film), let serverID = film.remoteServerID, let itemID = film.remoteItemID else { return }
        var entry = OfflineTitle(id: UUID(), serverID: serverID, itemID: itemID,
                                 mediaKey: film.key, title: film.title, year: film.year, season: film.season,
                                 episode: film.episode, tmdbID: info[film.id]?.id ?? film.remoteTMDBID,
                                 duration: film.remoteDuration, certification: info[film.id]?.certification,
                                 sourceName: film.sourceName ?? "Server", bytes: 0)
        entry.watchScope = watchServer(film)?.watchScope
        if let server = servers.first(where: { $0.id == serverID }), server.kind.isCloudFolder {
            let viewer = activeProfileID
            let title = entry
            Task {
                do {
                    let request = try await MediaServerClient.shared.originalDownloadRequest(itemID: itemID, server: server)
                    guard viewer == activeProfileID, servers.contains(server), canDownload(film) else { return }
                    OfflineDownloads.shared.enqueue(title, request: request)
                } catch {
                    guard viewer == activeProfileID, servers.contains(server) else { return }
                    offlinePlaybackNotice = "Couldn’t authorize the download. Check the cloud source in Settings."
                }
            }
            return
        }
        var request = URLRequest(url: film.url)
        if let server = servers.first(where: { $0.id == serverID }), server.kind == .webdav {
            guard let original = try? WebDAVSource(server: server).downloadRequest(itemID: itemID) else { return }
            request = original
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        OfflineDownloads.shared.enqueue(entry, request: request)
    }

    func retryOfflineDownload(_ title: OfflineTitle) async {
        guard canViewOfflineTitle(title), let server = servers.first(where: { $0.id == title.serverID }) else {
            OfflineDownloads.shared.requestFailed(title.id, message: "Reconnect the original server to resume this download.")
            return
        }
        let profile = activeProfileID
        do {
            let request = try await MediaServerClient.shared.originalDownloadRequest(itemID: title.itemID, server: server)
            guard profile == activeProfileID, canViewOfflineTitle(title),
                  servers.contains(server), !Task.isCancelled else { return }
            OfflineDownloads.shared.retry(title.id, request: request)
        } catch {
            OfflineDownloads.shared.requestFailed(title.id, message: "Couldn’t reconnect to the server. Check the source and try again.")
        }
    }

    func downloadOfflineSubtitles(_ title: OfflineTitle) async throws -> Int {
        guard canViewOfflineTitle(title),
              let server = servers.first(where: { $0.id == title.serverID && $0.supportsOfflineCatalogue }),
              title.watchScope.map({ $0 == server.watchScope }) ?? true else {
            throw APIError(message: "Reconnect the original server sign-in to download subtitles.")
        }
        let viewer = activeProfileID
        let requests = try await MediaServerClient.shared.offlineSubtitleRequests(server, itemID: title.itemID)
        var firstError: Error?
        for (track, request) in requests {
            if OfflineDownloads.shared.sidecars[title.id]?.contains(where: { $0.id == track.id }) == true { continue }
            do {
                let data = try await OfflineSubtitles.fetch(request, format: track.format, session: ServerScopedHTTP.session)
                guard viewer == activeProfileID, servers.contains(server), canViewOfflineTitle(title) else { throw CancellationError() }
                try Task.checkCancellation()
                try OfflineDownloads.shared.saveSubtitle(track, data: data, for: title.id)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        return OfflineDownloads.shared.sidecars[title.id]?.count ?? 0
    }

    func canViewOfflineTitle(_ title: OfflineTitle) -> Bool {
        activeProfile.effectiveMaturity.allows(certification: title.certification, isUnmatched: title.certification == nil)
    }

    func integrityTarget(for film: Film) -> Film? {
        guard isAllowedForActiveProfile(film), privateFoldersUnlocked || !isPrivate(film) else { return nil }
        let target: Film
        if film.isRemote {
            guard let entry = OfflineDownloads.shared.entry(serverID: film.remoteServerID, itemID: film.remoteItemID),
                  let local = offlineFilm(entry.title) else { return nil }
            target = local
        } else {
            target = film
        }
        guard !target.isBluRayDisc, !target.isDVDDisc, target.url.isFileURL,
              (try? target.url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return target
    }

    func offlineFilm(_ title: OfflineTitle) -> Film? {
        guard canViewOfflineTitle(title), let url = OfflineDownloads.shared.file(for: title) else { return nil }
        let film = Film(download: title, file: url)
        return isAllowedForActiveProfile(film) ? film : nil
    }

    private var bookmarks = defaults.dictionary(forKey: "libraryBookmarks") as? [String: Data] ?? [:]
    private var active = [String: URL]()
    private var scanner: Task<Void, Never>?
    private var previewPreloader: Task<Void, Never>?
    private var selectedCropPreloader: Task<Void, Never>?
    private let folderWatcher = FolderWatcher()
    private var lastScan = Date.distantPast
    @Published private var traktSnapshot: TraktHistorySync.Snapshot?

    func refreshHardwareSummary(for window: NSWindow? = nil) {
        let win = window ?? NSApp.mainWindow
        hardwareSummary = AutomaticDeviceEnvironment.summary(for: win?.screen)
    }

    func makeLibraryBackup() -> LibraryBackup {
        let sources = servers.compactMap { server -> LibraryBackup.Source? in
            if server.kind.isCloudFolder, let account = server.cloudAccount {
                return .init(id: server.id, kind: server.kind.rawValue, name: server.name,
                             endpoint: server.baseURL, cloudAccount: account)
            }
            guard let endpoint = LibraryBackup.cleanEndpoint(server.baseURL, kind: server.kind.rawValue) else { return nil }
            return .init(id: server.id, kind: server.kind.rawValue, name: server.name, endpoint: endpoint)
        }
        let viewers = profiles.filter { !$0.isGuest }.map {
            LibraryBackup.Profile(id: $0.id, name: $0.name, avatarPreset: $0.avatarPresetID, maturity: $0.effectiveMaturity.rawValue)
        }
        let values = defaults.dictionaryRepresentation().reduce(into: [String: LibraryBackup.Value]()) { result, entry in
            if let value = LibraryBackup.Value(stored: entry.value), LibraryBackup.accepts(value, for: entry.key) {
                result[entry.key] = value
            }
        }
        return LibraryBackup(version: LibraryBackup.currentVersion, createdAt: Date(),
                             folders: roots.filter(LibraryBackup.isLocalPath),
                             privateFolders: privateFolders.filter(LibraryBackup.isLocalPath).sorted(),
                             sources: sources, profiles: viewers, values: values)
    }

    func restoreLibrary(_ backup: LibraryBackup) throws {
        guard canChangeMetadataMatch else {
            throw APIError(message: "Use an unrestricted viewer profile to restore a library.")
        }
        guard !playing else { throw APIError(message: "Close playback before restoring a library.") }
        for item in backup.profiles {
            guard item.id.range(of: #"^[0-9a-f]{8}$"#, options: .regularExpression) != nil,
                  !profiles.contains(where: { $0.id == item.id }),
                  !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let maturity = MaturityLimit(rawValue: item.maturity) else { continue }
            let profile = ViewerProfile(id: item.id, name: String(item.name.prefix(80)), isGuest: false,
                                        avatarSymbol: nil, avatarPresetID: item.avatarPreset, avatarImagePath: nil,
                                        maturityLimit: maturity)
            profiles.insert(profile, at: max(1, profiles.count - 1))
        }
        ViewerProfile.saveAll(profiles)

        for path in backup.folders where LibraryBackup.isLocalPath(path) && !roots.contains(path) {
            roots.append(path)
        }
        privateFolders.formUnion(backup.privateFolders.filter(LibraryBackup.isLocalPath))
        defaults.set(Array(privateFolders).sorted(), forKey: "privateFolders")
        defaults.set(roots, forKey: "roots")
        LibrarySetup.save()
        for source in backup.sources {
            guard let kind = MediaServer.Kind(rawValue: source.kind) else { continue }
            if kind.isCloudFolder {
                guard let account = source.cloudAccount,
                      account.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil,
                      CloudFolderSource.validFolder(source.endpoint, kind: kind),
                      !servers.contains(where: {
                          $0.id == source.id ||
                              ($0.kind == kind && $0.cloudAccount == account && $0.baseURL == source.endpoint)
                      }) else { continue }
                servers.append(MediaServer(id: source.id, kind: kind, name: String(source.name.prefix(100)),
                                           baseURL: source.endpoint, apiKey: "", cloudAccount: account))
                continue
            }
            guard let endpoint = LibraryBackup.cleanEndpoint(source.endpoint, kind: source.kind),
                  !servers.contains(where: {
                      $0.id == source.id || ($0.kind == kind && LibraryBackup.cleanEndpoint($0.baseURL, kind: kind.rawValue) == endpoint)
                  }) else { continue }
            servers.append(MediaServer(id: source.id, kind: kind, name: String(source.name.prefix(100)), baseURL: endpoint, apiKey: ""))
        }
        saveServers()

        let profileIDs = Set(profiles.filter { !$0.isGuest }.map(\.id))
        let values = backup.valuesToRestore(existing: defaults.dictionaryRepresentation(), profileIDs: profileIDs)
        for (key, value) in values { defaults.set(value.stored, forKey: key) }
        collections = LibraryCollections.load(profileID: activeProfileID, from: defaults)
        smartFilters = SmartLibraryFilters.load(profileID: activeProfileID, from: defaults)
        homeLayout = HomeLayout.load(profileID: activeProfileID, from: defaults)
        savedPlaylists = PlaybackPlaylists.load(activeProfileID, from: defaults)
        for film in films where values["tmdbMatch." + film.key] != nil {
            info.removeValue(forKey: film.id)
            unmatchedIDs.remove(film.id)
        }
        generation += 1
        if privateFolders.isEmpty { scan() }
        else { panicLockPrivateFolders() }
    }

    func updateServer(_ server: MediaServer) {
        guard let index = servers.firstIndex(where: { $0.id == server.id }) else { return }
        if servers[index].catalogueEndpointKey != server.catalogueEndpointKey {
            retainedServerCatalog.removeValue(forKey: server.id)
            serverCatalogue.remove(serverID: server.id)
        }
        servers[index] = server
        saveServers()
        scan()
    }

    func addServer(_ server: MediaServer) {
        servers.append(server)
        saveServers()
        scan()
    }

    func saveCloudSource(_ requested: MediaServer, editing: Bool) async throws {
        var server = requested
        let previous = servers.first(where: { $0.id == server.id })
        let source = try CloudFolderSource(server: server)
        server.cloudAccount = try await source.account()
        guard !Task.isCancelled, servers.first(where: { $0.id == server.id }) == previous else { throw CancellationError() }
        if editing, let previous {
            guard previous.kind == server.kind, previous.cloudAccount == server.cloudAccount else {
                throw APIError(message: "This token belongs to a different cloud account. Add it as a new source.")
            }
        }
        try Vault.save(server.cloudCredentialKey, server.apiKey)
        if editing { updateServer(server) } else { addServer(server) }
    }

    func removeServer(_ id: UUID) {
        if let source = servers.first(where: { $0.id == id }), source.kind.isCloudFolder {
            do { try Vault.save(source.cloudCredentialKey, "") }
            catch { NSApp.presentError(error); return }
        }
        servers.removeAll { $0.id == id }
        retainedServerCatalog.removeValue(forKey: id)
        serverCatalogue.remove(serverID: id)
        unreachableServerIDs.remove(id)
        saveServers()
        scan()
    }

    private func saveServers() {
        let sources = servers.map { server in
            var server = server
            if server.kind.isCloudFolder { server.apiKey = "" }
            return server
        }
        if let data = try? JSONEncoder().encode(sources) {
            defaults.set(data, forKey: "mediaServers")
        }
    }

    func listenForDirectMovieShares() {
        directMovieSharePlay.onPlay = { [weak self] invite in
            guard let self else { return }
            try await self.joinMovieStream(invite, viaSharePlay: true)
        }
        directMovieSharePlay.onGuestEnd = { [weak self] in
            if let player = self?.playback, player.isDirectMovieShareGuest { player.close() }
        }
        directMovieSharePlay.onStatus = { [weak self] message in
            self?.playback?.showSyncStatus(message)
            self?.objectWillChange.send()
        }
        directMovieSharePlay.listen()
    }

    func startDirectMovieShare() {
        guard let player = playback, player.directMovieSample != nil else { return }
        listenForDirectMovieShares()
        Task { [weak self, weak player] in
            guard let self, let player, self.playback === player else { return }
            do {
                try await self.directMovieSharePlay.start(file: player.film.url) { [weak player] in player?.directMovieSample }
            } catch {
                NSApp.presentError(error)
            }
            self.objectWillChange.send()
        }
    }

    func stopDirectMovieShare() {
        directMovieSharePlay.stop()
        objectWillChange.send()
    }

    func joinMovieStream(_ invite: MovieStreamInvite, viaSharePlay: Bool = false) async throws {
        guard viaSharePlay || !playing else { throw MovieStreamGuest.ConnectionError.unavailable }
        let viewer = activeProfileID
        let guest = MovieStreamGuest(invite: invite)
        let initial = try await guest.connect()
        guard !Task.isCancelled, (viaSharePlay || !playing), activeProfileID == viewer else {
            throw MovieStreamGuest.ConnectionError.unavailable
        }
        let film = Film(remoteURL: invite.mediaURL, title: initial.state.title, sourceName: viaSharePlay ? "Original Movie SharePlay" : "Movie Share")
        guard isAllowedForActiveProfile(film) else { throw MovieStreamGuest.ConnectionError.unavailable }
        if viaSharePlay { playback?.close() }
        previewPreloader?.cancel()
        let player = Playback(film: film, offset: 0, subtitle: nil) { [weak self] event, _ in
            guard let self, ["end", "stop", "error", "cancel"].contains(event) else { return }
            self.playback = nil
            if viaSharePlay { self.directMovieSharePlay.guestPlaybackClosed() }
            if event == "error" { NSApp.presentError(MovieStreamGuest.ConnectionError.unavailable) }
        }
        player.isDirectMovieShareGuest = viaSharePlay
        player.followMovieStream(guest, initialPosition: initial.state.position(estimatedLatency: initial.latency))
        playback = player
    }

    func playStream(url: URL, title: String = "") {
        let film = Film(remoteURL: url, title: title.isEmpty ? url.lastPathComponent : title, sourceName: "Stream")
        if !films.contains(film) {
            films.insert(film, at: 0)
        }
        play(film)
    }

    private func enqueueFinderSiblings(after fileURL: URL) {
        let dir = fileURL.deletingLastPathComponent()
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let videos = items
            .filter {
                (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && extensions.contains($0.pathExtension.lowercased())
                && !Film.isExtraFile($0)
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard let idx = videos.firstIndex(where: { $0.standardizedFileURL == fileURL.standardizedFileURL }),
              idx + 1 < videos.count else { return }
        let upcoming = videos[(idx + 1)...].prefix(12).map { Film($0) }
        enqueueCollection(Array(upcoming))
    }

    func openDropped(urls: [URL]) {
        var firstPlaylistItem: Film?
        let playlistFiles = urls.filter { $0.isFileURL && PlaylistFile.extensions.contains($0.pathExtension.lowercased()) }
        for url in playlistFiles {
            do {
                let imported = try importPlaylist(url)
                if firstPlaylistItem == nil { firstPlaylistItem = imported.first(where: playableInQueue) }
            } catch { NSApp.presentError(error) }
        }
        if playlistFiles.count == urls.count {
            if !playing, let firstPlaylistItem { play(firstPlaylistItem) }
            return
        }
        let media = urls.filter {
            $0.isFileURL && extensions.contains($0.pathExtension.lowercased()) &&
                (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.map { url in films.first(where: { $0.url == url }) ?? Film(url) }.filter(permittedInQueue)
        if media.count > 1 {
            if playback != nil { playback?.close() }
            enqueueCollection(Array(media.dropFirst()))
            play(media[0])
            return
        }
        if urls.count == 1, let only = urls.first, only.isFileURL { enqueueFinderSiblings(after: only) }
        var addedFolder = false
        for url in urls {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDir {
                if BluRayParser.bdmvDirectory(in: url) != nil {
                    let titles = BluRayParser.parseDisc(at: url)
                    if !titles.isEmpty {
                        let discRoot = url.lastPathComponent.uppercased() == "BDMV" ? url.deletingLastPathComponent() : url
                        let film = Film(bluRayRoot: discRoot, titles: titles)
                        guard privateFoldersUnlocked || !isPrivate(film) else { return }
                        if !films.contains(film) { films.insert(film, at: 0) }
                        if playback != nil { playback?.close() }
                        play(film)
                        return
                    }
                }
                if !roots.contains(url.path) {
                    roots.append(url.path)
                    remember(url)
                    addedFolder = true
                }
                continue
            }
            let ext = url.pathExtension.lowercased()
            if ["srt", "ass", "ssa", "vtt", "sub", "idx", "sup"].contains(ext), let activePlayback = playback {
                activePlayback.loadExternalSubtitle(url)
                return
            }
            if extensions.contains(ext) {
                let film = Film(url)
                guard privateFoldersUnlocked || !isPrivate(film) else { return }
                if !films.contains(film) { films.insert(film, at: 0) }
                if playback != nil { playback?.close() }
                play(film)
                return
            }
        }
        if addedFolder { scan() }
    }

    /// Opens a file/folder picker where both folders and video files can be added cleanly.
    func browse() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose folders or video files to add to your Mavlo library."
        var allowed: [UTType] = [.folder, .movie, .video, .audiovisualContent]
        allowed.append(contentsOf: extensions.compactMap { UTType(filenameExtension: $0) })
        panel.allowedContentTypes = allowed
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if !roots.contains(url.path) { roots.append(url.path) }
            remember(url)
        }
        scan()
    }

    /// Dedicated folder-only picker used by Settings → Library → "Add Folder…" so macOS
    /// always allows choosing any folder (including Blu-ray BDMV folders) without greying it out.
    func browseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Folder"
        panel.message = "Choose one or more folders containing your movies, TV shows, or Blu-ray discs."
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if !roots.contains(url.path) { roots.append(url.path) }
            remember(url)
        }
        scan()
    }

    private func remember(_ url: URL) {
        do {
            bookmarks[url.path] = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            message = "Could not remember access to " + url.lastPathComponent
        }
    }

    func remove(_ path: String) {
        active.removeValue(forKey: path)?.stopAccessingSecurityScopedResource()
        roots.removeAll { $0 == path }
        bookmarks.removeValue(forKey: path)
        scan()
    }

    /// Rescans library folders when the app becomes active (debounced so quick app switches stay lightweight).
    func rescanIfNeeded() {
        refreshHardwareSummary()
        guard !playing, (!roots.isEmpty || !servers.isEmpty), Date().timeIntervalSince(lastScan) >= 3 else { return }
        scan()
    }

    private func continuityKey(_ film: Film) -> String {
        var edition = editionName(for: film)
        if let name = edition, movieVersions(for: film).filter({ editionName(for: $0)?.lowercased() == name.lowercased() }).count > 1 {
            edition = nil
        }
        return CloudContinuity.key(fileKey: film.key, mediaID: mediaIdentityKey(for: film),
                                   independent: hasIndependentProgress(film), edition: edition)
    }

    private func cloudRecord(for film: Film) -> CloudFilmRecord {
        CloudFilmRecord(
            progress: progress[film.id] ?? defaults.double(forKey: "resume." + film.key),
            watched: isWatched(film),
            rating: defaults.integer(forKey: "rating." + film.key),
            audioDelay: defaults.double(forKey: "audiodelay." + film.key),
            subDelay: defaults.double(forKey: "subdelay." + film.key),
            updatedAt: max(defaults.double(forKey: "cloudUpdated." + film.key), resumeActivityDate(for: film)),
            watchedAt: isWatched(film) ? lastWatchedDate(for: film) : nil
        )
    }

    private func rememberCloudRecord(_ record: CloudFilmRecord, key: String, film: Film) {
        cloudRecords[key] = record
        if let data = try? JSONEncoder().encode(cloudRecords) {
            defaults.set(data, forKey: "cloudContinuityRecords")
        }
        defaults.set(record.updatedAt, forKey: "cloudUpdated." + film.key)
    }

    @Published private(set) var preferenceSyncStatus = ""
    private var syncingPreferences = false
    private var repeatPreferenceSync = false

    private var canSyncPreferences: Bool {
        activeProfileID == "default" && (defaults.object(forKey: "enableCloudSync") as? Bool ?? true)
    }

    func syncPreferences() async {
        guard canSyncPreferences else { return }
        if syncingPreferences { repeatPreferenceSync = true; return }
        syncingPreferences = true
        defer { syncingPreferences = false }
        repeat {
            repeatPreferenceSync = false
            let before = CloudPreferences.snapshot(defaults)
            let prior = defaults.data(forKey: CloudPreferences.journalKey)
            do {
                let merged = try await CloudSyncManager.shared.exchangePreferences(before, prior: prior)
                guard canSyncPreferences else { return }
                // A user edit made during coordinated iCloud I/O takes priority.
                let current = CloudPreferences.snapshot(defaults)
                var changed = false
                for (key, revision) in merged where current[key] == before[key] && current[key] != revision.value {
                    if let value = revision.value { defaults.set(value.stored, forKey: key) }
                    else { defaults.removeObject(forKey: key) }
                    changed = true
                }
                if current != before { repeatPreferenceSync = true }
                if prior.flatMap({ try? JSONDecoder().decode(CloudPreferences.Journal.self, from: $0) }) != merged {
                    defaults.set(try JSONEncoder().encode(merged), forKey: CloudPreferences.journalKey)
                }
                if changed { LibraryBackup.savePreferences() }
                preferenceSyncStatus = ""
            } catch {
                preferenceSyncStatus = "Preferences are local until iCloud Drive is available."
                return
            }
        } while repeatPreferenceSync && canSyncPreferences
    }

    func syncCloudNow() {
        Task { await syncPreferences() }
        guard activeProfileID == "default" else { return }
        let currentFilms = films
        Task { await syncFromCloud(library: currentFilms) }
    }

    private func pushCloudState(for film: Film) {
        guard activeProfileID == "default", !isPrivate(film),
              defaults.object(forKey: "enableCloudSync") as? Bool ?? true else { return }
        let key = continuityKey(film)
        let snapshot = cloudRecord(for: film)
        let prior = cloudRecords[key] ?? cloudRecords[film.key]
        if let prior, prior.sameState(as: snapshot) { return }
        let record = snapshot.succeeding(prior.map { [$0] } ?? [])
        rememberCloudRecord(record, key: key, film: film)
        Task(priority: .utility) { await CloudSyncManager.shared.push(filmKey: key, record: record) }
    }

    private func applyCloudRecord(_ record: CloudFilmRecord, to film: Film) {
        progress[film.id] = record.progress
        defaults.set(record.progress, forKey: "resume." + film.key)
        defaults.set(record.watched, forKey: "watched." + film.key)
        defaults.set(record.rating, forKey: "rating." + film.key)
        defaults.set(record.audioDelay, forKey: "audiodelay." + film.key)
        defaults.set(record.subDelay, forKey: "subdelay." + film.key)
        let pausedRewatch = record.watched && EpisodeSelection.hasPausedResume(record.progress)
        let savedWatch = defaults.double(forKey: "lastWatched." + film.key)
        let timestamp = record.watchedAt ?? (pausedRewatch && savedWatch > 0 ? savedWatch : record.updatedAt)
        if record.progress > 0 || record.watched {
            defaults.set(timestamp, forKey: "lastWatched." + film.key)
        } else {
            defaults.removeObject(forKey: "lastWatched." + film.key)
        }
        if pausedRewatch {
            defaults.set(record.updatedAt, forKey: "resumeEditedAt." + film.key)
        } else {
            defaults.removeObject(forKey: "resumeEditedAt." + film.key)
        }
        mirrorStateByMediaID(film, progress: record.progress, watched: record.watched,
                             lastWatched: record.watched || record.progress > 0 ? timestamp : 0, rating: record.rating)
        if selected == film { rating = record.rating }
    }

    private func syncFromCloud(library: [Film]) async {
        cloudSyncStatus = await CloudSyncManager.shared.statusLabel()
        guard activeProfileID == "default", defaults.object(forKey: "enableCloudSync") as? Bool ?? true else { return }
        let eligible = library.filter { !isPrivate($0) && isAllowedForActiveProfile($0) }
        let keyed = eligible.map { ($0, continuityKey($0)) }
        let remote = await CloudSyncManager.shared.pullAll(filmKeys: keyed.flatMap { [$0.1, $0.0.key] })
        guard !Task.isCancelled, activeProfileID == "default",
              defaults.object(forKey: "enableCloudSync") as? Bool ?? true else { return }
        var handled = Set<String>()
        for (film, key) in keyed {
            guard !isPrivate(film), playback?.film.id != film.id, !hasPendingWatchState(film),
                  handled.insert(key).inserted else { continue }
            var values = remote[key] ?? remote[film.key] ?? []
            let snapshot = cloudRecord(for: film)
            let previous = cloudRecords[key] ?? cloudRecords[film.key]
            let local = previous ?? (snapshot.updatedAt > 0 || snapshot.progress > 0 || snapshot.watched ||
                snapshot.rating > 0 || snapshot.audioDelay != 0 || snapshot.subDelay != 0 ? snapshot : nil)
            if let local { values.append(local) }
            let heads = CloudContinuity.heads(values)
            cloudConflicts.removeAll { $0.id == key }
            guard !heads.isEmpty else { continue }
            guard let chosen = CloudContinuity.selection(heads) else {
                cloudConflicts.append(CloudContinuityConflict(id: key, title: film.title,
                                                             localIdentity: local?.identity, candidates: heads))
                continue
            }
            let changed = previous?.identity != chosen.identity
            if changed {
                applyCloudRecord(chosen, to: film)
                rememberCloudRecord(chosen, key: key, film: film)
            }
            let needsPublish = !(remote[key] ?? []).contains { $0.identity == chosen.identity } || changed
            if needsPublish {
                await CloudSyncManager.shared.push(filmKey: key, record: chosen)
                guard !Task.isCancelled, activeProfileID == "default" else { return }
            }
        }
    }

    func resolveCloudConflict(_ conflict: CloudContinuityConflict, using candidate: CloudFilmRecord) {
        guard activeProfileID == "default", defaults.object(forKey: "enableCloudSync") as? Bool ?? true,
              let current = cloudConflicts.first(where: { $0.id == conflict.id }),
              current.candidates.contains(where: { $0.identity == candidate.identity }),
              let film = films.first(where: { continuityKey($0) == conflict.id && !isPrivate($0) }),
              playback?.film.id != film.id, !hasPendingWatchState(film) else { return }
        let local = cloudRecords[conflict.id]
        let record = candidate.succeeding(current.candidates + (local.map { [$0] } ?? []))
        applyCloudRecord(record, to: film)
        rememberCloudRecord(record, key: conflict.id, film: film)
        cloudConflicts.removeAll { $0.id == conflict.id }
        Task { await CloudSyncManager.shared.push(filmKey: conflict.id, record: record) }
    }

    private var lastAutomaticTraktPull = Date.distantPast
    private var automaticTraktSession: UUID?
    private var traktPullInProgress = false

    func syncTraktAutomatically() async {
        trakt.flushCompletions()
        guard trakt.connected, !playing, !traktPullInProgress, !films.isEmpty else { return }
        let session = trakt.sessionID
        guard automaticTraktSession != session || Date().timeIntervalSince(lastAutomaticTraktPull) >= 60 else { return }
        automaticTraktSession = session
        lastAutomaticTraktPull = Date()
        traktPullInProgress = true
        defer { traktPullInProgress = false }
        await syncFromTrakt(library: films)
    }

    private func lookupTraktEntry(for film: Film, in snap: TraktHistorySync.Snapshot) -> TraktHistorySync.Entry? {
        let match = info[film.id]
        if let season = film.season, let episode = film.episode {
            if let tmdbID = match?.id ?? film.remoteTMDBID,
               let hit = snap.byEpisodeKey["\(tmdbID):S\(season)E\(episode)"] {
                return hit
            }
            for candidateTitle in [match?.name, match?.title, film.title].compactMap({ $0 }) where !candidateTitle.isEmpty {
                let norm = TraktHistorySync.Snapshot.normalizeTitle(candidateTitle)
                if let hit = snap.byEpisodeTitleKey["\(norm):S\(season)E\(episode)"] {
                    return hit
                }
            }
            return nil
        } else {
            if let tmdbID = match?.id ?? film.remoteTMDBID,
               let hit = snap.byMovieTMDB[tmdbID] {
                return hit
            }
            for candidateTitle in [match?.title, match?.name, film.title].compactMap({ $0 }) where !candidateTitle.isEmpty {
                let norm = TraktHistorySync.Snapshot.normalizeTitle(candidateTitle)
                let yearStr = String((match?.release_date ?? film.year).prefix(4))
                if !yearStr.isEmpty, let hit = snap.byMovieTitle["\(norm)|\(yearStr)"] {
                    return hit
                }
                if let hit = snap.byMovieTitle[norm] {
                    return hit
                }
            }
            return nil
        }
    }

    // Keep the pre-sync date for shelf ordering while resume sync uses the merged date.
    private func storedHomeHistory(_ key: String) -> HomeWatchHistory {
        let date = defaults.double(forKey: pKey("lastWatched.", key))
        if date > 0, let pair = defaults.array(forKey: pKey("traktWatchDates.", key)) as? [Double],
           pair.count == 2, pair[1] == date {
            return HomeWatchHistory(local: pair[0], trakt: date)
        }
        return HomeWatchHistory(local: date)
    }

    func homeHistory(for film: Film) -> HomeWatchHistory {
        var history = storedHomeHistory(film.key)
        if hasPausedResume(film) {
            history.local = max(history.local, defaults.double(forKey: pKey("resumeEditedAt.", film.key)))
        }
        if history.local <= 0, !isGuestProfile, !isPrivate(film), trakt.connected,
           !hasIndependentProgress(film), let snap = traktSnapshot,
           let entry = lookupTraktEntry(for: film, in: snap),
           entry.updatedAt > defaults.double(forKey: pKey("watchResetAt.", film.key)) {
            history.trakt = max(history.trakt, entry.updatedAt)
        }
        return history
    }

    func seriesHomeHistory(_ film: Film, episodes: [Film]) -> HomeWatchHistory {
        if let pass = seriesRewatch(film) { return HomeWatchHistory(local: pass.updatedAt) }
        var history = HomeWatchHistory()
        for episode in episodes { history.include(homeHistory(for: episode)) }
        guard let id = seriesID(film), let counts = seriesSummaries[id]?.counts else { return history }
        let present = Set(episodes.map { "S\($0.season ?? 1)E\($0.episode ?? 0)" })
        let snap = !isGuestProfile && !isPrivate(film) && trakt.connected ? traktSnapshot : nil
        let title = TraktHistorySync.Snapshot.normalizeTitle(info[film.id]?.name ?? film.title)
        for (season, count) in counts where count > 0 {
            for number in 1...count {
                let key = "S\(season)E\(number)"
                guard !present.contains(key) else { continue }
                history.include(storedHomeHistory("tmdb.tv.\(id).\(key)"))
                let entry = snap?.byEpisodeKey["\(id):\(key)"] ?? snap?.byEpisodeTitleKey[title + ":" + key]
                history.trakt = max(history.trakt, entry?.updatedAt ?? 0)
            }
        }
        return history
    }

    private func applyTraktSnapshot(_ snap: TraktHistorySync.Snapshot, to film: Film) {
        guard !isPrivate(film), isAllowedForActiveProfile(film), playback?.film.id != film.id else { return }
        let entry = lookupTraktEntry(for: film, in: snap)
        let confirmedBeforeSnapshot = trakt.confirmedWatch(for: film.key)
        let localTS = defaults.double(forKey: pKey("lastWatched.", film.key))
        let movie = film.episode == nil
        let complete = movie ? snap.moviesComplete : snap.episodesComplete
        let activity = movie ? snap.moviesActivity : snap.episodesActivity
        if entry?.watched == true, let stamp = entry?.watchedAt, complete || !movie {
            trakt.recordConfirmedWatch(for: film.key, at: stamp)
        }
        let pending = hasPendingWatchState(film) || trakt.hasPendingCompletion(for: film)
        if TraktWatchReconciliation.shouldRemove(localWatched: isWatched(film),
            localDate: localTS, remoteWatched: entry?.watched == true, completeHistory: complete,
            confirmedAt: trakt.confirmedWatch(for: film.key), remoteActivity: activity,
            matchedIdentity: mediaIdentityKey(for: film) != nil, pending: pending,
            independent: hasIndependentProgress(film), snapshotStartedAt: snap.startedAt) {
            let remaining = entry?.progress.map { min(94.9, max(0, $0)) } ?? 0
            progress[film.id] = remaining
            defaults.set(remaining, forKey: pKey("resume.", film.key))
            defaults.set(false, forKey: pKey("watched.", film.key))
            defaults.removeObject(forKey: pKey("lastWatched.", film.key))
            mirrorStateByMediaID(film, progress: remaining, watched: false, lastWatched: 0)
            trakt.forgetConfirmedWatch(for: film.key)
            pushCloudState(for: film)
        }
        guard let entry else { return }
        let localProg = progress[film.id] ?? defaults.double(forKey: pKey("resume.", film.key))
        let localActivity = max(localTS, defaults.double(forKey: pKey("resumeEditedAt.", film.key)))
        let shouldAdoptProgress = localActivity <= 0 || entry.updatedAt > localActivity + 5.0 || (localProg <= 0.5 && entry.updatedAt >= localTS && (entry.progress != nil || entry.watched))

        let continuityDate = activeProfileID == "default" ? cloudRecords[continuityKey(film)]?.updatedAt ?? 0 : 0
        let resetAt = defaults.double(forKey: pKey("watchResetAt.", film.key))
        let repairsEarlyClear = entry.watched && (entry.watchedAt ?? 0) > 0
            && TraktWatchReconciliation.repairsEarlyClear(watchedAt: entry.watchedAt ?? 0,
                confirmedAt: confirmedBeforeSnapshot, cloudDate: continuityDate, localProgress: localProg,
                localWatched: isWatched(film), localResetAt: resetAt)
        if !hasIndependentProgress(film), !hasPendingWatchState(film), !trakt.hasPendingCompletion(for: film), shouldAdoptProgress,
           entry.updatedAt >= resetAt,
           continuityDate <= 0 || entry.updatedAt > continuityDate || repairsEarlyClear {
            func saveWatchDate() {
                guard entry.updatedAt > localTS else { return }
                let dates = [storedHomeHistory(film.key).local, entry.updatedAt]
                defaults.set(dates, forKey: pKey("traktWatchDates.", film.key))
                if let mid = mediaIdentityKey(for: film) {
                    defaults.set(dates, forKey: pKey("traktWatchDates.", mid))
                }
                defaults.set(entry.updatedAt, forKey: pKey("lastWatched.", film.key))
            }
            if let p = entry.progress, !entry.watched || entry.updatedAt > (entry.watchedAt ?? entry.updatedAt),
               p > 0.5 && p < 95.0 {
                if entry.watched {
                    defaults.set(true, forKey: pKey("watched.", film.key))
                    let completed = max(localTS, entry.watchedAt ?? 0)
                    defaults.set(completed, forKey: pKey("lastWatched.", film.key))
                    defaults.set(entry.updatedAt, forKey: pKey("resumeEditedAt.", film.key))
                    mirrorStateByMediaID(film, progress: p, watched: true, lastWatched: completed)
                } else {
                    saveWatchDate()
                }
                progress[film.id] = p
                defaults.set(p, forKey: pKey("resume.", film.key))
            } else if entry.watched {
                defaults.removeObject(forKey: pKey("resumeEditedAt.", film.key))
                progress[film.id] = 100.0
                defaults.set(100.0, forKey: pKey("resume.", film.key))
                defaults.set(true, forKey: pKey("watched.", film.key))
                mirrorStateByMediaID(film, progress: 100, watched: true, lastWatched: max(localTS, entry.updatedAt))
                saveWatchDate()
                if repairsEarlyClear { pushCloudState(for: film) }
            }
        }

        // A later playback timestamp must never revive an earlier rating.
        let editedAt = max(resetAt, defaults.double(forKey: pKey("ratingEditedAt.", film.key)))
        if let r = entry.rating, r > 0, editedAt == 0 || (entry.ratedAt ?? 0) > editedAt {
            let localRating = defaults.integer(forKey: pKey("rating.", film.key))
            if localRating == 0 || (entry.ratedAt ?? 0) > max(editedAt, localTS) {
                defaults.set(r, forKey: pKey("rating.", film.key))
                if selected == film { rating = r }
            }
        }
    }

    private func syncFromTrakt(library: [Film]) async {
        guard !isGuestProfile, trakt.connected, !library.isEmpty else { return }
        let clientID = defaults.string(forKey: "client") ?? ""
        let session = trakt.sessionID
        guard !clientID.isEmpty, let token = try? await trakt.access(),
              session == trakt.sessionID, !Task.isCancelled else { return }
        async let histTask = TraktHistorySync.shared.fetch(clientID: clientID, rawOAuth: token)
        async let wlTask = trakt.fetchWatchlistTMDBIDs(token: token)
        let (snap, wl) = await (histTask, wlTask)
        guard session == trakt.sessionID, !Task.isCancelled else { return }
        traktWatchlistTMDB = wl
        if let snap {
            traktSnapshot = snap
            for film in library {
                applyTraktSnapshot(snap, to: film)
            }
        }
    }

    private var preferredCopies = [String: Film]()

    private func bestCopies(_ candidates: [Film]) async -> [Film] {
        let identities = candidates.map { film in
            MovieEditionIdentity(key: film.id, title: film.title, year: film.year,
                tmdbID: info[film.id]?.id ?? Artwork.manualMatchID(for: film) ?? film.remoteTMDBID)
        }
        let episodeIDsForGrouping = Set(candidates.filter { $0.episode != nil }.map(\.id))
        let groups = MovieEditionIdentity.groups(for: identities.filter { item in
            episodeIDsForGrouping.contains(item.key) == false
        }).merging(MovieEditionIdentity.groups(for: identities.filter { episodeIDsForGrouping.contains($0.key) })) { a, _ in a }
        let buckets = Dictionary(grouping: candidates) { film in
            let media = film.episode.map { "tv|\(film.season ?? 1)|\($0)" } ?? "movie"
            return "\(media)|\(groups[film.id] ?? film.id)|\(isPrivate(film))|\(editionName(for: film)?.lowercased() ?? "")"
        }
        var aliases = [String: Film]()
        for copies in buckets.values where copies.count > 1 {
            var best: (film: Film, rank: CopyQuality)?
            for film in copies.sorted(by: { $0.id < $1.id }) {
                guard !Task.isCancelled else { return [] }
                let name = film.url.lastPathComponent
                var width = CopyQuality.estimatedWidth(name)
                var bytes = 0
                if !film.isRemote {
                    bytes = (try? film.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if let crop = await Letterbox.shared.cached(for: film) { width = crop.width }
                    else if let video = await Letterbox.shared.probeVideoInfo(film.url) { width = video.width }
                }
                let rank = CopyQuality(available: playableInQueue(film), width: width,
                    remux: name.localizedCaseInsensitiveContains("remux"), bytes: bytes, local: !film.isRemote)
                if best == nil || rank > best!.rank { best = (film, rank) }
            }
            if let best {
                for copy in copies where copy.id != best.film.id { aliases[copy.id] = best.film }
            }
        }
        guard !Task.isCancelled else { return [] }
        preferredCopies = aliases
        return candidates.filter { aliases[$0.id] == nil }
    }

    private func revealScannedLibrary(_ scanned: [Film]) async {
        if !pendingTrash.isEmpty { rescanAfterTrash = true; return }
        let hidden = Set(defaults.stringArray(forKey: "hiddenServerTitles") ?? [])
        let legacyHiddenURLs = hidden.filter { $0.contains("://") }
        let legacyHiddenKeys = Set(legacyHiddenURLs.map(ServerCatalogueTitle.hash))
        let legacyHiddenResources = Set(legacyHiddenURLs.map { ServerCatalogue.endpointKey(kind: "stream", address: $0) })
        var seen = Set<String>()
        let candidates = scanned.filter { film in
            (!film.isRemote || (!hidden.contains(film.id) && !legacyHiddenKeys.contains(film.key)
                && !legacyHiddenResources.contains(ServerCatalogue.endpointKey(kind: "stream", address: film.url.absoluteString))))
                && seen.insert(film.id).inserted
        }
        let library = await bestCopies(candidates)
        guard !Task.isCancelled else { return }
        if !pendingTrash.isEmpty { rescanAfterTrash = true; return }
        let previousID = selected.flatMap { preferredCopies[$0.id]?.id ?? $0.id }
        let previousOfflineIDs = Set(films.filter(\.isCataloguePlaceholder).map(\.id))
        let previousFilms = films
        films = library
        discardFinishedRewatches(in: library, previous: previousFilms)
        if previousOfflineIDs != Set(library.filter(\.isCataloguePlaceholder).map(\.id)) { generation += 1 }
        markIndependentMovieVersions()
        progress = Dictionary(uniqueKeysWithValues: library.map { ($0.id, defaults.double(forKey: pKey("resume.", $0.key))) })
        let last = defaults.string(forKey: "last")
        let legacyLastKey = last.map(ServerCatalogueTitle.hash)
        select(library.first(where: { $0.id == previousID })
            ?? library.first(where: { $0.id == last || legacyLastKey == $0.key })
            ?? library.first)
        initialScanDone = true
    }

    private var pendingTrash = Set<String>()
    private var rescanAfterTrash = false

    func scan() {
        if !pendingTrash.isEmpty { rescanAfterTrash = true; return }
        lastScan = Date()
        refreshHardwareSummary()
        scanner?.cancel()
        var paths = [String]()
        var locations = roots
        for path in roots {
            var stale = false
            let url: URL
            if let data = bookmarks[path] {
                guard let resolved = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting],
                                              relativeTo: nil, bookmarkDataIsStale: &stale) else { continue }
                url = resolved
            } else {
                url = URL(fileURLWithPath: path)
            }
            if active[path] == nil && url.startAccessingSecurityScopedResource() { active[path] = url }
            if stale || bookmarks[path] == nil || url.path != path {
                if FileManager.default.isReadableFile(atPath: url.path) {
                    remember(url)
                    if url.path != path, bookmarks[url.path] != nil {
                        if privateFolders.remove(path) != nil {
                            privateFolders.insert(url.path)
                            defaults.set(Array(privateFolders).sorted(), forKey: "privateFolders")
                        }
                        locations = locations.map { $0 == path ? url.path : $0 }
                        bookmarks.removeValue(forKey: path)
                        active[url.path] = active.removeValue(forKey: path)
                    }
                }
            }
            paths.append(url.path)
        }
        roots = Array(Set(locations)).sorted()
        defaults.set(roots, forKey: "roots")
        defaults.set(bookmarks, forKey: "libraryBookmarks")
        LibrarySetup.save()
        let activePaths = privateFoldersUnlocked ? paths : paths.filter { !privateFolders.contains($0) }
        folderWatcher.watch(paths: activePaths) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.playing else { return }
                self.scan()
            }
        }
        let protectedRoots = privateFoldersUnlocked ? [] : privateFolders
        let configuredServers = servers
        scanner = Task {
            let local = await Task.detached { Film.scan(activePaths, excluding: protectedRoots) }.value
            guard !Task.isCancelled else { return }
            var remote = [Film]()
            var unreachable = Set<UUID>()
            let tracked = defaults.dictionary(forKey: "trackedFilmKeys") as? [String: String] ?? [:]
            let legacyKeys = Dictionary(tracked.compactMap { key, address -> (String, String)? in
                guard address.hasPrefix("http://") || address.hasPrefix("https://") else { return nil }
                return (ServerCatalogue.endpointKey(kind: "stream", address: address), key)
            }, uniquingKeysWith: { first, _ in first })
            let cached = Dictionary(uniqueKeysWithValues: configuredServers.filter(\.supportsOfflineCatalogue).map { server in
                (server.id, serverCatalogue.load(serverID: server.id, endpointKey: server.catalogueEndpointKey))
            })

            // Reveal local media and persisted remote titles before waiting on server timeouts.
            if !initialScanDone {
                let placeholders = cached.flatMap { serverID, titles in
                    titles.map { Film(catalogue: $0, serverID: serverID) }
                }
                let matches = await Task.detached(priority: .utility) {
                    placeholders.compactMap { film in Artwork.cachedMatch(for: film).map { (film.id, $0) } }
                }.value
                guard !Task.isCancelled else { return }
                info.merge(Dictionary(matches, uniquingKeysWith: { first, _ in first })) { current, _ in current }
                unreachableServerIDs = Set(cached.filter { !$0.value.isEmpty }.keys)
                await revealScannedLibrary(local + placeholders)
            }

            for server in configuredServers {
                let fetched = try? await MediaServerClient.shared.fetchFilms(from: server)
                guard !Task.isCancelled else { return }
                if let fetched {
                    let priorKeys = Dictionary(uniqueKeysWithValues: (cached[server.id] ?? []).map { ($0.itemID, $0.mediaKey) })
                    let stable = fetched.map { film in
                        guard let item = film.remoteItemID,
                              let key = priorKeys[item] ?? OfflineDownloads.shared.entry(serverID: server.id, itemID: item)?.title.mediaKey
                                  ?? legacyKeys[ServerCatalogue.endpointKey(kind: "stream", address: film.url.absoluteString)]
                        else { return film }
                        return film.preservingMediaKey(key)
                    }
                    retainedServerCatalog[server.id] = stable
                    if server.supportsOfflineCatalogue {
                        if server.supportsWatchSync {
                            let scope = server.watchScope
                            let downloads = OfflineDownloads.shared
                            for title in downloads.entries.map(\.title) where title.serverID == server.id && title.watchScope == nil {
                                if let original = fetched.first(where: { $0.remoteItemID == title.itemID }) {
                                    downloads.bindLegacyWatchScope(scope, itemID: title.itemID, verifiedMediaKey: original.key)
                                }
                            }
                        }
                        try? serverCatalogue.save(stable.compactMap(\.catalogueTitle), serverID: server.id,
                                                  endpointKey: server.catalogueEndpointKey)
                    }
                    remote.append(contentsOf: stable)
                } else {
                    unreachable.insert(server.id)
                    if server.supportsOfflineCatalogue {
                        let titles = retainedServerCatalog[server.id]?.compactMap(\.catalogueTitle) ?? cached[server.id] ?? []
                        remote.append(contentsOf: titles.map { Film(catalogue: $0, serverID: server.id) })
                    } else {
                        remote.append(contentsOf: retainedServerCatalog[server.id] ?? [])
                    }
                }
            }
            guard !Task.isCancelled else { return }
            unreachableServerIDs = unreachable
            await revealScannedLibrary(local + remote)
            for server in configuredServers where server.supportsWatchSync {
                flushServerWatch(server)
            }
            let library = films
            if let activeSelection = selected {
                await metadata(activeSelection)
            }
            await syncFromCloud(library: library)
            await syncFromTrakt(library: library)
            cleanupRemovedMedia(keeping: local + remote, scannedPaths: paths)
            SpotlightIndexer.index(films: library.filter { !isPrivate($0) }, info: info)
            prewarmLibraryPreviews()
        }
    }

    /// Wipes all cached artwork, metadata, letterbox crops, scrubbing thumbnails, downloaded subtitles,
    /// per-movie audio/subtitle delays & styles, and UserDefaults records for any removed title.
    func purgeData(for filmKeys: [String], filmIDs: [String] = []) {
        guard !filmKeys.isEmpty else { return }
        let keySet = Set(filmKeys)
        let fm = FileManager.default

        for key in keySet {
            for prefix in ["resume.", "duration.", "rating.", "ratingEditedAt.", "watched.", "lastWatched.", "resumeEditedAt.", "traktWatchDates.", "cloudUpdated.",
                           "audio.", "sub.", "subdelay.", "subdelaymap.", "subsynced.", "audiodelay.",
                           "subMode.", "subSize.", "subPosScreen.", "subPosPicture.", "subBackdrop.", "bookmarks."] {
                defaults.removeObject(forKey: prefix + key)
            }
            try? fm.removeItem(at: cache.appendingPathComponent(key + ".jpg"))
            try? fm.removeItem(at: cache.appendingPathComponent(key + "-ratings.json"))
            try? fm.removeItem(at: cache.appendingPathComponent("episode-ui-" + key))
            try? fm.removeItem(at: MovieSceneCropScanner.cachePath(in: cache, key: key))
            for ver in ["bars9-", "bars8-", "bars7-", "bars6-"] {
                try? fm.removeItem(at: cache.appendingPathComponent("\(ver)\(key).json"))
            }
        }

        if let entries = try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil) {
            for url in entries {
                let name = url.lastPathComponent
                for key in keySet {
                    if name.hasPrefix("thumbs-\(key)-") || name.hasPrefix("osub-\(key)-") {
                        try? fm.removeItem(at: url)
                        break
                    }
                }
            }
        }

        for id in filmIDs {
            info.removeValue(forKey: id)
            progress.removeValue(forKey: id)
            if defaults.string(forKey: "last") == id {
                defaults.removeObject(forKey: "last")
            }
        }
        SpotlightIndexer.remove(ids: filmIDs)

        var tracked = defaults.dictionary(forKey: "trackedFilmKeys") as? [String: String] ?? [:]
        for key in keySet { tracked.removeValue(forKey: key) }
        defaults.set(tracked, forKey: "trackedFilmKeys")
    }

    /// Detects files that disappeared from accessible watched folders and purges their orphaned app data
    /// while safely sparing titles on temporarily disconnected external drives.
    private func cleanupRemovedMedia(keeping current: [Film], scannedPaths: [String]) {
        let fm = FileManager.default
        let activeKeys = Set(current.map(\.key)).union(OfflineDownloads.shared.entries.map { $0.title.mediaKey })
        var tracked = defaults.dictionary(forKey: "trackedFilmKeys") as? [String: String] ?? [:]
        var removedKeys = [String]()
        var removedIDs = [String]()

        for (key, path) in tracked where !activeKeys.contains(key) {
            let isLocal = path.hasPrefix("/")
            if !isLocal {
                // A missing remote item during an unsuccessful scan is not a deletion.
                if !unreachableServerIDs.isEmpty { continue }
                removedKeys.append(key)
                removedIDs.append(path)
                continue
            }
            let parentMounted = scannedPaths.contains { path.hasPrefix($0) && fm.fileExists(atPath: $0) }
            let stillInRoots = roots.contains { path.hasPrefix($0) }
            if parentMounted || !stillInRoots {
                if !fm.fileExists(atPath: path) || !stillInRoots {
                    removedKeys.append(key)
                    removedIDs.append(path)
                }
            }
        }

        for film in current {
            tracked[film.key] = film.id
        }
        for key in removedKeys { tracked.removeValue(forKey: key) }
        defaults.set(tracked, forKey: "trackedFilmKeys")

        if !removedKeys.isEmpty {
            purgeData(for: removedKeys, filmIDs: removedIDs)
        }
    }

    /// Moves one or more local movies/episodes/BDMV folders to macOS Trash and wipes all associated Mavlo data.
    func restoreHiddenServerTitles() {
        defaults.removeObject(forKey: "hiddenServerTitles")
        scan()
    }

    func localTrashTarget(for film: Film) -> URL {
        film.localTrashTarget(protectedPaths: Set(roots).union(privateFolders))
    }

    func trashConfirmationMessage(for film: Film) -> String {
        let target = localTrashTarget(for: film)
        if target.hasDirectoryPath || film.isBluRayDisc || film.isDVDDisc {
            return "The folder “\(target.lastPathComponent)” and its contents will move to your Mac’s Trash."
        }
        return "The file “\(target.lastPathComponent)” will move to your Mac’s Trash."
    }

    func deleteFilms(_ targets: [Film], onTrash: (Set<String>) -> TimeInterval = { _ in 0 }) {
        var moved = Set<String>()
        guard !targets.isEmpty else { return }
        let fm = FileManager.default
        var trashed = [Film]()
        var hidden = Set(defaults.stringArray(forKey: "hiddenServerTitles") ?? [])

        for film in targets {
            if playback?.film == film { playback?.close() }
            if film.isRemote {
                hidden.insert(film.id)
                continue
            }
            let targetURL = localTrashTarget(for: film)
            if targetURL.isFileURL && fm.fileExists(atPath: targetURL.path) {
                do {
                    try fm.trashItem(at: targetURL, resultingItemURL: nil)
                    moved.insert(film.id)
                    trashed.append(film)
                } catch {
                    message = "Could not move \"\(film.title)\" to Trash: \(error.localizedDescription)"
                }
            } else {
                trashed.append(film)
            }
        }


        defaults.set(hidden.sorted(), forKey: "hiddenServerTitles")
        let previousFilms = films
        films.removeAll { hidden.contains($0.id) }
        discardFinishedRewatches(in: films, previous: previousFilms)
        if let selected, hidden.contains(selected.id) { select(films.first) }
        guard !trashed.isEmpty else { return }
        let removedIDs = Set(trashed.map(\.id))
        let delay = moved.isEmpty ? 0 : onTrash(moved)
        if delay > 0 {
            pendingTrash.formUnion(removedIDs)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self, trashed] in
                withAnimation(.smooth(duration: 0.32)) {
                    finishTrash(trashed, removedIDs: removedIDs)
                }
                pendingTrash.subtract(removedIDs)
                if pendingTrash.isEmpty && rescanAfterTrash {
                    rescanAfterTrash = false
                    scan()
                }
            }
        } else {
            finishTrash(trashed, removedIDs: removedIDs)
        }
    }

    private func finishTrash(_ trashed: [Film], removedIDs: Set<String>) {
        if preferredCopies.values.contains(where: { removedIDs.contains($0.id) }) { scan() }
        purgeData(for: trashed.map(\.key), filmIDs: Array(removedIDs))
        let previousFilms = films
        films.removeAll { removedIDs.contains($0.id) }
        discardFinishedRewatches(in: films, previous: previousFilms)
        if let current = selected, removedIDs.contains(current.id) {
            select(films.first)
        }
    }

    func resetProgress(for film: Film) {
        defaults.set(Date().timeIntervalSinceReferenceDate, forKey: pKey("watchResetAt.", film.key))
        trakt.cancelPendingCompletion(for: film)
        let wasRated = personalRating(for: film) > 0
        defaults.removeObject(forKey: pKey("rating.", film.key))
        mirrorStateByMediaID(film, progress: nil, watched: nil, lastWatched: nil, rating: 0)
        if selected == film { rating = 0 }
        if completionRating?.id == film.id { completionRating = nil }
        if !isGuestProfile { trakt.removeWatchHistory(for: film, match: info[film.id], clearRating: wasRated) }
        progress[film.id] = 0
        defaults.removeObject(forKey: pKey("resume.", film.key))
        defaults.removeObject(forKey: pKey("resumeEditedAt.", film.key))
        defaults.removeObject(forKey: pKey("watched.", film.key))
        defaults.removeObject(forKey: pKey("lastWatched.", film.key))
        defaults.removeObject(forKey: pKey("traktWatchDates.", film.key))
        if !hasIndependentProgress(film), let mid = mediaIdentityKey(for: film) {
            defaults.removeObject(forKey: pKey("resume.", mid))
            defaults.removeObject(forKey: pKey("watched.", mid))
            defaults.removeObject(forKey: pKey("lastWatched.", mid))
            defaults.removeObject(forKey: pKey("traktWatchDates.", mid))
        }
        queueServerWatch(film, event: .reset, progress: 0)
        pushCloudState(for: film)
    }

    func toggleWatched(for film: Film) {
        if isWatched(film) {
            resetProgress(for: film)
        } else {
            let ts = Date().timeIntervalSinceReferenceDate
            progress[film.id] = 100
            defaults.set(100.0, forKey: pKey("resume.", film.key))
            defaults.set(true, forKey: pKey("watched.", film.key))
            defaults.set(ts, forKey: pKey("lastWatched.", film.key))
            mirrorStateByMediaID(film, progress: 100.0, watched: true, lastWatched: ts)
            if !isGuestProfile {
                trakt.send(film, info[film.id], event: "stop", progress: 100)
            }
            queueServerWatch(film, event: .watched, progress: 100)
            pushCloudState(for: film)
        }
    }

    func lastWatchedDate(for film: Film) -> Double {
        defaults.double(forKey: pKey("lastWatched.", film.key))
    }

    func recentFilms(limit: Int = 3) -> [Film] {
        films
            .filter { lastWatchedDate(for: $0) > 0 }
            .sorted { lastWatchedDate(for: $0) > lastWatchedDate(for: $1) }
            .prefix(limit)
            .map { $0 }
    }

    func applyCustomArtwork(for film: Film, poster: String? = nil, backdrop: String? = nil, logo: String? = nil) {
        guard let match = info[film.id] else { return }
        Artwork.saveCustomArtwork(for: film, matchID: match.id, poster: poster, backdrop: backdrop, logo: logo)

        var updated = info
        updated[film.id] = Artwork.applyingCustomArtwork(to: match, for: film)
        if film.episode != nil, match.id > 0 {
            for episode in films where episode.episode != nil && episode.id != film.id {
                if let siblingMatch = info[episode.id], siblingMatch.id == match.id {
                    updated[episode.id] = Artwork.applyingCustomArtwork(to: siblingMatch, for: episode)
                }
            }
        }
        info = updated
        generation += 1
    }

    var canChangeMetadataMatch: Bool {
        !isGuestProfile && activeProfile.effectiveMaturity == .all
    }

    func setMetadataMatch(_ match: Match, for film: Film) async throws {
        guard canChangeMetadataMatch, privateFoldersUnlocked || !isPrivate(film) else {
            throw APIError(message: "The active profile can’t edit this match.")
        }
        try await Artwork.shared.pinMatch(match, for: film)
        refreshMetadataView(for: film)
    }

    func showMatchEpisodes(for film: Film) -> [Film] {
        guard canChangeMetadataMatch, film.episode != nil else { return [] }
        let identity = TVMatchIdentity(title: film.title, year: film.year, season: film.season, episode: film.episode,
                                       serverID: film.remoteServerID, seriesID: film.remoteSeriesID)
        return films.filter {
            TVMatchIdentity(title: $0.title, year: $0.year, season: $0.season, episode: $0.episode,
                            serverID: $0.remoteServerID, seriesID: $0.remoteSeriesID).belongs(to: identity)
                && isAllowedForActiveProfile($0) && (privateFoldersUnlocked || !isPrivate($0))
        }.sorted {
            if $0.season != $1.season { return ($0.season ?? 0) < ($1.season ?? 0) }
            if $0.episode != $1.episode { return ($0.episode ?? 0) < ($1.episode ?? 0) }
            return $0.id < $1.id
        }
    }

    func setShowMetadataMatch(_ match: Match, for film: Film, confirmedEpisodes: [Film]) async throws {
        let current = showMatchEpisodes(for: film)
        guard current.count > 1, Set(current.map(\.key)) == Set(confirmedEpisodes.map(\.key)),
              current.contains(film) else {
            throw APIError(message: "The available episodes changed. Review the show match again.")
        }
        try await Artwork.shared.pinShowMatch(match, for: current)
        for episode in current {
            info.removeValue(forKey: episode.id)
            unmatchedIDs.remove(episode.id)
        }
        generation += 1
        if let selected, current.contains(selected) {
            Task { await metadata(selected) }
        }
    }

    func resetMetadataMatch(for film: Film) async {
        guard canChangeMetadataMatch, privateFoldersUnlocked || !isPrivate(film) else { return }
        await Artwork.shared.resetPinnedMatch(for: film)
        refreshMetadataView(for: film)
    }

    private func refreshMetadataView(for film: Film) {
        info.removeValue(forKey: film.id)
        unmatchedIDs.remove(film.id)
        generation += 1
        Task { await metadata(film) }
    }

    func refreshMetadata(for film: Film) {
        let fm = FileManager.default
        try? fm.removeItem(at: cache.appendingPathComponent(film.key + "-ratings.json"))
        try? fm.removeItem(at: film.frame)
        refreshMetadataView(for: film)
    }

    func openFromSpotlight(id: String) {
        guard let film = films.first(where: { $0.id == id }), isAllowedForActiveProfile(film),
              privateFoldersUnlocked || !isPrivate(film) else { return }
        select(film)
        if !playing { play(film) }
    }

    func openDeepLink(url: URL) {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let items = comps.queryItems ?? []
        if let path = items.first(where: { $0.name == "path" })?.value, !path.isEmpty {
            let target = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: target.path) {
                openDropped(urls: [target])
                return
            }
        }
        if let stream = items.first(where: { $0.name == "url" })?.value, let streamURL = URL(string: stream) {
            playStream(url: streamURL)
            return
        }
        if let id = items.first(where: { $0.name == "id" })?.value, !id.isEmpty {
            openFromSpotlight(id: id)
        }
    }

    func prewarmLibraryPreviews() {
        previewPreloader?.cancel()
        guard !playing else { return }
        let queue = films.filter { !$0.isRemote }
        guard !queue.isEmpty else { return }
        previewPreloader = Task(priority: .background) { [weak self] in
            let prioritized: [Film]
            if let current = self?.selected {
                prioritized = [current] + queue.filter { $0 != current }
            } else {
                prioritized = queue
            }
            for film in prioritized {
                guard !Task.isCancelled, self?.playing == false else { return }
                if defaults.double(forKey: "duration." + film.key) <= 0 {
                    _ = await Artwork.shared.duration(film)
                }
                guard !Task.isCancelled, self?.playing == false else { return }
                await ThumbnailPreviewer.shared.prewarmFromLibrary(film: film)
            }
        }
    }

    func select(_ film: Film?) {
        if let film, !isAllowedForActiveProfile(film) || (!privateFoldersUnlocked && isPrivate(film)) { return }
        let selectionChanged = selected?.id != film?.id
        selected = film
        rating = film.map { defaults.integer(forKey: pKey("rating.", $0.key)) } ?? 0
        guard selectionChanged else { return }
        selectedCropPreloader?.cancel()
        guard let film, film.url.isFileURL, !film.isBluRayDisc, !film.isDVDDisc,
              !defaults.bool(forKey: "keepBlackBars"), !playing else { return }
        let path = MovieSceneCropScanner.cachePath(in: cache, key: film.key)
        let duration = defaults.double(forKey: "duration." + film.key)
        let percent = progress[film.id] ?? defaults.double(forKey: pKey("resume.", film.key))
        let resumeTime = percent < 95 ? duration * percent / 100 : 0
        selectedCropPreloader = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            while !Task.isCancelled, self?.playing == false, self?.selected?.id == film.id {
                guard let map = await MovieSceneCropScanner.shared.scan(source: film.url, at: path,
                                                                        position: resumeTime, segmentBudget: 1),
                      !map.isComplete else { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func isWatched(_ film: Film) -> Bool {
        defaults.bool(forKey: pKey("watched.", film.key)) || (progress[film.id] ?? 0) >= 100
    }

    func metadata(_ film: Film) async {
        guard info[film.id] == nil, !unmatchedIDs.contains(film.id) else { return }
        let token = Vault.read("tmdb")

        do {
            let hit = try await Artwork.shared.match(film, token: token)
            if let hit {
                guard !Task.isCancelled, Artwork.manualMatchID(for: film).map({ $0 == hit.id }) ?? true else { return }
                info[film.id] = Artwork.applyingCustomArtwork(to: hit, for: film)
                unmatchedIDs.remove(film.id)
                if film.episode == nil { markIndependentMovieVersions() }
                restoreStateFromMediaIDIfNeeded(film, match: hit)
                if selected?.id == film.id, !playing, activeProfileID == "default",
                   continuityKey(film) != film.key {
                    Task { await syncFromCloud(library: [film]) }
                }
                if let snap = traktSnapshot {
                    applyTraktSnapshot(snap, to: film)
                }
                if !isPrivate(film) { SpotlightIndexer.index(films: [film], info: info) }
            } else if !film.isCataloguePlaceholder {
                unmatchedIDs.insert(film.id)
            }
        } catch {
            if !(error is CancellationError), !Task.isCancelled { message = "TMDB lookup failed. Check your read token and network." }
        }
    }

    func rate(_ film: Film, _ value: Int) {
        guard (0...10).contains(value) else { return }
        let addWatch = value > 0 && !isWatched(film)
        let now = Date().timeIntervalSinceReferenceDate
        objectWillChange.send()
        if selected == film { rating = value }
        // Explicit zero distinguishes a clear from a file with no saved preference.
        defaults.set(value, forKey: pKey("rating.", film.key))
        defaults.set(now, forKey: pKey("ratingEditedAt.", film.key))
        mirrorStateByMediaID(film, progress: nil, watched: nil, lastWatched: nil, rating: value)
        if addWatch {
            progress[film.id] = 100
            defaults.set(100.0, forKey: pKey("resume.", film.key))
            defaults.set(true, forKey: pKey("watched.", film.key))
            defaults.set(now, forKey: pKey("lastWatched.", film.key))
            mirrorStateByMediaID(film, progress: 100, watched: true, lastWatched: now)
            queueServerWatch(film, event: .watched, progress: 100)
        }
        if !isGuestProfile, !isPrivate(film), trakt.connected {
            if addWatch && !trakt.hasPendingCompletion(for: film) {
                trakt.send(film, info[film.id], event: "unknownWatch")
            }
            trakt.send(film, info[film.id], event: "rating", rating: value)
        }
        pushCloudState(for: film)
    }

    /// Finds the next sequential TV episode in the library for seamless binge playback.
    func nextEpisode(after film: Film) -> Film? {
        guard let season = film.season, let episode = film.episode else { return nil }
        let key = film.title.lowercased()
        let sameShow = films.filter { $0.season != nil && $0.episode != nil && $0.title.lowercased() == key }
        if let nextInSeason = sameShow.first(where: { $0.season == season && $0.episode == episode + 1 }) {
            return nextInSeason
        }
        return sameShow
            .filter { ($0.season ?? 0) > season }
            .sorted {
                if ($0.season ?? 0) != ($1.season ?? 0) { return ($0.season ?? 0) < ($1.season ?? 0) }
                return ($0.episode ?? 0) < ($1.episode ?? 0)
            }
            .first
    }

    func playAudioSyncTest() async {
        guard !playing, !preparingAudioSyncTest else { return }
        preparingAudioSyncTest = true
        defer { preparingAudioSyncTest = false }
        let viewer = activeProfileID
        let tool = bundledToolPath("ffmpeg")
        do {
            let url = try await Task.detached(priority: .userInitiated) {
                try AudioSyncCalibration.generate(in: cache, ffmpeg: tool)
            }.value
            guard !Task.isCancelled, !playing, activeProfileID == viewer else { return }
            playback = Playback(film: Film(url), offset: 0, subtitle: nil, isAudioSyncTest: true) { [weak self] event, _ in
                guard let self, ["end", "stop", "error", "cancel"].contains(event) else { return }
                self.playback = nil
                if event == "error" { NSApp.presentError(AudioSyncCalibration.GenerationError.failed) }
            }
        } catch {
            NSApp.presentError(error)
        }
    }

    func play(_ requested: Film, restart: Bool = false, subtitle: URL? = nil, bluRayTitle: BluRayTitle? = nil,
              startingSeriesRewatch: SeriesRewatch? = nil) {
        guard !playing else { return }
        let film = currentServerFilm(preferredCopies[requested.id] ?? requested)
        guard isAllowedForActiveProfile(film), privateFoldersUnlocked || !isPrivate(film) else {
            message = "This title is restricted for the current viewer."
            return
        }
        let downloaded = OfflineDownloads.shared.entry(serverID: film.remoteServerID, itemID: film.remoteItemID)
        let localCopy = film.isRemote ? downloaded.flatMap { offlineFilm($0.title) } : nil
        if film.url.scheme == "mavlo-cloud", localCopy == nil {
            offlinePlaybackNotice = "Download this cloud title from its menu before playing."
            return
        }
        if isServerOffline(film), localCopy == nil {
            offlinePlaybackNotice = "Reconnect to the server or download this title before going offline."
            return
        }
        if film.episode == nil { markIndependentMovieVersions() }
        previewPreloader?.cancel()
        refreshHardwareSummary()
        message = ""
        select(film)
        defaults.set(film.id, forKey: "last")
        let wasQueued = upNextQueue.contains { $0.id == film.id }
        if wasQueued {
            upNextQueue.removeAll { $0.id == film.id }
            if !playedQueue.contains(where: { $0.id == film.id }) { playedQueue.append(film) }
        } else if !restart {
            playedQueue.removeAll()
        }
        let wasAlreadyWatched = isWatched(film)
        let episode = rewatchEpisode(film)
        let available = film.episode == nil ? [] : availableRewatchEpisodes(episodes(for: film))
        let keys = available.map(rewatchEpisode)
        var activePass = seriesRewatch(film, available: available)
        if let stored = storedSeriesRewatch(film), startingSeriesRewatch == nil,
           !wasAlreadyWatched || activePass == nil || !stored.scoped(keys).contains(episode) {
            endSeriesRewatch(film)
            activePass = nil
        }
        var pendingSeriesRewatch = startingSeriesRewatch
        var pass = pendingSeriesRewatch ?? activePass
        var rewatchProgress = pass?.progress(for: episode)
        if rewatchProgress == 100 {
            pass = nil
            rewatchProgress = nil
        }
        let rewatchID = pass?.id
        if pendingSeriesRewatch == nil, var pass, rewatchID != nil {
            pass.advanceCursor(to: episode.season, number: episode.number, available: keys,
                               at: Date().timeIntervalSinceReferenceDate)
            if pass.updatedAt != activePass?.updatedAt { saveSeriesRewatch(pass, for: film) }
        }
        let storedOffset = rewatchProgress ?? progress[film.id] ?? defaults.double(forKey: pKey("resume.", film.key))
        let offset = restart ? 0 : storedOffset
        let oneOff = wasAlreadyWatched && rewatchID == nil
        var committedOneOff = EpisodeSelection.hasPausedResume(offset)
        let lastTS = rewatchID != nil ? (pass?.updatedAt ?? 0) : resumeActivityDate(for: film)
        let resumeRewind: Double = (!restart && EpisodeSelection.hasPausedResume(offset) && lastTS > 0
            && (Date().timeIntervalSinceReferenceDate - lastTS) >= 120) ? 3.0 : 0.0
        let upNext = pendingSeriesRewatch.flatMap {
            rewatchTarget($0, in: available, excluding: film)
        } ?? (pendingSeriesRewatch == nil ? nextPlaybackItem(after: film) : nil)

        let updatePass: (Double, TimeInterval) -> Void = { [weak self] percent, date in
            guard let self, let rewatchID else { return }
            let current = self.availableRewatchEpisodes(self.episodes(for: film)).map(self.rewatchEpisode)
            if var pending = pendingSeriesRewatch {
                guard pending.scoped(current).contains(episode) else { return }
                pending.advanceCursor(to: episode.season, number: episode.number, available: current, at: date)
                pending.record(percent, for: episode, at: date)
                pendingSeriesRewatch = nil
                saveSeriesRewatch(pending.isComplete(for: current) ? nil : pending, for: film)
            } else if var saved = storedSeriesRewatch(film), saved.id == rewatchID,
                      saved.scoped(current).contains(episode),
                      saved.record(percent, for: episode, at: date) {
                saveSeriesRewatch(saved.isComplete(for: current) ? nil : saved, for: film)
            }
        }
        var creditsCompleted = false
        var replayingAfterCredits = false
        var lastServerCheckpoint = Date.distantPast
        var lastCloudCheckpoint = Date.distantPast
        let viewerID = activeProfileID
        let playingDownload = localCopy != nil || film.offlineDownloadID != nil
        let watchScope = playingDownload ? downloaded?.title.watchScope : watchServer(film)?.watchScope
        playback = Playback(
            film: localCopy ?? film,
            match: info[film.id],
            nextEpisode: upNext,
            servers: servers,
            offset: offset,
            resumeRewindSeconds: resumeRewind,
            subtitle: subtitle,
            bluRayTitle: bluRayTitle,
            onPlayNext: { [weak self] next in
                guard let self else { return }
                Task { @MainActor in
                    guard self.activeProfileID == viewerID else { return }
                    guard self.playback?.film.id == (localCopy ?? film).id, self.playableInQueue(next) else { return }
                    self.playback?.close()
                    if rewatchID != nil, !self.upNextQueue.contains(next) {
                        guard let pass = self.seriesRewatch(film),
                              let target = self.rewatchTarget(pass, in: self.availableRewatchEpisodes(self.episodes(for: film)),
                                                              excluding: film) else { return }
                        self.play(target)
                    } else {
                        self.play(next)
                    }
                }
            }
        ) { [weak self] rawEvent, value in
            guard let self, activeProfileID == viewerID else { return }
            let event = rawEvent == "replay" ? "start" : rawEvent
            if rawEvent == "replay" {
                replayingAfterCredits = true
                creditsCompleted = false
                completionRating = nil
            }
            if event == "error" { message = "Playback failed. See playback.log in ~/Library/Caches/Mavlo." }
            if TraktPlaybackPolicy.isCompletedViewing(event: event, progress: value), !creditsCompleted {
                creditsCompleted = true
                if film.episode != nil { completionRating = personalRating(for: film) == 0 ? film : nil }
                if !self.isGuestProfile {
                    WatchStatsStore.shared.recordCompletion(filmKey: film.key, rewatch: wasAlreadyWatched || replayingAfterCredits)
                    WatchStatsStore.shared.flush()
                }
                let ts = Date().timeIntervalSinceReferenceDate
                updatePass(100, ts)
                defaults.removeObject(forKey: pKey("resumeEditedAt.", film.key))
                progress[film.id] = 100
                defaults.set(100.0, forKey: pKey("resume.", film.key))
                defaults.set(true, forKey: pKey("watched.", film.key))
                defaults.set(ts, forKey: pKey("lastWatched.", film.key))
                mirrorStateByMediaID(film, progress: 100.0, watched: true, lastWatched: ts)
                if !isGuestProfile {
                    trakt.send(film, info[film.id], event: "stop", progress: 100)
                    if activeProfileID == "default" {
                        self.pushCloudState(for: film)
                        if let watchScope {
                            queueServerWatch(film, event: .watched, progress: 100,
                                             duration: playback?.duration ?? 0, scope: watchScope)
                        }
                    }
                }
            }
            if event == "credits" { return }
            if !creditsCompleted && event != "error" && event != "cancel" {
                let effectiveValue = min(99.0, TraktPlaybackPolicy.normalizedProgress(value))
                let ts = Date().timeIntervalSinceReferenceDate
                let recordsPosition = ["progress", "pause", "stop"].contains(event)
                let qualifies = EpisodeSelection.commitsRewatch(time: playback?.time ?? 0, percent: effectiveValue)
                let partial = EpisodeSelection.hasPausedResume(effectiveValue)
                let savesOneOff = oneOff && partial && recordsPosition && (committedOneOff || qualifies)
                if rewatchID != nil {
                    if recordsPosition && (pendingSeriesRewatch == nil || qualifies) {
                        let passPosition = effectiveValue >= 95 ? 94.99 : effectiveValue
                        updatePass(passPosition, ts)
                    }
                } else if !oneOff || savesOneOff {
                    if savesOneOff {
                        committedOneOff = true
                        defaults.set(ts, forKey: pKey("resumeEditedAt.", film.key))
                    } else {
                        defaults.set(ts, forKey: pKey("lastWatched.", film.key))
                    }
                    progress[film.id] = effectiveValue
                    defaults.set(effectiveValue, forKey: pKey("resume.", film.key))
                    mirrorStateByMediaID(film, progress: effectiveValue, watched: nil, lastWatched: oneOff ? nil : ts)
                }
                let syncPosition = rewatchID == nil && (!oneOff || savesOneOff)
                let scrobblePosition = rewatchID != nil || oneOff
                    ? (event == "start" && EpisodeSelection.hasPausedResume(offset) ? offset :
                        (savesOneOff ? effectiveValue : (rewatchID == nil && committedOneOff ? min(effectiveValue, 94.99) : 0)))
                    : effectiveValue
                if !self.isGuestProfile {
                    if event == "progress" { WatchStatsStore.shared.recordPlaybackSeconds(3.0) }
                    else if event == "pause" || event == "stop" { WatchStatsStore.shared.flush() }
                }
                if event == "progress", !isGuestProfile, playback?.paused == false {
                    trakt.retryLiveStart(film, info[film.id], progress: scrobblePosition)
                }
                if syncPosition, event == "progress", Date().timeIntervalSince(lastCloudCheckpoint) >= 30 {
                    lastCloudCheckpoint = Date()
                    pushCloudState(for: film)
                }
                if syncPosition, event == "progress", let watchScope, Date().timeIntervalSince(lastServerCheckpoint) >= 30 {
                    lastServerCheckpoint = Date()
                    queueServerWatch(film, event: .start, progress: effectiveValue,
                                     duration: playback?.duration ?? 0, scope: watchScope, deferFlush: true)
                }
                if event != "progress" {
                    if !isGuestProfile {
                        // Once credits already sent a 100% Trakt scrobble/stop, don't overwrite it with pause/start/stop.
                        if trakt.connected {
                            trakt.send(film, info[film.id], event: event, progress: scrobblePosition)
                        }
                        if activeProfileID == "default" {
                            if syncPosition { self.pushCloudState(for: film) }
                            if (syncPosition || event == "start"), let watchScope {
                                let action: ServerWatchChange.Event = event == "pause" ? .pause : (event == "stop" ? .stop : .start)
                                queueServerWatch(film, event: action, progress: scrobblePosition,
                                                 duration: playback?.duration ?? 0, scope: watchScope)
                            }
                        }
                    }
                }
            }
            if ["end", "stop", "error", "cancel"].contains(event) {
                let completedNaturally = (event == "end")
                if creditsCompleted, film.episode == nil { completionRating = personalRating(for: film) == 0 ? film : nil }
                playback = nil
                if completedNaturally {
                    Task { @MainActor in
                        guard self.activeProfileID == viewerID, !self.playing else { return }
                        if self.queueRepeat == .one, self.playableInQueue(film) {
                            self.play(film, restart: true)
                            return
                        }
                        guard film.episode != nil, defaults.bool(forKey: "autoplayNextEpisode") else {
                            self.prewarmLibraryPreviews()
                            return
                        }
                        if self.queueRepeat == .all, wasQueued, !self.upNextQueue.contains(where: self.playableInQueue) {
                            let repeated = self.playedQueue
                            self.playedQueue.removeAll()
                            self.enqueueCollection(repeated)
                        }
                        let next = self.upNextQueue.first(where: self.playableInQueue)
                            ?? (rewatchID == nil ? self.nextPlaybackItem(after: film) :
                                self.seriesRewatch(film).flatMap {
                                    self.rewatchTarget($0, in: self.availableRewatchEpisodes(self.episodes(for: film)), excluding: film)
                                })
                        if let next, self.playableInQueue(next),
                           EpisodeAutoplay.allows(enabled: defaults.bool(forKey: "autoplayNextEpisode"),
                                                  currentEpisode: film.episode, nextEpisode: next.episode) {
                            self.play(next)
                        } else {
                            self.prewarmLibraryPreviews()
                        }
                    }
                } else {
                    prewarmLibraryPreviews()
                }
            }
        }
        playback?.allowsMovieStreamHosting = activeProfileID == "default" && !isPrivate(film)
        playback?.startOriginalMovieShare = { [weak self] in self?.startDirectMovieShare() }
        playback?.stopOriginalMovieShare = { [weak self] in
            if self?.directMovieSharePlay.hosting == true { self?.stopDirectMovieShare() }
        }
    }
}
