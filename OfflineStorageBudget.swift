import Foundation

final class OfflineStorageBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var sizes: [String: Int64] = [:]
    private var used: Int64 = 0
    private var limit: Int64?

    init(directory: URL, limit: Int64?) {
        self.limit = limit
        if let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
            for case let file as URL in files {
                guard ["media", "partial", "srt", "ass", "ssa", "vtt"].contains(file.pathExtension),
                      let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true, let size = values.fileSize else { continue }
                replace(key(file), Int64(size))
            }
        }
    }

    var usedBytes: Int64 { lock.withLock { used } }
    func setLimit(_ limit: Int64?) { lock.withLock { self.limit = limit } }

    private func key(_ url: URL) -> String {
        url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
    }

    private func replace(_ path: String, _ bytes: Int64) {
        used -= sizes.removeValue(forKey: path) ?? 0
        if bytes > 0 { sizes[path] = bytes }
        used += bytes
    }

    func fits(_ url: URL, bytes: Int64, reserve: Bool = false) -> Bool {
        lock.withLock {
            let delta = bytes - sizes[key(url), default: 0]
            guard limit.map({ delta <= 0 || delta <= $0 - used }) ?? true else { return false }
            if reserve { replace(key(url), bytes) }
            return true
        }
    }

    func reconcile(_ url: URL) {
        lock.withLock {
            replace(key(url), Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
        }
    }

    func move(_ from: URL, to: URL) {
        lock.withLock {
            let bytes = sizes[key(from), default: 0]
            replace(key(from), 0)
            replace(key(to), bytes)
        }
    }
}
