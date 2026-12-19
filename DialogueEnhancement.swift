import Foundation

enum DialogueEnhancement {
    static let defaultAmount = 4.5

    static func amount(_ value: Double) -> Double {
        guard value.isFinite else { return defaultAmount }
        return (min(6, max(0, value)) * 2).rounded() / 2
    }

    /// Adjust the center channel relative to the other channels without raising its peak.
    /// Unknown layouts retain their channel configuration and receive speech-band processing.
    static func filters(layout: String, channels: Int, strength: Double) -> [String] {
        let strength = amount(strength)
        guard strength > 0 else { return [] }
        let known: [String: [String]] = [
            "3.0": ["FL", "FR", "FC"],
            "4.0": ["FL", "FR", "FC", "BC"],
            "5.0": ["FL", "FR", "FC", "BL", "BR"],
            "5.0(side)": ["FL", "FR", "FC", "SL", "SR"],
            "5.1": ["FL", "FR", "FC", "LFE", "BL", "BR"],
            "5.1(side)": ["FL", "FR", "FC", "LFE", "SL", "SR"],
            "6.1": ["FL", "FR", "FC", "LFE", "BC", "SL", "SR"],
            "7.1": ["FL", "FR", "FC", "LFE", "BL", "BR", "SL", "SR"]
        ]
        let normalized = layout.lowercased()
        if let names = known[normalized], names.count == channels {
            let gain = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), pow(10, -strength / 20))
            let mappings = names.map { $0 == "FC" ? "FC=FC" : "\($0)=\(gain)*\($0)" }
            return ["pan=" + normalized + "|" + mappings.joined(separator: "|")]
        }
        let gain = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), strength)
        return [
            "equalizer=f=2400:width_type=q:width=1.2:g=" + gain,
            "alimiter=limit=0.95:attack=5:release=50:level=false:latency=1"
        ]
    }
}
