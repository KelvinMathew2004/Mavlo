import SwiftUI
import CryptoKit

let defaults = UserDefaults.standard

func bundledToolPath(_ name: String) -> String {
    let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)").path
    if Bundle.main.url(forResource: "manifest", withExtension: "json", subdirectory: "DependencyNotices") != nil {
        return bundled
    }
    let candidates = [
        bundled,
        "/opt/homebrew/bin/\(name)",
        "/usr/local/bin/\(name)"
    ]
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/opt/homebrew/bin/\(name)"
}

/// Match full path components and resolve aliases expressed as symbolic links.
func isProtectedLibraryURL(_ url: URL, roots: Set<String>, includingDescendants: Bool = false) -> Bool {
    guard url.isFileURL, !roots.isEmpty else { return false }
    let path = url.resolvingSymlinksInPath().standardizedFileURL.path
    return roots.contains { root in
        let protected = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path
        return path == protected || path.hasPrefix(protected.hasSuffix("/") ? protected : protected + "/")
            || (includingDescendants && protected.hasPrefix(path.hasSuffix("/") ? path : path + "/"))
    }
}

let cache: URL = {
    let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    let mavloDir = base.appendingPathComponent("Mavlo")
    let legacyDir = base.appendingPathComponent("Defuse")
    if !FileManager.default.fileExists(atPath: mavloDir.path),
       FileManager.default.fileExists(atPath: legacyDir.path) {
        try? FileManager.default.moveItem(at: legacyDir, to: mavloDir)
    }
    return mavloDir
}()
// Broad Infuse-class container + audiophile DSD/SACD coverage natively decoded by libmpv / FFmpeg.
let extensions = Set("mkv mp4 m4v mov avi ts mts m2ts webm mpg mpeg mpe m2v mp2 wmv asf flv f4v vob ogv ogm mxf 3gp divx rmvb wtv iso img strm dsf dff".split(separator: " ").map(String.init))

struct Film: Identifiable, Hashable, Sendable {
    let url: URL
    private var legacyIdentity: String { bdmvRoot?.path ?? dvdRoot?.path ?? (url.isFileURL ? url.path : url.absoluteString) }
    var id: String {
        if let server = remoteServerID, let item = remoteItemID {
            return ServerCatalogueTitle.identity(serverID: server, itemID: item)
        }
        return legacyIdentity
    }
    var isRemote: Bool { !url.isFileURL }
    var isCataloguePlaceholder: Bool { url.scheme == "mavlo-catalogue" }
    var isBluRayDisc: Bool { bdmvRoot != nil }
    var isDVDDisc: Bool { dvdRoot != nil }
    let title: String
    let year: String
    let season: Int?
    let episode: Int?
    let addedDate: Date
    let remoteTMDBID: Int?
    let remoteDuration: Double?
    let remoteServerID: UUID?
    let remoteItemID: String?
    private(set) var remoteSeriesID: String?
    let sourceName: String?
    let bdmvRoot: URL?
    let dvdRoot: URL?
    let bluRayTitles: [BluRayTitle]
    let extras: [URL]
    private(set) var offlineKey: String?
    private(set) var offlineCertification: String?
    private(set) var offlineDownloadID: UUID?

    var label: String {
        if let season, let episode { return "S\(season) E\(episode)" }
        return year
    }
    var key: String { offlineKey ?? ServerCatalogueTitle.hash(legacyIdentity) }
    var collectionKey: String {
        let identity: String
        if episode != nil {
            identity = "show:" + title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        } else if let server = remoteServerID, let item = remoteItemID {
            identity = "server:\(server.uuidString):\(item)"
        } else {
            return key
        }
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var frame: URL { cache.appendingPathComponent(key + ".jpg") }

    private static let extraFolderNames: Set<String> = [
        "extras", "featurettes", "behind the scenes", "deleted scenes",
        "bonus", "bonus features", "special features", "interviews", "scenes", "shorts", "trailers"
    ]

    private static let extraSuffixTokens = [
        "-featurette", "-behindthescenes", "-deleted", "-interview", "-scene", "-short", "-trailer", "-extra"
    ]

    static func isExtraFile(_ url: URL) -> Bool {
        let parent = url.deletingLastPathComponent().lastPathComponent.lowercased()
        if extraFolderNames.contains(parent) { return true }
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        return extraSuffixTokens.contains { stem.hasSuffix($0) }
    }

    private static func parseFilename(_ rawName: String) -> (title: String, year: String, season: Int?, episode: Int?) {
        let raw = rawName.replacingOccurrences(of: "[._]+", with: " ", options: .regularExpression)
        let ep = raw.firstMatch(of: /(?i)\bS(\d{1,2})E(\d{1,3})\b/)
        let season = ep.flatMap { Int($0.1) }
        let episode = ep.flatMap { Int($0.2) }
        let date = raw.matches(of: /\b(?:19|20)\d\d\b/).first { $0.range.lowerBound != raw.startIndex }
        let year = date.map { String($0.0) } ?? ""
        let quality = raw.firstMatch(of: /(?i)\b(?:4320p|8k|2160p|4k|uhd|1080[pi]|720p|576p|480p|bluray|blu-ray|bdmv|remux|web-dl|webrip|hdtv|x265|x264)\b/)
        let end = [ep?.range.lowerBound, date?.range.lowerBound, quality?.range.lowerBound].compactMap { $0 }.min() ?? raw.endIndex
        let clean = raw[..<end].trimmingCharacters(in: CharacterSet(charactersIn: " -(["))
        return (clean.isEmpty ? raw : clean, year, season, episode)
    }

    init(_ file: URL, extras: [URL] = []) {
        url = file
        let parsed = Self.parseFilename(file.deletingPathExtension().lastPathComponent)
        title = parsed.title
        year = parsed.year
        season = parsed.season
        episode = parsed.episode
        let vals = try? file.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey])
        addedDate = vals?.addedToDirectoryDate ?? vals?.creationDate ?? vals?.contentModificationDate ?? .distantPast
        remoteTMDBID = nil
        remoteDuration = nil
        remoteServerID = nil
        remoteItemID = nil
        sourceName = nil
        bdmvRoot = nil
        dvdRoot = nil
        bluRayTitles = []
        self.extras = extras
    }

    /// Creates a single clean movie entry for a parsed Blu-ray `BDMV` disc folder.
    init(bluRayRoot: URL, titles: [BluRayTitle], extras: [URL] = []) {
        let primaryStream = titles.first?.streamPaths.first.map { URL(fileURLWithPath: $0) } ?? bluRayRoot
        url = primaryStream
        let folderName = bluRayRoot.lastPathComponent.uppercased() == "BDMV"
            ? bluRayRoot.deletingLastPathComponent().lastPathComponent
            : bluRayRoot.lastPathComponent
        let parsed = Self.parseFilename(folderName)
        title = parsed.title
        year = parsed.year
        season = nil
        episode = nil
        let vals = try? bluRayRoot.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey])
        addedDate = vals?.addedToDirectoryDate ?? vals?.creationDate ?? vals?.contentModificationDate ?? .distantPast
        remoteTMDBID = nil
        remoteDuration = titles.first?.duration
        remoteServerID = nil
        remoteItemID = nil
        sourceName = "Blu-ray"
        bdmvRoot = bluRayRoot
        dvdRoot = nil
        bluRayTitles = titles
        self.extras = extras
    }

    init(dvdRoot: URL, extras: [URL] = []) {
        url = dvdRoot
        let folderName = dvdRoot.lastPathComponent.uppercased() == "VIDEO_TS"
            ? dvdRoot.deletingLastPathComponent().lastPathComponent
            : dvdRoot.lastPathComponent
        let parsed = Self.parseFilename(folderName)
        title = parsed.title
        year = parsed.year
        season = nil
        episode = nil
        let vals = try? dvdRoot.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey])
        addedDate = vals?.addedToDirectoryDate ?? vals?.creationDate ?? vals?.contentModificationDate ?? .distantPast
        remoteTMDBID = nil
        remoteDuration = nil
        remoteServerID = nil
        remoteItemID = nil
        sourceName = "DVD"
        bdmvRoot = nil
        self.dvdRoot = dvdRoot
        bluRayTitles = []
        self.extras = extras
    }

    init(remoteURL: URL, title: String, year: String = "", season: Int? = nil, episode: Int? = nil,
         addedDate: Date = .distantPast, tmdbID: Int? = nil, duration: Double? = nil,
         serverID: UUID? = nil, itemID: String? = nil, seriesID: String? = nil, sourceName: String? = nil) {
        self.url = remoteURL
        if season == nil && episode == nil && year.isEmpty {
            let parsed = Self.parseFilename(title.isEmpty ? remoteURL.deletingPathExtension().lastPathComponent : title)
            self.title = parsed.title
            self.year = parsed.year
            self.season = parsed.season
            self.episode = parsed.episode
        } else {
            self.title = title.isEmpty ? remoteURL.deletingPathExtension().lastPathComponent : title
            self.year = year
            self.season = season
            self.episode = episode
        }
        self.addedDate = addedDate
        self.remoteTMDBID = tmdbID
        self.remoteDuration = duration
        self.remoteServerID = serverID
        self.remoteItemID = itemID
        self.remoteSeriesID = seriesID
        self.sourceName = sourceName
        self.bdmvRoot = nil
        self.dvdRoot = nil
        self.bluRayTitles = []
        self.extras = []
    }

    init(catalogue: ServerCatalogueTitle, serverID: UUID) {
        let placeholder = URL(string: "mavlo-catalogue://\(serverID.uuidString)/\(ServerCatalogueTitle.hash(catalogue.itemID))")!
        self.init(remoteURL: placeholder, title: catalogue.title, year: catalogue.year,
                  season: catalogue.season, episode: catalogue.episode, addedDate: catalogue.addedDate,
                  tmdbID: catalogue.tmdbID, duration: catalogue.duration,
                  serverID: serverID, itemID: catalogue.itemID, seriesID: catalogue.seriesID, sourceName: catalogue.sourceName)
        offlineKey = catalogue.mediaKey
    }

    func preservingMediaKey(_ key: String) -> Film {
        var film = self
        film.offlineKey = key
        return film
    }

    var catalogueTitle: ServerCatalogueTitle? {
        guard let itemID = remoteItemID else { return nil }
        return ServerCatalogueTitle(itemID: itemID, mediaKey: key, title: title, year: year,
                                    season: season, episode: episode, tmdbID: remoteTMDBID,
                                    duration: remoteDuration, seriesID: remoteSeriesID,
                                    sourceName: sourceName ?? "Server", addedDate: addedDate)
    }

    static func videoTSDirectory(in root: URL) -> URL? {
        let fm = FileManager.default
        let direct = root.appendingPathComponent("VIDEO_TS", isDirectory: true)
        let candidate = root.lastPathComponent.uppercased() == "VIDEO_TS" ? root : direct
        let ifo = candidate.appendingPathComponent("VIDEO_TS.IFO")
        return fm.fileExists(atPath: ifo.path) ? candidate : nil
    }

    init(download: OfflineTitle, file: URL) {
        url = file
        title = download.title
        year = download.year
        season = download.season
        episode = download.episode
        addedDate = .now
        remoteTMDBID = download.tmdbID
        remoteDuration = download.duration
        remoteServerID = download.serverID
        remoteItemID = download.itemID
        sourceName = download.sourceName
        bdmvRoot = nil
        dvdRoot = nil
        bluRayTitles = []
        extras = []
        offlineKey = download.mediaKey
        offlineCertification = download.certification
        offlineDownloadID = download.id
    }

    func isProtected(from roots: Set<String>) -> Bool {
        guard !roots.isEmpty else { return false }
        if let discRoot = bdmvRoot, let folder = BluRayParser.bdmvDirectory(in: discRoot) {
            return isProtectedLibraryURL(folder, roots: roots, includingDescendants: true)
        }
        if let discRoot = dvdRoot, let folder = Self.videoTSDirectory(in: discRoot) {
            return isProtectedLibraryURL(folder, roots: roots, includingDescendants: true)
        }
        return isProtectedLibraryURL(bdmvRoot ?? dvdRoot ?? url, roots: roots)
            || isProtectedLibraryURL(url, roots: roots)
    }

    func localTrashTarget(protectedPaths: Set<String>) -> URL {
        if let discRoot = bdmvRoot ?? dvdRoot { return discRoot }
        guard url.isFileURL, episode == nil, offlineDownloadID == nil else { return url }
        let folder = url.deletingLastPathComponent()
        let parsed = Self.parseFilename(folder.lastPathComponent)
        func normalized(_ value: String) -> String {
            value.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let movieTitle = normalized(title)
        guard !movieTitle.isEmpty, parsed.episode == nil, normalized(parsed.title) == movieTitle,
              parsed.year.isEmpty || year.isEmpty || parsed.year == year else { return url }
        return MovieTrashTarget.dedicatedFolder(for: url, protectedPaths: protectedPaths) ?? url
    }

    static func scan(_ paths: [String], excluding protectedRoots: Set<String> = []) -> [Film] {
        var regularFiles = Set<URL>()
        var extraFiles = [URL]()
        var discs = [Film]()
        var seenDiscRoots = Set<String>()

        for path in paths {
            let root = URL(fileURLWithPath: path)
            guard !isProtectedLibraryURL(root, roots: protectedRoots) else { continue }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir) else { continue }
            if !isDir.boolValue {
                if extensions.contains(root.pathExtension.lowercased()) { regularFiles.insert(root) }
                continue
            }

            if let discFolder = BluRayParser.bdmvDirectory(in: root) {
                guard !isProtectedLibraryURL(discFolder, roots: protectedRoots, includingDescendants: true) else { continue }
                let titles = BluRayParser.parseDisc(at: root)
                if !titles.isEmpty && seenDiscRoots.insert(root.path).inserted {
                    discs.append(Film(bluRayRoot: root, titles: titles))
                }
                continue
            }
            if let discFolder = videoTSDirectory(in: root) {
                guard !isProtectedLibraryURL(discFolder, roots: protectedRoots, includingDescendants: true) else { continue }
                let discRoot = root.lastPathComponent.uppercased() == "VIDEO_TS" ? root.deletingLastPathComponent() : root
                if seenDiscRoots.insert(discRoot.path).inserted {
                    discs.append(Film(dvdRoot: discRoot))
                }
                continue
            }

            let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
            while let url = enumerator?.nextObject() as? URL {
                if isProtectedLibraryURL(url, roots: protectedRoots) {
                    enumerator?.skipDescendants()
                    continue
                }
                let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                if vals?.isDirectory == true {
                    if let discFolder = BluRayParser.bdmvDirectory(in: url) {
                        guard !isProtectedLibraryURL(discFolder, roots: protectedRoots, includingDescendants: true) else {
                            enumerator?.skipDescendants()
                            continue
                        }
                        let discRoot = url.lastPathComponent.uppercased() == "BDMV" ? url.deletingLastPathComponent() : url
                        if seenDiscRoots.insert(discRoot.path).inserted {
                            let titles = BluRayParser.parseDisc(at: discRoot)
                            if !titles.isEmpty {
                                discs.append(Film(bluRayRoot: discRoot, titles: titles))
                            }
                        }
                        enumerator?.skipDescendants()
                        continue
                    }
                    if let discFolder = videoTSDirectory(in: url) {
                        guard !isProtectedLibraryURL(discFolder, roots: protectedRoots, includingDescendants: true) else {
                            enumerator?.skipDescendants()
                            continue
                        }
                        let discRoot = url.lastPathComponent.uppercased() == "VIDEO_TS" ? url.deletingLastPathComponent() : url
                        if seenDiscRoots.insert(discRoot.path).inserted {
                            discs.append(Film(dvdRoot: discRoot))
                        }
                        enumerator?.skipDescendants()
                        continue
                    }
                } else if vals?.isRegularFile == true,
                          extensions.contains(url.pathExtension.lowercased()) {
                    if !url.path.contains("/BDMV/STREAM/") && !url.path.contains("/VIDEO_TS/") {
                        if isExtraFile(url) {
                            extraFiles.append(url)
                        } else {
                            regularFiles.insert(url)
                        }
                    }
                }
            }
        }

        // Attach Extras/Featurettes to their sibling/parent movie folder so the main grid stays uncluttered.
        var extrasByParentDir = [String: [URL]]()
        for ex in extraFiles.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let parent = ex.deletingLastPathComponent()
            let ownerDir = extraFolderNames.contains(parent.lastPathComponent.lowercased())
                ? parent.deletingLastPathComponent().path
                : parent.path
            extrasByParentDir[ownerDir, default: []].append(ex)
        }

        let fileFilms = regularFiles
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { file -> Film in
                let dir = file.deletingLastPathComponent().path
                let matchedExtras = extrasByParentDir[dir] ?? []
                return Film(file, extras: matchedExtras)
            }
        let discFilms = discs.map { disc -> Film in
            let dir = disc.bdmvRoot?.path ?? disc.url.deletingLastPathComponent().path
            let matchedExtras = extrasByParentDir[dir] ?? []
            return matchedExtras.isEmpty ? disc : Film(bluRayRoot: disc.bdmvRoot ?? disc.url, titles: disc.bluRayTitles, extras: matchedExtras)
        }
        return (discFilms + fileFilms).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

enum RemoteStreamQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case original = "original"
    case hd1080High = "1080p12"
    case hd1080Med = "1080p6"
    case hd720 = "720p3"
    case sd480 = "480p1"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return "Original (Direct Play)"
        case .hd1080High: return "1080p · 12 Mbps"
        case .hd1080Med: return "1080p · 6 Mbps"
        case .hd720: return "720p · 3 Mbps"
        case .sd480: return "480p · 1.5 Mbps"
        }
    }

    var shortLabel: String {
        switch self {
        case .original: return "Original"
        case .hd1080High: return "1080p 12M"
        case .hd1080Med: return "1080p 6M"
        case .hd720: return "720p"
        case .sd480: return "480p"
        }
    }

    var maxBitrateBps: Int {
        switch self {
        case .original: return 0
        case .hd1080High: return 12_000_000
        case .hd1080Med: return 6_000_000
        case .hd720: return 3_000_000
        case .sd480: return 1_500_000
        }
    }

    var maxDimensions: (w: Int, h: Int) {
        switch self {
        case .original: return (0, 0)
        case .hd1080High, .hd1080Med: return (1920, 1080)
        case .hd720: return (1280, 720)
        case .sd480: return (854, 480)
        }
    }
}

enum RemoteStreamTranscoder {
    static func supportsTranscoding(_ film: Film, servers: [MediaServer]) -> Bool {
        guard film.isRemote,
              let sid = film.remoteServerID,
              let itemID = film.remoteItemID, !itemID.isEmpty,
              let server = servers.first(where: { $0.id == sid }) else { return false }
        return server.kind == .plex || server.kind == .jellyfin || server.kind == .emby
    }

    static func streamURL(for film: Film, servers: [MediaServer], quality: RemoteStreamQuality) -> URL {
        guard let sid = film.remoteServerID,
              let itemID = film.remoteItemID, !itemID.isEmpty,
              let server = servers.first(where: { $0.id == sid }) else { return film.url }

        if quality == .original {
            guard var components = URLComponents(url: film.url, resolvingAgainstBaseURL: false) else { return film.url }
            var query = components.queryItems ?? []
            let name = server.kind == .plex ? "X-Plex-Client-Identifier" : "DeviceId"
            query.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            query.append(URLQueryItem(name: name, value: ServerPlaybackIdentity.clientID))
            components.queryItems = query
            return components.url ?? film.url
        }

        var base = server.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.contains("://") { base = "http://" + base }
        while base.hasSuffix("/") { base.removeLast() }
        let key = server.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !key.isEmpty else { return film.url }
        let dims = quality.maxDimensions

        switch server.kind {
        case .jellyfin, .emby:
            guard var comps = URLComponents(string: "\(base)/Videos/\(itemID)/stream.mp4") else { return film.url }
            comps.queryItems = [
                URLQueryItem(name: "static", value: "false"),
                URLQueryItem(name: "videoCodec", value: "h264"),
                URLQueryItem(name: "audioCodec", value: "aac"),
                URLQueryItem(name: "maxStreamingBitrate", value: String(quality.maxBitrateBps)),
                URLQueryItem(name: "maxWidth", value: String(dims.w)),
                URLQueryItem(name: "maxHeight", value: String(dims.h)),
                URLQueryItem(name: "audioBitRate", value: "192000"),
                URLQueryItem(name: "maxAudioChannels", value: "2"),
                URLQueryItem(name: "DeviceId", value: ServerPlaybackIdentity.clientID),
                URLQueryItem(name: "api_key", value: key)
            ]
            return comps.url ?? film.url

        case .plex:
            guard var comps = URLComponents(string: "\(base)/video/:/transcode/universal/start.m3u8") else { return film.url }
            comps.queryItems = [
                URLQueryItem(name: "path", value: "/library/metadata/\(itemID)"),
                URLQueryItem(name: "mediaIndex", value: "0"),
                URLQueryItem(name: "partIndex", value: "0"),
                URLQueryItem(name: "protocol", value: "hls"),
                URLQueryItem(name: "directPlay", value: "0"),
                URLQueryItem(name: "directStream", value: "0"),
                URLQueryItem(name: "videoQuality", value: "75"),
                URLQueryItem(name: "maxVideoBitrate", value: String(quality.maxBitrateBps / 1000)),
                URLQueryItem(name: "videoResolution", value: "\(dims.w)x\(dims.h)"),
                URLQueryItem(name: "X-Plex-Client-Identifier", value: ServerPlaybackIdentity.clientID),
                URLQueryItem(name: "X-Plex-Product", value: "Mavlo"),
                URLQueryItem(name: "X-Plex-Platform", value: "macOS"),
                URLQueryItem(name: "X-Plex-Token", value: key)
            ]
            return comps.url ?? film.url

        default:
            return film.url
        }
    }
}

struct MediaServer: Identifiable, Codable, Hashable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case jellyfin = "Jellyfin"
        case emby = "Emby"
        case plex = "Plex"
        case smb = "SMB Share"
        case webdav = "WebDAV"
        case m3u = "M3U Playlist"
        case googleDrive = "Google Drive"
        case dropbox = "Dropbox"
        case oneDrive = "OneDrive"

        var isCloudFolder: Bool { [.googleDrive, .dropbox, .oneDrive].contains(self) }

        var sourceAddressLabel: String {
            switch self {
            case .smb: return "SMB share URL"
            case .m3u: return "Playlist URL"
            case .webdav: return "WebDAV folder URL"
            case .googleDrive, .oneDrive: return "Folder ID or root"
            case .dropbox: return "Folder path, such as /Movies"
            default: return "Server URL"
            }
        }

        var sourceCredentialLabel: String {
            switch self {
            case .plex: return "Plex token"
            case .smb, .webdav: return "Username:Password (optional)"
            case .m3u: return "Bearer token (optional)"
            case .googleDrive, .dropbox, .oneDrive: return "Read-only access token"
            default: return "API key"
            }
        }
    }
    var id: UUID = UUID()
    var kind: Kind
    var name: String
    var baseURL: String
    var apiKey: String
    var watchUserID: String? = nil
    var cloudAccount: String? = nil

    var cloudCredentialKey: String { "cloudFolder." + id.uuidString }
    var supportsWatchSync: Bool { [.plex, .jellyfin, .emby].contains(kind) }
    var supportsOfflineCatalogue: Bool { supportsWatchSync || kind == .webdav || kind.isCloudFolder }
    var catalogueEndpointKey: String {
        if kind.isCloudFolder { return ServerCatalogueTitle.hash(kind.rawValue + "|" + (cloudAccount ?? "") + "|" + baseURL) }
        return kind == .webdav ? WebDAVSource.endpointKey(self) : ServerCatalogue.endpointKey(kind: kind.rawValue, address: baseURL)
    }
}

enum ServerSourceError: Error {
    case http(Int)

    static func require(_ response: URLResponse, status: Int = 200) throws {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == status else { throw Self.http(http.statusCode) }
    }
}

enum ServerConnectionCheck: Equatable {
    case connected(count: Int?, milliseconds: Int)
    case failed(String)

    var message: String {
        switch self {
        case let .connected(count, milliseconds):
            if let count { return "Connected · \(count) titles · \(milliseconds) ms" }
            return "Connected · \(milliseconds) ms"
        case let .failed(reason): return reason
        }
    }
}

/// Imports movies and TV episodes from Jellyfin, Emby, Plex, SMB network shares, WebDAV, or M3U playlists
/// so they appear and stream in Mavlo identically to local files.
actor MediaServerClient {
    static let shared = MediaServerClient()

    func normalizedBase(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    func playbackDecision(for film: Film, servers: [MediaServer]) async -> ServerPlaybackDecision? {
        guard let serverID = film.remoteServerID, let itemID = film.remoteItemID,
              let server = servers.first(where: { $0.id == serverID }), server.supportsWatchSync,
              !server.apiKey.isEmpty else { return nil }
        let plex = server.kind == .plex
        guard let url = URL(string: normalizedBase(server.baseURL) + (plex ? "/status/sessions" : "/Sessions")) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(server.apiKey, forHTTPHeaderField: plex ? "X-Plex-Token" : "X-Emby-Token")
        if plex { request.setValue(ServerPlaybackIdentity.clientID, forHTTPHeaderField: "X-Plex-Client-Identifier") }
        else { request.setValue(ServerPlaybackIdentity.embyAuthorization, forHTTPHeaderField: "X-Emby-Authorization") }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return plex ? ServerPlaybackDecision.plex(data, deviceID: ServerPlaybackIdentity.clientID, itemID: itemID)
            : ServerPlaybackDecision.jellyfin(data, deviceID: ServerPlaybackIdentity.clientID, itemID: itemID)
    }

    func originalDownloadRequest(itemID: String, server: MediaServer) async throws -> URLRequest {
        if server.kind.isCloudFolder { return try await CloudFolderSource(server: server).downloadRequest(itemID: itemID) }
        if server.kind == .webdav { return try WebDAVSource(server: server).downloadRequest(itemID: itemID) }
        guard server.supportsWatchSync, !server.apiKey.isEmpty,
              itemID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { throw URLError(.userAuthenticationRequired) }
        let base = normalizedBase(server.baseURL)
        guard var endpoint = URLComponents(string: base + "/Videos/\(itemID)/stream") else { throw URLError(.badURL) }
        if server.kind == .plex {
            guard let url = URL(string: base + "/library/metadata/\(itemID)") else { throw URLError(.badURL) }
            var request = URLRequest(url: url, timeoutInterval: 10)
            request.setValue(server.apiKey, forHTTPHeaderField: "X-Plex-Token")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let container = root["MediaContainer"] as? [String: Any],
                  let metadata = (container["Metadata"] as? [[String: Any]])?.first,
                  let media = (metadata["Media"] as? [[String: Any]])?.first,
                  let part = (media["Part"] as? [[String: Any]])?.first,
                  let path = part["key"] as? String, path.hasPrefix("/"), !path.hasPrefix("//"),
                  let direct = URLComponents(string: base + path),
                  direct.host == endpoint.host, direct.scheme == endpoint.scheme else { throw URLError(.cannotParseResponse) }
            endpoint = direct
            var query = endpoint.queryItems ?? []
            query.removeAll { $0.name.lowercased() == "x-plex-token" }
            query.append(URLQueryItem(name: "X-Plex-Token", value: server.apiKey))
            endpoint.queryItems = query
        } else {
            endpoint.queryItems = [URLQueryItem(name: "static", value: "true"),
                                   URLQueryItem(name: "api_key", value: server.apiKey)]
        }
        guard let url = endpoint.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    func checkConnection(to server: MediaServer) async -> ServerConnectionCheck {
        let start = ContinuousClock.now
        do {
            let count: Int?
            if server.kind == .smb {
                guard await SMBMountHelper.mount(rawURL: server.baseURL, credentials: server.apiKey) != nil else {
                    return .failed("Could not mount the share. Check the address and credentials.")
                }
                count = nil
            } else {
                count = try await fetchFilms(from: server).count
            }
            let elapsed = start.duration(to: .now).components
            return .connected(count: count, milliseconds: Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
        } catch ServerSourceError.http(let status) {
            if status == 401 || status == 403 { return .failed("Access denied. Check the source credentials.") }
            if status == 404 { return .failed("Source endpoint was not found. Check the address.") }
            return .failed("Server returned HTTP \(status).")
        } catch let error as URLError {
            switch error.code {
            case .timedOut: return .failed("The connection timed out.")
            case .badURL, .unsupportedURL: return .failed("Check the source address and credentials.")
            case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost:
                return .failed("The source could not be reached.")
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .secureConnectionFailed:
                return .failed("Could not establish a trusted secure connection.")
            default: return .failed("The source did not return a valid response.")
            }
        } catch {
            return .failed("The source did not return a valid catalogue.")
        }
    }

    func fetchFilms(from server: MediaServer) async throws -> [Film] {
        switch server.kind {
        case .jellyfin, .emby:
            return try await fetchJellyfinOrEmby(server)
        case .plex:
            return try await fetchPlex(server)
        case .smb:
            return await fetchSMB(server)
        case .webdav:
            return try await fetchWebDAV(server)
        case .m3u:
            return try await fetchM3U(server)
        case .googleDrive, .dropbox, .oneDrive:
            return try await CloudFolderSource(server: server).films()
        }
    }

    private func fetchSMB(_ server: MediaServer) async -> [Film] {
        guard let mounted = await SMBMountHelper.mount(rawURL: server.baseURL, credentials: server.apiKey) else {
            return []
        }
        return await Task.detached(priority: .utility) {
            Film.scan([mounted.path])
        }.value
    }

    private func fetchJellyfinOrEmby(_ server: MediaServer) async throws -> [Film] {
        struct Response: Decodable {
            struct Item: Decodable {
                let Id: String
                let Name: String?
                let itemType: String?
                let SeriesName: String?
                let SeriesId: String?
                let ParentIndexNumber: Int?
                let IndexNumber: Int?
                let ProductionYear: Int?
                let RunTimeTicks: Int64?
                let ProviderIds: [String: String]?

                enum CodingKeys: String, CodingKey {
                    case Id, Name, SeriesName, SeriesId, ParentIndexNumber, IndexNumber, ProductionYear, RunTimeTicks, ProviderIds
                    case itemType = "Type"
                }
            }
            let Items: [Item]?
        }
        let base = normalizedBase(server.baseURL)
        let key = server.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !key.isEmpty else { throw URLError(.badURL) }

        var comps = URLComponents(string: base + "/Items")!
        comps.queryItems = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Episode"),
            URLQueryItem(name: "Fields", value: "ProviderIds,RunTimeTicks,ProductionYear"),
            URLQueryItem(name: "SortBy", value: "SortName"),
            URLQueryItem(name: "Limit", value: "500")
        ]
        guard let url = comps.url else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.setValue(key, forHTTPHeaderField: "X-Emby-Token")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req)
        try ServerSourceError.require(resp)
        let items = try JSONDecoder().decode(Response.self, from: data).Items ?? []
        let source = server.name.isEmpty ? server.kind.rawValue : server.name

        var films = [Film]()
        for item in items {
            let isEpisode = item.itemType == "Episode"
            let title = isEpisode ? (item.SeriesName ?? item.Name ?? "Untitled") : (item.Name ?? "Untitled")
            let tmdb = item.ProviderIds?["Tmdb"].flatMap(Int.init) ?? item.ProviderIds?["tmdb"].flatMap(Int.init)
            let duration = item.RunTimeTicks.map { Double($0) / 10_000_000.0 }
            var stream = URLComponents(string: "\(base)/Videos/\(item.Id)/stream")!
            stream.queryItems = [
                URLQueryItem(name: "static", value: "true"),
                URLQueryItem(name: "api_key", value: key)
            ]
            guard let streamURL = stream.url else { continue }
            films.append(Film(
                remoteURL: streamURL,
                title: title,
                year: item.ProductionYear.map(String.init) ?? "",
                season: isEpisode ? item.ParentIndexNumber : nil,
                episode: isEpisode ? item.IndexNumber : nil,
                tmdbID: tmdb,
                duration: duration,
                serverID: server.id,
                itemID: item.Id,
                seriesID: isEpisode ? item.SeriesId : nil,
                sourceName: source
            ))
        }
        return films
    }

    private func fetchPlex(_ server: MediaServer) async throws -> [Film] {
        struct Sections: Decodable {
            struct Container: Decodable {
                struct Dir: Decodable { let key: String; let type: String }
                let Directory: [Dir]?
            }
            let MediaContainer: Container
        }
        struct LibraryItems: Decodable {
            struct Container: Decodable {
                struct Meta: Decodable {
                    struct Media: Decodable {
                        struct Part: Decodable { let key: String? }
                        let Part: [Part]?
                    }
                    let ratingKey: String?
                    let title: String?
                    let grandparentTitle: String?
                    let grandparentRatingKey: String?
                    let parentIndex: Int?
                    let index: Int?
                    let year: Int?
                    let duration: Int?
                    let Media: [Media]?
                }
                let Metadata: [Meta]?
            }
            let MediaContainer: Container
        }
        let base = normalizedBase(server.baseURL)
        let token = server.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !token.isEmpty,
              let secURL = URL(string: "\(base)/library/sections") else { throw URLError(.badURL) }

        func get<T: Decodable>(_ type: T.Type, url: URL) async throws -> T {
            var req = URLRequest(url: url, timeoutInterval: 12)
            req.setValue(token, forHTTPHeaderField: "X-Plex-Token")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, resp) = try await URLSession.shared.data(for: req)
            try ServerSourceError.require(resp)
            return try JSONDecoder().decode(type, from: data)
        }

        let sections = try await get(Sections.self, url: secURL).MediaContainer.Directory ?? []
        let source = server.name.isEmpty ? "Plex" : server.name
        var films = [Film]()
        for sec in sections where sec.type == "movie" || sec.type == "show" {
            let typeParam = sec.type == "movie" ? "1" : "4"
            guard let listURL = URL(string: "\(base)/library/sections/\(sec.key)/all?type=\(typeParam)") else { continue }
            let items = try await get(LibraryItems.self, url: listURL).MediaContainer.Metadata ?? []
            for item in items {
                guard let partKey = item.Media?.first?.Part?.first?.key,
                      var comps = URLComponents(string: base + partKey) else { continue }
                var q = comps.queryItems ?? []
                q.append(URLQueryItem(name: "X-Plex-Token", value: token))
                comps.queryItems = q
                guard let streamURL = comps.url else { continue }
                let isEpisode = sec.type == "show"
                films.append(Film(
                    remoteURL: streamURL,
                    title: isEpisode ? (item.grandparentTitle ?? item.title ?? "Untitled") : (item.title ?? "Untitled"),
                    year: item.year.map(String.init) ?? "",
                    season: isEpisode ? item.parentIndex : nil,
                    episode: isEpisode ? item.index : nil,
                    tmdbID: nil,
                    duration: item.duration.map { Double($0) / 1000.0 },
                    serverID: server.id,
                    itemID: item.ratingKey,
                    seriesID: isEpisode ? item.grandparentRatingKey : nil,
                    sourceName: source
                ))
            }
        }
        return films
    }

    func offlineSubtitleRequests(_ server: MediaServer, itemID: String) async throws -> [(OfflineSidecar, URLRequest)] {
        if server.kind.isCloudFolder { return try await CloudFolderSource(server: server).subtitles(itemID: itemID) }
        if server.kind == .webdav { return try await WebDAVSource(server: server).subtitles(itemID: itemID) }
        return try await mediaServerSubtitleRequests(server, itemID: itemID)
    }

    private func fetchWebDAV(_ server: MediaServer) async throws -> [Film] {
        try await WebDAVSource(server: server).films()
    }

    private func fetchM3U(_ server: MediaServer) async throws -> [Film] {
        let rawURL = normalizedBase(server.baseURL)
        guard let url = URL(string: rawURL) else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: 15)
        let token = server.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        try ServerSourceError.require(resp)
        guard let text = String(data: data, encoding: .utf8) else { throw URLError(.badServerResponse) }

        let source = server.name.isEmpty ? "Playlist" : server.name
        var films = [Film]()
        var pendingTitle = ""
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTINF:") {
                if let comma = line.lastIndex(of: ",") {
                    pendingTitle = String(line[line.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
                }
            } else if !line.hasPrefix("#"), let streamURL = URL(string: line) {
                let title = pendingTitle.isEmpty ? streamURL.deletingPathExtension().lastPathComponent : pendingTitle
                films.append(Film(remoteURL: streamURL, title: title, sourceName: source))
                pendingTitle = ""
            }
        }
        return films
    }
}

struct CastMember: Codable, Hashable, Identifiable, Sendable {
    let name: String
    let character: String?
    let profile_path: String?
    var id: String { "\(name)|\(character ?? "")" }
}

struct TrailerVideo: Codable, Hashable, Identifiable, Sendable {
    let key: String
    let name: String
    let official: Bool?
    var id: String { key }
}

struct StudioBrand: Codable, Hashable, Identifiable, Sendable {
    let name: String
    let logo_path: String?
    var id: String { name }
}

struct EpisodeDetails: Codable, Hashable, Sendable {
    let episode_number: Int
    let name: String?
    let overview: String?
    let still_path: String?
    let air_date: String?
    let runtime: Int?
    let vote_average: Double?
    let vote_count: Int?
}

struct Match: Codable {
    var title: String?
    var name: String?
    var id: Int
    var vote_average: Double?
    var overview: String?
    var poster_path: String?
    var backdrop_path: String?
    var release_date: String?
    var first_air_date: String?
    var genre_ids: [Int]?
    var genres: [String]?
    var details_checked: Bool?
    var logo_path: String?
    var logo_checked: Bool?
    var logo_version: Int?
    var director: String?
    var cast: [String]?
    var trailer_key: String?
    var credits_checked: Bool?
    var collection_id: Int?
    var collection_name: String?
    var collection_checked: Bool?
    var has_mid_credits: Bool?
    var has_post_credits: Bool?
    var stingers_checked: Bool?
    var tagline: String?
    var certification: String?
    var original_language: String?
    var budget: Int64?
    var revenue: Int64?
    var director_profile_path: String?
    var cast_members: [CastMember]?
    var trailers: [TrailerVideo]?
    var studios: [StudioBrand]?
    var recommendation_ids: [Int]?
    var rich_version: Int?

    var genreNames: [String] {
        if let genres, !genres.isEmpty {
            return Array(genres.prefix(3))
        }
        guard let genre_ids, !genre_ids.isEmpty else { return [] }
        return Array(genre_ids.compactMap { Self.genreMap[$0] }.prefix(3))
    }

    private static let genreMap: [Int: String] = [
        28: "Action", 12: "Adventure", 16: "Animation", 35: "Comedy",
        80: "Crime", 99: "Documentary", 18: "Drama", 10751: "Family",
        14: "Fantasy", 36: "History", 27: "Horror", 10402: "Music",
        9648: "Mystery", 10749: "Romance", 878: "Sci-Fi", 10770: "TV Movie",
        53: "Thriller", 10752: "War", 37: "Western",
        10759: "Action & Adventure", 10762: "Kids", 10763: "News",
        10764: "Reality", 10765: "Sci-Fi & Fantasy", 10766: "Soap",
        10767: "Talk", 10768: "War & Politics"
    ]
}

struct TMDBArtworkImage: Identifiable, Decodable, Hashable, Sendable {
    let file_path: String
    let aspect_ratio: Double?
    let iso_639_1: String?
    let vote_average: Double?
    var id: String { file_path }
}

struct TMDBArtworkSet: Sendable {
    let posters: [TMDBArtworkImage]
    let backdrops: [TMDBArtworkImage]
    let logos: [TMDBArtworkImage]
}

actor Artwork {
    func allArtwork(id: Int, movie: Bool, token: String) async -> TMDBArtworkSet {
        struct ImagesResp: Decodable {
            let posters: [TMDBArtworkImage]?
            let backdrops: [TMDBArtworkImage]?
            let logos: [TMDBArtworkImage]?
        }
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id > 0, !cleanToken.isEmpty,
              let url = URL(string: "https://api.themoviedb.org/3/\(movie ? "movie" : "tv")/\(id)/images?include_image_language=en,null") else {
            return TMDBArtworkSet(posters: [], backdrops: [], logos: [])
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer " + cleanToken, forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(ImagesResp.self, from: data) else {
            return TMDBArtworkSet(posters: [], backdrops: [], logos: [])
        }
        let cleanLogos = (decoded.logos ?? []).filter { !$0.file_path.lowercased().hasSuffix(".svg") }
        return TMDBArtworkSet(
            posters: Array((decoded.posters ?? []).prefix(24)),
            backdrops: Array((decoded.backdrops ?? []).prefix(24)),
            logos: Array(cleanLogos.prefix(18))
        )
    }
    static let shared = Artwork()

    func duration(_ film: Film) -> Double? {
        if let remote = film.remoteDuration, remote > 0 { return remote }
        let key = "duration." + film.key
        let cached = defaults.double(forKey: key)
        if cached > 0 { return cached }
        guard !film.isRemote else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: bundledToolPath("ffprobe"))
        task.qualityOfService = .utility
        task.arguments = ["-v", "error", "-show_entries", "format=duration",
                          "-of", "default=noprint_wrappers=1:nokey=1", film.url.path]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = Double(text), seconds.isFinite, seconds > 0 else { return nil }
        defaults.set(seconds, forKey: key)
        return seconds
    }

    func still(_ film: Film) -> Data? {
        guard !film.isRemote else { return nil }
        if let data = try? Data(contentsOf: film.frame) { return data }
        for time in ["75", "2", "0"] {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            task.arguments = ["-nostdin", "-loglevel", "error", "-ss", time, "-i", film.url.path, "-frames:v", "1", "-vf", "scale=1280:-2", "-q:v", "3", "-y", film.frame.path]
            do { try task.run(); task.waitUntilExit() } catch { return nil }
            if let data = try? Data(contentsOf: film.frame), !data.isEmpty { return data }
        }
        return nil
    }

    private func logo(id: Int, movie: Bool, token: String) async -> (path: String?, checked: Bool) {
        struct Images: Decodable {
            struct Logo: Decodable {
                let file_path: String
                let iso_639_1: String?
            }
            let logos: [Logo]?
        }
        guard !token.isEmpty,
              let url = URL(string: "https://api.themoviedb.org/3/\(movie ? "movie" : "tv")/\(id)/images?include_image_language=en,null")
        else { return (nil, false) }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let images = try? JSONDecoder().decode(Images.self, from: data)
        else { return (nil, false) }
        let all = images.logos ?? []
        let en = all.filter { $0.iso_639_1 == "en" }
        let neutral = all.filter { $0.iso_639_1 == nil }
        let ordered = en + neutral + all
        let best = ordered.first { !$0.file_path.lowercased().hasSuffix(".svg") } ?? ordered.first
        guard var path = best?.file_path else { return (nil, true) }
        if path.lowercased().hasSuffix(".svg") {
            path = String(path.dropLast(4)) + ".png"
        }
        return (path, true)
    }

    private struct TMDBDetailsPayload {
        let overview: String?
        let genres: [String]?
        let director: String?
        let directorProfilePath: String?
        let cast: [String]?
        let castMembers: [CastMember]?
        let trailer: String?
        let trailers: [TrailerVideo]?
        let collectionID: Int?
        let collectionName: String?
        let hasMidCredits: Bool?
        let hasPostCredits: Bool?
        let tagline: String?
        let certification: String?
        let originalLanguage: String?
        let budget: Int64?
        let revenue: Int64?
        let studios: [StudioBrand]?
        let recommendationIDs: [Int]?
        let checked: Bool

        static let empty = TMDBDetailsPayload(
            overview: nil, genres: nil, director: nil, directorProfilePath: nil,
            cast: nil, castMembers: nil, trailer: nil, trailers: nil,
            collectionID: nil, collectionName: nil, hasMidCredits: nil, hasPostCredits: nil,
            tagline: nil, certification: nil, originalLanguage: nil, budget: nil, revenue: nil,
            studios: nil, recommendationIDs: nil, checked: false
        )
    }

    /// Fetches all rich metadata (credits with headshots, trailers, studios, budget/revenue,
    /// US certification, stinger keywords, collection, and recommendations) in one TMDB request.
    private func fetchDetails(id: Int, movie: Bool, token: String) async -> TMDBDetailsPayload {
        struct Details: Decodable {
            struct Genre: Decodable { let name: String }
            struct Creator: Decodable { let name: String; let profile_path: String? }
            struct Collection: Decodable { let id: Int; let name: String }
            struct Company: Decodable { let name: String; let logo_path: String? }
            struct Credits: Decodable {
                struct Person: Decodable {
                    let name: String
                    let job: String?
                    let character: String?
                    let profile_path: String?
                }
                let cast: [Person]?
                let crew: [Person]?
            }
            struct Videos: Decodable {
                struct Item: Decodable {
                    let key: String
                    let name: String?
                    let site: String?
                    let type: String?
                    let official: Bool?
                }
                let results: [Item]?
            }
            struct KeywordWrap: Decodable {
                struct Tag: Decodable { let id: Int; let name: String }
                let keywords: [Tag]?
                let results: [Tag]?
            }
            struct ReleaseDatesWrap: Decodable {
                struct Country: Decodable {
                    struct Entry: Decodable { let certification: String? }
                    let iso_3166_1: String
                    let release_dates: [Entry]?
                }
                let results: [Country]?
            }
            struct ContentRatingsWrap: Decodable {
                struct Country: Decodable { let iso_3166_1: String; let rating: String? }
                let results: [Country]?
            }
            struct RecWrap: Decodable {
                struct Item: Decodable { let id: Int }
                let results: [Item]?
            }
            let overview: String?
            let tagline: String?
            let original_language: String?
            let budget: Int64?
            let revenue: Int64?
            let genres: [Genre]?
            let created_by: [Creator]?
            let belongs_to_collection: Collection?
            let production_companies: [Company]?
            let networks: [Company]?
            let credits: Credits?
            let videos: Videos?
            let keywords: KeywordWrap?
            let release_dates: ReleaseDatesWrap?
            let content_ratings: ContentRatingsWrap?
            let recommendations: RecWrap?
        }
        let append = movie
            ? "credits,videos,keywords,release_dates,recommendations"
            : "credits,videos,keywords,content_ratings,recommendations"
        guard !token.isEmpty,
              let url = URL(string: "https://api.themoviedb.org/3/\(movie ? "movie" : "tv")/\(id)?append_to_response=\(append)")
        else { return .empty }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let details = try? JSONDecoder().decode(Details.self, from: data)
        else { return .empty }

        let names = (details.genres ?? []).map { $0.name == "Science Fiction" ? "Sci-Fi" : $0.name }
        let dirPerson = movie
            ? details.credits?.crew?.first(where: { $0.job == "Director" })
            : details.credits?.crew?.first(where: { $0.job == "Executive Producer" })
        let director = movie
            ? dirPerson?.name
            : (details.created_by?.first?.name ?? dirPerson?.name)
        let directorPhoto = movie
            ? dirPerson?.profile_path
            : (details.created_by?.first?.profile_path ?? dirPerson?.profile_path)

        let rawCast = details.credits?.cast ?? []
        let castNames = Array(rawCast.prefix(6).map(\.name))
        let castMembers = Array(rawCast.prefix(14).map {
            CastMember(name: $0.name, character: $0.character, profile_path: $0.profile_path)
        })

        let ytVideos = (details.videos?.results ?? []).filter { ($0.site ?? "").lowercased() == "youtube" }
        let orderedYT = ytVideos.sorted { a, b in
            let scoreA = (a.type == "Trailer" ? 4 : (a.type == "Teaser" ? 2 : 0)) + (a.official == true ? 1 : 0)
            let scoreB = (b.type == "Trailer" ? 4 : (b.type == "Teaser" ? 2 : 0)) + (b.official == true ? 1 : 0)
            return scoreA > scoreB
        }
        let trailer = orderedYT.first?.key
        let trailers = Array(orderedYT.prefix(5).map {
            TrailerVideo(key: $0.key, name: ($0.name ?? "Trailer"), official: $0.official)
        })

        let ov = (details.overview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = (details.tagline ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let tags = (details.keywords?.keywords ?? []) + (details.keywords?.results ?? [])
        let hasMid = tags.contains { $0.id == 179431 || $0.name.lowercased() == "duringcreditsstinger" }
        let hasPost = tags.contains { $0.id == 179430 || $0.name.lowercased() == "aftercreditsstinger" }

        let cert: String? = {
            if movie {
                let countries = details.release_dates?.results ?? []
                if let us = countries.first(where: { $0.iso_3166_1 == "US" }),
                   let val = us.release_dates?.compactMap({ $0.certification?.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty }) {
                    return val
                }
                return countries.compactMap { c in
                    c.release_dates?.compactMap({ $0.certification?.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty })
                }.first
            } else {
                let countries = details.content_ratings?.results ?? []
                if let us = countries.first(where: { $0.iso_3166_1 == "US" }),
                   let val = us.rating?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                    return val
                }
                return countries.compactMap { $0.rating?.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty })
            }
        }()

        let rawCompanies = (movie ? details.production_companies : (details.networks ?? details.production_companies)) ?? []
        let studios = Array(rawCompanies.filter { ($0.logo_path ?? "").isEmpty == false }.prefix(6).map {
            StudioBrand(name: $0.name, logo_path: $0.logo_path)
        })
        let recIDs = Array((details.recommendations?.results ?? []).prefix(16).map(\.id))

        return TMDBDetailsPayload(
            overview: ov.isEmpty ? nil : ov,
            genres: names,
            director: director,
            directorProfilePath: directorPhoto,
            cast: castNames.isEmpty ? nil : castNames,
            castMembers: castMembers.isEmpty ? nil : castMembers,
            trailer: trailer,
            trailers: trailers.isEmpty ? nil : trailers,
            collectionID: details.belongs_to_collection?.id,
            collectionName: details.belongs_to_collection?.name,
            hasMidCredits: details.keywords == nil ? nil : hasMid,
            hasPostCredits: details.keywords == nil ? nil : hasPost,
            tagline: tag.isEmpty ? nil : tag,
            certification: cert,
            originalLanguage: details.original_language,
            budget: (details.budget ?? 0) > 0 ? details.budget : nil,
            revenue: (details.revenue ?? 0) > 0 ? details.revenue : nil,
            studios: studios.isEmpty ? nil : studios,
            recommendationIDs: recIDs.isEmpty ? nil : recIDs,
            checked: true
        )
    }

    struct SeriesSummary: Codable {
        let counts: [Int: Int]
        let runtimeSeconds: Double?
        var releasedCounts: [Int: Int]? = nil
    }

    func seriesSummary(showID: Int, token: String) async -> SeriesSummary? {
        struct Season: Decodable { let season_number: Int; let episode_count: Int; let air_date: String? }
        struct AiredEpisode: Decodable { let season_number: Int; let episode_number: Int }
        struct Show: Decodable {
            let seasons: [Season]
            let episode_run_time: [Int]?
            let last_episode_to_air: AiredEpisode?
        }
        let file = cache.appendingPathComponent("series-summary-\(showID).json")
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(SeriesSummary.self, from: $0) }
        if let saved, saved.releasedCounts != nil,
           let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           date.timeIntervalSinceNow > -86400 { return saved }
        let oldFile = cache.appendingPathComponent("series-counts-\(showID).json")
        let oldCounts = (try? Data(contentsOf: oldFile)).flatMap { try? JSONDecoder().decode([Int: Int].self, from: $0) }
        let fallback = saved ?? oldCounts.map { SeriesSummary(counts: $0, runtimeSeconds: nil) }
        let key = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard showID > 0, !key.isEmpty, let url = URL(string: "https://api.themoviedb.org/3/tv/\(showID)") else { return fallback }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let show = try? JSONDecoder().decode(Show.self, from: data) else { return fallback }
        var counts: [Int: Int] = [:]
        for season in show.seasons where season.season_number > 0 && season.episode_count > 0 {
            counts[season.season_number] = season.episode_count
        }
        guard !counts.isEmpty else { return fallback }
        let runtime = show.episode_run_time?.first { $0 > 0 }.map { Double($0) * 60 }
        var released: [Int: Int]? = [:]
        if let last = show.last_episode_to_air {
            if last.season_number > 0 {
                released = EpisodeSelection.releasedCounts(counts, throughSeason: last.season_number, episode: last.episode_number)
            } else {
                // A special can be the latest broadcast. Find the latest regular episode separately.
                let today = String(Date.now.ISO8601Format().prefix(10))
                if let season = show.seasons.filter({
                    $0.season_number > 0 && $0.episode_count > 0 && ($0.air_date.map { $0 <= today } ?? false)
                }).map(\.season_number).max() {
                    let episodes = await seasonEpisodes(showID: showID, season: season, token: key)
                    let aired = episodes.values.filter { $0.air_date.map { $0 <= today } ?? false }
                    released = aired.map(\.episode_number).max().map {
                        EpisodeSelection.releasedCounts(counts, throughSeason: season, episode: $0)
                    } ?? fallback?.releasedCounts
                }
            }
        }
        let result = SeriesSummary(counts: counts, runtimeSeconds: runtime, releasedCounts: released)
        try? JSONEncoder().encode(result).write(to: file, options: .atomic)
        return result
    }

    func tvCredits(showID: Int, season: Int, episode: Int?, file: URL, token: String) async -> [CastMember] {
        struct Credits: Decodable {
            struct Crew: Decodable {
                let name: String
                let job: String?
                let profile_path: String?
            }
            let cast: [CastMember]?
            let guest_stars: [CastMember]?
            let crew: [Crew]?
        }
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([CastMember].self, from: data),
           !saved.isEmpty { return saved }
        let suffix = episode.map { "/episode/\($0)" } ?? ""
        guard showID > 0, !token.isEmpty,
              let url = URL(string: "https://api.themoviedb.org/3/tv/\(showID)/season/\(season)\(suffix)/credits") else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let credits = try? JSONDecoder().decode(Credits.self, from: data),
              !Task.isCancelled else { return [] }
        var people = (credits.cast ?? []) + (credits.guest_stars ?? [])
        guard !people.isEmpty else { return [] }
        for member in credits.crew ?? [] {
            guard let job = member.job, ["Director", "Writer", "Screenplay", "Teleplay", "Story", "Showrunner"].contains(job) else { continue }
            people.append(CastMember(name: member.name, character: job, profile_path: member.profile_path))
        }
        if let encoded = try? JSONEncoder().encode(people) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? encoded.write(to: file, options: .atomic)
        }
        return people
    }

    func seasonEpisodes(showID: Int, season: Int, token: String) async -> [Int: EpisodeDetails] {
        struct SeasonResp: Decodable { let episodes: [EpisodeDetails]? }
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard showID > 0, season >= 0 else { return [:] }
        let file = cache.appendingPathComponent("season-\(showID)-\(season).json")
        let cached = (try? JSONDecoder().decode([EpisodeDetails].self, from: Data(contentsOf: file))) ?? []
        let offline = Dictionary(uniqueKeysWithValues: cached.map { ($0.episode_number, $0) })
        if cached.contains(where: { $0.vote_count != nil }) { return offline }
        guard !cleanToken.isEmpty,
              let url = URL(string: "https://api.themoviedb.org/3/tv/\(showID)/season/\(season)") else { return offline }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer " + cleanToken, forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(SeasonResp.self, from: data),
              let eps = decoded.episodes else { return offline }
        try? JSONEncoder().encode(eps).write(to: file, options: .atomic)
        return Dictionary(uniqueKeysWithValues: eps.map { ($0.episode_number, $0) })
    }

    private func overlayLocalSidecar(_ base: Match?, film: Film) -> Match? {
        guard let local = LocalSidecarLoader.load(for: film) else { return base }
        guard var hit = base else { return local }
        if (hit.poster_path ?? "").isEmpty { hit.poster_path = local.poster_path }
        if (hit.backdrop_path ?? "").isEmpty { hit.backdrop_path = local.backdrop_path }
        if (hit.logo_path ?? "").isEmpty { hit.logo_path = local.logo_path }
        if (hit.overview ?? "").isEmpty { hit.overview = local.overview }
        if hit.director == nil { hit.director = local.director }
        if (hit.cast ?? []).isEmpty { hit.cast = local.cast }
        return hit
    }

    private static func artworkPreferenceKey(for film: Film, matchID: Int) -> String {
        if film.episode != nil, matchID > 0 { return "customArtwork.show.\(matchID)" }
        return "customArtwork.file.\(film.key).\(matchID)"
    }

    static func saveCustomArtwork(for film: Film, matchID: Int, poster: String?, backdrop: String?, logo: String?) {
        let key = artworkPreferenceKey(for: film, matchID: matchID)
        var artwork = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        if let poster { artwork["poster"] = poster }
        if let backdrop { artwork["backdrop"] = backdrop }
        if let logo { artwork["logo"] = logo }
        defaults.set(artwork, forKey: key)
    }

    static func applyingCustomArtwork(to match: Match, for film: Film) -> Match {
        let key = artworkPreferenceKey(for: film, matchID: match.id)
        guard let artwork = defaults.dictionary(forKey: key) as? [String: String] else { return match }
        var match = match
        if let poster = artwork["poster"] { match.poster_path = poster }
        if let backdrop = artwork["backdrop"] { match.backdrop_path = backdrop }
        if let logo = artwork["logo"] {
            match.logo_path = logo
            match.logo_checked = true
            match.logo_version = 2
        }
        return match
    }

    static func cachedMatch(for film: Film) -> Match? {
        let file = cache.appendingPathComponent(film.key + "-ratings.json")
        guard let data = try? Data(contentsOf: file),
              let hit = try? JSONDecoder().decode(Match.self, from: data),
              manualMatchID(for: film).map({ $0 == hit.id }) ?? true else { return nil }
        return applyingCustomArtwork(to: hit, for: film)
    }

    static func manualMatchID(for film: Film) -> Int? {
        let id = defaults.integer(forKey: "tmdbMatch." + film.key)
        return id > 0 ? id : nil
    }

    func searchMatches(query: String, movie: Bool, token: String) async throws -> [Match] {
        struct Results: Decodable { let results: [Match] }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw APIError(message: "Add a TMDB read token in Settings → Accounts.") }
        guard var components = URLComponents(string: "https://api.themoviedb.org/3/search/\(movie ? "movie" : "tv")") else {
            throw URLError(.badURL)
        }
        components.queryItems = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "include_adult", value: "false")]
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw APIError(message: "TMDB search failed. Check your read token and try again.")
        }
        return try JSONDecoder().decode(Results.self, from: data).results.filter { $0.id > 0 }
    }

    func pinMatch(_ match: Match, for film: Film) throws {
        guard match.id > 0 else { throw URLError(.cannotParseResponse) }
        let file = cache.appendingPathComponent(film.key + "-ratings.json")
        try JSONEncoder().encode(match).write(to: file, options: .atomic)
        defaults.set(match.id, forKey: "tmdbMatch." + film.key)
    }

    func pinShowMatch(_ match: Match, for episodes: [Film]) throws {
        guard match.id > 0, !episodes.isEmpty, episodes.allSatisfy({ $0.episode != nil }) else {
            throw URLError(.cannotParseResponse)
        }
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(match)
        // Pins are authoritative. A failed cache write falls back to fetching the pinned ID.
        for episode in episodes {
            defaults.set(match.id, forKey: "tmdbMatch." + episode.key)
            try? data.write(to: cache.appendingPathComponent(episode.key + "-ratings.json"), options: .atomic)
        }
    }

    func resetPinnedMatch(for film: Film) {
        defaults.removeObject(forKey: "tmdbMatch." + film.key)
        try? FileManager.default.removeItem(at: cache.appendingPathComponent(film.key + "-ratings.json"))
    }

    static func decodeMatchDetails(_ data: Data) throws -> Match {
        // Detail responses use genre objects. Cached matches use their display names.
        guard var item = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        if let genres = item["genres"] as? [[String: Any]] {
            item["genres"] = genres.compactMap { $0["name"] as? String }
        }
        return try JSONDecoder().decode(Match.self, from: JSONSerialization.data(withJSONObject: item))
    }

    func match(_ film: Film, token: String) async throws -> Match? {
        if film.isCataloguePlaceholder { return Self.cachedMatch(for: film) }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let movie = film.episode == nil
        let pinnedID = Self.manualMatchID(for: film)
        let file = cache.appendingPathComponent(film.key + "-ratings.json")
        if let data = try? Data(contentsOf: file), var hit = try? JSONDecoder().decode(Match.self, from: data), pinnedID == nil || pinnedID == hit.id {
            var changed = false
            if hit.logo_version != 2, !token.isEmpty {
                let result = await logo(id: hit.id, movie: movie, token: token)
                if result.checked {
                    hit.logo_path = result.path
                    hit.logo_checked = true
                    hit.logo_version = 2
                    changed = true
                }
            }
            if ((hit.genreNames.isEmpty && hit.details_checked != true) || hit.credits_checked != true || hit.rich_version != 3 || (movie && (hit.collection_checked != true || hit.stingers_checked != true))), !token.isEmpty {
                let details = await fetchDetails(id: hit.id, movie: movie, token: token)
                if details.checked {
                    if (hit.overview ?? "").isEmpty, let ov = details.overview { hit.overview = ov }
            if hit.genreNames.isEmpty { hit.genres = details.genres }
                    hit.director = details.director
                    hit.cast = details.cast
                    hit.trailer_key = details.trailer
                    hit.collection_id = details.collectionID
                    hit.collection_name = details.collectionName
                    hit.details_checked = true
                    hit.credits_checked = true
                    hit.collection_checked = true
                    hit.has_mid_credits = details.hasMidCredits
                    hit.has_post_credits = details.hasPostCredits
                    hit.stingers_checked = details.hasMidCredits != nil && details.hasPostCredits != nil
                    hit.tagline = details.tagline
                    hit.certification = details.certification
                    hit.original_language = details.originalLanguage
                    hit.budget = details.budget
                    hit.revenue = details.revenue
                    hit.director_profile_path = details.directorProfilePath
                    hit.cast_members = details.castMembers
                    hit.trailers = details.trailers
                    hit.studios = details.studios
                    hit.recommendation_ids = details.recommendationIDs
                    hit.rich_version = 3
                    changed = true
                }
            }
            guard pinnedID == Self.manualMatchID(for: film) else { throw CancellationError() }
            if changed {
                try? JSONEncoder().encode(hit).write(to: file, options: .atomic)
            }
            return overlayLocalSidecar(hit, film: film)
        }
        guard !token.isEmpty else { return LocalSidecarLoader.load(for: film) }
        var hit: Match?
        if let tmdbID = pinnedID ?? (movie ? film.remoteTMDBID : nil),
           let directURL = URL(string: "https://api.themoviedb.org/3/\(movie ? "movie" : "tv")/\(tmdbID)") {
            var directReq = URLRequest(url: directURL)
            directReq.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if let (data, resp) = try? await URLSession.shared.data(for: directReq),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                hit = try? Self.decodeMatchDetails(data)
            }
        }
        if hit == nil, pinnedID != nil { throw APIError(message: "Couldn’t load the pinned TMDB match. Try refreshing later.") }
        if hit == nil {
            var url = URLComponents(string: "https://api.themoviedb.org/3/search/" + (movie ? "movie" : "tv"))!
            var items = [URLQueryItem(name: "query", value: film.title)]
            if movie && !film.year.isEmpty { items.append(URLQueryItem(name: "year", value: film.year)) }
            url.queryItems = items
            struct Results: Decodable { let results: [Match] }
            var request = URLRequest(url: url.url!)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            hit = try JSONDecoder().decode(Results.self, from: data).results.first
        }
        guard var hit else { return LocalSidecarLoader.load(for: film) }
        let result = await logo(id: hit.id, movie: movie, token: token)
        if result.checked {
            hit.logo_path = result.path
            hit.logo_checked = true
            hit.logo_version = 2
        }
        let details = await fetchDetails(id: hit.id, movie: movie, token: token)
        if details.checked {
            if (hit.overview ?? "").isEmpty, let ov = details.overview { hit.overview = ov }
            if hit.genreNames.isEmpty { hit.genres = details.genres }
            hit.director = details.director
            hit.cast = details.cast
            hit.trailer_key = details.trailer
            hit.collection_id = details.collectionID
            hit.collection_name = details.collectionName
            hit.details_checked = true
            hit.credits_checked = true
            hit.collection_checked = true
            hit.has_mid_credits = details.hasMidCredits
            hit.has_post_credits = details.hasPostCredits
            hit.stingers_checked = details.hasMidCredits != nil && details.hasPostCredits != nil
            hit.tagline = details.tagline
            hit.certification = details.certification
            hit.original_language = details.originalLanguage
            hit.budget = details.budget
            hit.revenue = details.revenue
            hit.director_profile_path = details.directorProfilePath
            hit.cast_members = details.castMembers
            hit.trailers = details.trailers
            hit.studios = details.studios
            hit.recommendation_ids = details.recommendationIDs
            hit.rich_version = 3
        }
        guard pinnedID == Self.manualMatchID(for: film) else { throw CancellationError() }
        try JSONEncoder().encode(hit).write(to: file, options: .atomic)
        return overlayLocalSidecar(hit, film: film)
    }
}
