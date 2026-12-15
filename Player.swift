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
    private var barPreloader: Task<Void, Never>?
    private var lastScan = Date.distantPast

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

    /// Rescans library folders when the app becomes active (debounced so quick app switches stay lightweight).
    func rescanIfNeeded() {
        guard !playing, !roots.isEmpty, Date().timeIntervalSince(lastScan) >= 3 else { return }
        scan()
    }

    func scan() {
        lastScan = Date()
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
            let previous = selected
            films = library
            progress = Dictionary(uniqueKeysWithValues: films.map { ($0.id,defaults.double(forKey:"resume." + $0.key)) })
            if let previous, library.contains(previous) {
                select(previous)
            } else {
                select(films.first { $0.id == defaults.string(forKey:"last") } ?? films.first)
            }
            precomputeLetterbox()
        }
    }

    /// Pre-calculates and caches black-bar crop values in the background so playback starts cropped immediately.
    func precomputeLetterbox() {
        barPreloader?.cancel()
        guard !playing, !defaults.bool(forKey: "keepBlackBars") else { return }
        let queue = films
        guard !queue.isEmpty else { return }
        barPreloader = Task(priority: .background) { [weak self] in
            // Prioritize the currently selected film first, then scan remaining library items.
            let prioritized: [Film]
            if let current = self?.selected {
                prioritized = [current] + queue.filter { $0 != current }
            } else {
                prioritized = queue
            }
            for film in prioritized {
                guard !Task.isCancelled, self?.playing == false,
                      !defaults.bool(forKey: "keepBlackBars") else { return }
                await Letterbox.shared.precompute(for: film)
            }
        }
    }

    func select(_ film:Film?) {
        selected = film
        rating = film.map { defaults.integer(forKey:"rating." + $0.key) } ?? 0
    }
    func isWatched(_ film: Film) -> Bool {
        defaults.bool(forKey: "watched." + film.key) || (progress[film.id] ?? 0) >= 80
    }
    func metadata(_ film: Film) async {
        guard info[film.id] == nil else { return }
        let token = Vault.read("tmdb")

        do { info[film.id] = try await Artwork.shared.match(film,token:token) }
        catch { if !Task.isCancelled { message = "TMDB lookup failed. Check your read token and network." } }
    }
    func rate(_ film: Film,_ value:Int) {
        rating = value
        if value <= 0 {
            defaults.removeObject(forKey: "rating." + film.key)
            return
        }
        defaults.set(value,forKey:"rating." + film.key)
        if trakt.connected {
            if !isWatched(film) {
                defaults.set(true, forKey: "watched." + film.key)
                trakt.send(film, info[film.id], event: "stop", progress: 100)
            }
            trakt.send(film, info[film.id], event: "rating", rating: value)
        }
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

    func play(_ film:Film, restart:Bool = false, subtitle:URL? = nil) {
        guard !playing else { return }
        barPreloader?.cancel()
        message = ""
        select(film)
        defaults.set(film.id, forKey: "last")
        let offset = restart ? 0 : progress[film.id] ?? 0
        let upNext = nextEpisode(after: film)
        playback = Playback(
            film: film,
            match: info[film.id],
            nextEpisode: upNext,
            offset: offset,
            subtitle: subtitle,
            onPlayNext: { [weak self] next in
                guard let self else { return }
                Task { @MainActor in
                    self.playback?.close(completed: true)
                    self.play(next)
                }
            }
        ) { [weak self] event, value in
            guard let self else { return }
            if event == "error" { message = "Playback failed. See playback.log in ~/Library/Caches/Defuse." }
            if event != "error" && event != "cancel" {
                progress[film.id] = value
                defaults.set(value, forKey: "resume." + film.key)
                if value >= 80 {
                    defaults.set(true, forKey: "watched." + film.key)
                }
                if event != "progress" {
                    trakt.send(film, info[film.id], event: event, progress: value)
                }
            }
            if ["stop", "error", "cancel"].contains(event) {
                playback = nil
                precomputeLetterbox()
            }
        }
    }
}