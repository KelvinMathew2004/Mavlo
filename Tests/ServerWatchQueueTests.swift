import Foundation

@main
struct ServerWatchQueueTests {
    static func main() throws {
        let server = UUID()
        let scope = ServerWatchScope(serverID: server, endpoint: "known-source", token: "secret-token")
        let other = ServerWatchScope(serverID: server, endpoint: "known-source", token: "other-token")
        let otherAccount = ServerWatchScope(serverID: server, endpoint: "known-source", token: "secret-token", account: "another-user")
        let replaced = ServerWatchScope(serverID: server, endpoint: "other-source", token: "secret-token")
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        func state(_ percent: Double, _ offset: Double) -> ServerWatchState {
            .init(progress: percent, watched: percent == 100, duration: 1200, date: now.addingTimeInterval(offset))
        }
        func change(_ percent: Double, _ offset: Double, merge: Bool = false) -> ServerWatchChange {
            .init(id: UUID(), scope: scope, itemID: "episode-42", mediaKey: "media",
                  state: state(percent, offset), event: percent == 0 ? .reset : .stop, needsMerge: merge)
        }

        var queue = ServerWatchQueue()
        queue.put(change(20, 0, merge: true))
        queue.put(change(40, 10))
        queue.put(change(24, 9))
        precondition(queue.pending(in: scope).map(\.state.progress) == [40])
        precondition(queue.pending(in: scope)[0].needsMerge)
        precondition(queue.pending(in: other).isEmpty && queue.pending(in: replaced).isEmpty && queue.pending(in: otherAccount).isEmpty)
        let data = try JSONEncoder().encode(queue)
        precondition(!String(decoding: data, as: UTF8.self).contains("secret-token"))
        queue = try JSONDecoder().decode(ServerWatchQueue.self, from: data)
        let sent = queue.pending(in: scope)[0]
        queue.put(change(0, 11))
        queue.remove(sent)
        precondition(queue.pending(in: scope).first?.event == .reset)
        precondition(state(100, 12).isNewer(than: queue.pending(in: scope)[0].state))
        precondition(!state(100, 2).isNewer(than: queue.pending(in: scope)[0].state))
        precondition(state(0, 20).agrees(with: queue.pending(in: scope)[0].state))
        queue.requireMerge()
        precondition(queue.pending(in: scope)[0].needsMerge)
        print("Server watch queue checks passed")
    }
}
