import Foundation

@main
struct PlaybackPlaylistTests {
    static func main() throws {
        let m3u = URL(fileURLWithPath: "/Volumes/Movies/My List.m3u8")
        let entries = PlaylistFile.parse("""
        \u{feff}#EXTM3U
        #EXTINF:-1,Opening
        Opening Clip.mp4
        https://example.test/movie.mkv?token=pass
        file:///Volumes/Movies/Opening%20Clip.mp4
        smb://example.test/share/movie.mp4
        https://example.test/finale.mp4
        """, at: m3u)
        precondition(entries.count == 3)
        precondition(entries[0].path == "/Volumes/Movies/Opening Clip.mp4")
        precondition(entries[1].query == "token=pass")
        precondition(entries[2].lastPathComponent == "finale.mp4")
        let encoded = String(decoding: PlaylistFile.encode(entries), as: UTF8.self)
        precondition(PlaylistFile.parse(encoded, at: m3u) == entries)
        let hls = PlaylistFile.parse("#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:4,\nsegment.ts", at: m3u)
        precondition(hls == [m3u])
        let pls = URL(fileURLWithPath: "/Volumes/Movies/My List.pls")
        precondition(PlaylistFile.parse("[playlist]\nFile2=Second.mp4\nFile1=First.mp4\nTitle1=Clip\n",
                                         at: pls).map(\.lastPathComponent) == ["First.mp4", "Second.mp4"])

        var store = PlaybackPlaylists()
        let first = String(repeating: "a", count: 64)
        let second = String(repeating: "b", count: 64)
        try store.create(" Movie Night ", keys: [second, first, second])
        precondition(store.items.first?.keys == [second, first])
        do {
            try store.create("movie night", keys: [first])
            preconditionFailure("Accepted a duplicate playlist name")
        } catch PlaybackPlaylists.Invalid.duplicate {}
        let data = try JSONEncoder().encode(store)
        precondition(PlaybackPlaylists.decode(data) == store)
        let prefs = UserDefaults(suiteName: "MavloPlaylistTests." + UUID().uuidString)!
        store.save("guest", to: prefs)
        precondition(prefs.data(forKey: PlaybackPlaylists.preferenceKey("guest")) == nil)
        store.save("default", to: prefs)
        precondition(PlaybackPlaylists.load("default", from: prefs) == store)
        precondition(PlaybackPlaylists.load("12345678", from: prefs).items.isEmpty)
        precondition(PlaybackTimeEntry.seconds("1:02:03.25") == 3723.25)
        precondition(PlaybackTimeEntry.seconds("120.5") == 120.5)
        precondition(PlaybackTimeEntry.seconds("1:60") == nil)
        precondition(PlaybackTimeEntry.seconds("1::2") == nil)
        precondition(PlaybackTimeEntry.seconds("-5") == nil)
        print("Playlist order, import/export, viewer isolation, and jump time checks passed")
    }
}
