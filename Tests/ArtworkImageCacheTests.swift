import AppKit

private final class ArtworkStub: URLProtocol {
    static var calls = 0
    static var bytes = Data()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.calls += 1
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct ArtworkImageCacheTests {
    @MainActor static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ArtworkStub.self]
        config.urlCache = nil
        let session = URLSession(configuration: config)
        let cache = ArtworkImageCache()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let png = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            .representation(using: .png, properties: [:])!
        ArtworkStub.bytes = png
        let poster = URLRequest(url: URL(string: "https://example.invalid/w342/show.jpg")!)
        let first = Task { await cache.load(poster, session: session) }
        let second = Task { await cache.load(poster, session: session) }
        first.cancel()
        let a = await first.value
        let b = await second.value
        precondition(a != nil && a === b && ArtworkStub.calls == 1)
        let third = await cache.load(poster, session: session)
        precondition(third === b && ArtworkStub.calls == 1)
        let thumb = URLRequest(url: URL(string: "https://example.invalid/w300/show.jpg")!)
        ArtworkStub.bytes = Data()
        let failed = await cache.load(thumb, session: session)
        precondition(failed == nil && ArtworkStub.calls == 2)
        ArtworkStub.bytes = png
        let retry = await cache.load(thumb, session: session, diskFile: file)
        precondition(retry != nil && ArtworkStub.calls == 3)
        let restored = await ArtworkImageCache().load(thumb, session: session, diskFile: file)
        precondition(restored != nil && ArtworkStub.calls == 3)
        print("Artwork sharing, cancellation, size separation, retry and disk thumbnail checks passed")
    }
}
