import Foundation
@main
struct CloudContinuityTests {
    static func main() throws {
        let date = Date(timeIntervalSinceReferenceDate: 1000)
        let original = CloudFilmRecord(progress: 20, watched: false, rating: 0, audioDelay: 0, subDelay: 0, updatedAt: 1000)
        var first = original
        first.progress = 50
        let a = first.succeeding([original], at: date.addingTimeInterval(1))
        var second = original
        second.progress = 0
        let b = second.succeeding([original], at: date.addingTimeInterval(2))
        precondition(CloudContinuity.heads([original, a]) == [a])
        precondition(CloudContinuity.selection([a, b]) == nil)
        let chosen = b.succeeding([a, b], at: date.addingTimeInterval(3))
        precondition(CloudContinuity.selection([a, b, chosen]) == chosen)
        precondition(chosen.progress == 0 && !chosen.watched)
        let equivalent = first.succeeding([original], at: date.addingTimeInterval(3))
        let merged = CloudContinuity.selection([a, equivalent])!
        precondition(merged.sameState(as: a) && merged.ancestry!.contains(a.identity))
        let decoded = try JSONDecoder().decode(CloudFilmRecord.self, from: JSONEncoder().encode(chosen))
        precondition(decoded == chosen)
        precondition(CloudContinuity.key(fileKey: "Mac1", mediaID: "tmdb.mv.1", independent: false, edition: nil) ==
                     CloudContinuity.key(fileKey: "Mac2", mediaID: "tmdb.mv.1", independent: false, edition: nil))
        precondition(CloudContinuity.key(fileKey: "Mac1", mediaID: "tmdb.mv.1", independent: true, edition: nil) == "Mac1")
        precondition(CloudContinuity.key(fileKey: "Mac1", mediaID: "tmdb.mv.1", independent: true, edition: "Extended") ==
                     CloudContinuity.key(fileKey: "Mac2", mediaID: "tmdb.mv.1", independent: true, edition: "extended"))
        var pausedRewatch = original
        pausedRewatch.progress = 50
        pausedRewatch.watched = true
        pausedRewatch.watchedAt = 900
        let paused = pausedRewatch.succeeding([original], at: date.addingTimeInterval(5))
        var cleared = paused
        cleared.progress = 100
        cleared = cleared.succeeding([paused], at: date.addingTimeInterval(6))
        let restored = try JSONDecoder().decode(CloudFilmRecord.self, from: JSONEncoder().encode(cleared))
        precondition(restored.watched && restored.progress == 100 && restored.watchedAt == 900)
        precondition(restored.updatedAt > paused.updatedAt)
        precondition(CloudContinuity.selection([paused, restored]) == restored)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = CloudContinuityFiles(directory: dir)
        let macA = UUID().uuidString, macB = UUID().uuidString
        files.publish(a, key: "title", deviceID: macA)
        files.publish(b, key: "title", deviceID: macB)
        precondition(CloudContinuity.heads(files.records(keys: ["title"])["title"] ?? []).count == 2)
        files.publish(chosen, key: "title", deviceID: macA)
        files.publish(a, key: "title", deviceID: macA) // Delayed older write cannot replace the resolution.
        precondition(CloudContinuity.selection(files.records(keys: ["title"])["title"] ?? []) == chosen)
        precondition(files.records(keys: ["unrelated"]).isEmpty)
        print("Cloud continuity checks passed")
    }
}
