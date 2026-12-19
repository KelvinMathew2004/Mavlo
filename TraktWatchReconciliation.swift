import Foundation

enum TraktWatchReconciliation {
    /// An absent entry only counts after a successful watched-history response.
    /// A newer Trakt activity timestamp supports migration of previously synced libraries.
    static func shouldRemove(localWatched: Bool, localDate: TimeInterval,
                             remoteWatched: Bool, completeHistory: Bool,
                             confirmedAt: TimeInterval?, remoteActivity: TimeInterval,
                             matchedIdentity: Bool, pending: Bool, independent: Bool,
                             snapshotStartedAt: TimeInterval) -> Bool {
        guard localWatched, !remoteWatched, completeHistory, !pending, !independent,
              localDate <= snapshotStartedAt else { return false }
        if let confirmedAt, confirmedAt >= localDate - 5 { return true }
        return matchedIdentity && localDate > 0 && remoteActivity > localDate + 5
            && remoteActivity <= snapshotStartedAt + 30
    }
}
