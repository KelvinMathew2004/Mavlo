import AppKit

/// Share a single load across prefetch, shelf tiles and detail views.
@MainActor
final class ArtworkImageCache {
    static let shared = ArtworkImageCache()
    private let images = NSCache<NSURL, NSImage>()
    private var pending: [URL: Task<NSImage?, Never>] = [:]

    init() {
        images.totalCostLimit = 96 * 1024 * 1024
        images.countLimit = 256
    }

    func image(for url: URL) -> NSImage? { images.object(forKey: url as NSURL) }

    func load(_ request: URLRequest, session: URLSession, diskFile: URL? = nil) async -> NSImage? {
        guard let url = request.url else { return nil }
        if let image = image(for: url) { return image }
        if let task = pending[url] { return await task.value }
        let task = Task<NSImage?, Never> {
            if let diskFile, let data = await Task.detached(operation: { try? Data(contentsOf: diskFile) }).value,
               let image = NSImage(data: data) { return image }
            if url.isFileURL {
                let data = await Task.detached { try? Data(contentsOf: url) }.value
                return data.flatMap { NSImage(data: $0) }
            }
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = NSImage(data: data) else {
                session.configuration.urlCache?.removeCachedResponse(for: request)
                return nil
            }
            if let diskFile {
                await Task.detached(priority: .utility) {
                    try? FileManager.default.createDirectory(at: diskFile.deletingLastPathComponent(),
                                                             withIntermediateDirectories: true)
                    try? data.write(to: diskFile, options: .atomic)
                }.value
            }
            return image
        }
        pending[url] = task
        let image = await task.value
        pending[url] = nil
        if let image {
            let rep = image.representations.first
            let cost = (rep?.pixelsWide ?? 0) * (rep?.pixelsHigh ?? 0) * 4
            images.setObject(image, forKey: url as NSURL, cost: cost)
        }
        return image
    }
}
