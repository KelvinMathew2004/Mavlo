import Foundation

struct CloudFolderSource {
    struct Item: Equatable {
        let id: String
        let name: String
    }

    struct Page {
        let items: [Item]
        let continuation: String?
    }

    private let server: MediaServer
    private let load: (URLRequest) async throws -> (Data, URLResponse)
    private let root: String

    init(server: MediaServer, load: @escaping (URLRequest) async throws -> (Data, URLResponse) = {
        try await ServerScopedHTTP.session.data(for: $0)
    }) throws {
        guard server.kind.isCloudFolder, Self.validFolder(server.baseURL, kind: server.kind),
              !server.apiKey.isEmpty else { throw URLError(.userAuthenticationRequired) }
        self.server = server
        self.load = load
        root = server.baseURL
    }

    static func validFolder(_ raw: String, kind: MediaServer.Kind) -> Bool {
        guard !raw.isEmpty, raw.utf8.count <= 1024,
              !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        if kind == .dropbox { return raw.hasPrefix("/") && !raw.contains("\\") && !raw.contains("//") }
        guard raw != ".", raw != ".." else { return false }
        return raw == "root" || raw.range(of: #"^[a-zA-Z0-9_!.-]+$"#, options: .regularExpression) != nil
    }

    private func request(_ endpoint: String, query: [URLQueryItem] = [], json: [String: Any]? = nil) throws -> URLRequest {
        guard var components = URLComponents(string: endpoint) else { throw URLError(.badURL) }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Bearer " + server.apiKey, forHTTPHeaderField: "Authorization")
        if let json {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        return request
    }

    private func object(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await load(request)
        try ServerSourceError.require(response)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return object
    }

    func account() async throws -> String {
        let identifier: String?
        switch server.kind {
        case .googleDrive:
            let result = try await object(request("https://www.googleapis.com/drive/v3/about",
                query: [.init(name: "fields", value: "user(permissionId)")]))
            identifier = (result["user"] as? [String: Any])?["permissionId"] as? String
        case .dropbox:
            var query = try request("https://api.dropboxapi.com/2/users/get_current_account")
            query.httpMethod = "POST"
            identifier = try await object(query)["account_id"] as? String
        case .oneDrive:
            identifier = try await object(request("https://graph.microsoft.com/v1.0/me/drive",
                query: [.init(name: "$select", value: "id")]))["id"] as? String
        default: throw URLError(.unsupportedURL)
        }
        guard let identifier, !identifier.isEmpty else { throw URLError(.cannotParseResponse) }
        return ServerCatalogueTitle.hash(server.kind.rawValue + "|" + identifier)
    }

    private func verifyAccount() async throws {
        guard let expected = server.cloudAccount, try await account() == expected else {
            throw URLError(.userAuthenticationRequired)
        }
    }

    private func graphItemsPath() -> String {
        root == "root" ? "https://graph.microsoft.com/v1.0/me/drive/root/children"
            : "https://graph.microsoft.com/v1.0/me/drive/items/\(root)/children"
    }

    private func page(_ continuation: String?) async throws -> Page {
        let result: [String: Any]
        let values: [[String: Any]]
        let next: String?
        switch server.kind {
        case .googleDrive:
            var query: [URLQueryItem] = [
                .init(name: "q", value: "'\(root)' in parents and trashed = false and mimeType != 'application/vnd.google-apps.folder'"),
                .init(name: "fields", value: "nextPageToken,incompleteSearch,files(id,name,mimeType,capabilities(canDownload))"),
                .init(name: "pageSize", value: "1000")
            ]
            if let continuation { query.append(.init(name: "pageToken", value: continuation)) }
            result = try await object(request("https://www.googleapis.com/drive/v3/files", query: query))
            guard result["incompleteSearch"] as? Bool != true,
                  let files = result["files"] as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
            values = files.filter {
                ($0["mimeType"] as? String)?.hasPrefix("application/vnd.google-apps.") != true
                    && ($0["capabilities"] as? [String: Any])?["canDownload"] as? Bool != false
            }
            next = result["nextPageToken"] as? String
        case .dropbox:
            let path = continuation == nil ? "files/list_folder" : "files/list_folder/continue"
            let body: [String: Any] = continuation.map { ["cursor": $0] } ?? ["path": root == "/" ? "" : root, "recursive": false]
            result = try await object(request("https://api.dropboxapi.com/2/" + path, json: body))
            guard let entries = result["entries"] as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
            values = entries.filter { $0[".tag"] as? String == "file" && $0["is_downloadable"] as? Bool != false }
            if result["has_more"] as? Bool == true {
                guard let cursor = result["cursor"] as? String else { throw URLError(.cannotParseResponse) }
                next = cursor
            } else { next = nil }
        case .oneDrive:
            let endpoint = graphItemsPath()
            if let continuation {
                guard let url = URL(string: continuation),
                      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      components.scheme == "https", components.host == "graph.microsoft.com", components.user == nil,
                      components.password == nil, components.port == nil,
                      components.path == URL(string: endpoint)?.path else { throw URLError(.badServerResponse) }
                result = try await object(request(continuation))
            } else {
                result = try await object(request(endpoint, query: [.init(name: "$select", value: "id,name,file")]))
            }
            guard let entries = result["value"] as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
            values = entries.filter { $0["file"] is [String: Any] }
            next = result["@odata.nextLink"] as? String
        default: throw URLError(.unsupportedURL)
        }
        let items = values.compactMap { value -> Item? in
            guard let id = value["id"] as? String, Self.validItem(id, kind: server.kind),
                  let name = value["name"] as? String, !name.isEmpty, !name.contains("/"),
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return Item(id: id, name: name)
        }
        return Page(items: items, continuation: next)
    }

    private static func validItem(_ id: String, kind: MediaServer.Kind) -> Bool {
        id.utf8.count <= 512 && id.range(of: kind == .dropbox ? #"^id:[A-Za-z0-9_-]+$"# : #"^[A-Za-z0-9_!.-]+$"#,
                                       options: .regularExpression) != nil && id != "." && id != ".."
    }

    func list() async throws -> [Item] {
        try await verifyAccount()
        var cursor: String?
        var cursors = Set<String>()
        var items = [Item]()
        var ids = Set<String>()
        repeat {
            try Task.checkCancellation()
            let result = try await page(cursor)
            items.append(contentsOf: result.items.filter { ids.insert($0.id).inserted })
            cursor = result.continuation
            if let cursor, !cursors.insert(cursor).inserted || cursors.count > 100 {
                throw URLError(.cannotParseResponse)
            }
        } while cursor != nil
        return items
    }

    func films() async throws -> [Film] {
        try await list().compactMap { item in
            let ext = (item.name as NSString).pathExtension.lowercased()
            guard extensions.contains(ext) else { return nil }
            let url = URL(string: "mavlo-cloud://\(server.id.uuidString)/\(ServerCatalogueTitle.hash(item.id))")!
            let film = Film(remoteURL: url, title: (item.name as NSString).deletingPathExtension,
                            serverID: server.id, itemID: item.id, sourceName: server.name.isEmpty ? server.kind.rawValue : server.name)
            return film.preservingMediaKey(ServerCatalogueTitle.hash(film.id))
        }
    }

    private func download(for id: String) async throws -> URLRequest {
        guard Self.validItem(id, kind: server.kind) else { throw URLError(.badURL) }
        switch server.kind {
        case .googleDrive:
            return try request("https://www.googleapis.com/drive/v3/files/" + id,
                               query: [.init(name: "alt", value: "media")])
        case .dropbox:
            var result = try request("https://content.dropboxapi.com/2/files/download")
            result.httpMethod = "POST"
            let data = try JSONSerialization.data(withJSONObject: ["path": id])
            result.setValue(String(decoding: data, as: UTF8.self), forHTTPHeaderField: "Dropbox-API-Arg")
            return result
        case .oneDrive:
            let data = try await object(request("https://graph.microsoft.com/v1.0/me/drive/items/" + id,
                query: [.init(name: "$select", value: "id,@microsoft.graph.downloadUrl")]))
            guard data["id"] as? String == id, let link = data["@microsoft.graph.downloadUrl"] as? String,
                  let url = URL(string: link), url.scheme == "https", url.host != nil,
                  url.user == nil, url.password == nil else { throw URLError(.cannotParseResponse) }
            return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        default: throw URLError(.unsupportedURL)
        }
    }

    func downloadRequest(itemID: String) async throws -> URLRequest {
        try await verifyAccount()
        return try await download(for: itemID)
    }

    func subtitles(itemID: String) async throws -> [(OfflineSidecar, URLRequest)] {
        let items = try await list()
        guard let item = items.first(where: { $0.id == itemID }) else { throw URLError(.fileDoesNotExist) }
        let stem = (item.name as NSString).deletingPathExtension
        var results: [(OfflineSidecar, URLRequest)] = []
        for item in items {
            let name = (item.name as NSString).deletingPathExtension
            let ext = (item.name as NSString).pathExtension.lowercased()
            guard ["srt", "ass", "ssa", "vtt"].contains(ext), name == stem || name.hasPrefix(stem + ".") else { continue }
            let suffix = name == stem ? "" : String(name.dropFirst(stem.count + 1))
            let track = OfflineSidecar(id: ServerCatalogueTitle.hash(item.id), format: ext,
                language: suffix.split(separator: ".").first.map(String.init) ?? "",
                title: suffix.isEmpty ? "External Subtitle" : suffix)
            results.append((track, try await download(for: item.id)))
        }
        return results
    }
}
