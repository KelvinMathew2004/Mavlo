import Foundation

enum TheaterPictureMode: String, Codable, CaseIterable, Identifiable {
    case automatic, projectorDark, projectorBright, hdrTelevision, laptop

    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .projectorDark: return "SDR Projector · Dark Room"
        case .projectorBright: return "SDR Projector · Bright Room"
        case .hdrTelevision: return "HDR Television / OLED"
        case .laptop: return "Mac Display"
        }
    }

    var roomBrightness: String {
        switch self {
        case .projectorDark: return "dim"
        case .projectorBright: return "bright"
        default: return "auto"
        }
    }

    var forcesSDR: Bool { self == .projectorDark || self == .projectorBright }

    static func recommended(displayClass: String) -> Self {
        switch displayClass {
        case "Projector": return .projectorDark
        case "OLED TV", "HDR TV": return .hdrTelevision
        case "XDR", "Built-In": return .laptop
        default: return .automatic
        }
    }

    func applyDefaults(to store: UserDefaults) {
        store.set(roomBrightness, forKey: "hdrBrightness")
        store.set(true, forKey: "matchRefreshRate")
        store.set(false, forKey: "motionSmoothing")
    }
}

struct TheaterAudioCapabilities: Equatable {
    let isHDMI: Bool
    let acceptsBitstream: Bool
    let ddPlusAtmos: Bool
    let trueHDAtmos: Bool
    let pcmChannels: Int

    var reportedFormats: [String] {
        var formats = [String]()
        if ddPlusAtmos { formats.append("DD+ Atmos carrier (192 kHz)") }
        if trueHDAtmos { formats.append("TrueHD / MAT carrier (768 kHz)") }
        if acceptsBitstream && formats.isEmpty { formats.append("Encoded surround") }
        if pcmChannels > 0 { formats.append("\(pcmChannels)-channel PCM") }
        return formats
    }

    var guidance: String {
        if isHDMI && acceptsBitstream {
            return "Start a known Atmos track and check the receiver’s own display. Mavlo can report encoded output in Playback Info (I)."
        }
        if isHDMI && pcmChannels <= 2 {
            return "This output currently exposes stereo PCM. Connect the Mac to the Atmos-capable receiver or soundbar and check again."
        }
        return "Choose an HDMI receiver for encoded Atmos. Automatic audio uses the capabilities that macOS reports."
    }
}
