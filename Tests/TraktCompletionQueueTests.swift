import Foundation

@main
struct TraktCompletionQueueTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1700000000)
        let movie = TraktCompletion(profile: "default", mediaKey: "a", title: "Movie", year: 2024,
                                    tmdbID: 42, season: nil, episode: nil, watchedAt: now)
        let episode = TraktCompletion(profile: "other", mediaKey: "b", title: "Show", year: 2024,
                                      tmdbID: 43, season: 1, episode: 2, watchedAt: now)
        var queue = TraktCompletionQueue()
        queue.enqueue(movie)
        queue.enqueue(movie)
        queue.enqueue(episode)
        precondition(queue.pending(for: "default") == [movie])
        precondition(queue.pending(for: "other") == [episode])
        let data = try JSONEncoder().encode(queue)
        queue = try JSONDecoder().decode(TraktCompletionQueue.self, from: data)
        precondition(queue.pending(for: "default") == [movie])
        precondition(movie.matchesHistory(["movie": ["ids": ["tmdb": 42]]]))
        precondition(!movie.matchesHistory(["movie": ["ids": ["tmdb": 44]]]))
        precondition(episode.matchesHistory(["show": ["ids": ["tmdb": 43]], "episode": ["season": 1, "number": 2]]))
        precondition(!episode.matchesHistory(["show": ["ids": ["tmdb": 43]], "episode": ["season": 1, "number": 3]]))
        let history = movie.historyBody["movies"] as? [[String: Any]]
        precondition(history?.first?["watched_at"] as? String == "2023-11-14T22:13:20Z")
        precondition(JSONSerialization.isValidJSONObject(episode.historyBody))
        queue.acknowledge(movie.id)
        precondition(queue.pending(for: "default").isEmpty)
        queue.remove(profile: "other", mediaKey: "b")
        precondition(queue.items.isEmpty)
        print("Trakt completion persistence, profile isolation, replay matching, and history payload checks passed")
    }
}
