import Foundation
import SwiftUI

struct OfflineTitle: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let serverID: UUID
    let itemID: String
    let mediaKey: String
    let title: String
    let year: String
    let season: Int?
    let episode: Int?
    let tmdbID: Int?
    let duration: Double?
    let certification: String?
    let sourceName: String
    var bytes: Int64
    var watchScope: ServerWatchScope? = nil

    var hasValidMediaKey: Bool {
        mediaKey.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
    }

    var subtitle: String {
        if let season, let episode { return "S\(season) E\(episode) · \(sourceName)" }
        return [year, sourceName].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

@MainActor
final class OfflineDownloads: ObservableObject {
    static let shared = OfflineDownloads()

    enum Phase: Equatable {
        case downloading(Double?)
        case paused
        case failed(String)
        case ready
    }

    struct Entry: Identifiable {
        var title: OfflineTitle
        var phase: Phase
        var id: UUID { title.id }
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var limit: Int64?
    @Published private(set) var sidecars: [UUID: [OfflineSidecar]] = [:]
    private let budget: OfflineStorageBudget
    private let preferences: UserDefaults
    private let directory: URL
    private let configuration: URLSessionConfiguration
    private var transfers: [UUID: OfflineTransfer] = [:]
    private var attempts: [UUID: UUID] = [:]
    private var requests: [UUID: URLRequest] = [:]
    private var restartAfterPause = Set<UUID>()

    init(directory: URL? = nil, configuration: URLSessionConfiguration = .ephemeral, preferences: UserDefaults = .standard) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? support.appendingPathComponent("Mavlo/Offline", isDirectory: true)
        self.preferences = preferences
        let bytes = preferences.integer(forKey: "offlineLimitBytes")
        let initialLimit = bytes > 0 ? Int64(bytes) : nil
        self.limit = initialLimit
        self.budget = OfflineStorageBudget(directory: self.directory, limit: initialLimit)
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 24 * 3600
        configuration.urlCache = nil
        self.configuration = configuration
        if let data = try? Data(contentsOf: self.directory.appendingPathComponent("index.json")),
           let saved = try? JSONDecoder().decode([OfflineTitle].self, from: data) {
            var seen = Set<UUID>()
            entries = saved.compactMap { title in
                guard title.hasValidMediaKey, seen.insert(title.id).inserted else { return nil }
                let size = (try? self.mediaURL(title.id).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size > 0, title.bytes == 0 || title.bytes == Int64(size) {
                    var recovered = title
                    recovered.bytes = Int64(size)
                    return Entry(title: recovered, phase: .ready)
                }
                guard title.bytes == 0 else { return nil }
                return Entry(title: title, phase: .paused)
            }
        }
        for entry in entries {
            let folder = subtitleDirectory(entry.id)
            if let data = try? Data(contentsOf: folder.appendingPathComponent("index.json")),
               let tracks = try? JSONDecoder().decode([OfflineSidecar].self, from: data) {
                sidecars[entry.id] = tracks.filter {
                    $0.valid && FileManager.default.isReadableFile(atPath: folder.appendingPathComponent($0.filename).path)
                }
            }
        }
    }

    var usedBytes: Int64 { budget.usedBytes }

    func setLimit(_ bytes: Int64?) {
        budget.setLimit(bytes)
        preferences.set(bytes ?? 0, forKey: "offlineLimitBytes")
        limit = bytes
    }

    private func subtitleDirectory(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".subtitles", isDirectory: true)
    }

    func subtitleFiles(_ id: UUID) -> [(OfflineSidecar, URL)] {
        let folder = subtitleDirectory(id)
        return (sidecars[id] ?? []).compactMap { track in
            let url = folder.appendingPathComponent(track.filename)
            return FileManager.default.isReadableFile(atPath: url.path) ? (track, url) : nil
        }
    }

    func saveSubtitle(_ track: OfflineSidecar, data: Data, for id: UUID) throws {
        guard entries.contains(where: { $0.id == id && $0.phase == .ready }),
              track.valid, OfflineSubtitles.valid(data, format: track.format) else { throw URLError(.cannotDecodeContentData) }
        let existing = sidecars[id] ?? []
        guard !existing.contains(where: { $0.id == track.id }) else { return }
        let folder = subtitleDirectory(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(track.filename)
        guard budget.fits(file, bytes: Int64(data.count), reserve: true) else {
            throw APIStorageError()
        }
        do {
            try data.write(to: file, options: .atomic)
            let updated = existing + [track]
            try JSONEncoder().encode(updated).write(to: folder.appendingPathComponent("index.json"), options: .atomic)
            sidecars[id] = updated
        } catch {
            try? FileManager.default.removeItem(at: file)
            budget.reconcile(file)
            throw error
        }
    }

    private struct APIStorageError: LocalizedError {
        var errorDescription: String? { "Subtitle download exceeds the storage limit." }
    }

    private func mediaURL(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".media") }
    private func partialURL(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".partial") }
    private func checkpointURL(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".transfer.json") }

    func partialBytes(_ id: UUID) -> Int64 {
        Int64((try? partialURL(id).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    func entry(serverID: UUID?, itemID: String?) -> Entry? {
        guard let serverID, let itemID else { return nil }
        return entries.first { $0.title.serverID == serverID && $0.title.itemID == itemID }
    }

    func bindLegacyWatchScope(_ scope: ServerWatchScope, itemID: String, verifiedMediaKey: String) {
        guard let index = entries.firstIndex(where: {
            $0.title.serverID == scope.serverID && $0.title.itemID == itemID &&
                $0.title.mediaKey == verifiedMediaKey && $0.title.watchScope == nil
        }) else { return }
        entries[index].title.watchScope = scope
        do { try save() }
        catch { entries[index].title.watchScope = nil }
    }

    func file(for title: OfflineTitle) -> URL? {
        guard entries.contains(where: { $0.id == title.id && $0.phase == .ready }) else { return nil }
        let file = mediaURL(title.id)
        return FileManager.default.isReadableFile(atPath: file.path) ? file : nil
    }

    private func valid(_ request: URLRequest) -> Bool {
        request.url?.host != nil && ["http", "https"].contains(request.url?.scheme?.lowercased() ?? "")
    }

    func enqueue(_ title: OfflineTitle, request: URLRequest) {
        guard title.hasValidMediaKey, valid(request), entry(serverID: title.serverID, itemID: title.itemID) == nil else { return }
        var title = title
        title.bytes = 0
        requests[title.id] = request
        entries.insert(Entry(title: title, phase: .paused), at: 0)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try save()
            begin(title.id)
        } catch {
            update(title.id, .failed("Couldn’t create the downloads folder."))
        }
    }

    func pause(_ id: UUID) {
        guard let transfer = transfers[id] else { return }
        restartAfterPause.remove(id)
        update(id, .paused)
        transfer.cancel()
    }

    func retry(_ id: UUID, request: URLRequest? = nil) {
        guard let entry = entries.first(where: { $0.id == id }), entry.phase != .ready else { return }
        if let request, valid(request) { requests[id] = request }
        guard requests[id] != nil else {
            update(id, .failed("Reconnect to the server to resume this download."))
            return
        }
        if transfers[id] != nil {
            if entry.phase == .paused { restartAfterPause.insert(id) }
            return
        }
        begin(id)
    }

    func requestFailed(_ id: UUID, message: String) {
        guard transfers[id] == nil else { return }
        update(id, .failed(message))
    }

    func remove(_ id: UUID) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let subtitles = subtitleDirectory(id)
        if FileManager.default.fileExists(atPath: subtitles.path) {
            let files = (try? FileManager.default.contentsOfDirectory(at: subtitles, includingPropertiesForKeys: nil)) ?? []
            try FileManager.default.removeItem(at: subtitles)
            for file in files { budget.reconcile(file) }
            sidecars.removeValue(forKey: id)
        }
        if FileManager.default.fileExists(atPath: mediaURL(id).path) {
            try FileManager.default.removeItem(at: mediaURL(id))
            budget.reconcile(mediaURL(id))
        }
        restartAfterPause.remove(id)
        requests.removeValue(forKey: id)
        entries.remove(at: index)
        if let transfer = transfers[id] { transfer.cancel() }
        else { discardPartial(id) }
        try save()
    }

    private func discardPartial(_ id: UUID) {
        try? FileManager.default.removeItem(at: partialURL(id))
        budget.reconcile(partialURL(id))
        try? FileManager.default.removeItem(at: checkpointURL(id))
    }

    private func begin(_ id: UUID) {
        guard transfers[id] == nil, let request = requests[id] else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try save()
        } catch {
            update(id, .failed("Couldn’t create the downloads folder."))
            return
        }
        update(id, .downloading(nil))
        let attempt = UUID()
        attempts[id] = attempt
        let transfer = OfflineTransfer(request: request, configuration: configuration, partial: partialURL(id),
                                       checkpoint: checkpointURL(id), budget: budget, progress: { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.attempts[id] == attempt,
                      case .downloading = self.entries.first(where: { $0.id == id })?.phase else { return }
                self.update(id, .downloading(fraction))
            }
        }, completion: { [weak self] result in
            Task { @MainActor in self?.complete(id, attempt: attempt, result: result) }
        })
        transfers[id] = transfer
        transfer.start()
    }

    private func complete(_ id: UUID, attempt: UUID, result: OfflineTransfer.Result) {
        guard attempts[id] == attempt else { return }
        attempts.removeValue(forKey: id)
        transfers.removeValue(forKey: id)
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            discardPartial(id)
            return
        }
        let wasPaused = entries[index].phase == .paused
        let shouldRestart = restartAfterPause.remove(id) != nil
        switch result {
        case .complete(let bytes):
            do {
                try FileManager.default.moveItem(at: partialURL(id), to: mediaURL(id))
                budget.move(partialURL(id), to: mediaURL(id))
                entries[index].title.bytes = bytes
                entries[index].phase = .ready
                try save()
                discardPartial(id)
                requests.removeValue(forKey: id)
            } catch {
                // A completed file can be recovered on launch if the index write failed.
                if FileManager.default.fileExists(atPath: mediaURL(id).path) {
                    entries[index].title.bytes = bytes
                    entries[index].phase = .ready
                    requests.removeValue(forKey: id)
                } else {
                    update(id, .failed("Couldn’t save the download. Check available disk space."))
                }
            }
        case .restart:
            discardPartial(id)
            if !wasPaused || shouldRestart { begin(id) }
        case .cancelled, .failed:
            if wasPaused {
                if shouldRestart { begin(id) }
            } else if case .failed(let message) = result {
                update(id, .failed(message))
            } else {
                update(id, .paused)
            }
        }
    }

    private func update(_ id: UUID, _ phase: Phase) {
        if let index = entries.firstIndex(where: { $0.id == id }), entries[index].phase != phase {
            entries[index].phase = phase
        }
    }

    private func save() throws {
        let titles = entries.map { entry -> OfflineTitle in
            var title = entry.title
            if entry.phase != .ready { title.bytes = 0 }
            return title
        }
        try JSONEncoder().encode(titles).write(to: directory.appendingPathComponent("index.json"), options: .atomic)
    }
}
