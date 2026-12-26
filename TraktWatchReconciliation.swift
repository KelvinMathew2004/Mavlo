import Foundation

enum TraktWatchReconciliation {
    private static let propagationGrace: TimeInterval = 120

    /// An absent entry only counts after a successful watched-history response.
    /// A newer Trakt activity timestamp supports migration of previously synced libraries.
    static func shouldRemove(localWatched: Bool, localDate: TimeInterval,
                             remoteWatched: Bool, completeHistory: Bool,
                             confirmedAt: TimeInterval?, remoteActivity: TimeInterval,
                             matchedIdentity: Bool, pending: Bool, independent: Bool,
                             snapshotStartedAt: TimeInterval) -> Bool {
        guard localWatched, !remoteWatched, completeHistory, !pending, !independent,
              localDate <= snapshotStartedAt else { return false }
        if let confirmedAt, confirmedAt >= localDate - 5 {
            let completed = max(localDate, confirmedAt)
            return snapshotStartedAt - completed >= propagationGrace
                && remoteActivity > completed + 5 && remoteActivity <= snapshotStartedAt + 30
        }
        return matchedIdentity && localDate > 0 && remoteActivity > localDate + 5
            && remoteActivity <= snapshotStartedAt + 30
    }

    // Earlier builds could publish an unwatched cloud revision while Trakt's summary
    // caught up. Repair only a matching, confirmed watch within that lag window.
    static func repairsEarlyClear(watchedAt: TimeInterval, confirmedAt: TimeInterval?,
                                  cloudDate: TimeInterval, localProgress: Double,
                                  localWatched: Bool, localResetAt: TimeInterval) -> Bool {
        guard let confirmedAt, watchedAt > 0, abs(confirmedAt - watchedAt) <= 5,
              !localWatched, localProgress <= 0.5, localResetAt < watchedAt else { return false }
        return cloudDate >= watchedAt && cloudDate - watchedAt <= propagationGrace
    }
}
