import Foundation

enum PlaybackEndEstimate {
    static func creditsStart(duration: Double, position: Double, starts: [Double], chapters: [String],
                             midCredits: Bool?, postCredits: Bool?, chapterStarts: [Double] = [],
                             detectedStart: Double? = nil) -> Double? {
        guard duration.isFinite, duration >= 30, position.isFinite,
              midCredits != true, postCredits != true,
              !chapters.contains(where: chapterHasBonusScene) else { return nil }
        func valid(_ time: Double) -> Bool {
            time.isFinite && time >= duration * 0.65 && time < duration
        }
        // A local chapter describes this cut. Prefer it for the clock even when
        // an earlier title card made the Skip Credits action available.
        let chapter = chapterStarts.filter(valid).min()
        let visual = detectedStart.flatMap { valid($0) ? $0 : nil }
        let confirmed = midCredits == false && postCredits == false
        let fallback = confirmed ? starts.filter(valid).min() : nil
        guard let start = chapter ?? visual ?? fallback, position < start else { return nil }
        return start
    }

    static func chapterHasBonusScene(_ name: String) -> Bool {
        let words = name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        let compact = words.joined()
        return ["midcredit", "postcredit", "aftercredit", "duringcredit", "creditscene", "stinger", "bonusscene", "afterthecredits"]
            .contains { compact.contains($0) }
    }
}

enum EpisodeAutoplay {
    static func allows(enabled: Bool, currentEpisode: Int?, nextEpisode: Int?) -> Bool {
        enabled && currentEpisode != nil && nextEpisode != nil
    }
}
