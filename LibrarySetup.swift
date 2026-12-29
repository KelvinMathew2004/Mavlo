import Foundation

/// Local only. Folder permissions and private-folder protections travel together.
struct LibrarySetup: Codable, Equatable {
    var roots: [String]
    var privateFolders: [String]
    var bookmarks: [String: Data]
    var profiles: Data?
    var activeProfile: String?
    var cinemaPresets: Data?

    static let directory = URL.applicationSupportDirectory.appending(path: "Mavlo", directoryHint: .isDirectory)
    static let file = directory.appending(path: "LibrarySetup.plist")

    init(_ store: UserDefaults) {
        roots = store.stringArray(forKey: "roots") ?? []
        privateFolders = store.stringArray(forKey: "privateFolders") ?? []
        bookmarks = store.dictionary(forKey: "libraryBookmarks") as? [String: Data] ?? [:]
        cinemaPresets = store.data(forKey: "cinemaPresetsByDisplay")
        profiles = store.data(forKey: "viewerProfiles")
        activeProfile = store.string(forKey: "activeProfileID")
    }

    static func save(_ store: UserDefaults = .standard, to url: URL = file) {
        let setup = LibrarySetup(store)
        do {
            if let old = try? Data(contentsOf: url),
               try PropertyListDecoder().decode(Self.self, from: old) == setup { return }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try PropertyListEncoder().encode(setup)
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("Could not save Mavlo library setup: %@", error.localizedDescription)
        }
    }

    static func restore(_ store: UserDefaults = .standard, from url: URL = file) {
        guard let data = try? Data(contentsOf: url) else {
            save(store, to: url)
            return
        }
        guard let setup = try? PropertyListDecoder().decode(Self.self, from: data) else { return }
        // An explicitly empty list means that the user removed the folders.
        let missingRoots = store.object(forKey: "roots") == nil
        if missingRoots || store.object(forKey: "privateFolders") == nil {
            let protected = Set(store.stringArray(forKey: "privateFolders") ?? []).union(setup.privateFolders)
            store.set(protected.sorted(), forKey: "privateFolders")
        }
        if missingRoots { store.set(setup.roots, forKey: "roots") }
        if missingRoots || store.object(forKey: "libraryBookmarks") == nil {
            let roots = Set(store.stringArray(forKey: "roots") ?? [])
            store.set(setup.bookmarks.filter { roots.contains($0.key) }, forKey: "libraryBookmarks")
        }
        if store.data(forKey: "cinemaPresetsByDisplay") == nil, let presets = setup.cinemaPresets {
            store.set(presets, forKey: "cinemaPresetsByDisplay")
        }
        if store.data(forKey: "viewerProfiles") == nil, let profiles = setup.profiles {
            store.set(profiles, forKey: "viewerProfiles")
            if let id = setup.activeProfile { store.set(id, forKey: "activeProfileID") }
        }
    }
}
