import Foundation

/// A DAV identity represents the relative file path under one configured root.
/// It contains no URL credentials and can be resolved after reconnecting.
struct WebDAVSource {
    let server: MediaServer
    let root: URL

    init(server: MediaServer) throws {
        self.server = server
        let address = server.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: address.contains("://") ? address : "http://" + address),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              components.host != nil, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              Self.safePath(components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath)
        else { throw URLError(.badURL) }
        if !components.path.hasSuffix("/") { components.path += "/" }
        guard let url = components.url else { throw URLError(.badURL) }
        root = url
    }

    static func endpointKey(_ server: MediaServer) -> String {
        let rootKey = ServerCatalogue.endpointKey(kind: server.kind.rawValue, address: server.baseURL)
        // An app-password rotation should keep the same catalogue, a new username should not.
        let username = String(server.apiKey.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        return ServerCatalogueTitle.hash(rootKey + "|" + username)
    }

    static func safePath(_ encoded: String) -> Bool {
        guard !encoded.lowercased().contains("%2f"), !encoded.lowercased().contains("%5c"),
              let decoded = encoded.removingPercentEncoding else { return false }
        return !decoded.contains("\\") && !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !decoded.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }

    private func sameOrigin(_ url: URL) -> Bool {
        func port(_ value: URL) -> Int { value.port ?? (value.scheme == "https" ? 443 : 80) }
        return url.scheme == root.scheme && url.host?.lowercased() == root.host?.lowercased() && port(url) == port(root)
    }

    func relativePath(_ href: String) -> String? {
        guard !href.hasPrefix("//"), let original = URLComponents(string: href), Self.safePath(original.percentEncodedPath),
              let url = URL(string: href, relativeTo: root)?.absoluteURL,
              sameOrigin(url), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              Self.safePath(components.percentEncodedPath), let rootPath = URLComponents(url: root, resolvingAgainstBaseURL: false)?.path,
              components.path.hasPrefix(rootPath) else { return nil }
        let relative = String(components.path.dropFirst(rootPath.count))
        // Depth 1 deliberately exposes only direct files.
        guard !relative.isEmpty, !relative.contains("/"), relative != ".", relative != "..",
              !relative.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return relative
    }

    func itemID(for relative: String) -> String {
        let name = Data(relative.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "dav_" + Self.endpointKey(server) + "_" + name
    }

    func relativePath(forItemID id: String) throws -> String {
        let prefix = "dav_" + Self.endpointKey(server) + "_"
        guard id.hasPrefix(prefix), id.count <= 6144 else { throw URLError(.badURL) }
        var encoded = String(id.dropFirst(prefix.count)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded), let name = String(data: data, encoding: .utf8),
              !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != "..",
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              itemID(for: name) == id else { throw URLError(.badURL) }
        return name
    }

    func fileURL(_ relative: String, forPlayback: Bool = false) -> URL {
        var url = URLComponents(url: root, resolvingAgainstBaseURL: false)!
        url.path += relative
        if forPlayback, !server.apiKey.isEmpty {
            let credentials = server.apiKey.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            if credentials.count == 2 {
                url.user = String(credentials[0])
                url.password = String(credentials[1])
            }
        }
        return url.url!
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        if !server.apiKey.isEmpty {
            request.setValue("Basic " + Data(server.apiKey.utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        return request
    }

    func downloadRequest(itemID: String) throws -> URLRequest {
        let name = try relativePath(forItemID: itemID)
        guard extensions.contains((name as NSString).pathExtension.lowercased()) else { throw URLError(.unsupportedURL) }
        return request(fileURL(name))
    }

    func list() async throws -> [String] {
        var request = request(root)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>"#.utf8)
        let (data, response) = try await ServerScopedHTTP.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 207 else { throw URLError(.badServerResponse) }
        let parser = DAVListingParser()
        let hrefs = try parser.parse(data)
        var seen = Set<String>()
        return hrefs.compactMap(relativePath).filter { seen.insert($0).inserted }
    }

    func films() async throws -> [Film] {
        try await list().compactMap { name in
            guard extensions.contains((name as NSString).pathExtension.lowercased()) else { return nil }
            let film = Film(remoteURL: fileURL(name, forPlayback: true),
                            title: (name as NSString).deletingPathExtension, serverID: server.id,
                            itemID: itemID(for: name), sourceName: server.name.isEmpty ? "WebDAV" : server.name)
            return film.preservingMediaKey(ServerCatalogueTitle.hash(film.id))
        }
    }

    func subtitles(itemID: String) async throws -> [(OfflineSidecar, URLRequest)] {
        let movie = try relativePath(forItemID: itemID)
        let stem = (movie as NSString).deletingPathExtension
        return try await list().compactMap { name in
            let format = (name as NSString).pathExtension.lowercased()
            guard ["srt", "ass", "ssa", "vtt"].contains(format) else { return nil }
            let subtitleStem = (name as NSString).deletingPathExtension
            guard subtitleStem == stem || subtitleStem.hasPrefix(stem + ".") else { return nil }
            let suffix = subtitleStem == stem ? "" : String(subtitleStem.dropFirst(stem.count + 1))
            let language = suffix.split(separator: ".").first.map(String.init) ?? ""
            let track = OfflineSidecar(id: ServerCatalogueTitle.hash(itemID + "|" + name), format: format,
                                       language: language, title: suffix.isEmpty ? "External Subtitle" : suffix)
            return (track, request(fileURL(name)))
        }
    }
}

private final class DAVListingParser: NSObject, XMLParserDelegate {
    private var hrefs: [String] = []
    private var stack: [String] = []
    private var value = ""
    private var href = ""
    private var collection = false
    private var directStatus: Int?
    private var successfulProperty = false

    func parse(_ data: Data) throws -> [String] {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        guard parser.parse() else { throw URLError(.cannotParseResponse) }
        return hrefs
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        stack.append(elementName.lowercased())
        value = ""
        if stack.last == "response" {
            href = ""
            collection = false
            directStatus = nil
            successfulProperty = false
        }
        if stack.last == "collection", stack.contains("resourcetype") { collection = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { value += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let element = stack.removeLast()
        if element == "href", stack.last == "response" {
            href = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if element == "status", let code = value.split(whereSeparator: \.isWhitespace).dropFirst().first.flatMap({ Int($0) }) {
            if stack.last == "response" { directStatus = code }
            if stack.last == "propstat", (200...299).contains(code) { successfulProperty = true }
        }
        if element == "response", !href.isEmpty, !collection,
           directStatus.map({ (200...299).contains($0) }) ?? successfulProperty {
            hrefs.append(href)
        }
        value = ""
    }
}
