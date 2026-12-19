import Foundation

@main
struct TraktWatchReconciliationTests {
    static func main() {
        func remove(local: Bool = true, remote: Bool = false, complete: Bool = true,
                    receipt: Double? = 100, activity: Double = 0, matched: Bool = true,
                    pending: Bool = false, independent: Bool = false, localDate: Double = 100) -> Bool {
            TraktWatchReconciliation.shouldRemove(localWatched: local, localDate: localDate,
                remoteWatched: remote, completeHistory: complete, confirmedAt: receipt,
                remoteActivity: activity, matchedIdentity: matched, pending: pending,
                independent: independent, snapshotStartedAt: 200)
        }
        precondition(remove())
        precondition(remove(receipt: nil, activity: 150))
        precondition(!remove(receipt: nil, activity: 90))
        precondition(!remove(receipt: nil, activity: 150, matched: false))
        precondition(!remove(complete: false))
        precondition(!remove(remote: true))
        precondition(!remove(pending: true))
        precondition(!remove(independent: true))
        precondition(!remove(local: false))
        precondition(!remove(localDate: 210))
        print("Trakt remote watch-removal reconciliation checks passed")
    }
}
