import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class Library: ObservableObject {
    @Published var films = [Film]()
    @Published var selected: Film?
    @Published var info = [String:Match]()
    @Published var progress = [String:Double]()
    @Published var playback: Playback?
    var playing: Bool { playback != nil }
    @Published var message = ""
    @Published var rating = 0
    let trakt = Trakt()
    @Published var generation = 0
    @Published private(set) var roots = defaults.stringArray(forKey: "roots") ?? []
    private var bookmarks = defaults.dictionary(forKey: "libraryBookmarks") as? [String: Data] ?? [:]
    private var active = [String: URL]()
    private var scanner: Task<Void, Never>?

    func browse() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if !roots.contains(url.path) { roots.append(url.path) }
            remember(url)
        }
        scan()
    }

    private func remember(_ url: URL) {
        // Outside the App Sandbox, ordinary bookmarks preserve implicit security scope.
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

    func scan() {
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
        scanner = Task {
            let library = await Task.detached { Film.scan(paths) }.value
            guard !Task.isCancelled else { return }
            films = library
            progress = Dictionary(uniqueKeysWithValues: films.map { ($0.id,defaults.double(forKey:"resume." + $0.key)) })
            select(films.first { $0.id == defaults.string(forKey:"last") } ?? films.first)
        }
    }
    func select(_ film:Film?) {
        selected = film
        rating = film.map { defaults.integer(forKey:"rating." + $0.key) } ?? 0
    }
    func metadata(_ film: Film) async {
        guard info[film.id] == nil else { return }
        let token = Vault.read("tmdb")

        do { info[film.id] = try await Artwork.shared.match(film,token:token) }
        catch { if !Task.isCancelled { message = "TMDB lookup failed. Check your read token and network." } }
    }
    func rate(_ film: Film,_ value:Int) {
        rating = value
        defaults.set(value,forKey:"rating." + film.key)
        trakt.send(film,info[film.id],event:"rating",rating:value)
    }
    func play(_ film:Film, restart:Bool = false, subtitle:URL? = nil) {
        guard !playing else { return }
        message = ""
        select(film)
        defaults.set(film.id, forKey: "last")
        let offset = restart ? 0 : progress[film.id] ?? 0
        playback = Playback(film: film, offset: offset, subtitle: subtitle) { [weak self] event, value in
            guard let self else { return }
            if event == "error" { message = "Playback failed. See playback.log in ~/Library/Caches/Defuse." }
            if event != "error" && event != "cancel" {
                progress[film.id] = value
                defaults.set(value, forKey: "resume." + film.key)
                if event != "progress" {
                    trakt.send(film, info[film.id], event: event, progress: value)
                }
            }
            if ["stop", "error", "cancel"].contains(event) { playback = nil }
        }
    }
}
