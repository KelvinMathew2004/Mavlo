import SwiftUI

struct Ratings: Codable {
    var imdb: String?
    var trakt: Double?
    var tomatoes: String?
    var metacritic: String?
    var saved = Date()
    var usedOMDb = false
}

private enum RatingLookup {
    struct SearchResult: Decodable {
        struct Media: Decodable {
            struct IDs: Decodable { let imdb: String? }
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
        let Ratings: [Score]?
        let imdbRating: String?
        let Metascore: String?
    }

    static func get<T: Decodable>(_ type: T.Type, _ path: String, headers: [String:String] = [:]) async -> T? {
        guard !Task.isCancelled, let url = URL(string: path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.allHTTPHeaderFields = headers
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func ratings(id: Int, movie: Bool) async -> Ratings {
        let type = movie ? "movie" : "show"
        let file = cache.appendingPathComponent("scores-\(type)-\(id).json")
        let cached = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Ratings.self, from: $0) }
        let client = defaults.string(forKey: "client") ?? ""
        let omdb = Vault.read("omdb")
        if let cached, Date().timeIntervalSince(cached.saved) < 86400,
           client.isEmpty || cached.trakt != nil, omdb.isEmpty || cached.usedOMDb { return cached }

        var scores = cached ?? Ratings()
        var imdbID: String?
        if !client.isEmpty {
            let search = await get([SearchResult].self,
                "https://api.trakt.tv/search/tmdb/\(id)?type=\(type)&extended=full",
                headers: ["trakt-api-key":client,"trakt-api-version":"2","Content-Type":"application/json"])
            let medium = movie ? search?.first?.movie : search?.first?.show
            imdbID = medium?.ids.imdb
            if let value = medium?.rating, value > 0 { scores.trakt = value }
        }
        if imdbID == nil {
            let token = Vault.read("tmdb")
            if !token.isEmpty {
                let endpoint = movie ? "movie" : "tv"
                imdbID = await get(External.self,"https://api.themoviedb.org/3/\(endpoint)/\(id)/external_ids",
                                   headers:["Authorization":"Bearer " + token])?.imdb_id
            }
        }
        if let imdbID, imdbID.wholeMatch(of: /tt[0-9]+/) != nil {
            var found = false
            if !omdb.isEmpty {
                var url = URLComponents(string:"https://www.omdbapi.com/")!
                url.queryItems = [URLQueryItem(name:"i",value:imdbID), URLQueryItem(name:"apikey",value:omdb)]
                if let path = url.string, let result = await get(OMDb.self,path), let ratings = result.Ratings {
                    scores.usedOMDb = true
                    scores.tomatoes = ratings.first { $0.Source == "Rotten Tomatoes" }?.Value
                    let meta = ratings.first { $0.Source == "Metacritic" }?.Value.split(separator: "/").first
                    scores.metacritic = result.Metascore.flatMap { Int($0) != nil ? $0 : nil } ?? meta.map(String.init)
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
        if !Task.isCancelled, scores.imdb != nil || scores.trakt != nil || scores.tomatoes != nil || scores.metacritic != nil {
            scores.saved = Date()
            try? JSONEncoder().encode(scores).write(to:file,options:.atomic)
        }
        return scores
    }
}

struct RatingStrip: View {
    let match: Match
    let movie: Bool
    let generation: Int
    @State private var scores = Ratings()

    private func badge(_ icon: String, _ name: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Image(icon).resizable().scaledToFit()
                .frame(width: icon == "imdb" ? 42 : 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: icon == "imdb" ? 0 : 6))
            Text(value).monospacedDigit().bold()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name) \(value)").help(name)
    }

    var body: some View {
        HStack(spacing: 16) {
            if let value = match.vote_average, value > 0 {
                badge("themoviedatabase", "TMDB", String(format:"%.1f", value))
            }
            if let value = scores.imdb { badge("imdb","IMDb",value) }
            if let value = scores.trakt { badge("trakt","Trakt",String(format:"%.1f",value)) }
            if let value = scores.tomatoes { badge("rottentomatoes","Rotten Tomatoes",value) }
            if let value = scores.metacritic { badge("metacritic","Metacritic",value) }
        }
        .fixedSize()
        .task(id: "\(movie)-\(match.id)-\(generation)") {
            scores = Ratings()
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let result = await RatingLookup.ratings(id: match.id, movie: movie)
            if !Task.isCancelled { scores = result }
        }
    }
}
