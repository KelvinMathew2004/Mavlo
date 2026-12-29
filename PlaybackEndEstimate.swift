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

    // Only skip a marked credits range. A new credits marker after a scene
    // allows another jump without guessing when the scene itself ends.
    static func movieSkipTarget(start: Double, duration: Double, chapters: [(time: Double, title: String)],
                                mid: Bool?, post: Bool?) -> Double? {
        guard duration.isFinite, start >= duration * 0.65, start < duration else { return nil }
        let scenes = chapters.filter { chapterHasBonusScene($0.title) }
        guard scenes.allSatisfy({ $0.time >= duration * 0.65 && $0.time < duration && $0.time != start }) else { return nil }
        if let next = scenes.filter({ $0.time > start }).min(by: { $0.time < $1.time }) {
            // A known post-credits chapter must never skip an unmarked mid-credits scene.
            if mid == true && !scenes.contains(where: { scene in
                let label = scene.title.lowercased().filter { $0.isLetter }
                return scene.time <= next.time && (label.contains("midcredit") || label.contains("duringcredit"))
            }) { return nil }
            return next.time
        }
        // Missing metadata is not confirmation that the ending is safe to skip.
        guard mid == false, post == false, scenes.isEmpty else { return nil }
        return duration
    }

    static func chapterHasBonusScene(_ name: String) -> Bool {
        let words = name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        let compact = words.joined()
        return ["midcredit", "postcredit", "aftercredit", "duringcredit", "creditscene", "creditsscene", "stinger", "bonusscene", "afterthecredits"]
            .contains { compact.contains($0) }
    }
}

enum EpisodeAutoplay {
    static func allows(enabled: Bool, currentEpisode: Int?, nextEpisode: Int?) -> Bool {
        enabled && currentEpisode != nil && nextEpisode != nil
    }
}
