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

/// Renders score-specific Rotten Tomatoes critic badges:
/// Certified Fresh (>= 75%), Fresh (60–74%), and Rotten (< 60%).
private struct RottenTomatoesIcon: View {
    let score: Int

    private enum Tier { case rotten, fresh, certified }

    private var tier: Tier {
        if score >= 75 { return .certified }
        if score >= 60 { return .fresh }
        return .rotten
    }

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let cx = w * 0.5
            let cy = h * 0.54

            switch tier {
            case .rotten:
                // Jagged green splat for Rotten (< 60%)
                var splat = Path()
                let lobes = 9
                for i in 0..<(lobes * 2) {
                    let angle = (Double(i) / Double(lobes * 2)) * .pi * 2 - .pi / 2
                    let outer = (i % 2 == 0)
                    let jitter = outer ? (i % 4 == 0 ? 0.46 : 0.39) : 0.23
                    let rx = w * jitter
                    let ry = h * jitter
                    let pt = CGPoint(x: cx + cos(angle) * rx, y: h * 0.52 + sin(angle) * ry)
                    if i == 0 { splat.move(to: pt) } else { splat.addLine(to: pt) }
                }
                splat.closeSubpath()
                ctx.fill(splat, with: .radialGradient(
                    Gradient(colors: [
                        Color(red: 0.44, green: 0.90, blue: 0.28),
                        Color(red: 0.16, green: 0.64, blue: 0.16)
                    ]),
                    center: CGPoint(x: w * 0.44, y: h * 0.42),
                    startRadius: 1,
                    endRadius: w * 0.48
                ))
                // Small detached splatter droplets
                ctx.fill(Path(ellipseIn: CGRect(x: w * 0.78, y: h * 0.12, width: w * 0.13, height: h * 0.13)),
                         with: .color(Color(red: 0.32, green: 0.78, blue: 0.22)))
                ctx.fill(Path(ellipseIn: CGRect(x: w * 0.10, y: h * 0.74, width: w * 0.11, height: h * 0.11)),
                         with: .color(Color(red: 0.26, green: 0.72, blue: 0.20)))

            case .fresh, .certified:
                let isCert = (tier == .certified)
                if isCert {
                    // Gold/amber Certified Fresh seal ring behind the tomato
                    var seal = Path()
                    let points = 16
                    for i in 0..<(points * 2) {
                        let angle = (Double(i) / Double(points * 2)) * .pi * 2 - .pi / 2
                        let r = (i % 2 == 0) ? w * 0.49 : w * 0.42
                        let pt = CGPoint(x: cx + cos(angle) * r, y: h * 0.50 + sin(angle) * r)
                        if i == 0 { seal.move(to: pt) } else { seal.addLine(to: pt) }
                    }
                    seal.closeSubpath()
                    ctx.fill(seal, with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 1.0, green: 0.85, blue: 0.24),
                            Color(red: 0.92, green: 0.62, blue: 0.06)
                        ]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: w, y: h)
                    ))
                    ctx.stroke(seal, with: .color(.white.opacity(0.35)), lineWidth: 0.6)
                }

                // Plump glossy red tomato body
                let scale: CGFloat = isCert ? 0.68 : 0.82
                let tw = w * scale
                let th = h * scale * 0.88
                let bodyRect = CGRect(x: cx - tw / 2, y: (isCert ? h * 0.54 : cy) - th / 2, width: tw, height: th)
                let tomato = Path(ellipseIn: bodyRect)
                ctx.fill(tomato, with: .radialGradient(
                    Gradient(colors: [
                        Color(red: 1.0, green: 0.34, blue: 0.24),
                        Color(red: 0.90, green: 0.13, blue: 0.10),
                        Color(red: 0.68, green: 0.06, blue: 0.06)
                    ]),
                    center: CGPoint(x: bodyRect.minX + tw * 0.36, y: bodyRect.minY + th * 0.32),
                    startRadius: 1,
                    endRadius: tw * 0.65
                ))

                // Specular highlight
                let shine = Path(ellipseIn: CGRect(x: bodyRect.minX + tw * 0.20,
                                                   y: bodyRect.minY + th * 0.18,
                                                   width: tw * 0.24,
                                                   height: th * 0.16))
                ctx.fill(shine, with: .color(.white.opacity(0.45)))

                // Green leaf crown & stem
                let topY = bodyRect.minY + th * 0.08
                var leaves = Path()
                leaves.move(to: CGPoint(x: cx, y: topY - th * 0.20))
                leaves.addLine(to: CGPoint(x: cx + tw * 0.06, y: topY - th * 0.02))
                leaves.addLine(to: CGPoint(x: cx + tw * 0.28, y: topY - th * 0.06))
                leaves.addLine(to: CGPoint(x: cx + tw * 0.10, y: topY + th * 0.08))
                leaves.addLine(to: CGPoint(x: cx + tw * 0.18, y: topY + th * 0.20))
                leaves.addLine(to: CGPoint(x: cx, y: topY + th * 0.10))
                leaves.addLine(to: CGPoint(x: cx - tw * 0.18, y: topY + th * 0.20))
                leaves.addLine(to: CGPoint(x: cx - tw * 0.10, y: topY + th * 0.08))
                leaves.addLine(to: CGPoint(x: cx - tw * 0.28, y: topY - th * 0.06))
                leaves.addLine(to: CGPoint(x: cx - tw * 0.06, y: topY - th * 0.02))
                leaves.closeSubpath()
                ctx.fill(leaves, with: .color(Color(red: 0.20, green: 0.76, blue: 0.24)))
            }
        }
        .frame(width: 24, height: 24)
    }
}

struct RatingStrip: View {
    let match: Match
    let movie: Bool
    let generation: Int
    @State private var fetched: (key: String, scores: Ratings)?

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
    private func badge(_ icon: String, _ name: String, _ value: String, destination: URL?, tomatoScore: Int? = nil) -> some View {
        let label = HStack(spacing: 5) {
            if icon == "rottentomatoes", let tomatoScore {
                RottenTomatoesIcon(score: tomatoScore)
            } else {
                Image(icon).resizable().scaledToFit()
                    .frame(width: icon == "imdb" ? 42 : 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: icon == "imdb" ? 0 : 6))
            }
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
            if let value = match.vote_average, value > 0 {
                badge("themoviedatabase", "TMDB", String(format:"%.1f", value), destination: tmdbURL)
            }
            if let value = scores.imdb {
                badge("imdb", "IMDb", value, destination: imdbURL)
            }
            if let value = scores.trakt {
                badge("trakt", "Trakt", String(format:"%.1f", value), destination: traktURL)
            }
            if let value = scores.tomatoes {
                let numeric = parseTomatoScore(value)
                badge("rottentomatoes", tomatoLabel(for: numeric), value, destination: rtURL, tomatoScore: numeric)
            }
            if let value = scores.metacritic {
                badge("metacritic", "Metacritic", value, destination: metacriticURL)
            }
        }
        .fixedSize()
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