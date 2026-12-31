import Foundation

enum MovieCacheRetention {
    private static let maxAge: TimeInterval = 30 * 24 * 60 * 60
    private static let folderPrefixes = ["thumbs-", "episode-ui-"]
    private static let folders: Set<String> = ["Artwork", "TrailerPreviews"]
    private static let filePrefixes = ["scene-crop-v", "bars", "series-summary-", "series-counts-", "season-", "scores-"]

    static func isExpired(_ date: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(date) >= maxAge
    }

    // Only regenerated files under the movie cache directory belong here.
    // Watch history, progress, and recap inputs are stored separately.
    static func prune(in directory: URL, now: Date = Date()) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                         .contentModificationDateKey]
        func removeExpiredFile(_ url: URL) {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink != true, let written = values.contentModificationDate,
                  isExpired(written, now: now) else { return }
            try? fm.removeItem(at: url)
        }

        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                       options: .skipsHiddenFiles) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            if folders.contains(name) || folderPrefixes.contains(where: { name.hasPrefix($0) }) {
                guard let values = try? entry.resourceValues(forKeys: keys), values.isDirectory == true,
                      values.isSymbolicLink != true,
                      let files = fm.enumerator(at: entry, includingPropertiesForKeys: Array(keys),
                                                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                for case let file as URL in files { removeExpiredFile(file) }
            } else if filePrefixes.contains(where: { name.hasPrefix($0) }) ||
                        name.hasSuffix("-ratings.json") ||
                        name.range(of: #"^[0-9a-f]{64}\.jpg$"#, options: .regularExpression) != nil {
                removeExpiredFile(entry)
            }
        }
    }
}
