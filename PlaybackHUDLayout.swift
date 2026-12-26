import Foundation

enum PlaybackHUDZone: String, CaseIterable, Identifiable, Codable {
    case leading, trailing, tools

    var id: Self { self }
    var title: String {
        switch self {
        case .leading: return "Left of Play"
        case .trailing: return "Right of Play"
        case .tools: return "Top Row"
        }
    }
    var limit: Int { self == .tools ? 10 : 4 }
}

enum PlaybackHUDItem: String, CaseIterable, Identifiable, Codable {
    case volume, audio, subtitles, previousChapter, backTen, forwardTen, nextChapter
    case picture, fill, pictureInPicture, fullScreen
    case pin, dialogue, airPlay, info, screenshot, clip, loop, bookmark, copyText
    case shazam, remote, cast, watchTogether, streamQuality, discMenu

    var id: Self { self }
    var label: String {
        switch self {
        case .volume: return "Volume"
        case .audio: return "Audio"
        case .subtitles: return "Subtitles"
        case .previousChapter: return "Previous Chapter"
        case .backTen: return "Back 10 Seconds"
        case .forwardTen: return "Forward 10 Seconds"
        case .nextChapter: return "Next Chapter"
        case .picture: return "Picture & Ambient Glow"
        case .fill: return "Zoom to Fill"
        case .pictureInPicture: return "Picture in Picture"
        case .fullScreen: return "Full Screen"
        case .pin: return "Float on Top"
        case .dialogue: return "Find Dialogue"
        case .airPlay: return "AirPlay"
        case .info: return "Playback Info"
        case .screenshot: return "Save Screenshot"
        case .clip: return "Export Clip"
        case .loop: return "A–B Loop"
        case .bookmark: return "Bookmark Scene"
        case .copyText: return "Copy On-Screen Text"
        case .shazam: return "Identify Song"
        case .remote: return "iPhone Remote"
        case .cast: return "Cast to TV"
        case .watchTogether: return "Watch Together"
        case .streamQuality: return "Stream Quality"
        case .discMenu: return "Disc Menu"
        }
    }
    var symbol: String {
        switch self {
        case .volume: return "speaker.wave.2.fill"
        case .audio: return "waveform"
        case .subtitles: return "captions.bubble"
        case .previousChapter: return "backward.end.fill"
        case .backTen: return "gobackward.10"
        case .forwardTen: return "goforward.10"
        case .nextChapter: return "forward.end.fill"
        case .picture: return "light.max"
        case .fill: return "arrow.up.left.and.arrow.down.right"
        case .pictureInPicture: return "pip.enter"
        case .fullScreen: return "viewfinder"
        case .pin: return "pin"
        case .dialogue: return "magnifyingglass"
        case .airPlay: return "airplay.video"
        case .info: return "info.circle"
        case .screenshot: return "camera"
        case .clip: return "scissors"
        case .loop: return "repeat"
        case .bookmark: return "bookmark"
        case .copyText: return "text.viewfinder"
        case .shazam: return "shazam.logo"
        case .remote: return "iphone.radiowaves.left.and.right"
        case .cast: return "tv.and.mediabox"
        case .watchTogether: return "person.2"
        case .streamQuality: return "sparkles.tv"
        case .discMenu: return "opticaldisc"
        }
    }

    var zones: [PlaybackHUDZone] {
        switch self {
        case .backTen, .forwardTen: return []
        case .volume, .audio, .subtitles, .previousChapter, .nextChapter,
             .picture, .fill, .pictureInPicture, .fullScreen: return [.leading, .trailing]
        default: return [.tools]
        }
    }
}

struct PlaybackHUDLayout: Codable, Equatable {
    static let storageKey = "playbackHUDLayout"
    static let standard = Self(
        leading: [.volume, .audio, .subtitles],
        trailing: [.picture, .pictureInPicture, .fullScreen],
        tools: [.pin, .dialogue, .airPlay, .info, .screenshot]
    )

    static let inlineVolumeMinimumWidth = 224.0
    static let transportButtonWidth = 32.0
    static let transportButtonSpacing = 4.0
    static let inlineVolumeWidth = transportButtonWidth + 4 + 84

    static func sideWidth(for totalWidth: Double) -> Double {
        max(0, (totalWidth - 130) / 2)
    }

    private(set) var leading: [PlaybackHUDItem]
    private(set) var trailing: [PlaybackHUDItem]
    private(set) var tools: [PlaybackHUDItem]

    private init(leading: [PlaybackHUDItem], trailing: [PlaybackHUDItem], tools: [PlaybackHUDItem]) {
        self.leading = leading
        self.trailing = trailing
        self.tools = tools
    }

    init(data: Data) {
        guard data.count <= 4096, var decoded = try? JSONDecoder().decode(Self.self, from: data) else { self = .standard; return }
        decoded.leading.removeAll { $0 == .backTen || $0 == .forwardTen }
        decoded.trailing.removeAll { $0 == .backTen || $0 == .forwardTen }
        guard decoded.isValid else { self = .standard; return }
        self = decoded
    }

    var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }
    var hidden: [PlaybackHUDItem] {
        let shown = Set(leading + trailing + tools)
        return PlaybackHUDItem.allCases.filter { !$0.zones.isEmpty && !shown.contains($0) }
    }

    private var isValid: Bool {
        let all = leading + trailing + tools
        return Set(all).count == all.count && PlaybackHUDZone.allCases.allSatisfy { zone in
            self[zone].count <= zone.limit && self[zone].allSatisfy { $0.zones.contains(zone) }
        }
    }

    private(set) subscript(zone: PlaybackHUDZone) -> [PlaybackHUDItem] {
        get {
            switch zone {
            case .leading: return leading
            case .trailing: return trailing
            case .tools: return tools
            }
        }
        set {
            switch zone {
            case .leading: leading = newValue
            case .trailing: trailing = newValue
            case .tools: tools = newValue
            }
        }
    }

    @discardableResult
    mutating func place(_ item: PlaybackHUDItem, in zone: PlaybackHUDZone, before anchor: PlaybackHUDItem? = nil) -> Bool {
        guard item.zones.contains(zone) else { return false }
        if let anchor, !self[zone].contains(anchor) { return false }
        if item == anchor { return true }
        guard self[zone].contains(item) || self[zone].count < zone.limit else { return false }
        remove(item)
        var items = self[zone]
        let index = anchor.flatMap { items.firstIndex(of: $0) } ?? items.endIndex
        items.insert(item, at: index)
        self[zone] = items
        return true
    }

    mutating func move(_ item: PlaybackHUDItem, in zone: PlaybackHUDZone, by offset: Int) {
        var items = self[zone]
        guard let index = items.firstIndex(of: item), items.indices.contains(index + offset) else { return }
        items.swapAt(index, index + offset)
        self[zone] = items
    }

    mutating func remove(_ item: PlaybackHUDItem) {
        for zone in item.zones { self[zone].removeAll { $0 == item } }
    }

    /// The controls nearest Play stay visible at narrow widths. The player
    /// presents the remaining actions in its secondary menus.
    func fitted(_ zone: PlaybackHUDZone, width: Double, inlineVolume: Bool) -> [PlaybackHUDItem] {
        guard zone != .tools else { return tools }
        let ordered = zone == .leading ? Array(leading.reversed()) : trailing
        var used = 0.0
        var result = [PlaybackHUDItem]()
        for item in ordered {
            let cost = item == .volume && inlineVolume ? Self.inlineVolumeWidth : Self.transportButtonWidth
            let spacing = result.isEmpty ? 0 : Self.transportButtonSpacing
            guard used + cost + spacing <= width else { continue }
            used += cost + spacing
            result.append(item)
        }
        return zone == .leading ? Array(result.reversed()) : result
    }
}
