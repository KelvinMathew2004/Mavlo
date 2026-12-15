import SwiftUI
import CryptoKit

let defaults = UserDefaults.standard
let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Defuse")
let extensions = Set("mkv mp4 m4v mov avi ts mts m2ts webm mpg mpeg wmv flv vob ogv mxf 3gp divx".split(separator:" ").map(String.init))

struct Film: Identifiable, Hashable {
    let url: URL
    var id: String { url.path }
    let title: String
    let year: String
    let season: Int?
    let episode: Int?
    var label: String {
        if let season, let episode { return "S\(season) E\(episode)" }
        return year
    }
    var key: String { SHA256.hash(data: Data(id.utf8)).map { String(format:"%02x",$0) }.joined() }
    var frame: URL { cache.appendingPathComponent(key + ".jpg") }
    init(_ file: URL) {
        url = file
        let raw = file.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "[._]+", with: " ", options: .regularExpression)
        let ep = raw.firstMatch(of: /(?i)\bS(\d{1,2})E(\d{1,3})\b/)
        season = ep.flatMap { Int($0.1) }
        episode = ep.flatMap { Int($0.2) }
        let date = raw.matches(of: /\b(?:19|20)\d\d\b/).first { $0.range.lowerBound != raw.startIndex }
        year = date.map { String($0.0) } ?? ""
        let quality = raw.firstMatch(of: /(?i)\b(?:2160p|1080p|720p|480p|bluray|web-dl|webrip|hdtv|x265|x264)\b/)
        let end = [ep?.range.lowerBound,date?.range.lowerBound,quality?.range.lowerBound].compactMap{$0}.min() ?? raw.endIndex
        let clean = raw[..<end].trimmingCharacters(in: CharacterSet(charactersIn:" -(["))
        title = clean.isEmpty ? raw : clean
    }
    static func scan(_ paths: [String]) -> [Film] {
        var urls = Set<URL>()
        for path in paths {
            let root = URL(fileURLWithPath:path)
            if !root.hasDirectoryPath {
                if extensions.contains(root.pathExtension.lowercased()) { urls.insert(root) }
                continue
            }
            let files = FileManager.default.enumerator(at:root, includingPropertiesForKeys:[.isRegularFileKey], options:[.skipsHiddenFiles,.skipsPackageDescendants])
            while let url = files?.nextObject() as? URL {
                if extensions.contains(url.pathExtension.lowercased()),
                   (try? url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true { urls.insert(url) }
            }
        }
        return urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }.map(Film.init)
    }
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
    var logo_path: String?
    var logo_checked: Bool?
    var logo_version: Int?
}

actor Artwork {
    static let shared = Artwork()

    func duration(_ film: Film) -> Double? {
        let key = "duration." + film.key
        let cached = defaults.double(forKey: key)
        if cached > 0 { return cached }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        task.qualityOfService = .utility
        task.arguments = ["-v", "error", "-show_entries", "format=duration",
                          "-of", "default=noprint_wrappers=1:nokey=1", film.id]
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
        if let data = try? Data(contentsOf:film.frame) { return data }
        for time in ["75","2","0"] {
            let task = Process()
            task.executableURL = URL(fileURLWithPath:"/opt/homebrew/bin/ffmpeg")
            task.arguments = ["-nostdin","-loglevel","error","-ss",time,"-i",film.id,"-frames:v","1","-vf","scale=1280:-2","-q:v","3","-y",film.frame.path]
            do { try task.run(); task.waitUntilExit() } catch { return nil }
            if let data = try? Data(contentsOf:film.frame), !data.isEmpty { return data }
        }
        return nil
    }

    /// Fetches the best title logo (preferring English, converting SVG paths to TMDB's PNG rendition).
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
        // TMDB serves SVG-origin logos as PNG when requested with a .png extension at sized paths (e.g. w500).
        if path.lowercased().hasSuffix(".svg") {
            path = String(path.dropLast(4)) + ".png"
        }
        return (path, true)
    }

    func match(_ film: Film, token: String) async throws -> Match? {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let movie = film.episode == nil
        let file = cache.appendingPathComponent(film.key + "-ratings.json")
        if let data = try? Data(contentsOf: file), var hit = try? JSONDecoder().decode(Match.self, from: data) {
            if hit.logo_version != 2, !token.isEmpty {
                let result = await logo(id: hit.id, movie: movie, token: token)
                if result.checked {
                    hit.logo_path = result.path
                    hit.logo_checked = true
                    hit.logo_version = 2
                    try? JSONEncoder().encode(hit).write(to: file, options: .atomic)
                }
            }
            return hit
        }
        guard !token.isEmpty else { return nil }
        var url = URLComponents(string:"https://api.themoviedb.org/3/search/" + (movie ? "movie":"tv"))!
        var items = [URLQueryItem(name:"query",value:film.title)]
        if movie && !film.year.isEmpty { items.append(URLQueryItem(name:"year",value:film.year)) }
        url.queryItems = items
        struct Results: Decodable { let results: [Match] }
        var request = URLRequest(url:url.url!)
        request.setValue("Bearer " + token, forHTTPHeaderField:"Authorization")
        let (data,response) = try await URLSession.shared.data(for:request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard var hit = try JSONDecoder().decode(Results.self,from:data).results.first else { return nil }
        let result = await logo(id: hit.id, movie: movie, token: token)
        if result.checked {
            hit.logo_path = result.path
            hit.logo_checked = true
            hit.logo_version = 2
        }
        try JSONEncoder().encode(hit).write(to:file,options:.atomic)
        return hit
    }
}