import Foundation

enum PlaybackEndEstimate {
    static func creditsStart(duration: Double, position: Double, starts: [Double], chapters: [String],
                             midCredits: Bool?, postCredits: Bool?) -> Double? {
        guard duration.isFinite, duration >= 30, position.isFinite,
              midCredits == false, postCredits == false,
              !chapters.contains(where: chapterHasBonusScene) else { return nil }
        guard let start = starts.filter({ $0.isFinite && $0 >= duration * 0.65 && $0 < duration }).min(),
              position < start else { return nil }
        return start
    }

    static func chapterHasBonusScene(_ name: String) -> Bool {
        let words = name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        let compact = words.joined()
        return ["midcredit", "postcredit", "aftercredit", "duringcredit", "creditscene", "stinger"]
            .contains { compact.contains($0) }
    }
}
