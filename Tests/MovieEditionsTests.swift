import Foundation

@main
struct MovieEditionsTests {
    static func main() throws {
        func rank(_ filename: String, online: Bool = true) -> CopyQuality {
            CopyQuality(available: online, width: CopyQuality.estimatedWidth(filename),
                        remux: filename.contains("REMUX"), bytes: 0, local: true)
        }
        precondition(rank("Arrival.2160p.mkv") > rank("Arrival.1080p.REMUX.mkv"))
        precondition(rank("Show.S01E01.4K.mkv") > rank("Show.S01E01.720p.mkv"))
        precondition(rank("Film.UHD.mkv", online: false) < rank("Film.1080p.mkv"))
        precondition(rank("Film.1080p.REMUX.mkv") > rank("Film.1080p.mkv"))
        let theatrical = String(repeating: "a", count: 64)
        let directors = String(repeating: "b", count: 64)
        let remake = String(repeating: "c", count: 64)
        let alternateName = String(repeating: "d", count: 64)
        let unknown = String(repeating: "e", count: 64)
        let movies = [
            MovieEditionIdentity(key: theatrical, title: "Arrival", year: "2016", tmdbID: 100),
            MovieEditionIdentity(key: directors, title: " arrival ", year: "2016", tmdbID: nil),
            MovieEditionIdentity(key: remake, title: "Arrival", year: "1996", tmdbID: 200),
            MovieEditionIdentity(key: alternateName, title: "Alternate title", year: "2016", tmdbID: 100)
        ]
        let groups = MovieEditionIdentity.groups(for: movies)
        precondition(groups[theatrical] == groups[directors] && groups[theatrical] == groups[alternateName])
        precondition(groups[remake] != groups[theatrical])
        let ambiguous = MovieEditionIdentity.groups(for: movies + [
            .init(key: unknown, title: "Arrival", year: "2016", tmdbID: 300)
        ])
        precondition(ambiguous[theatrical] != ambiguous[directors] && ambiguous[unknown] != ambiguous[directors])

        let suite = "Mavlo.MovieEditionsTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = MovieEditionPreferences(defaults: defaults)
        prefs.markIndependent([theatrical, directors])
        prefs.setName("  Director’s Cut  ", for: directors)
        precondition(prefs.name(for: directors) == "Director’s Cut")
        prefs.setName("", for: directors)
        precondition(prefs.name(for: directors) == nil && prefs.isIndependent(directors))
        // Relaunch / disconnected edition must not make shared title-level progress eligible.
        let reopened = MovieEditionPreferences(defaults: defaults)
        precondition(reopened.isIndependent(theatrical) && reopened.isIndependent(directors))
        precondition(!reopened.isIndependent(remake))

        let keys = [theatrical, directors]
        let viewer = "12345678"
        let now = Date(timeIntervalSinceReferenceDate: 100)
        prefs.setPreferred(directors, in: keys, profileID: "default", now: now)
        prefs.setPreferred(theatrical, in: keys, profileID: viewer, now: now)
        precondition(reopened.preferredKey(in: keys, profileID: "default") == directors)
        precondition(reopened.preferredKey(in: keys, profileID: viewer) == theatrical)
        precondition(reopened.preferredKey(in: [theatrical], profileID: "default") == nil)
        prefs.setPreferred(remake, in: keys, profileID: "default", now: now)
        precondition(prefs.preferredKey(in: keys, profileID: "default") == directors)
        prefs.setPreferred(directors, in: keys, profileID: "guest", now: now)
        precondition(prefs.preferredKey(in: keys, profileID: "guest") == nil)
        prefs.setPreferred(nil, in: keys, profileID: viewer)
        precondition(prefs.preferredKey(in: keys, profileID: viewer) == nil)

        let name = "movieEditionName." + directors
        let independent = "movieEditionIndependent." + theatrical
        let preferred = "movieEditionPreferred." + viewer + "." + theatrical
        let backup = LibraryBackup(version: LibraryBackup.currentVersion, createdAt: now,
            folders: [], privateFolders: [], sources: [], profiles: [],
            values: [name: .text("Director’s Cut"), independent: .flag(true), preferred: .number(100)])
        let decoded = try LibraryBackup.decode(backup.encoded())
        let restored = decoded.valuesToRestore(existing: [name: "Extended"], profileIDs: ["default"])
        precondition(restored[name] == nil && restored[independent] == .flag(true) && restored[preferred] == nil)
        precondition(decoded.valuesToRestore(existing: [:], profileIDs: [viewer])[preferred] == .number(100))
        precondition(!LibraryBackup.accepts(.text("x\n"), for: name))

        let show = TVMatchIdentity(title: "Signal", year: "2025", season: 1, episode: 1)
        precondition(TVMatchIdentity(title: " signal ", year: "2025", season: 2, episode: 4).belongs(to: show))
        precondition(TVMatchIdentity(title: "Signal", year: "", season: 1, episode: 2).belongs(to: show))
        precondition(!TVMatchIdentity(title: "Signal", year: "2016", season: 1, episode: 2).belongs(to: show))
        precondition(!TVMatchIdentity(title: "Signal", year: "2025", season: nil, episode: nil).belongs(to: show))
        precondition(!TVMatchIdentity(title: "Signals", year: "2025", season: 1, episode: 2).belongs(to: show))
        let server = UUID()
        let remoteShow = TVMatchIdentity(title: "Signal", year: "2025", season: 1, episode: 1, serverID: server, seriesID: "series-a")
        precondition(TVMatchIdentity(title: "Signal", year: "2026", season: 2, episode: 1, serverID: server, seriesID: "series-a").belongs(to: remoteShow))
        precondition(!TVMatchIdentity(title: "Signal", year: "2025", season: 1, episode: 1, serverID: server, seriesID: "series-b").belongs(to: remoteShow))
        print("Movie edition and show-match checks passed")
    }
}
