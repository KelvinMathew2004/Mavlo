import CoreGraphics
import Foundation

struct SubtitleStylePreset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var placement: String
    var size: Int
    var screenPosition: Double
    var picturePosition: Double
    var backdrop: Bool
    var color: String
    var font: String

    var isValid: Bool {
        !name.isEmpty && name.count <= 60 && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && ["screen", "picture", "speaker"].contains(placement)
            && (SubtitlePresets.minimumSize...64).contains(size)
            && (0...100).contains(screenPosition) && (0...100).contains(picturePosition)
            && ["white", "yellow", "ivory"].contains(color)
            && ["sans", "serif", "rounded"].contains(font)
    }
}

enum SubtitlePresets {
    static let minimumSize = 16
    static func key(_ viewer: String) -> String { "subtitlePresets." + viewer }

    static func decode(_ data: Data) -> [SubtitleStylePreset]? {
        guard data.count <= 64 * 1024,
              let styles = try? JSONDecoder().decode([SubtitleStylePreset].self, from: data),
              styles.count <= 40, styles.allSatisfy(\.isValid),
              Set(styles.map(\.id)).count == styles.count,
              Set(styles.map { $0.name.lowercased() }).count == styles.count else { return nil }
        return styles
    }

    static func load(viewer: String, from prefs: UserDefaults) -> [SubtitleStylePreset] {
        guard viewer != "guest", let data = prefs.data(forKey: key(viewer)) else { return [] }
        return decode(data) ?? []
    }

    static func add(_ style: SubtitleStylePreset, to styles: inout [SubtitleStylePreset]) -> Bool {
        guard style.isValid, styles.count < 40,
              !styles.contains(where: { $0.name.caseInsensitiveCompare(style.name) == .orderedSame }) else { return false }
        styles.append(style)
        return true
    }

    static func save(_ styles: [SubtitleStylePreset], viewer: String, to prefs: UserDefaults) {
        guard viewer != "guest", let data = try? JSONEncoder().encode(styles), decode(data) != nil else { return }
        prefs.set(data, forKey: key(viewer))
    }
}


enum PiPSubtitleSizing {
    static func scale(baseSize: CGFloat, screenSize: CGSize, aspect: Double) -> CGFloat {
        let referenceHeight = min(screenSize.height, screenSize.width / max(0.5, aspect))
        return baseSize / max(1, referenceHeight)
    }

    static func pointSize(baseSize: CGFloat, scale: CGFloat, videoHeight: CGFloat) -> CGFloat {
        min(baseSize, max(CGFloat(SubtitlePresets.minimumSize), videoHeight * scale))
    }
}

enum SubtitlePlacement {
    static func bottom(screenHeight: CGFloat, picture: CGRect, height: CGFloat,
                       percent: Double, inPicture: Bool, hudVisible: Bool = false) -> CGFloat {
        let inset = inPicture ? max(0, screenHeight - picture.maxY) : 0
        let travel = max(0, (inPicture ? picture.height : screenHeight) - height - 16)
        let base = inset + 8 + travel * CGFloat(percent / 100)
        return min(max(0, screenHeight - height - 8), hudVisible ? max(base, 126) : base)
    }
}
