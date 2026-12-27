import SwiftUI

struct Ratings: Codable, Equatable {
    var imdb: String?
    var imdbID: String?
    var trakt: Double?
    var traktSlug: String?
    var tomatoes: String?
    var tomatoURL: String?
    var metacritic: String?
    var saved = Date()
    var usedOMDb = false
    var usedTrakt: Bool?
}

struct AudienceScore: Codable {
    enum Source: String, Codable {
        case trakt = "Trakt"
        case imdb = "IMDb"
        case tmdb = "TMDB"
    }
    let source: Source
    let value: Double
    var isEpisodeAverage = false
    var icon: String { source == .tmdb ? "themoviedatabase" : source.rawValue.lowercased() }
    var formatted: String { value.formatted(.number.precision(.fractionLength(1))) }
}

enum RatingLookup {
    @MainActor private static var memory = [String: Ratings]()

    @MainActor
    static func clearMemory() {
        memory.removeAll()
    }

    struct SearchResult: Decodable {
        struct Media: Decodable {
            struct IDs: Decodable {
                let imdb: String?
                let slug: String?
            }
            let ids: IDs
            let rating: Double?
        }
        let movie: Media?
        let show: Media?
    }
    struct External: Decodable { let imdb_id: String? }
    struct Cinemeta: Decodable {
        struct Meta: Decodable { let imdbRating: String? }
        let meta: Meta
    }
    struct OMDb: Decodable {
        struct Score: Decodable { let Source: String; let Value: String }
        let Response: String?
        let Error: String?
        let Ratings: [Score]?
        let imdbRating: String?
        let Metascore: String?
        let tomatoURL: String?
    }

    private struct ScopedRatingCache<Value: Codable>: Codable {
        let value: Value?
        let expires: Date
    }

    private static func cachedLookup<Value: Codable>(_ name: String, fetch: () async -> Value?) async -> Value? {
        let file = cache.appendingPathComponent(name + ".json")
        if let data = try? Data(contentsOf: file),
           let entry = try? JSONDecoder().decode(ScopedRatingCache<Value>.self, from: data),
           entry.expires > Date() { return entry.value }
        let value = await fetch()
        if !Task.isCancelled {
            let entry = ScopedRatingCache(value: value, expires: Date().addingTimeInterval(value == nil ? 600 : 86400))
            try? JSONEncoder().encode(entry).write(to: file, options: .atomic)
        }
        return value
    }

    private struct TraktRating: Decodable {
        let rating: Double?
        let votes: Int?

        var votedScore: Double? {
            guard let rating, (0.01...10).contains(rating), (votes ?? 0) > 0 else { return nil }
            return rating
        }
    }

    private struct IMDbEpisodeScore: Decodable {
        let Season: String?
        let Episode: String?
        let imdbRating: String?
    }

    private struct IMDbSeasonScores: Decodable {
        let Season: String?
        let Episodes: [IMDbEpisodeScore]?
    }

    private struct IMDbSeriesMetadata: Decodable {
        struct Video: Decodable {
            let season: Int?
            let episode: Int?
            let imdbRating: String?
        }
        struct Meta: Decodable { let videos: [Video]? }
        let meta: Meta
    }

    struct ScopedAudience {
        var episodes: [AudienceScore] = []
        var seasons: [AudienceScore] = []
        var episode: AudienceScore? { episodes.first }
        var season: AudienceScore? { seasons.first }
    }

    static func audienceScores(showID: Int, season: Int, episode: Int, includeSeason: Bool = true, allSources: Bool = false) async -> ScopedAudience {
        guard showID > 0, season >= 0, episode > 0 else { return ScopedAudience() }
        let client = (defaults.string(forKey: "client") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let omdb = Vault.read("omdb").trimmingCharacters(in: .whitespacesAndNewlines)
        let show = await ratings(id: showID, movie: false)
        let capabilities = "\(client.isEmpty ? 0 : 1)-\(omdb.isEmpty ? 0 : 1)"

        @Sendable func traktScore(_ number: Int?) async -> AudienceScore? {
            guard !client.isEmpty, let showKey = show.traktSlug ?? show.imdbID,
                  showKey.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
            let path = "https://api.trakt.tv/shows/\(showKey)/seasons/\(season)"
            let endpoint = number.map { path + "/episodes/\($0)/ratings" } ?? path + "/ratings"
            let headers = ["trakt-api-key": client, "trakt-api-version": "2"]
            let direct: AudienceScore? = await cachedLookup("audience-trakt-\(showID)-\(season)-\(number ?? 0)-\(capabilities)") {
                guard let value = await get(TraktRating.self, endpoint, headers: headers)?.votedScore else { return nil }
                return AudienceScore(source: .trakt, value: value)
            }
            guard number == nil, direct == nil, allSources, !Task.isCancelled else { return direct }
            // Fetch all episode votes in one request, independently of locally available files.
            return await cachedLookup("trakt-season-average-\(showID)-\(season)") {
                guard let episodes = await get([TraktRating].self, path + "?extended=full", headers: headers) else { return nil }
                let values = episodes.compactMap(\.votedScore)
                guard !values.isEmpty else { return nil }
                return AudienceScore(source: .trakt, value: values.reduce(0, +) / Double(values.count), isEpisodeAverage: true)
            }
        }

        async let episodeTrakt = traktScore(episode)
        async let seasonTrakt = includeSeason ? traktScore(nil) : nil
        let (episodeScore, seasonScore) = await (episodeTrakt, seasonTrakt)
        var result = ScopedAudience(episodes: [episodeScore].compactMap { $0 }, seasons: [seasonScore].compactMap { $0 })
        if !allSources, episodeScore != nil && (!includeSeason || seasonScore != nil) { return result }
        guard !Task.isCancelled, let imdb = show.imdbID, imdb.wholeMatch(of: /tt[0-9]+/) != nil else {
            return result
        }

        let fallback: [Int: Double]? = await cachedLookup("audience-imdb-\(imdb)-\(season)-\(capabilities)") {
            var values: [Int: Double] = [:]
            if !omdb.isEmpty, var url = URLComponents(string: "https://www.omdbapi.com/") {
                url.queryItems = [.init(name: "i", value: imdb), .init(name: "Season", value: String(season)),
                                  .init(name: "apikey", value: omdb)]
                if let path = url.string, let result = await get(IMDbSeasonScores.self, path),
                   result.Season.flatMap(Int.init) == season {
                    for row in result.Episodes ?? [] {
                        if let number = row.Episode.flatMap(Int.init), let value = row.imdbRating.flatMap(Double.init),
                           (0.01...10).contains(value) { values[number] = value }
                    }
                }
            }
            if values.isEmpty,
               let data = await get(IMDbSeriesMetadata.self, "https://v3-cinemeta.strem.io/meta/series/\(imdb).json") {
                for video in data.meta.videos ?? [] where video.season == season {
                    if let number = video.episode, let value = video.imdbRating.flatMap(Double.init),
                       (0.01...10).contains(value) { values[number] = value }
                }
            }
            return values.isEmpty ? nil : values
        }

        let average = fallback.flatMap { scores in
            scores.isEmpty ? nil : scores.values.reduce(0, +) / Double(scores.count)
        }
        if let value = fallback?[episode] { result.episodes.append(AudienceScore(source: .imdb, value: value)) }
        if includeSeason, let average {
            result.seasons.append(AudienceScore(source: .imdb, value: average, isEpisodeAverage: true))
        }
        return result
    }

    static func letterboxdScore(id: Int, movie: Bool) async -> Double? {
        await cachedLookup("audience-letterboxd-\(movie ? "movie" : "tv")-\(id)") {
            guard id > 0,
                  let url = URL(string: "https://letterboxd.com/tmdb/\(id)\(movie ? "/" : "/tv/")"),
                  let (bytes, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 8)),
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url?.host == "letterboxd.com", http.url?.path.hasPrefix("/film/") == true else { return nil }
            return letterboxdScore(in: String(decoding: bytes, as: UTF8.self))
        }
    }

    static func letterboxdScore(in html: String) -> Double? {
        let pattern = /(?is)<script\b[^>]*\btype\s*=\s*["']application\/ld\+json["'][^>]*>(.*?)<\/script>/
        for match in html.matches(of: pattern) {
            let json = match.1.replacingOccurrences(of: "<!--", with: "").replacingOccurrences(of: "-->", with: "")
            guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  let rating = object["aggregateRating"] as? [String: Any] else { continue }
            let value = (rating["ratingValue"] as? NSNumber)?.doubleValue ?? (rating["ratingValue"] as? String).flatMap(Double.init)
            let scale = (rating["bestRating"] as? NSNumber)?.doubleValue ?? (rating["bestRating"] as? String).flatMap(Double.init) ?? 5
            if let value, scale > 0, value > 0, value <= scale { return value / scale * 5 }
        }
        return nil
    }

    static func testOMDb(key: String) async -> String {
        guard !key.isEmpty else { return "Enter an OMDb API key first." }
        var url = URLComponents(string: "https://www.omdbapi.com/")!
        url.queryItems = [
            URLQueryItem(name: "i", value: "tt16277242"),
            URLQueryItem(name: "tomatoes", value: "true"),
            URLQueryItem(name: "apikey", value: key)
        ]
        guard let reqURL = url.url else { return "Invalid URL." }
        do {
            let (data, response) = try await URLSession.shared.data(from: reqURL)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let decoded = try? JSONDecoder().decode(OMDb.self, from: data) {
                if decoded.Response == "False" { return decoded.Error ?? "OMDb rejected the key (HTTP \(code))." }
                let rt = decoded.Ratings?.first { $0.Source == "Rotten Tomatoes" }?.Value
                return rt != nil ? "OMDb key active (Rotten Tomatoes working)." : "OMDb key active."
            }
            return code == 401 ? "Invalid or unactivated OMDb key — check your activation email." : "OMDb returned HTTP \(code)."
        } catch {
            return "Network error: \(error.localizedDescription)"
        }
    }

    static func get<T: Decodable>(_ type: T.Type, _ path: String, headers: [String:String] = [:]) async -> T? {
        guard !Task.isCancelled, let url = URL(string: path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.allHTTPHeaderFields = headers
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Synchronous memory + disk cache check so switching titles shows cached badges immediately.
    @MainActor
    static func cached(id: Int, movie: Bool) -> (scores: Ratings, fresh: Bool)? {
        let key = "\(movie ? "movie" : "show")-\(id)"
        let stored: Ratings
        if let hit = memory[key] {
            stored = hit
        } else {
            let file = cache.appendingPathComponent("scores-\(key).json")
            guard let data = try? Data(contentsOf: file),
                  let decoded = try? JSONDecoder().decode(Ratings.self, from: data) else { return nil }
            memory[key] = decoded
            stored = decoded
        }
        let client = (defaults.string(forKey: "client") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let omdb = Vault.read("omdb").trimmingCharacters(in: .whitespacesAndNewlines)
        let fresh = Date().timeIntervalSince(stored.saved) < 86400 &&
            (client.isEmpty || stored.usedTrakt == true || stored.trakt != nil) &&
            (omdb.isEmpty || stored.usedOMDb) &&
            (stored.imdb == nil || stored.imdbID != nil)
        return (stored, fresh)
    }

    @MainActor
    private static func store(_ scores: Ratings, id: Int, movie: Bool) {
        memory["\(movie ? "movie" : "show")-\(id)"] = scores
    }

    static func ratings(id: Int, movie: Bool) async -> Ratings {
        let type = movie ? "movie" : "show"
        let file = cache.appendingPathComponent("scores-\(type)-\(id).json")
        let cached = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Ratings.self, from: $0) }
        let client = (defaults.string(forKey: "client") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let omdb = Vault.read("omdb").trimmingCharacters(in: .whitespacesAndNewlines)
        if let cached, Date().timeIntervalSince(cached.saved) < 86400,
           client.isEmpty || cached.usedTrakt == true || cached.trakt != nil,
           omdb.isEmpty || cached.usedOMDb,
           cached.imdb == nil || cached.imdbID != nil {
            await store(cached, id: id, movie: movie)
            return cached
        }

        var scores = cached ?? Ratings()
        var imdbID = scores.imdbID
        if !client.isEmpty {
            let search = await get([SearchResult].self,
                "https://api.trakt.tv/search/tmdb/\(id)?type=\(type)&extended=full",
                headers: ["trakt-api-key":client,"trakt-api-version":"2","Content-Type":"application/json"])
            if search != nil { scores.usedTrakt = true }
            let medium = movie ? search?.first?.movie : search?.first?.show
            if let foundIMDB = medium?.ids.imdb { imdbID = foundIMDB }
            if let slug = medium?.ids.slug, !slug.isEmpty { scores.traktSlug = slug }
            if let value = medium?.rating, value > 0 { scores.trakt = value }
        }
        if imdbID == nil {
            let token = Vault.read("tmdb").trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                let endpoint = movie ? "movie" : "tv"
                imdbID = await get(External.self,"https://api.themoviedb.org/3/\(endpoint)/\(id)/external_ids",
                                   headers:["Authorization":"Bearer " + token])?.imdb_id
            }
        }
        if let imdbID, imdbID.wholeMatch(of: /tt[0-9]+/) != nil {
            scores.imdbID = imdbID
            var found = false
            if !omdb.isEmpty {
                var url = URLComponents(string:"https://www.omdbapi.com/")!
                url.queryItems = [
                    URLQueryItem(name:"i",value:imdbID),
                    URLQueryItem(name:"tomatoes",value:"true"),
                    URLQueryItem(name:"apikey",value:omdb)
                ]
                if let path = url.string, let result = await get(OMDb.self, path), result.Response != "False" {
                    scores.usedOMDb = true
                    if let rtLink = result.tomatoURL, rtLink.hasPrefix("http") {
                        scores.tomatoURL = rtLink
                    }
                    if let ratings = result.Ratings {
                        if let rt = ratings.first(where: { $0.Source == "Rotten Tomatoes" })?.Value, rt != "N/A" {
                            scores.tomatoes = rt
                        }
                        let meta = ratings.first { $0.Source == "Metacritic" }?.Value.split(separator: "/").first
                        scores.metacritic = result.Metascore.flatMap { Int($0) != nil ? $0 : nil }
                            ?? meta.flatMap { Int($0) != nil ? String($0) : nil }
                    }
                    if let value = result.imdbRating, Double(value) != nil {
                        scores.imdb = value
                        found = true
                    }
                }
            }
            if !found {
                let category = movie ? "movie" : "series"
                let data = await get(Cinemeta.self,"https://v3-cinemeta.strem.io/meta/\(category)/\(imdbID).json")
                if let value = data?.meta.imdbRating, Double(value) != nil { scores.imdb = value }
            }
        }
        if !Task.isCancelled,
           scores.imdb != nil || scores.trakt != nil || scores.tomatoes != nil || scores.metacritic != nil || scores.usedOMDb || scores.usedTrakt == true {
            scores.saved = Date()
            try? JSONEncoder().encode(scores).write(to:file,options:.atomic)
            await store(scores, id: id, movie: movie)
        }
        return scores
    }
}

struct RatingStrip: View {
    @Environment(\.mavloAccent) private var accent
    let match: Match
    let movie: Bool
    let generation: Int
    @State private var fetched: (key: String, scores: Ratings)?
    @State private var letterboxd: (key: String, score: Double)?

    private var key: String { "\(movie ? "movie" : "show")-\(match.id)" }
    private var titleQuery: String {
        let name = match.title ?? match.name ?? ""
        return name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
    }

    @MainActor
    private var scores: Ratings {
        if let fetched, fetched.key == key { return fetched.scores }
        return RatingLookup.cached(id: match.id, movie: movie)?.scores ?? Ratings()
    }

    private func parseTomatoScore(_ raw: String) -> Int? {
        let digits = raw.filter(\.isNumber)
        return Int(digits)
    }

    private func tomatoLabel(for score: Int?) -> String {
        guard let score else { return "Rotten Tomatoes" }
        if score >= 75 { return "Rotten Tomatoes · Certified Fresh" }
        if score >= 60 { return "Rotten Tomatoes · Fresh" }
        return "Rotten Tomatoes · Rotten"
    }

    private func tomatoIcon(for score: Int?) -> String {
        let preferred: String
        if let score {
            if score >= 75 { preferred = "rottentomatoes_certified" }
            else if score >= 60 { preferred = "rottentomatoes_fresh" }
            else { preferred = "rottentomatoes_rotten" }
        } else {
            preferred = "rottentomatoes"
        }
        return NSImage(named: preferred) != nil ? preferred : "rottentomatoes"
    }

    private var tmdbURL: URL? {
        URL(string: "https://www.themoviedb.org/\(movie ? "movie" : "tv")/\(match.id)")
    }

    @MainActor
    private var imdbURL: URL? {
        if let id = scores.imdbID, !id.isEmpty {
            return URL(string: "https://www.imdb.com/title/\(id)/")
        }
        return URL(string: "https://www.imdb.com/find/?q=\(titleQuery)")
    }

    @MainActor
    private var traktURL: URL? {
        if let slug = scores.traktSlug, !slug.isEmpty {
            return URL(string: "https://trakt.tv/\(movie ? "movies" : "shows")/\(slug)")
        }
        return URL(string: "https://trakt.tv/search/tmdb/\(match.id)?id_type=\(movie ? "movie" : "show")")
    }

    @MainActor
    private var rtURL: URL? {
        if let direct = scores.tomatoURL, let url = URL(string: direct) { return url }
        return URL(string: "https://www.rottentomatoes.com/search?search=\(titleQuery)")
    }

    private var metacriticURL: URL? {
        let pathQuery = (match.title ?? match.name ?? "")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? titleQuery
        return URL(string: "https://www.metacritic.com/search/\(pathQuery)/")
    }

    @ViewBuilder
    private func badge(_ icon: String, _ name: String, _ value: String, destination: URL?) -> some View {
        let unclipped = icon == "imdb" || icon.hasPrefix("rottentomatoes_")
        let label = HStack(spacing: 5) {
            Image(icon).resizable().scaledToFit()
                .frame(width: icon == "imdb" ? 42 : 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: unclipped ? 0 : 6))
            Text(value).monospacedDigit().bold()
        }
        .foregroundStyle(.white)
        .contentShape(Rectangle())

        if let destination {
            Link(destination: destination) { label }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(name) \(value)")
                .help("Open on \(name)")
        } else {
            label
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(name) \(value)")
                .help(name)
        }
    }

    var body: some View {
        HStack(spacing: 16) {
            if let value = scores.imdb {
                badge("imdb", "IMDb", value, destination: imdbURL)
            }
            if let value = scores.trakt {
                badge("trakt", "Trakt", String(format:"%.1f", value), destination: traktURL)
            }
            if let letterboxd, letterboxd.key == key,
               let url = URL(string: "https://letterboxd.com/tmdb/\(match.id)\(movie ? "/" : "/tv/")") {
                Link(destination: url) {
                    HStack(spacing: 5) {
                        HStack(spacing: 0) {
                            Circle().fill(accent.color)
                            Circle().fill(.green)
                            Circle().fill(.cyan)
                        }.frame(width: 24, height: 10)
                        Text(letterboxd.score.formatted(.number.precision(.fractionLength(1)))).monospacedDigit().bold()
                    }.foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Letterboxd \(letterboxd.score.formatted()) out of 5")
                .help("Open on Letterboxd")
            }
            if let value = match.vote_average, value > 0 {
                badge("themoviedatabase", "TMDB", String(format:"%.1f", value), destination: tmdbURL)
            }
            if let value = scores.metacritic {
                badge("metacritic", "Metacritic", value, destination: metacriticURL)
            }
            if let value = scores.tomatoes {
                let numeric = parseTomatoScore(value)
                badge(tomatoIcon(for: numeric), tomatoLabel(for: numeric), value, destination: rtURL)
            }
        }
        .fixedSize()
        .task(id: key) {
            let current = key
            if let value = await RatingLookup.letterboxdScore(id: match.id, movie: movie), !Task.isCancelled {
                letterboxd = (current, value)
            }
        }
        .task(id: "\(key)-\(generation)") {
            let cached = RatingLookup.cached(id: match.id, movie: movie)
            if let cached {
                fetched = (key, cached.scores)
                if cached.fresh { return }
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let result = await RatingLookup.ratings(id: match.id, movie: movie)
            if !Task.isCancelled { fetched = (key, result) }
        }
    }
}