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
    private let directory: URL
    private let session: URLSession
    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    private var attempts: [UUID: UUID] = [:]
    private var resumeData: [UUID: Data] = [:]
    private var requests: [UUID: URLRequest] = [:]
    private var refreshProgress: Task<Void, Never>?

    init(directory: URL? = nil, configuration: URLSessionConfiguration = .ephemeral) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? support.appendingPathComponent("Mavlo/Offline", isDirectory: true)
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 24 * 3600
        configuration.urlCache = nil
        self.session = URLSession(configuration: configuration)
        if let data = try? Data(contentsOf: self.directory.appendingPathComponent("index.json")),
           let saved = try? JSONDecoder().decode([OfflineTitle].self, from: data) {
            entries = saved.filter { title in
                let file = self.directory.appendingPathComponent(title.id.uuidString + ".media")
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return title.hasValidMediaKey && title.bytes > 0 && Int64(size) == title.bytes
            }.map { Entry(title: $0, phase: .ready) }
        }
    }

    func entry(serverID: UUID?, itemID: String?) -> Entry? {
        guard let serverID, let itemID else { return nil }
        return entries.first { $0.title.serverID == serverID && $0.title.itemID == itemID }
    }

    func file(for title: OfflineTitle) -> URL? {
        guard entries.contains(where: { $0.id == title.id && $0.phase == .ready }) else { return nil }
        let file = directory.appendingPathComponent(title.id.uuidString + ".media")
        return FileManager.default.isReadableFile(atPath: file.path) ? file : nil
    }

    func enqueue(_ title: OfflineTitle, request: URLRequest) {
        guard title.hasValidMediaKey, let scheme = request.url?.scheme?.lowercased(), ["http", "https"].contains(scheme),
              entry(serverID: title.serverID, itemID: title.itemID) == nil else { return }
        requests[title.id] = request
        entries.insert(Entry(title: title, phase: .downloading(nil)), at: 0)
        begin(title.id)
    }

    func pause(_ id: UUID) {
        guard let task = tasks.removeValue(forKey: id) else { return }
        let pausedAttempt = UUID()
        attempts[id] = pausedAttempt
        update(id, .paused)
        task.cancel(byProducingResumeData: { [weak self] data in
            Task { @MainActor in
                guard let self, self.attempts[id] == pausedAttempt, let data else { return }
                self.resumeData[id] = data
            }
        })
    }

    func retry(_ id: UUID) {
        guard requests[id] != nil, tasks[id] == nil,
              entries.contains(where: { $0.id == id && $0.phase != .ready }) else { return }
        begin(id)
    }

    func remove(_ id: UUID) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let entry = entries[index]
        let file = directory.appendingPathComponent(id.uuidString + ".media")
        if entry.phase == .ready, FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        attempts.removeValue(forKey: id)
        tasks.removeValue(forKey: id)?.cancel()
        resumeData.removeValue(forKey: id)
        requests.removeValue(forKey: id)
        entries.remove(at: index)
        if entry.phase == .ready { try save() }
    }

    private func begin(_ id: UUID) {
        guard let request = requests[id] else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            update(id, .failed("Couldn’t create the downloads folder."))
            return
        }
        update(id, .downloading(nil))
        let attempt = UUID()
        attempts[id] = attempt
        let staging = directory.appendingPathComponent(attempt.uuidString + ".partial")

        let completion: @Sendable (URL?, URLResponse?, (any Error)?) -> Void = { [weak self] url, response, error in
            // URLSession removes its temporary file when this callback returns.
            var failure: String?
            var bytes: Int64 = 0
            var resumable: Data?
            if let error {
                let nsError = error as NSError
                resumable = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                failure = "Download interrupted. Retry when the server is reachable."
            } else if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                failure = "Server returned HTTP \(http.statusCode)."
            } else if let mime = response?.mimeType?.lowercased(),
                      mime.hasPrefix("text/") || mime.contains("json") || mime.contains("xml") || mime.contains("mpegurl") {
                failure = "The server returned a page or playlist instead of a media file."
            } else if let url {
                do {
                    bytes = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                    guard bytes > 0 else { throw CocoaError(.fileReadCorruptFile) }
                    try FileManager.default.moveItem(at: url, to: staging)
                } catch {
                    failure = "Couldn’t save the download. Check available disk space."
                }
            } else {
                failure = "No media file was received."
            }
            Task { @MainActor in
                guard let self else { try? FileManager.default.removeItem(at: staging); return }
                self.complete(id, attempt: attempt, staging: staging, bytes: bytes, failure: failure, resume: resumable)
            }
        }
        if let data = resumeData.removeValue(forKey: id) {
            tasks[id] = session.downloadTask(withResumeData: data, completionHandler: completion)
        } else {
            tasks[id] = session.downloadTask(with: request, completionHandler: completion)
        }
        tasks[id]?.resume()
        monitorProgress()
    }

    private func complete(_ id: UUID, attempt: UUID, staging: URL, bytes: Int64, failure: String?, resume: Data?) {
        defer { try? FileManager.default.removeItem(at: staging) }
        guard attempts[id] == attempt, let index = entries.firstIndex(where: { $0.id == id }) else { return }
        tasks.removeValue(forKey: id)
        attempts.removeValue(forKey: id)
        if let failure {
            if let resume { resumeData[id] = resume }
            update(id, .failed(failure))
            return
        }
        let file = directory.appendingPathComponent(id.uuidString + ".media")
        do {
            try FileManager.default.moveItem(at: staging, to: file)
            entries[index].title.bytes = bytes
            entries[index].phase = .ready
            try save()
            requests.removeValue(forKey: id)
        } catch {
            try? FileManager.default.removeItem(at: file)
            update(id, .failed("Couldn’t save the download. Check available disk space."))
        }
    }

    private func update(_ id: UUID, _ phase: Phase) {
        if let index = entries.firstIndex(where: { $0.id == id }), entries[index].phase != phase {
            entries[index].phase = phase
        }
    }

    private func save() throws {
        let titles = entries.filter { $0.phase == .ready }.map(\.title)
        try JSONEncoder().encode(titles).write(to: directory.appendingPathComponent("index.json"), options: .atomic)
    }

    private func monitorProgress() {
        guard refreshProgress == nil else { return }
        refreshProgress = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                guard let self else { return }
                if tasks.isEmpty { refreshProgress = nil; return }
                for (id, task) in tasks {
                    let total = task.countOfBytesExpectedToReceive
                    let fraction = total > 0 ? min(1, Double(task.countOfBytesReceived) / Double(total)) : nil
                    update(id, .downloading(fraction))
                }
            }
        }
    }
}
