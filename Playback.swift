import IOKit
import Foundation
import CoreMedia
import AudioToolbox
import AppKit
import Accelerate
import AVFoundation
import CoreAudio
import IOSurface
import MediaPlayer
import Metal
import QuartzCore
import ShazamKit
import SwiftUI
import UniformTypeIdentifiers
import Vision

/// Reads macOS's built-in AppleLMUController ambient light sensor when available (returns 0.0 dark room to 1.0 bright room).
enum AmbientLightProbe {
    static func normalizedRoomBrightness() -> Double? {
        guard let matching = IOServiceMatching("AppleLMUController") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else { return nil }
        defer { IOServiceClose(conn) }

        var outputCount: UInt32 = 2
        var values: [UInt64] = [0, 0]
        let status = IOConnectCallMethod(conn, 0, nil, 0, nil, 0, &values, &outputCount, nil, nil)
        guard status == KERN_SUCCESS, outputCount > 0 else { return nil }

        let avg = outputCount >= 2 ? Double(values[0] + values[1]) * 0.5 : Double(values[0])
        // Empirical AppleLMU log scale: ~0–400k = dark cinema room, ~1.5M = dim lamp, ~8M+ = sunlit room.
        let logNorm = log10(max(1.0, avg) / 150_000.0 + 1.0) / log10(60.0)
        return min(1.0, max(0.0, logNorm))
    }
}

/// 20 Hz vocal energy slice extracted from the movie's active audio track (isolating the Center channel on 5.1/7.1)
/// so Active Speaker Detection correlates lip articulation directly against real spoken syllables.
struct AudioEnvelopeWindow: Sendable {
    let start: Double
    let hz: Double
    let values: [Float]

    func sample(at time: Double) -> Double? {
        let idx = Int(((time - start) * hz).rounded())
        guard idx >= 0, idx < values.count else { return nil }
        return Double(values[idx])
    }
}

/// Lazily extracts and caches lightweight 5-minute 20 Hz speech-band vocal envelopes (~24 KB per window)
/// so Audio-Visual Active Speaker Detection knows *when* speech occurs and *how* its syllabic energy pulses.
actor AudioSpeechEnvelope {
    static let shared = AudioSpeechEnvelope()

    private let hz = 20.0
    private let windowSec = 300.0
    private var cacheMap = [String: AudioEnvelopeWindow]()
    private var inFlight = Set<String>()

    func window(mediaPath: String, audioFFIndex: Int?, sourceChannels: Int, around time: Double) async -> AudioEnvelopeWindow? {
        guard FileManager.default.fileExists(atPath: mediaPath), time >= 0 else { return nil }
        let bucket = max(0, Int(floor(time / windowSec)))
        let key = "\(mediaPath)|\(audioFFIndex ?? -1)|\(bucket)"
        if let hit = cacheMap[key] { return hit }
        guard !inFlight.contains(key) else { return nil }
        inFlight.insert(key)
        defer { inFlight.remove(key) }

        let start = max(0.0, Double(bucket) * windowSec - 2.0)
        let length = windowSec + 4.0
        let sampleRate = 4000
        let binHz = hz

        let extracted: AudioEnvelopeWindow? = await Task.detached(priority: .utility) { () -> AudioEnvelopeWindow? in
            let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"
            // Isolate Center dialogue channel heavily on 5.1/7.1 mixes so music/SFX in L/R don't pollute VAD.
            let af = sourceChannels >= 6
                ? "pan=mono|c0=0.72*FC+0.14*FL+0.14*FR,highpass=f=220,lowpass=f=3400"
                : "highpass=f=220,lowpass=f=3400"
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
            task.qualityOfService = .utility
            task.arguments = [
                "-nostdin", "-v", "error",
                "-ss", String(format: "%.2f", start),
                "-t", String(format: "%.2f", length),
                "-i", mediaPath,
                "-map", map, "-vn", "-sn", "-dn",
                "-af", af,
                "-ac", "1", "-ar", String(sampleRate), "-f", "f32le", "-"
            ]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0, data.count >= sampleRate * 4 else { return nil }

            let samplesPerBin = max(1, Int(Double(sampleRate) / binHz))
            let sampleCount = data.count / MemoryLayout<Float>.size
            let binCount = sampleCount / samplesPerBin
            guard binCount >= 20 else { return nil }

            var env = [Float](repeating: 0, count: binCount)
            data.withUnsafeBytes { raw in
                let floats = raw.bindMemory(to: Float.self)
                var absBuf = [Float](repeating: 0, count: samplesPerBin)
                for b in 0..<binCount {
                    let offset = b * samplesPerBin
                    vDSP_vabs(floats.baseAddress! + offset, 1, &absBuf, 1, vDSP_Length(samplesPerBin))
                    var mean: Float = 0
                    vDSP_meanv(absBuf, 1, &mean, vDSP_Length(samplesPerBin))
                    env[b] = log1pf(mean * 65.0)
                }
            }
            let sorted = env.sorted()
            let floorVal = sorted[Int(Double(sorted.count) * 0.30)]
            let ceilVal = max(floorVal + 0.04, sorted[Int(Double(sorted.count) * 0.92)])
            let norm = env.map { min(1.0, max(0.0, ($0 - floorVal) / (ceilVal - floorVal))) }
            return AudioEnvelopeWindow(start: start, hz: binHz, values: norm)
        }.value

        if let extracted {
            if cacheMap.count > 12 { cacheMap.removeAll() }
            cacheMap[key] = extracted
        }
        return extracted
    }

    func reset() {
        cacheMap.removeAll()
        inFlight.removeAll()
    }
}


/// Snapshot of a real macOS CoreAudio output device & its live Audio MIDI Setup configuration.
struct CoreAudioDevice: Identifiable, Hashable, Sendable {
    let deviceID: AudioDeviceID
    let uid: String
    let name: String
    let transport: String
    let isDigitalVideoAudio: Bool
    let isBluetooth: Bool
    let isAirPods: Bool
    let isHeadphones: Bool
    let midiChannels: Int
    let midiSampleRate: Double
    let supportsBitstream: Bool
    let supportsTrueHDAtmos: Bool
    let supportsEAC3Atmos: Bool

    var id: String { uid }

    var channelLabel: String {
        switch midiChannels {
        case 8...: return "7.1"
        case 6: return "5.1"
        case 4: return "4.0"
        case 2: return "2.0"
        case 1: return "Mono"
        default: return midiChannels > 0 ? "\(midiChannels)ch" : ""
        }
    }

    var midiSummary: String {
        let rateStr = midiSampleRate > 0
            ? String(format: "%.1f kHz", midiSampleRate / 1000.0).replacingOccurrences(of: ".0 ", with: " ")
            : ""
        let role = isAirPods ? "Spatial Ready" : (isHeadphones && !isBluetooth ? "Headphones" : transport)
        let parts = [role, channelLabel, rateStr].filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    var bitstreamSummary: String {
        var caps = [String]()
        if supportsTrueHDAtmos { caps.append("TrueHD Atmos 768kHz") }
        if supportsEAC3Atmos { caps.append("DD+ Atmos 192kHz") }
        if caps.isEmpty && supportsBitstream { caps.append("AC-3 / DTS 48kHz") }
        return caps.isEmpty ? "Bitstream Ready" : caps.joined(separator: " · ")
    }
}

/// Inspects macOS CoreAudio & Audio MIDI Setup automatically so Defuse adapts to any
/// TV, projector, soundbar, AVR, USB DAC, wired headphones/IEMs, AirPods, or Mac speakers
/// with zero manual configuration.
enum CoreAudioProbe {
    private static func cfStringProperty(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr,
              let str = value?.takeRetainedValue() else { return nil }
        return str as String
    }

    private static func uint32Property(_ id: AudioObjectID,
                                       selector: AudioObjectPropertySelector,
                                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func outputChannelCount(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func nominalSampleRate(_ id: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr, rate.isFinite else { return 0 }
        return rate
    }

    /// Detects whether a Built-In or external output is actively driving wired 3.5mm headphones / IEMs
    /// (CoreAudio data source `'hdpn'` vs internal speakers `'ispk'`).
    private static func isWiredHeadphoneJack(_ id: AudioDeviceID, name: String) -> Bool {
        if let source = uint32Property(id, selector: kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput) {
            if source == 0x6864706e { return true } // 'hdpn' (External Headphones)
            if source == 0x6973706b { return false } // 'ispk' (Internal Speakers)
        }
        let lower = name.lowercased()
        let tokens = ["headphone", "earphone", "earbud", "iem", "airpods", "beats", "bose", "sennheiser", "wh-1000", "wf-1000", "buds"]
        return tokens.contains { lower.contains($0) }
    }

    private static func bitstreamCapabilities(_ id: AudioDeviceID) -> (anyBitstream: Bool, trueHDAtmos: Bool, eac3Atmos: Bool) {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &streamsAddr, 0, nil, &streamsSize) == noErr,
              streamsSize > 0 else { return (false, false, false) }
        let streamCount = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        var streams = [AudioStreamID](repeating: 0, count: streamCount)
        guard AudioObjectGetPropertyData(id, &streamsAddr, 0, nil, &streamsSize, &streams) == noErr else {
            return (false, false, false)
        }

        let legacyIDs: Set<UInt32> = [
            kAudioFormat60958AC3,
            kAudioFormatAC3,
            0x69616333, // 'iac3'
            0x63656333  // 'cec3' (E-AC-3)
        ]
        let eac3AtmosIDs: Set<UInt32> = [
            0x63632b33, // 'cc+3' (E-AC-3 + Atmos JOC @ 192 kHz)
            0x63642b33  // 'cd+3' (E-AC-3 + Atmos alt)
        ]
        let trueHDAtmosIDs: Set<UInt32> = [
            0x6d74632b, // 'mtc+' (TrueHD MAT 2.0 + Atmos @ 768 kHz)
            0x6d746374  // 'mtct' (TrueHD MAT 2.0 @ 768 kHz)
        ]

        var anyB = false
        var hasTrueHD = false
        var hasEAC3Atmos = false

        for stream in streams {
            var fmtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var fmtSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(stream, &fmtAddr, 0, nil, &fmtSize) == noErr,
                  fmtSize > 0 else { continue }
            let count = Int(fmtSize) / MemoryLayout<AudioStreamRangedDescription>.size
            var formats = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: count)
            guard AudioObjectGetPropertyData(stream, &fmtAddr, 0, nil, &fmtSize, &formats) == noErr else { continue }
            for desc in formats {
                let fid = desc.mFormat.mFormatID
                if trueHDAtmosIDs.contains(fid) { hasTrueHD = true; anyB = true }
                else if eac3AtmosIDs.contains(fid) { hasEAC3Atmos = true; anyB = true }
                else if legacyIDs.contains(fid) { anyB = true }
            }
        }
        return (anyB, hasTrueHD, hasEAC3Atmos)
    }

    private static func transportInfo(_ raw: UInt32) -> (label: String, isDigitalAV: Bool, isBluetooth: Bool) {
        switch raw {
        case kAudioDeviceTransportTypeHDMI: return ("HDMI", true, false)
        case kAudioDeviceTransportTypeDisplayPort: return ("DisplayPort", true, false)
        case kAudioDeviceTransportTypeBuiltIn: return ("Built-In", false, false)
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return ("Bluetooth", false, true)
        case kAudioDeviceTransportTypeUSB: return ("USB", false, false)
        case kAudioDeviceTransportTypeAirPlay: return ("AirPlay", false, false)
        case kAudioDeviceTransportTypeThunderbolt: return ("Thunderbolt", false, false)
        default: return ("Audio", false, false)
        }
    }

    static func inspect(_ id: AudioDeviceID) -> CoreAudioDevice? {
        let channels = outputChannelCount(id)
        guard channels > 0 else { return nil }
        let name = cfStringProperty(id, selector: kAudioDevicePropertyDeviceNameCFString) ?? "Output Device"
        let uid = cfStringProperty(id, selector: kAudioDevicePropertyDeviceUID) ?? String(id)
        let tRaw = uint32Property(id, selector: kAudioDevicePropertyTransportType) ?? 0
        let tInfo = transportInfo(tRaw)
        let rate = nominalSampleRate(id)
        let caps = bitstreamCapabilities(id)
        let lower = name.lowercased()
        let isAirPods = tInfo.isBluetooth && (lower.contains("airpods") || lower.contains("beats"))
        let isHeadphones = isAirPods || tInfo.isBluetooth || isWiredHeadphoneJack(id, name: name)
        return CoreAudioDevice(
            deviceID: id,
            uid: uid,
            name: name,
            transport: tInfo.label,
            isDigitalVideoAudio: tInfo.isDigitalAV,
            isBluetooth: tInfo.isBluetooth,
            isAirPods: isAirPods,
            isHeadphones: isHeadphones,
            midiChannels: channels,
            midiSampleRate: rate,
            supportsBitstream: caps.anyBitstream,
            supportsTrueHDAtmos: caps.trueHDAtmos,
            supportsEAC3Atmos: caps.eac3Atmos
        )
    }

    static func allOutputDevices() -> [CoreAudioDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.compactMap(inspect)
    }

    static func defaultOutputDevice() -> CoreAudioDevice? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != 0 else { return nil }
        return inspect(devID)
    }

    /// Resolves the ideal generalized audio route for any user's hardware without hardcoding device names.
    static func resolveRoute(mode: String, preferredDeviceName: String) -> (device: CoreAudioDevice?, bitstream: Bool, matchMIDIFormat: Bool) {
        let all = allOutputDevices()
        let systemDefault = defaultOutputDevice()

        let chosen: CoreAudioDevice? = {
            if !preferredDeviceName.isEmpty && preferredDeviceName != "auto",
               let exact = all.first(where: { $0.name == preferredDeviceName || $0.uid == preferredDeviceName }) {
                return exact
            }
            if mode == "bitstream" {
                if let def = systemDefault, def.isDigitalVideoAudio || def.supportsBitstream { return def }
                if let digital = all.first(where: { $0.isDigitalVideoAudio && $0.supportsBitstream })
                    ?? all.first(where: { $0.isDigitalVideoAudio }) {
                    return digital
                }
            }
            return systemDefault ?? all.first
        }()

        guard let target = chosen else { return (nil, false, false) }

        switch mode {
        case "pcm":
            let shouldMatch = target.isDigitalVideoAudio || target.transport == "USB"
            return (target, false, shouldMatch)
        case "bitstream":
            let canPass = target.supportsBitstream || target.isDigitalVideoAudio
            return (target, canPass, !canPass && target.transport == "USB")
        default:
            let autoBitstream = target.isDigitalVideoAudio && target.supportsBitstream
            let shouldMatch = !autoBitstream && (target.isDigitalVideoAudio || target.transport == "USB")
            return (target, autoBitstream, shouldMatch)
        }
    }
}

/// Silently observes live CoreAudio output switches AND 3.5mm headphone jack plug/unplug events
/// so playback adapts automatically mid-movie with zero UI interruptions.
final class CoreAudioRouteMonitor {
    private var defaultBlock: AudioObjectPropertyListenerBlock?
    private var devicesBlock: AudioObjectPropertyListenerBlock?
    private var dataSourceBlock: AudioObjectPropertyListenerBlock?
    private var watchedDeviceID: AudioDeviceID = 0
    private let queue = DispatchQueue(label: "com.defuse.coreaudio.monitor", qos: .utility)

    func start(onChange: @escaping @Sendable () -> Void) {
        stop()
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block1: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.attachDataSourceListener(onChange: onChange)
            onChange()
        }
        let block2: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
        defaultBlock = block1
        devicesBlock = block2
        AudioObjectAddPropertyListenerBlock(sys, &defaultAddr, queue, block1)
        AudioObjectAddPropertyListenerBlock(sys, &devicesAddr, queue, block2)
        attachDataSourceListener(onChange: onChange)
    }

    private func attachDataSourceListener(onChange: @escaping @Sendable () -> Void) {
        if watchedDeviceID != 0, let block = dataSourceBlock {
            var oldAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(watchedDeviceID, &oldAddr, queue, block)
            watchedDeviceID = 0
            dataSourceBlock = nil
        }
        guard let dev = CoreAudioProbe.defaultOutputDevice() else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(dev.deviceID, &addr) else { return }
        let block: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
        watchedDeviceID = dev.deviceID
        dataSourceBlock = block
        AudioObjectAddPropertyListenerBlock(dev.deviceID, &addr, queue, block)
    }

    func stop() {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        if let block1 = defaultBlock {
            var defaultAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(sys, &defaultAddr, queue, block1)
            defaultBlock = nil
        }
        if let block2 = devicesBlock {
            var devicesAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(sys, &devicesAddr, queue, block2)
            devicesBlock = nil
        }
        if watchedDeviceID != 0, let block3 = dataSourceBlock {
            var dsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(watchedDeviceID, &dsAddr, queue, block3)
            watchedDeviceID = 0
            dataSourceBlock = nil
        }
    }

    deinit {
        stop()
    }
}

/// Container view that hosts `MovieView` with edge-to-edge Auto Layout constraints so it can be
/// cleanly reparented into native macOS Picture-in-Picture (`PIP.framework`) and restored seamlessly.
final class SurfaceHostView: NSView {
    weak var movieView: MovieView?

    func attach(_ view: MovieView) {
        movieView = view
        if view.superview !== self {
            view.removeFromSuperview()
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func layout() {
        super.layout()
        if let movieView, movieView.superview === self {
            movieView.frame = bounds
        }
    }
}

struct MovieSurface: NSViewRepresentable {
    let surface: MovieView
    let inPiP: Bool

    func makeNSView(context: Context) -> SurfaceHostView {
        let host = SurfaceHostView(frame: .zero)
        if !inPiP { host.attach(surface) }
        return host
    }

    func updateNSView(_ host: SurfaceHostView, context: Context) {
        if !inPiP && surface.superview !== host {
            host.attach(surface)
        }
    }
}

/// Manages native macOS Picture-in-Picture via system `PIP.framework` (`PIPViewController`),
/// pinning `MovieView` edge-to-edge with Auto Layout and cleanly restoring back to the main window.
@MainActor
final class PiPController: NSObject {
    private static var loadedFramework = false
    private var pipVC: NSViewController?
    private var contentVC: NSViewController?
    private var fallbackPanel: NSPanel?
    private weak var hostView: SurfaceHostView?
    private weak var movieView: MovieView?
    private var onTogglePlayPause: (() -> Void)?
    private var onStateChange: ((Bool) -> Void)?

    private(set) var active = false

    func enter(movieView: MovieView,
               aspect: Double,
               paused: Bool,
               onTogglePlayPause: @escaping () -> Void,
               onStateChange: @escaping (Bool) -> Void) {
        guard !active else { return }
        self.movieView = movieView
        self.hostView = movieView.superview as? SurfaceHostView
        self.onTogglePlayPause = onTogglePlayPause
        self.onStateChange = onStateChange

        let safeAspect = max(0.5, min(3.5, aspect))
        let ratio = NSSize(width: safeAspect * 100.0, height: 100.0)

        if !Self.loadedFramework {
            Self.loadedFramework = Bundle(path: "/System/Library/PrivateFrameworks/PIP.framework")?.load() ?? false
        }

        if let pipClass = NSClassFromString("PIPViewController") as? NSViewController.Type {
            let pip = pipClass.init()
            let presentSel = NSSelectorFromString("presentViewControllerAsPictureInPicture:")
            if pip.responds(to: presentSel) {
                let container = NSViewController()
                let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: round(480 / safeAspect)))
                wrapper.wantsLayer = true
                wrapper.layer?.backgroundColor = NSColor.black.cgColor
                movieView.removeFromSuperview()
                movieView.translatesAutoresizingMaskIntoConstraints = false
                wrapper.addSubview(movieView)
                NSLayoutConstraint.activate([
                    movieView.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                    movieView.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                    movieView.topAnchor.constraint(equalTo: wrapper.topAnchor),
                    movieView.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor)
                ])
                container.view = wrapper

                pip.setValue(self, forKey: "delegate")
                pip.setValue(NSValue(size: ratio), forKey: "aspectRatio")
                pip.setValue(!paused, forKey: "playing")
                if let win = hostView?.window {
                    pip.setValue(win, forKey: "replacementWindow")
                    let rectInWin = hostView.map { $0.convert($0.bounds, to: nil) } ?? win.contentLayoutRect
                    pip.setValue(NSValue(rect: rectInWin), forKey: "replacementRect")
                }

                self.pipVC = pip
                self.contentVC = container
                self.active = true
                onStateChange(true)
                _ = pip.perform(presentSel, with: container)
                return
            }
        }

        let width: CGFloat = 460
        let height = max(180, round(width / CGFloat(safeAspect)))
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(x: screenFrame.maxX - width - 24, y: screenFrame.minY + 24)
        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.aspectRatio = ratio
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .black
        panel.delegate = self

        movieView.removeFromSuperview()
        movieView.translatesAutoresizingMaskIntoConstraints = false
        if let content = panel.contentView {
            content.addSubview(movieView)
            NSLayoutConstraint.activate([
                movieView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                movieView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                movieView.topAnchor.constraint(equalTo: content.topAnchor),
                movieView.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
        panel.orderFrontRegardless()

        self.fallbackPanel = panel
        self.active = true
        onStateChange(true)
    }

    func update(paused: Bool, aspect: Double) {
        guard active else { return }
        let safeAspect = max(0.5, min(3.5, aspect))
        let ratio = NSSize(width: safeAspect * 100.0, height: 100.0)
        if let pipVC {
            pipVC.setValue(!paused, forKey: "playing")
            pipVC.setValue(NSValue(size: ratio), forKey: "aspectRatio")
        }
        fallbackPanel?.aspectRatio = ratio
    }

    func exit() {
        guard active else { return }
        if let pipVC, let contentVC {
            let dismissSel = NSSelectorFromString("dismissViewController:")
            if pipVC.responds(to: dismissSel) {
                if let win = hostView?.window {
                    pipVC.setValue(win, forKey: "replacementWindow")
                    let rectInWin = hostView.map { $0.convert($0.bounds, to: nil) } ?? win.contentLayoutRect
                    pipVC.setValue(NSValue(rect: rectInWin), forKey: "replacementRect")
                }
                _ = pipVC.perform(dismissSel, with: contentVC)
            }
        }
        finishExit()
    }

    private func finishExit() {
        guard active else { return }
        active = false
        fallbackPanel?.delegate = nil
        fallbackPanel?.orderOut(nil)
        fallbackPanel = nil
        pipVC = nil
        contentVC = nil
        if let hostView, let movieView {
            hostView.attach(movieView)
        }
        onStateChange?(false)
    }

    @objc func pipShouldClose(_ pip: AnyObject) -> Bool { true }
    @objc func pipWillClose(_ pip: AnyObject) { finishExit() }
    @objc func pipDidClose(_ pip: AnyObject) { finishExit() }
    @objc func pipActionPlay(_ pip: AnyObject) { onTogglePlayPause?() }
    @objc func pipActionPause(_ pip: AnyObject) { onTogglePlayPause?() }
    @objc func pipActionStop(_ pip: AnyObject) { finishExit() }
}

extension PiPController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        finishExit()
    }
}

/// Detects the true cinema output display (including when a MacBook is mirrored to an HDMI projector)
/// and matches its refresh rate to 23.976 / 24p to eliminate 3:2 pulldown judder.
@MainActor
final class DisplaySync {
    private var originalDisplay: CGDirectDisplayID?
    private var originalMode: CGDisplayMode?

    struct OutputProfile {
        let displayID: CGDirectDisplayID
        let screen: NSScreen?
        let displayName: String
        let displayClass: DisplayClass
        let isExternal: Bool
        let isMirroredToExternal: Bool
        let pixelWidth: Int
        let pixelHeight: Int
        let refreshRate: Double
        let supportsP3: Bool
        let edrHeadroom: Double
        let potentialEDRHeadroom: Double
    }

    static func displayID(for screen: NSScreen?) -> CGDirectDisplayID? {
        guard let num = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return CGDirectDisplayID(num.uint32Value)
    }

    /// Resolves the actual viewing target: if the current screen is mirrored to an external HDMI
    /// projector/TV (even through a soundbar), inspects and adapts to that external display.
    static func resolveOutput(for windowScreen: NSScreen?) -> OutputProfile {
        let fallbackScreen = windowScreen ?? NSScreen.main
        let primaryID = displayID(for: fallbackScreen) ?? CGMainDisplayID()
        var targetID = primaryID
        var mirroredExternal = false

        if CGDisplayIsInMirrorSet(primaryID) != 0 {
            var online = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            if CGGetOnlineDisplayList(16, &online, &count) == .success {
                for i in 0..<Int(count) {
                    let cand = online[i]
                    if CGDisplayIsInMirrorSet(cand) != 0 && CGDisplayIsBuiltin(cand) == 0 {
                        targetID = cand
                        mirroredExternal = true
                        break
                    }
                }
            }
        }

        let matchedScreen = NSScreen.screens.first { displayID(for: $0) == targetID } ?? fallbackScreen
        let isExternal = CGDisplayIsBuiltin(targetID) == 0
        let activeMode = CGDisplayCopyDisplayMode(targetID)
        let pixelWidth = activeMode?.pixelWidth ?? Int(CGDisplayPixelsWide(targetID))
        let pixelHeight = activeMode?.pixelHeight ?? Int(CGDisplayPixelsHigh(targetID))
        let refreshRate = activeMode?.refreshRate ?? 60.0
        let supportsP3: Bool = {
            if let cg = matchedScreen?.colorSpace?.cgColorSpace {
                return cg.isWideGamutRGB
            }
            return false
        }()
        let potentialEDR = Double(matchedScreen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0)
        let currentEDR = Double(matchedScreen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
        let dClass = DisplayClass.detect(
            displayID: targetID,
            screen: matchedScreen,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            potentialEDR: potentialEDR
        )

        return OutputProfile(
            displayID: targetID,
            screen: matchedScreen,
            displayName: matchedScreen?.localizedName ?? dClass.rawValue,
            displayClass: dClass,
            isExternal: isExternal,
            isMirroredToExternal: mirroredExternal,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            refreshRate: refreshRate,
            supportsP3: supportsP3,
            edrHeadroom: currentEDR,
            potentialEDRHeadroom: potentialEDR
        )
    }

    /// Switches to an integer multiple of `fps` when supported; returns `true` if the display is
    /// now running at a clean multiple of `fps`, or `false` if locked to a non-multiple (e.g. 60 Hz).
    @discardableResult
    func match(fps: Double, on screen: NSScreen?, fullScreen: Bool) -> Bool {
        let profile = Self.resolveOutput(for: screen)
        let id = profile.displayID
        guard let current = CGDisplayCopyDisplayMode(id) else { return false }
        let currentHz = current.refreshRate
        if currentHz > 0, isGoodMultiple(displayHz: currentHz, videoFPS: fps) { return true }
        guard profile.isExternal || fullScreen else { return false }

        guard let modes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode] else { return false }
        let sameRes = modes.filter {
            $0.width == current.width && $0.height == current.height &&
            $0.pixelWidth == current.pixelWidth && $0.pixelHeight == current.pixelHeight &&
            $0.refreshRate > 0
        }
        guard let best = sameRes
            .filter({ isGoodMultiple(displayHz: $0.refreshRate, videoFPS: fps) })
            .min(by: { abs($0.refreshRate - fps) < abs($1.refreshRate - fps) }) else { return false }

        if originalMode == nil {
            originalDisplay = id
            originalMode = current
        }
        return CGDisplaySetDisplayMode(id, best, nil) == .success
    }

    func restore() {
        if let id = originalDisplay, let mode = originalMode {
            CGDisplaySetDisplayMode(id, mode, nil)
        }
        originalDisplay = nil
        originalMode = nil
    }

    private func isGoodMultiple(displayHz: Double, videoFPS: Double) -> Bool {
        guard videoFPS >= 20, displayHz >= 20 else { return false }
        for mult in [1.0, 2.0, 3.0, 4.0, 5.0] {
            if abs(displayHz - videoFPS * mult) <= 0.15 { return true }
        }
        return false
    }
}

@MainActor
final class ScreenBlackout {
    private var curtains = [NSWindow]()

    func update(enabled: Bool, activeWindow: NSWindow?) {
        clear()
        guard enabled,
              let activeWindow,
              activeWindow.styleMask.contains(.fullScreen),
              let activeScreen = activeWindow.screen,
              NSScreen.screens.count > 1 else { return }

        for screen in NSScreen.screens where screen != activeScreen {
            let curtain = NSWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false,
                screen: screen
            )
            curtain.backgroundColor = .black
            curtain.isOpaque = true
            curtain.hasShadow = false
            curtain.ignoresMouseEvents = true
            curtain.level = .screenSaver
            curtain.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            curtain.alphaValue = 0
            curtain.orderFrontRegardless()
            curtains.append(curtain)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                curtain.animator().alphaValue = 1
            }
        }
    }

    func clear() {
        for win in curtains { win.orderOut(nil) }
        curtains.removeAll()
    }
}

/// Integrates Defuse with macOS hardware media keys, AirPods play/pause, and Control Center Now Playing.
@MainActor
final class NowPlayingController {
    private var tokens = [Any]()

    func attach(title: String,
                onPlay: @escaping () -> Void,
                onPause: @escaping () -> Void,
                onToggle: @escaping () -> Void,
                onSkipForward: @escaping () -> Void,
                onSkipBackward: @escaping () -> Void,
                onSeek: @escaping (Double) -> Void) {
        detach()
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        center.changePlaybackPositionCommand.isEnabled = true

        tokens.append(center.playCommand.addTarget { _ in onPlay(); return .success })
        tokens.append(center.pauseCommand.addTarget { _ in onPause(); return .success })
        tokens.append(center.togglePlayPauseCommand.addTarget { _ in onToggle(); return .success })
        tokens.append(center.skipForwardCommand.addTarget { _ in onSkipForward(); return .success })
        tokens.append(center.skipBackwardCommand.addTarget { _ in onSkipBackward(); return .success })
        tokens.append(center.changePlaybackPositionCommand.addTarget { event in
            guard let pos = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            onSeek(pos.positionTime)
            return .success
        })

        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue
        ]
        MPNowPlayingInfoCenter.default().playbackState = .playing
    }

    func update(time: Double, duration: Double, paused: Bool) {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        info[MPNowPlayingInfoPropertyPlaybackRate] = paused ? 0.0 : 1.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = paused ? .paused : .playing
    }

    func detach() {
        let center = MPRemoteCommandCenter.shared()
        for t in tokens {
            center.playCommand.removeTarget(t)
            center.pauseCommand.removeTarget(t)
            center.togglePlayPauseCommand.removeTarget(t)
            center.skipForwardCommand.removeTarget(t)
            center.skipBackwardCommand.removeTarget(t)
            center.changePlaybackPositionCommand.removeTarget(t)
        }
        tokens.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }
}

struct Track: Identifiable, Equatable {
    let id: String
    let title: String
    let kind: String
    let lang: String
    let rawTitle: String
    let codec: String
    let isImage: Bool
    let isForced: Bool
}

struct ChapterMark: Identifiable, Equatable {
    let id: Int
    let title: String
    let time: Double
}

struct SkipSegment: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case recap = "Skip Recap"
        case intro = "Skip Intro"
        case credits = "Skip Credits"
    }
    let id: String
    let kind: Kind
    let start: Double
    let end: Double
}

struct OnlineSubtitle: Identifiable, Equatable, Sendable {
    let id: String
    let lang: String
    let displayLang: String
    let url: URL
}

/// Formats ISO language codes & codec tags into clean, human-readable cinema labels.
private enum TrackFormatter {
    static func languageName(for raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "und", trimmed.lowercased() != "unk" else { return nil }
        let normalized = trimmed.replacingOccurrences(of: "_", with: "-")
        if let localized = Locale.current.localizedString(forIdentifier: normalized), !localized.isEmpty {
            return localized.prefix(1).uppercased() + localized.dropFirst()
        }
        let primary = normalized.split(separator: "-").first.map(String.init) ?? normalized
        if let localized = Locale.current.localizedString(forLanguageCode: primary), !localized.isEmpty {
            return localized.prefix(1).uppercased() + localized.dropFirst()
        }
        return nil
    }

    static func audioFormat(codec: String, channels: Int, title: String) -> String? {
        let c = codec.lowercased()
        let t = title.lowercased()
        let atmos = t.contains("atmos")
        let dtsX = t.contains("dts:x") || t.contains("dts-x") || t.contains("dtsx")

        let base: String
        switch c {
        case "truehd": base = atmos ? "TrueHD Atmos" : "TrueHD"
        case "eac3": base = atmos ? "Dolby Digital+ Atmos" : "Dolby Digital+"
        case "ac3": base = "Dolby Digital"
        case "dts":
            if dtsX { base = "DTS:X" }
            else if t.contains("hd") || t.contains("ma") { base = "DTS-HD MA" }
            else { base = "DTS" }
        case "flac": base = "FLAC"
        case "alac": base = "ALAC"
        case "aac": base = "AAC"
        case "opus": base = "Opus"
        case "mp3": base = "MP3"
        default:
            if c.hasPrefix("pcm_") { base = "PCM" }
            else if c.isEmpty { base = "" }
            else { base = c.uppercased() }
        }

        let ch: String
        switch channels {
        case 8: ch = "7.1"
        case 6: ch = "5.1"
        case 2: ch = "2.0"
        case 1: ch = "Mono"
        default: ch = channels > 0 ? "\(channels)ch" : ""
        }

        let combined = [base, ch].filter { !$0.isEmpty }.joined(separator: " ")
        return combined.isEmpty ? nil : combined
    }

    static func audioLabel(lang: String, title: String, codec: String, channels: Int, fallbackID: String) -> String {
        let language = languageName(for: lang)
        let format = audioFormat(codec: codec, channels: channels, title: title)
        let lowerTitle = title.lowercased()
        var qualifiers = [String]()
        if lowerTitle.contains("commentary") { qualifiers.append("Commentary") }
        if lowerTitle.contains("descriptive") || lowerTitle.contains("audio description") { qualifiers.append("AD") }

        var parts = [String]()
        if let language {
            parts.append(language)
        } else if !title.isEmpty {
            parts.append(title)
        } else {
            parts.append("Track \(fallbackID)")
        }
        if let format { parts.append(format) }
        parts.append(contentsOf: qualifiers)
        return parts.joined(separator: " · ")
    }

    static func subtitleLabel(lang: String, title: String, forced: Bool, fallbackID: String) -> String {
        let language = languageName(for: lang)
        let lowerTitle = title.lowercased()
        var qualifiers = [String]()
        if forced || lowerTitle.contains("forced") { qualifiers.append("Forced") }
        if lowerTitle.contains("sdh") || lowerTitle.contains("hearing") { qualifiers.append("SDH") }
        if lowerTitle.contains("commentary") { qualifiers.append("Commentary") }
        if lowerTitle.contains("signs") || lowerTitle.contains("songs") { qualifiers.append("Signs & Songs") }

        var parts = [String]()
        if let language {
            parts.append(language)
        } else if !title.isEmpty {
            parts.append(title)
        } else {
            parts.append("Track \(fallbackID)")
        }
        parts.append(contentsOf: qualifiers)
        return parts.joined(separator: " · ")
    }
}

/// Fast, non-blocking keyframe thumbnail strip + tiny disk cache (~400 KB/movie) for instant hover previews.
/// All `ffmpeg` calls run detached outside actor isolation so hover lookups never wait for background prewarming.
actor ThumbnailPreviewer {
    static let shared = ThumbnailPreviewer()
    private var memory = [String: Data]()
    private var order = [String]()
    private var prewarmedKeys = Set<String>()
    private var stepSeconds = [String: Double]()
    private let limit = 240

    private func cacheKey(filmKey: String, cropInset: Int) -> String {
        "\(filmKey)-\(cropInset)"
    }

    private func store(_ data: Data, key: String) {
        if memory[key] == nil {
            order.append(key)
        }
        memory[key] = data
        if order.count > limit, let oldest = order.first {
            order.removeFirst()
            memory.removeValue(forKey: oldest)
        }
    }

    private func computeStep(for duration: Double) -> Double {
        max(5.0, (duration / 96.0).rounded())
    }

    private func loadDiskThumbnails(into cKey: String, dir: URL, step: Double) -> Int {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return 0
        }
        var loaded = 0
        for file in files where file.pathExtension == "jpg" {
            if let idx = Int(file.deletingPathExtension().lastPathComponent),
               let data = try? Data(contentsOf: file), !data.isEmpty {
                let sec = Int(Double(max(0, idx - 1)) * step)
                store(data, key: "\(cKey)-\(sec)")
                loaded += 1
            }
        }
        return loaded
    }

    /// Background library pre-caching triggered from the Home screen so hover previews are instant on frame 1.
    func prewarmFromLibrary(film: Film) async {
        guard film.url.isFileURL else { return }
        let dur = defaults.double(forKey: "duration." + film.key)
        guard dur > 15 else { return }
        let keepBars = defaults.bool(forKey: "keepBlackBars")
        let cachedCrop = keepBars ? nil : await Letterbox.shared.cached(for: film)
        await prewarm(
            for: film,
            duration: dur,
            cropInset: cachedCrop?.inset ?? 0,
            cropHeight: cachedCrop?.height ?? 0
        )
    }

    func prewarm(for film: Film, duration: Double, cropInset: Int, cropHeight: Int) async {
        guard film.url.isFileURL, duration > 15 else { return }
        let cKey = cacheKey(filmKey: film.key, cropInset: cropInset)
        let step = computeStep(for: duration)
        stepSeconds[cKey] = step

        guard !prewarmedKeys.contains(cKey) else { return }
        prewarmedKeys.insert(cKey)

        let dir = cache.appendingPathComponent("thumbs-\(cKey)", isDirectory: true)
        if loadDiskThumbnails(into: cKey, dir: dir, step: step) >= 16 {
            return
        }

        let filmPath = film.id
        let success = await Task.detached(priority: .background) { () -> Bool in
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var vfParts = [String]()
            if cropInset > 0 && cropHeight > cropInset * 2 {
                vfParts.append("crop=iw:\(cropHeight - 2 * cropInset):0:\(cropInset)")
            }
            vfParts.append("fps=1/\(Int(step))")
            vfParts.append("scale=240:-2:flags=fast_bilinear")

            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
            task.qualityOfService = .background
            task.arguments = [
                "-nostdin", "-v", "error", "-an", "-sn", "-dn",
                "-skip_frame", "nokey",
                "-i", filmPath,
                "-vf", vfParts.joined(separator: ","),
                "-q:v", "11", "-y",
                dir.appendingPathComponent("%04d.jpg").path
            ]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return false }
            task.waitUntilExit()
            return task.terminationStatus == 0
        }.value

        if success && !Task.isCancelled {
            _ = loadDiskThumbnails(into: cKey, dir: dir, step: step)
        } else {
            prewarmedKeys.remove(cKey)
        }
    }

    func thumbnail(for film: Film, at seconds: Double, cropInset: Int, cropHeight: Int) async -> Data? {
        guard film.url.isFileURL else { return nil }
        let cKey = cacheKey(filmKey: film.key, cropInset: cropInset)

        // 1. Instant lookup from prewarmed memory cache (or already-written disk strip).
        if let step = stepSeconds[cKey], step > 0 {
            let snapped = max(0, Int((seconds / step).rounded()) * Int(step))
            if let hit = memory["\(cKey)-\(snapped)"] { return hit }
            let prev = max(0, snapped - Int(step))
            if let hit = memory["\(cKey)-\(prev)"] { return hit }
            let next = snapped + Int(step)
            if let hit = memory["\(cKey)-\(next)"] { return hit }

            let idx = max(1, Int((seconds / step).rounded()) + 1)
            let diskFile = cache
                .appendingPathComponent("thumbs-\(cKey)", isDirectory: true)
                .appendingPathComponent(String(format: "%04d.jpg", idx))
            if let diskData = try? Data(contentsOf: diskFile), !diskData.isEmpty {
                store(diskData, key: "\(cKey)-\(snapped)")
                return diskData
            }
        }

        // 2. Instant lookup from exact on-demand memory cache.
        let bucket = max(0, Int((seconds / 5.0).rounded()) * 5)
        let key = "\(cKey)-exact-\(bucket)"
        if let hit = memory[key] { return hit }
        guard !Task.isCancelled else { return nil }

        // 3. Fast single-keyframe extraction run detached so concurrent hovers never block each other.
        let filmPath = film.id
        let data = await Task.detached(priority: .userInitiated) { () -> Data? in
            var vfParts = [String]()
            if cropInset > 0 && cropHeight > cropInset * 2 {
                vfParts.append("crop=iw:\(cropHeight - 2 * cropInset):0:\(cropInset)")
            }
            vfParts.append("scale=240:-2:flags=fast_bilinear")

            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
            task.qualityOfService = .userInitiated
            task.arguments = [
                "-nostdin", "-v", "error", "-an", "-sn", "-dn",
                "-ss", String(bucket), "-i", filmPath,
                "-frames:v", "1", "-vf", vfParts.joined(separator: ","),
                "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", "10", "-"
            ]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let out = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0, !out.isEmpty else { return nil }
            return out
        }.value

        guard !Task.isCancelled, let data else { return nil }
        store(data, key: key)
        return data
    }
}

/// Identifies the song currently playing in the movie using Apple's native ShazamKit framework.
struct IdentifiedSong: Equatable, Sendable {
    let title: String
    let artist: String
    let artworkURL: URL?
    let webURL: URL?
}

private final class ShazamDelegateBridge: NSObject, SHSessionDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<Result<IdentifiedSong?, Error>, Never>?
    private var activeSession: SHSession?
    private let lock = NSLock()

    init(continuation: CheckedContinuation<Result<IdentifiedSong?, Error>, Never>, session: SHSession) {
        self.continuation = continuation
        self.activeSession = session
    }

    private func finish(_ result: Result<IdentifiedSong?, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        activeSession = nil
        lock.unlock()
        cont?.resume(returning: result)
    }

    func timeout() {
        finish(.success(nil))
    }

    func session(_ session: SHSession, didFind match: SHMatch) {
        if let item = match.mediaItems.first {
            let song = IdentifiedSong(
                title: item.title ?? "Unknown Track",
                artist: item.artist ?? "",
                artworkURL: item.artworkURL,
                webURL: item.appleMusicURL ?? item.webURL
            )
            finish(.success(song))
        } else {
            finish(.success(nil))
        }
    }

    func session(_ session: SHSession, didNotFindMatchFor signature: SHSignature, error: Error?) {
        if let error {
            finish(.failure(error))
        } else {
            finish(.success(nil))
        }
    }
}

actor SongIdentifier {
    static let shared = SongIdentifier()

    func identify(mediaPath: String, audioFFIndex: Int?, at seconds: Double) async -> (song: IdentifiedSong?, message: String) {
        let sampleRate = 44100.0
        let start = max(0.0, seconds - 4.0)
        let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .userInitiated
        task.arguments = [
            "-nostdin", "-v", "error",
            "-ss", String(format: "%.2f", start), "-t", "10",
            "-i", mediaPath, "-map", map, "-vn", "-sn", "-dn",
            "-ac", "1", "-ar", String(Int(sampleRate)), "-f", "f32le", "-"
        ]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return (nil, "Could not sample audio track.") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, data.count >= 44100 * 4 * 3 else {
            return (nil, "Not enough audio to identify song.")
        }

        let frameCount = data.count / MemoryLayout<Float>.size
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channel = buffer.floatChannelData?[0] else {
            return (nil, "Audio buffer initialization failed.")
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { raw in
            if let base = raw.bindMemory(to: Float.self).baseAddress {
                channel.update(from: base, count: frameCount)
            }
        }

        let generator = SHSignatureGenerator()
        do {
            try generator.append(buffer, at: nil)
        } catch {
            return (nil, "Could not fingerprint audio.")
        }
        let signature = generator.signature()

        let session = SHSession()
        let result: Result<IdentifiedSong?, Error> = await withCheckedContinuation { cont in
            let bridge = ShazamDelegateBridge(continuation: cont, session: session)
            session.delegate = bridge
            session.match(signature)
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                bridge.timeout()
            }
        }

        switch result {
        case .success(let song):
            if let song { return (song, "") }
            return (nil, "No song recognized in this scene.")
        case .failure(let error):
            let desc = error.localizedDescription
            if desc.lowercased().contains("entitlement") || desc.lowercased().contains("token") || desc.lowercased().contains("developer") {
                return (nil, "ShazamKit needs an Apple Developer Team ID in Xcode to match songs.")
            }
            return (nil, "Shazam couldn't match this scene.")
        }
    }
}

/// Fetches free, zero-key Intro/Recap/Credits timestamps from TheIntroDB & IntroDB,
/// merged with instant offline MKV chapter heuristics.
enum SegmentLookup {
    private struct TheIntroDBResponse: Decodable {
        struct Seg: Decodable { let start_ms: Double?; let end_ms: Double? }
        let intro: [Seg]?
        let recap: [Seg]?
        let credits: [Seg]?
    }
    private struct IntroDBResponse: Decodable {
        let start_sec: Double?
        let end_sec: Double?
    }

    static func fetch(imdbID: String?, tmdbID: Int?, season: Int?, episode: Int?,
                      chapters: [ChapterMark], duration: Double) async -> [SkipSegment] {
        var found = [SkipSegment]()

        if let tmdbID {
            var comps = URLComponents(string: "https://api.theintrodb.org/v1/media")!
            var items = [URLQueryItem(name: "tmdb_id", value: String(tmdbID))]
            if let season, let episode {
                items.append(URLQueryItem(name: "season", value: String(season)))
                items.append(URLQueryItem(name: "episode", value: String(episode)))
            }
            comps.queryItems = items
            if let url = comps.url,
               let (data, resp) = try? await URLSession.shared.data(from: url),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let decoded = try? JSONDecoder().decode(TheIntroDBResponse.self, from: data) {
                for (i, s) in (decoded.recap ?? []).enumerated() {
                    if let a = s.start_ms, let b = s.end_ms, b > a + 3000 {
                        found.append(SkipSegment(id: "tidb-recap-\(i)", kind: .recap, start: a / 1000, end: b / 1000))
                    }
                }
                for (i, s) in (decoded.intro ?? []).enumerated() {
                    if let a = s.start_ms, let b = s.end_ms, b > a + 3000 {
                        found.append(SkipSegment(id: "tidb-intro-\(i)", kind: .intro, start: a / 1000, end: b / 1000))
                    }
                }
                for (i, s) in (decoded.credits ?? []).enumerated() {
                    if let a = s.start_ms, a > 60_000 {
                        let b = (s.end_ms ?? (duration * 1000)) / 1000
                        found.append(SkipSegment(id: "tidb-credits-\(i)", kind: .credits, start: a / 1000, end: max(a / 1000 + 5, b)))
                    }
                }
            }
        }

        if !found.contains(where: { $0.kind == .intro }),
           let imdbID, let season, let episode,
           let url = URL(string: "https://api.introdb.app/intro?imdb_id=\(imdbID)&season=\(season)&episode=\(episode)"),
           let (data, resp) = try? await URLSession.shared.data(from: url),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let decoded = try? JSONDecoder().decode(IntroDBResponse.self, from: data),
           let a = decoded.start_sec, let b = decoded.end_sec, b > a + 3 {
            found.append(SkipSegment(id: "idb-intro", kind: .intro, start: a, end: b))
        }

        for (idx, ch) in chapters.enumerated() {
            let lower = ch.title.lowercased()
            let nextTime = idx + 1 < chapters.count ? chapters[idx + 1].time : duration
            guard nextTime > ch.time + 5 else { continue }
            if !found.contains(where: { $0.kind == .recap }),
               lower.contains("recap") || lower.contains("previously") {
                found.append(SkipSegment(id: "ch-recap-\(idx)", kind: .recap, start: ch.time, end: nextTime))
            } else if !found.contains(where: { $0.kind == .intro }),
                      (lower.contains("intro") || lower.contains("opening") || lower == "op" || lower.contains("title sequence")),
                      nextTime - ch.time <= 210 {
                found.append(SkipSegment(id: "ch-intro-\(idx)", kind: .intro, start: ch.time, end: nextTime))
            } else if !found.contains(where: { $0.kind == .credits }),
                      (lower.contains("credit") || lower.contains("ending") || lower.contains("outro")),
                      ch.time > duration * 0.65 {
                found.append(SkipSegment(id: "ch-credits-\(idx)", kind: .credits, start: ch.time, end: nextTime))
            }
        }
        return found
    }
}

/// Free, zero-API-key OpenSubtitles v3 search and download (ordered by popularity within preferred languages).
enum OnlineSubtitleClient {
    private struct Response: Decodable {
        struct Item: Decodable { let id: String; let url: String; let lang: String }
        let subtitles: [Item]?
    }

    static func search(imdbID: String, season: Int?, episode: Int?, preferredLangs: [String]) async -> [OnlineSubtitle] {
        let type = (season != nil && episode != nil) ? "series" : "movie"
        let idPath = (season != nil && episode != nil) ? "\(imdbID):\(season!):\(episode!)" : imdbID
        guard let url = URL(string: "https://opensubtitles-v3.strem.io/subtitles/\(type)/\(idPath).json"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(Response.self, from: data) else { return [] }

        let items = (decoded.subtitles ?? []).compactMap { item -> OnlineSubtitle? in
            guard let subURL = URL(string: item.url) else { return nil }
            let name = TrackFormatter.languageName(for: item.lang) ?? item.lang.uppercased()
            return OnlineSubtitle(id: item.id, lang: item.lang.lowercased(), displayLang: name, url: subURL)
        }

        let prefs = Set(preferredLangs.map { $0.lowercased() })
        let preferred = items.filter { prefs.contains($0.lang) || prefs.contains(String($0.lang.prefix(2))) }
        let others = items.filter { !(prefs.contains($0.lang) || prefs.contains(String($0.lang.prefix(2)))) }
        return preferred + others
    }

    static func download(_ sub: OnlineSubtitle, filmKey: String) async -> URL? {
        guard let (data, resp) = try? await URLSession.shared.data(from: sub.url),
              (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return nil }
        let safeID = sub.id.filter { $0.isLetter || $0.isNumber }
        let dest = cache.appendingPathComponent("osub-\(filmKey)-\(safeID).srt")
        do {
            try data.write(to: dest, options: .atomic)
            return dest
        } catch { return nil }
    }
}

/// Aligns text subtitle cues to spoken dialogue in the audio track using
/// multi-window speech-band energy envelope cross-correlation (up to ±60 s offset).
actor SubtitleSync {
    static let shared = SubtitleSync()
    private let binHz = 10.0

    func estimateDelay(mediaPath: String, audioFFIndex: Int?, subtitlePath: String?,
                       subtitleFFIndex: Int?, duration: Double) async -> Double? {
        guard duration > 45 else { return nil }
        let cues: [(Double, Double)]
        if let subtitlePath {
            cues = parseCues(from: URL(fileURLWithPath: subtitlePath))
        } else if let subtitleFFIndex {
            guard let extracted = extractSubtitle(mediaPath: mediaPath, streamIndex: subtitleFFIndex) else { return nil }
            defer { try? FileManager.default.removeItem(at: extracted) }
            cues = parseCues(from: extracted)
        } else {
            return nil
        }
        guard cues.count >= 15 else { return nil }

        let windowLen = min(600.0, max(120.0, duration - 40.0))
        let candidateFractions = [0.15, 0.35, 0.55]
        let windowStart: Double = candidateFractions
            .map { min(max(20.0, duration * $0), max(20.0, duration - windowLen - 15.0)) }
            .max(by: { a, b in
                let countA = cues.filter { $0.0 >= a && $0.0 <= a + windowLen }.count
                let countB = cues.filter { $0.0 >= b && $0.0 <= b + windowLen }.count
                return countA < countB
            }) ?? max(20.0, duration * 0.15)
        guard windowLen >= 120, !Task.isCancelled else { return nil }

        guard let audioEnv = extractSpeechEnvelope(mediaPath: mediaPath, audioFFIndex: audioFFIndex,
                                                   start: windowStart, length: windowLen) else { return nil }
        guard !Task.isCancelled else { return nil }

        let subEnv = buildSubtitleEnvelope(cues: cues, start: windowStart, count: audioEnv.count)
        let activeBins = subEnv.reduce(0) { $0 + ($1 > 0.5 ? 1 : 0) }
        guard activeBins >= 35 else { return nil }

        return bestLag(audio: audioEnv, subs: subEnv, maxLagBins: Int(60.0 * binHz))
    }

    private func extractSubtitle(mediaPath: String, streamIndex: Int) -> URL? {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("defuse-sync-\(UUID().uuidString).srt")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .utility
        task.arguments = ["-nostdin", "-v", "error", "-y", "-i", mediaPath,
                          "-map", "0:\(streamIndex)", "-c:s", "srt", temp.path]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run(); task.waitUntilExit() } catch { return nil }
        guard task.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: temp)
            return nil
        }
        return temp
    }

    private func parseCues(from url: URL) -> [(Double, Double)] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        var cues = [(Double, Double)]()
        let ext = url.pathExtension.lowercased()
        if ext == "ass" || ext == "ssa" {
            for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("Dialogue:") {
                let parts = line.dropFirst(9).split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
                if parts.count >= 3,
                   let s = parseTimestamp(String(parts[1])),
                   let e = parseTimestamp(String(parts[2])), e > s {
                    cues.append((s, min(e, s + 12)))
                }
            }
        } else {
            for line in text.split(whereSeparator: \.isNewline) where line.contains("-->") {
                let parts = line.components(separatedBy: "-->")
                if parts.count == 2,
                   let s = parseTimestamp(parts[0]),
                   let e = parseTimestamp(parts[1].split(separator: " ").first.map(String.init) ?? parts[1]),
                   e > s {
                    cues.append((s, min(e, s + 12)))
                }
            }
        }
        return cues
    }

    private func parseTimestamp(_ raw: String) -> Double? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":")
        guard parts.count == 3 || parts.count == 2 else { return nil }
        if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) {
            return h * 3600 + m * 60 + s
        }
        if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
            return m * 60 + s
        }
        return nil
    }

    private func extractSpeechEnvelope(mediaPath: String, audioFFIndex: Int?, start: Double, length: Double) -> [Float]? {
        let sampleRate = 4000
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.qualityOfService = .utility
        let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"
        task.arguments = ["-nostdin", "-v", "error", "-ss", String(format: "%.2f", start),
                          "-t", String(format: "%.2f", length), "-i", mediaPath,
                          "-map", map, "-vn", "-sn", "-dn",
                          "-af", "highpass=f=250,lowpass=f=3500,acompressor=threshold=-28dB:ratio=4:attack=10:release=150",
                          "-ac", "1", "-ar", String(sampleRate), "-f", "f32le", "-"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, data.count >= sampleRate * 30 else { return nil }

        let samplesPerBin = Int(Double(sampleRate) / binHz)
        let sampleCount = data.count / MemoryLayout<Float>.size
        let binCount = sampleCount / samplesPerBin
        guard binCount >= 400 else { return nil }

        var env = [Float](repeating: 0, count: binCount)
        data.withUnsafeBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            var absBuf = [Float](repeating: 0, count: samplesPerBin)
            for b in 0..<binCount {
                let offset = b * samplesPerBin
                vDSP_vabs(floats.baseAddress! + offset, 1, &absBuf, 1, vDSP_Length(samplesPerBin))
                var mean: Float = 0
                vDSP_meanv(absBuf, 1, &mean, vDSP_Length(samplesPerBin))
                env[b] = log1pf(mean * 60.0)
            }
        }
        let sorted = env.sorted()
        let floorVal = sorted[Int(Double(sorted.count) * 0.35)]
        let ceilVal = max(floorVal + 0.05, sorted[Int(Double(sorted.count) * 0.90)])
        return env.map { min(1.0, max(0.0, ($0 - floorVal) / (ceilVal - floorVal))) }
    }

    private func buildSubtitleEnvelope(cues: [(Double, Double)], start: Double, count: Int) -> [Float] {
        var env = [Float](repeating: 0, count: count)
        for (s, e) in cues {
            let b0 = max(0, Int(((s - start) * binHz).rounded(.down)))
            let b1 = min(count - 1, Int(((e - start) * binHz).rounded(.up)))
            if b0 <= b1 {
                for b in b0...b1 { env[b] = 1.0 }
            }
        }
        return env
    }

    private func bestLag(audio: [Float], subs: [Float], maxLagBins: Int) -> Double? {
        let n = min(audio.count, subs.count)
        let lagLimit = min(maxLagBins, n / 4)
        guard lagLimit > 10 else { return nil }

        func normalize(_ x: [Float]) -> [Float] {
            var mean: Float = 0
            vDSP_meanv(x, 1, &mean, vDSP_Length(n))
            var centered = [Float](repeating: 0, count: n)
            var neg = -mean
            vDSP_vsadd(x, 1, &neg, &centered, 1, vDSP_Length(n))
            var sqSum: Float = 0
            vDSP_svesq(centered, 1, &sqSum, vDSP_Length(n))
            let denom = sqrt(sqSum)
            guard denom > 1e-6 else { return centered }
            var inv = 1.0 / denom
            var out = [Float](repeating: 0, count: n)
            vDSP_vsmul(centered, 1, &inv, &out, 1, vDSP_Length(n))
            return out
        }

        let a = normalize(audio)
        let s = normalize(subs)

        var scores = [Double]()
        scores.reserveCapacity(lagLimit * 2 + 1)
        var bestScore = -Double.infinity
        var bestLagBin = 0

        a.withUnsafeBufferPointer { aPtr in
            s.withUnsafeBufferPointer { sPtr in
                for lag in -lagLimit...lagLimit {
                    let count = n - abs(lag)
                    let aStart = lag >= 0 ? lag : 0
                    let sStart = lag >= 0 ? 0 : -lag
                    var dot: Float = 0
                    vDSP_dotpr(aPtr.baseAddress! + aStart, 1, sPtr.baseAddress! + sStart, 1, &dot, vDSP_Length(count))
                    let score = Double(dot) * (Double(n) / Double(count))
                    scores.append(score)
                    if score > bestScore {
                        bestScore = score
                        bestLagBin = lag
                    }
                }
            }
        }

        let mean = scores.reduce(0, +) / Double(scores.count)
        let variance = scores.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(scores.count)
        let zScore = variance > 1e-9 ? (bestScore - mean) / sqrt(variance) : 0
        guard bestScore >= 0.055, zScore >= 2.7 else { return nil }
        return Double(bestLagBin) / binHz
    }
}

/// Verified active on-screen speaker in normalized video coordinates (0..1, top-left origin).
struct ActiveSpeaker: Equatable, Sendable {
    let speakerID: Int
    let speakerBox: CGRect
    let mouthPoint: CGPoint
    let confidence: Double
}

/// Frame-level face & active-speaker snapshot emitted by `SpeakerSubtitleTracker`.
/// `activeSpeaker` is strictly `nil` when dialogue comes from an off-screen character or
/// silent listeners are on screen, keeping subtitles cleanly at the user's configured fallback position.
struct SpeakerLayout: Equatable, Sendable {
    let activeSpeaker: ActiveSpeaker?
    let allFaceBoxes: [CGRect]
    let isSceneCut: Bool
}

/// Research-backed Audio-Visual Active Speaker Detector (LR-ASD IJCV 2025 CoreML Neural Engine +
/// Dual-Modality Vision & Center-Channel AV-Synchrony fallback):
/// 1. When `LRASD.mlpackage` / `LRASD.mlmodelc` is installed, runs true neural Active Speaker Detection
///    on Apple's Neural Engine using 25-frame 112×112 grayscale face crops + 100-frame 13-dim MFCCs.
/// 2. Always maintains rotation-invariant inner/outer lip aperture + mouth-vs-forehead pixel flux +
///    20 Hz Center-channel Audio VAD & Pearson AV-Synchrony so it works out of the box with zero setup.
actor SpeakerSubtitleTracker {
    private struct Sample {
        let time: Double
        let innerMAR: Double
        let outerMAR: Double
        let mouthFlux: Double
        let relFlux: Double
    }

    private struct FaceTrack {
        let id: Int
        var box: CGRect              // normalized top-left origin (0..1)
        var mouthPoint: CGPoint      // normalized top-left origin (0..1)
        var samples: [Sample]
        var faceCrops112: [[Float]]  // rolling 25-frame 112x112 grayscale crops for CoreML LR-ASD
        var prevMouthGrid: [Float]?
        var prevRigidGrid: [Float]?
        var coreMLProb: Double?
        var speechConfidence: Double
        var lastHighConfTime: Double
        var lastSeenTime: Double
    }

    private var tracks = [FaceTrack]()
    private var nextID = 1
    private var activeSpeakerID: Int?
    private var lastUpdateTime = 0.0
    private var lastCoreMLRunTime = 0.0
    private var prevFrameLumaHist: [Float]?

    func reset() {
        tracks.removeAll()
        activeSpeakerID = nil
        lastUpdateTime = 0
        lastCoreMLRunTime = 0
        prevFrameLumaHist = nil
    }

    private func sampleLumaGrid(from image: CGImage,
                                normRect: CGRect,
                                cols: Int = 8,
                                rows: Int = 6,
                                scale255: Bool = false) -> [Float]? {
        guard image.bitsPerPixel == 32,
              let provider = image.dataProvider,
              let cfData = provider.data,
              let base = CFDataGetBytePtr(cfData) else { return nil }
        let imgW = image.width
        let imgH = image.height
        let bpr = image.bytesPerRow
        let dataLen = CFDataGetLength(cfData)
        guard imgW >= 32, imgH >= 32, bpr >= imgW * 4 else { return nil }

        let x0 = max(0.0, min(1.0, Double(normRect.minX)))
        let y0 = max(0.0, min(1.0, Double(normRect.minY)))
        let rw = max(0.005, min(1.0 - x0, Double(normRect.width)))
        let rh = max(0.005, min(1.0 - y0, Double(normRect.height)))
        let inv: Float = scale255 ? 1.0 : (1.0 / 255.0)

        var grid = [Float]()
        grid.reserveCapacity(cols * rows)
        for r in 0..<rows {
            let fy = y0 + (Double(r) + 0.5) / Double(rows) * rh
            let py = min(imgH - 1, max(0, Int((fy * Double(imgH)).rounded(.down))))
            let rowOff = py * bpr
            for c in 0..<cols {
                let fx = x0 + (Double(c) + 0.5) / Double(cols) * rw
                let px = min(imgW - 1, max(0, Int((fx * Double(imgW)).rounded(.down))))
                let idx = rowOff + px * 4
                guard idx + 2 < dataLen else { grid.append(0); continue }
                let b = Float(base[idx])
                let g = Float(base[idx + 1])
                let rr = Float(base[idx + 2])
                grid.append((0.299 * rr + 0.587 * g + 0.114 * b) * inv)
            }
        }
        return grid
    }

    /// Extracts a square `112×112` grayscale face crop (0..255 float32) matching LR-ASD's training protocol.
    private func extractFaceCrop112(from image: CGImage, faceBox: CGRect) -> [Float]? {
        let side = max(faceBox.width, faceBox.height) * 1.18
        let cx = faceBox.midX
        let cy = faceBox.midY + faceBox.height * 0.04
        let cropRect = CGRect(x: cx - side * 0.5, y: cy - side * 0.5, width: side, height: side)
        return sampleLumaGrid(from: image, normRect: cropRect, cols: 112, rows: 112, scale255: true)
    }

    private func meanAbsDiff(_ a: [Float]?, _ b: [Float]?) -> Double {
        guard let a, let b, a.count == b.count, !a.isEmpty else { return 0 }
        var sum = 0.0
        for i in 0..<a.count { sum += abs(Double(a[i] - b[i])) }
        return sum / Double(a.count)
    }

    private func detectGlobalSceneCut(image: CGImage) -> Bool {
        guard let grid = sampleLumaGrid(from: image, normRect: CGRect(x: 0.05, y: 0.05, width: 0.90, height: 0.90), cols: 12, rows: 8) else {
            return false
        }
        defer { prevFrameLumaHist = grid }
        guard let prev = prevFrameLumaHist else { return false }
        return meanAbsDiff(grid, prev) >= 0.18
    }

    private func computeMouthMetrics(for obs: VNFaceObservation) -> (innerMAR: Double, outerMAR: Double, mouthNorm: CGPoint, reliable: Bool) {
        let bbox = obs.boundingBox
        var mouthLocal = CGPoint(x: 0.5, y: 0.25)
        var innerMAR = 0.0
        var outerMAR = 0.0
        var reliable = false

        let absYaw = abs(obs.yaw?.doubleValue ?? 0.0)

        if let landmarks = obs.landmarks,
           let outerPts = landmarks.outerLips?.normalizedPoints,
           outerPts.count >= 6 {
            let leftCorner = outerPts.min(by: { $0.x < $1.x }) ?? outerPts[0]
            let rightCorner = outerPts.max(by: { $0.x < $1.x }) ?? outerPts[0]
            let dx = Double(rightCorner.x - leftCorner.x)
            let dy = Double(rightCorner.y - leftCorner.y)
            let mouthWidth = hypot(dx, dy)

            if mouthWidth >= 0.08 {
                let ux = dx / mouthWidth
                let uy = dy / mouthWidth
                let vx = -uy
                let vy = ux

                let oProjs = outerPts.map { Double($0.x) * vx + Double($0.y) * vy }
                if let oMin = oProjs.min(), let oMax = oProjs.max() {
                    outerMAR = max(0.0, (oMax - oMin) / mouthWidth)
                }

                if let innerPts = landmarks.innerLips?.normalizedPoints, innerPts.count >= 4 {
                    let iProjs = innerPts.map { Double($0.x) * vx + Double($0.y) * vy }
                    if let iMin = iProjs.min(), let iMax = iProjs.max() {
                        innerMAR = max(0.0, (iMax - iMin) / mouthWidth)
                        reliable = absYaw <= 0.78
                    }
                }

                let cx = outerPts.reduce(0.0) { $0 + Double($1.x) } / Double(outerPts.count)
                let cy = outerPts.reduce(0.0) { $0 + Double($1.y) } / Double(outerPts.count)
                mouthLocal = CGPoint(x: cx, y: cy)
            }
        }

        let imgX = bbox.origin.x + mouthLocal.x * bbox.size.width
        let imgYBottomLeft = bbox.origin.y + mouthLocal.y * bbox.size.height
        return (innerMAR, outerMAR, CGPoint(x: imgX, y: 1.0 - imgYBottomLeft), reliable)
    }

    private func topLeftBox(from visionBox: CGRect) -> CGRect {
        CGRect(
            x: max(0, min(1, visionBox.origin.x)),
            y: max(0, min(1, 1.0 - visionBox.origin.y - visionBox.size.height)),
            width: max(0, min(1, visionBox.size.width)),
            height: max(0, min(1, visionBox.size.height))
        )
    }

    private func countSyllabicReversals(_ series: [Double], deadband: Double = 0.011) -> Int {
        guard series.count >= 3 else { return 0 }
        var lastDir = 0
        var reversals = 0
        for i in 1..<series.count {
            let d = series[i] - series[i - 1]
            let dir = d > deadband ? 1 : (d < -deadband ? -1 : 0)
            if dir != 0 {
                if lastDir != 0 && dir != lastDir {
                    reversals += 1
                }
                lastDir = dir
            }
        }
        return reversals
    }

    private func audioVisualSynchrony(samples: [Sample], audio: AudioEnvelopeWindow) -> (r: Double, speechPeak: Double) {
        guard samples.count >= 6 else { return (0, 0) }
        var visual = [Double]()
        visual.reserveCapacity(samples.count)
        for i in 0..<samples.count {
            let s = samples[i]
            let lipDelta = i > 0 ? abs(s.innerMAR - samples[i - 1].innerMAR) : 0.0
            let v = s.innerMAR * 0.55 + lipDelta * 1.4 + min(0.25, s.mouthFlux * 2.4)
            visual.append(v)
        }
        let vMean = visual.reduce(0, +) / Double(visual.count)
        let vVar = visual.reduce(0) { $0 + ($1 - vMean) * ($1 - vMean) }
        guard vVar > 1e-6 else { return (0, 0) }

        var bestR = -1.0
        var bestPeak = 0.0
        for lag in [-0.10, -0.05, 0.0, 0.05, 0.10] {
            var aVals = [Double]()
            aVals.reserveCapacity(samples.count)
            for s in samples {
                guard let a = audio.sample(at: s.time + lag) else { break }
                aVals.append(a)
            }
            guard aVals.count == samples.count else { continue }
            if lag == 0.0 {
                bestPeak = aVals.suffix(8).max() ?? 0.0
            }
            let aMean = aVals.reduce(0, +) / Double(aVals.count)
            let aVar = aVals.reduce(0) { $0 + ($1 - aMean) * ($1 - aMean) }
            guard aVar > 1e-5 else { continue }
            var cov = 0.0
            for i in 0..<visual.count {
                cov += (visual[i] - vMean) * (aVals[i] - aMean)
            }
            let r = cov / sqrt(vVar * aVar)
            if r > bestR { bestR = r }
        }
        return (max(-1.0, bestR), bestPeak)
    }

    func process(image: CGImage,
                 playbackTime: Double,
                 audioWindow: AudioEnvelopeWindow?,
                 mfccWindow: MFCCWindow?,
                 useCoreML: Bool) async -> SpeakerLayout {
        let now = CACurrentMediaTime()
        let globalCut = detectGlobalSceneCut(image: image)
        if globalCut || (lastUpdateTime > 0 && now - lastUpdateTime > 1.0) {
            tracks.removeAll()
            activeSpeakerID = nil
        }
        lastUpdateTime = now

        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return SpeakerLayout(activeSpeaker: nil, allFaceBoxes: [], isSceneCut: globalCut)
        }

        let observations = (request.results ?? []).filter { obs in
            obs.boundingBox.height >= 0.048 && (obs.boundingBox.width * obs.boundingBox.height) >= 0.0022
        }

        guard !observations.isEmpty else {
            let hadTracks = !tracks.isEmpty
            tracks.removeAll()
            activeSpeakerID = nil
            return SpeakerLayout(activeSpeaker: nil, allFaceBoxes: [], isSceneCut: globalCut || hadTracks)
        }

        let shouldRunCoreMLThisTick = useCoreML && mfccWindow != nil && (now - lastCoreMLRunTime >= 0.14)
        let mfccSlice: [Float]? = shouldRunCoreMLThisTick ? mfccWindow?.slice(endingAt: playbackTime, frameCount: 100) : nil
        if shouldRunCoreMLThisTick { lastCoreMLRunTime = now }

        var matchedTrackIndices = Set<Int>()
        var updatedTracks = [FaceTrack]()
        var matchedAnyPrevious = false

        for obs in observations {
            let box = topLeftBox(from: obs.boundingBox)
            let metrics = computeMouthMetrics(for: obs)

            let mouthROI = CGRect(
                x: metrics.mouthNorm.x - box.width * 0.21,
                y: metrics.mouthNorm.y - box.height * 0.11,
                width: box.width * 0.42,
                height: box.height * 0.22
            )
            let rigidROI = CGRect(
                x: box.midX - box.width * 0.22,
                y: box.minY + box.height * 0.16,
                width: box.width * 0.44,
                height: box.height * 0.18
            )
            let mouthGrid = sampleLumaGrid(from: image, normRect: mouthROI, cols: 8, rows: 6)
            let rigidGrid = sampleLumaGrid(from: image, normRect: rigidROI, cols: 8, rows: 6)
            let crop112 = useCoreML ? extractFaceCrop112(from: image, faceBox: box) : nil

            var bestIdx: Int?
            var bestDist = 0.16
            for (idx, tr) in tracks.enumerated() where !matchedTrackIndices.contains(idx) {
                let d = hypot(Double(box.midX - tr.box.midX), Double(box.midY - tr.box.midY))
                let sizeRatio = max(box.height, 0.01) / max(tr.box.height, 0.01)
                if d < bestDist && sizeRatio > 0.62 && sizeRatio < 1.62 {
                    bestDist = d
                    bestIdx = idx
                }
            }

            if let idx = bestIdx {
                matchedAnyPrevious = true
                matchedTrackIndices.insert(idx)
                var tr = tracks[idx]
                let moveDist = hypot(Double(box.midX - tr.box.midX), Double(box.midY - tr.box.midY))
                let sizeChange = abs(Double(box.height - tr.box.height)) / max(0.01, Double(tr.box.height))
                let stabilityFactor = (moveDist > 0.035 || sizeChange > 0.10) ? 0.28 : 1.0

                let alpha: CGFloat = 0.36
                tr.box = CGRect(
                    x: tr.box.origin.x + (box.origin.x - tr.box.origin.x) * alpha,
                    y: tr.box.origin.y + (box.origin.y - tr.box.origin.y) * alpha,
                    width: tr.box.width + (box.width - tr.box.width) * alpha,
                    height: tr.box.height + (box.height - tr.box.height) * alpha
                )
                tr.mouthPoint = CGPoint(
                    x: tr.mouthPoint.x + (metrics.mouthNorm.x - tr.mouthPoint.x) * alpha,
                    y: tr.mouthPoint.y + (metrics.mouthNorm.y - tr.mouthPoint.y) * alpha
                )

                let mouthFlux = meanAbsDiff(mouthGrid, tr.prevMouthGrid) * stabilityFactor
                let rigidFlux = meanAbsDiff(rigidGrid, tr.prevRigidGrid)
                let relFlux = mouthFlux / max(0.014, rigidFlux * 1.15)
                tr.prevMouthGrid = mouthGrid
                tr.prevRigidGrid = rigidGrid

                tr.samples.append(Sample(
                    time: playbackTime,
                    innerMAR: metrics.innerMAR,
                    outerMAR: metrics.outerMAR,
                    mouthFlux: mouthFlux,
                    relFlux: relFlux
                ))
                if tr.samples.count > 25 { tr.samples.removeFirst() }

                if let crop112 {
                    tr.faceCrops112.append(crop112)
                    if tr.faceCrops112.count > 25 { tr.faceCrops112.removeFirst() }
                }

                // 1. Run Apple Neural Engine CoreML LR-ASD when model is installed & 25-frame buffer is filled.
                if let mfccSlice, tr.faceCrops112.count >= 12 {
                    var padded = tr.faceCrops112
                    if padded.count < 25, let first = padded.first {
                        padded = Array(repeating: first, count: 25 - padded.count) + padded
                    }
                    if let prob = await CoreMLActiveSpeakerEngine.shared.predict(faceFrames25: padded, mfcc100x13: mfccSlice) {
                        tr.coreMLProb = prob
                    }
                }

                // 2. Compute dual-modality Vision + Audio-Visual Synchrony evidence.
                var avEvidence = 0.0
                if tr.samples.count >= 5 {
                    let recent = Array(tr.samples.suffix(16))
                    let combinedTrace = recent.map { $0.innerMAR * 0.72 + $0.outerMAR * 0.28 }
                    let peakInner = recent.map(\.innerMAR).max() ?? 0
                    let marSpread = (combinedTrace.max() ?? 0) - (combinedTrace.min() ?? 0)
                    let reversals = countSyllabicReversals(combinedTrace, deadband: 0.011)
                    let recentDelta = abs((combinedTrace.last ?? 0) - (combinedTrace.dropLast().last ?? 0)) * stabilityFactor

                    let recentFlux = recent.suffix(6).map(\.mouthFlux)
                    let avgMouthFlux = recentFlux.isEmpty ? 0.0 : recentFlux.reduce(0, +) / Double(recentFlux.count)
                    let recentRel = recent.suffix(6).map(\.relFlux)
                    let avgRelFlux = recentRel.isEmpty ? 0.0 : recentRel.reduce(0, +) / Double(recentRel.count)

                    let landmarkSpeaking = metrics.reliable
                        && peakInner >= 0.064
                        && marSpread >= 0.044
                        && reversals >= 2

                    let pixelSpeaking = avgMouthFlux >= 0.020
                        && avgRelFlux >= 1.50
                        && (peakInner >= 0.048 || !metrics.reliable)
                        && (marSpread >= 0.028 || reversals >= 1)

                    var visualEvidence = 0.0
                    if landmarkSpeaking && pixelSpeaking {
                        visualEvidence = min(1.0, 0.72 + marSpread * 2.2 + min(0.25, (avgRelFlux - 1.4) * 0.16))
                    } else if landmarkSpeaking {
                        visualEvidence = min(0.88, 0.56 + marSpread * 2.1 + recentDelta * 2.5)
                    } else if pixelSpeaking && reversals >= 1 {
                        visualEvidence = min(0.84, 0.52 + (avgRelFlux - 1.45) * 0.22 + marSpread * 1.6)
                    }

                    if let audioWindow {
                        let sync = audioVisualSynchrony(samples: recent, audio: audioWindow)
                        if sync.speechPeak < 0.09 {
                            avEvidence = 0.0
                        } else if visualEvidence > 0.0 {
                            if sync.r >= 0.24 {
                                avEvidence = min(1.0, visualEvidence * 0.75 + sync.r * 0.55)
                            } else if sync.r >= 0.08 {
                                avEvidence = visualEvidence * 0.72
                            } else {
                                avEvidence = visualEvidence * 0.22
                            }
                        }
                    } else {
                        avEvidence = visualEvidence
                    }
                }

                // Fuse CoreML LR-ASD (primary authority when available) with Vision AV-Synchrony.
                let instantEvidence: Double = {
                    if useCoreML, mfccWindow != nil, let ml = tr.coreMLProb {
                        return min(1.0, ml * 0.82 + avEvidence * 0.18)
                    }
                    return avEvidence
                }()

                let blend = instantEvidence > tr.speechConfidence ? 0.42 : 0.34
                tr.speechConfidence = tr.speechConfidence * (1.0 - blend) + instantEvidence * blend
                if tr.speechConfidence >= 0.52 {
                    tr.lastHighConfTime = now
                }
                tr.lastSeenTime = now
                updatedTracks.append(tr)
            } else {
                let fresh = FaceTrack(
                    id: nextID,
                    box: box,
                    mouthPoint: metrics.mouthNorm,
                    samples: [Sample(time: playbackTime, innerMAR: metrics.innerMAR, outerMAR: metrics.outerMAR, mouthFlux: 0, relFlux: 0)],
                    faceCrops112: crop112.map { [$0] } ?? [],
                    prevMouthGrid: mouthGrid,
                    prevRigidGrid: rigidGrid,
                    coreMLProb: nil,
                    speechConfidence: 0.0,
                    lastHighConfTime: 0.0,
                    lastSeenTime: now
                )
                nextID += 1
                updatedTracks.append(fresh)
            }
        }

        let isSceneCut = globalCut || (!tracks.isEmpty && !matchedAnyPrevious)
        tracks = updatedTracks
        if isSceneCut {
            activeSpeakerID = nil
        }

        let allBoxes = tracks.map(\.box)
        let promoteThreshold = useCoreML ? 0.54 : 0.56
        let holdThreshold = 0.32
        let activeCandidates = tracks.filter { $0.speechConfidence >= promoteThreshold }

        if let currentID = activeSpeakerID,
           let current = tracks.first(where: { $0.id == currentID }) {
            let stillSpeaking = current.speechConfidence >= holdThreshold || (now - current.lastHighConfTime) < 0.65
            if let challenger = activeCandidates
                .filter({ $0.id != currentID })
                .max(by: { $0.speechConfidence < $1.speechConfidence }),
               (!stillSpeaking || challenger.speechConfidence > current.speechConfidence * 1.25 + 0.10) {
                activeSpeakerID = challenger.id
                return SpeakerLayout(
                    activeSpeaker: ActiveSpeaker(
                        speakerID: challenger.id,
                        speakerBox: challenger.box,
                        mouthPoint: challenger.mouthPoint,
                        confidence: challenger.speechConfidence
                    ),
                    allFaceBoxes: allBoxes,
                    isSceneCut: isSceneCut
                )
            }
            if stillSpeaking {
                return SpeakerLayout(
                    activeSpeaker: ActiveSpeaker(
                        speakerID: current.id,
                        speakerBox: current.box,
                        mouthPoint: current.mouthPoint,
                        confidence: current.speechConfidence
                    ),
                    allFaceBoxes: allBoxes,
                    isSceneCut: isSceneCut
                )
            }
            activeSpeakerID = nil
        }

        if let best = activeCandidates.max(by: { $0.speechConfidence < $1.speechConfidence }) {
            activeSpeakerID = best.id
            return SpeakerLayout(
                activeSpeaker: ActiveSpeaker(
                    speakerID: best.id,
                    speakerBox: best.box,
                    mouthPoint: best.mouthPoint,
                    confidence: best.speechConfidence
                ),
                allFaceBoxes: allBoxes,
                isSceneCut: isSceneCut
            )
        }

        return SpeakerLayout(activeSpeaker: nil, allFaceBoxes: allBoxes, isSceneCut: isSceneCut)
    }
}

@MainActor
final class Playback: ObservableObject {
    let surface = MovieView()
    let film: Film
    let match: Match?
    let nextEpisode: Film?
    let bluRayTitle: BluRayTitle?
    private let offset: Double
    private let subtitle: URL?
    private let onPlayNext: ((Film) -> Void)?
    private let report: (String, Double) -> Void
    private let displaySync = DisplaySync()
    private let screenBlackout = ScreenBlackout()
    private let nowPlaying = NowPlayingController()
    private let pipController = PiPController()
    private let routeMonitor = CoreAudioRouteMonitor()
    private let speakerTracker = SpeakerSubtitleTracker()
    private let spatialAudio = SpatialAudioEngine()
    private let dacController = AudiophileDACController()
    private let hdmiChannelLayout = HDMIAutoChannelLayout()
    let airPlay = AirPlayVideoEngine()
    private var sleepActivity: NSObjectProtocol?
    private var started = false
    private var letterboxStarted = false
    private var letterboxVerified = false
    private var preCroppedHeight: Int?
    private var preCroppedWidth: Int?
    private var preCroppedInset: Int = 0
    private var resolvedAudioDevice: CoreAudioDevice?
    private var dv5ShaderActive = false
    private var hwdecFallbackTried = false
    private var loadedAt: Date?
    private var sleepTimerTask: Task<Void, Never>?
    private var whatDidTheySayTask: Task<Void, Never>?
    private var autoSkippedSegments = Set<String>()
    private var syncedTrack: String?
    private var pendingSeek: (target: Double, until: Date)?
    private var syncTask: Task<Void, Never>?
    private var letterboxTask: Task<Void, Never>?
    private var segmentTask: Task<Void, Never>?
    private var onlineSubTask: Task<Void, Never>?
    private var autoSubTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var shazamTask: Task<Void, Never>?
    private var speakerTask: Task<Void, Never>?
    private var routeChangeTask: Task<Void, Never>?
    private var dynamicHDRTask: Task<Void, Never>?
    private var dacTask: Task<Void, Never>?
    private var dynamicHDRProfile: DynamicHDRProfile?
    private var dynamicHDRTimeline: [DynamicHDRScenePoint] = []
    private var lastDynamicSceneIndex = -1
    private var lastSpatialTrackID = ""
    private var spatialStartToken: UInt64 = 0
    private var spatialStarting = false
    private var activeLUTPath: String?
    private var activeShaderSummary = ""
    private var metalFXActive = false
    private var autoCadencePacingActive = false
    private var coreMLSpeakerActive = false
    private var hi10pFallbackApplied = false
    private var mpvSupportsDoP = false
    private var libplaceboVersion = ""
    private var activeToneMapper = "bt.2390"
    private var loudnessTask: Task<Void, Never>?
    private var loudnessGain = 0.0
    private var lastShaderPaths = [String]()
    let nativeHDR = NativeAppleHDREngine()
    @Published var nativeAppleHDRActive = false
    private var nativeHDRFailed = false
    private var debandChecked = false
    private var segmentsLoaded = false
    private var autoSubChecked = false
    private var refreshSynced = false
    private var audioPreferenceApplied = false
    private var prewarmStarted = false
    private var finished = false
    private var savedAt = Date.distantPast

    @Published var preparingMessage: String?
    @Published var ready = false
    @Published var cropped = false
    @Published var cropInset = 0
    @Published var cropHeight = 0
    @Published var paused = false
    @Published var muted = false
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var volume = 100.0
    @Published var speed = 1.0
    @Published var audioDelay = 0.0
    @Published var audioProfile = "normal"
    @Published var fillFrame = false
    @Published var inPiP = false
    @Published var loopA: Double?
    @Published var loopB: Double?
    @Published var sleepTimerLabel = ""
    @Published var sleepAtEndOfTitle = false
    @Published var dvProfile5Corrected = false
    @Published var isHDR = false
    @Published var activePQEDR = false
    @Published var activeHLGEDR = false
    @Published var activeEDRMultiplier = 1.0
    @Published var spatialAudioMode: SpatialAudioEngine.Mode = .none
    @Published var dacStatus = ""
    @Published var inAirPlayVideo = false
    @Published var airPlayModeLabel = ""
    @Published var shazamBusy = false
    @Published var identifiedSong: IdentifiedSong?
    @Published var tracks: [Track] = []
    @Published var chapterMarks: [ChapterMark] = []
    @Published var segments: [SkipSegment] = []
    @Published var dismissedSegments = Set<String>()
    @Published var onlineSubtitles: [OnlineSubtitle] = []
    @Published var searchingOnlineSubs = false
    @Published var onlineSubMessage = ""
    @Published var showSpecs = false
    @Published var streamSpecs = ""
    @Published var audio = ""
    @Published var captions = ""
    @Published var secondaryCaptions = "no"
    @Published var subsVisible = true
    @Published var subtitleText = ""
    @Published var secondarySubtitleText = ""
    @Published var speakerLayout: SpeakerLayout?
    @Published var pinnedOnTop = false
    @Published var videoAspect = 16.0 / 9.0
    @Published var ambientEnabled = !defaults.bool(forKey: "disableAmbient")
    @Published var bitstream = false
    @Published var chapters = false
    @Published var subDelay = 0.0
    @Published var syncing = false
    @Published var syncStatus = ""

    @Published var subtitleFontSize = 28
    @Published var subPlacementMode = "screen"
    @Published var subPosScreen = 5.0
    @Published var subPosPicture = 4.0
    @Published var subBackdrop = false
    @Published var hasCustomSubtitleStyle = false
    @Published var currentAudioDeviceName = ""
    @Published var hdrSubtitleDimScale = 1.0

    static let speedPresets: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]

    private var activeBluRayTitle: BluRayTitle? {
        bluRayTitle ?? film.bluRayTitles.first
    }

    private var primaryMediaPath: String {
        if let firstStream = activeBluRayTitle?.streamPaths.first {
            return firstStream
        }
        return film.url.isFileURL ? film.url.path : film.id
    }

    private var playbackTargetPath: String {
        if let bd = activeBluRayTitle, !bd.streamPaths.isEmpty {
            if bd.streamPaths.count == 1 { return bd.streamPaths[0] }
            let clips = bd.streamPaths.map { path -> String in
                "%\(path.utf8.count)%\(path)"
            }
            return "edl://" + clips.joined(separator: ";")
        }
        return film.id
    }

    private var spatialAudioActive: Bool {
        spatialAudioMode != .none
    }

    init(film: Film,
         match: Match? = nil,
         nextEpisode: Film? = nil,
         offset: Double,
         subtitle: URL?,
         bluRayTitle: BluRayTitle? = nil,
         onPlayNext: ((Film) -> Void)? = nil,
         report: @escaping (String, Double) -> Void) {
        self.film = film
        self.match = match
        self.nextEpisode = nextEpisode
        self.offset = offset
        self.subtitle = subtitle
        self.bluRayTitle = bluRayTitle
        self.onPlayNext = onPlayNext
        self.report = report
        loadSubtitleStyle()
    }

    private var percent: Double {
        duration > 0 ? min(100, max(0, time * 100 / duration)) : offset
    }

    var activeSegment: SkipSegment? {
        guard defaults.object(forKey: "enableSkipSegments") as? Bool ?? true else { return nil }
        return segments.first { seg in
            !dismissedSegments.contains(seg.id) && time >= seg.start && time < seg.end - 1.5
        }
    }

    var showNextEpisodePill: Bool {
        guard nextEpisode != nil, duration > 120 else { return false }
        if activeSegment?.kind == .credits { return true }
        return duration - time <= 45
    }

    private var currentTrackIsImageSub: Bool {
        tracks.first { $0.kind == "sub" && $0.id == captions }?.isImage ?? false
    }

    /// Routes styled ASS/SSA anime & cinema typography natively through mpv's libass renderer
    /// (preserving signs, colors, and custom positioning) while keeping clean SRT/VTT in SwiftUI.
    private var currentTrackUsesMpvSubRenderer: Bool {
        guard let track = tracks.first(where: { $0.kind == "sub" && $0.id == captions }) else { return false }
        if track.isImage { return true }
        let c = track.codec.lowercased()
        let isStyledASS = (c == "ass" || c == "ssa")
        return isStyledASS && subPlacementMode != "speaker"
    }
    private var subtitleStylePrefixes: [String] { ["subMode.", "subSize.", "subPosScreen.", "subPosPicture.", "subBackdrop."] }

    private func loadSubtitleStyle() {
        let key = film.key
        hasCustomSubtitleStyle = subtitleStylePrefixes.contains { defaults.object(forKey: $0 + key) != nil }
        subPlacementMode = defaults.string(forKey: "subMode." + key) ?? defaults.string(forKey: "subPlacementMode") ?? "screen"
        subtitleFontSize = min(64, max(22, defaults.object(forKey: "subSize." + key) as? Int ?? defaults.object(forKey: "size") as? Int ?? 28))
        subPosPicture = min(100, max(0, defaults.object(forKey: "subPosPicture." + key) as? Double ?? defaults.object(forKey: "subPosPercentPicture") as? Double ?? 4))
        subPosScreen = min(100, max(0, defaults.object(forKey: "subPosScreen." + key) as? Double ?? defaults.object(forKey: "subPosPercentScreen") as? Double ?? 5))
        subBackdrop = defaults.object(forKey: "subBackdrop." + key) as? Bool ?? defaults.bool(forKey: "subBackdrop")
    }

    func saveSubtitleStyle() {
        let key = film.key
        defaults.set(subPlacementMode, forKey: "subMode." + key)
        defaults.set(subtitleFontSize, forKey: "subSize." + key)
        defaults.set(subPosPicture, forKey: "subPosPicture." + key)
        defaults.set(subPosScreen, forKey: "subPosScreen." + key)
        defaults.set(subBackdrop, forKey: "subBackdrop." + key)
        hasCustomSubtitleStyle = true
        applyMpvSubtitleStyle()
        syncNativeSubVisibility()
        updateSpeakerTracking()
        updateNativeAppleHDREngine()
    }

    func resetSubtitleStyle() {
        for prefix in subtitleStylePrefixes { defaults.removeObject(forKey: prefix + film.key) }
        loadSubtitleStyle()
        applyMpvSubtitleStyle()
        syncNativeSubVisibility()
        updateSpeakerTracking()
        updateNativeAppleHDREngine()
    }

    private func preferredLanguages(forKey key: String) -> [String] {
        let raw = defaults.string(forKey: key) ?? "eng,en"
        let normalized = PreferredLanguage.normalizedTag(for: raw)
        if normalized == "auto" { return [] }
        let tokens = normalized
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        var out = [String]()
        for token in (tokens.isEmpty ? ["eng", "en"] : tokens) {
            if !out.contains(token) { out.append(token) }
            if token == "eng" || token == "en" {
                for alias in ["eng", "en", "en-us", "en-gb"] where !out.contains(alias) { out.append(alias) }
            }
        }
        return out
    }

    private func applyMpvSubtitleStyle() {
        let size = subtitleFontSize
        surface.send(["set", "sub-use-margins", subPlacementMode == "picture" ? "no" : "yes"])
        surface.send(["set", "sub-font-size", String(size)])
        surface.send(["set", "sub-margin-y", "0"])
        let position = subPlacementMode == "picture" ? subPosPicture : subPosScreen
        surface.send(["set", "sub-pos", String(Int((100 - position).rounded()))])
        surface.send(["set", "sub-back-color", subBackdrop ? "#00000090" : "#00000000"])
    }

    /// Starts or stops the lightweight Apple Vision lip-movement loop based on subtitle mode and playback state.
    func updateSpeakerTracking() {
        let modeActive = subPlacementMode == "speaker"
        let hasTextSubs = subsVisible && !captions.isEmpty && captions != "no" && !currentTrackIsImageSub
        let shouldRun = started && !finished && !paused && !inPiP && !inAirPlayVideo && modeActive && hasTextSubs

        surface.setSpeakerTrackingEnabled(shouldRun)

        if !shouldRun {
            speakerTask?.cancel()
            speakerTask = nil
            if !modeActive || inPiP || !hasTextSubs {
                speakerLayout = nil
                let tracker = speakerTracker
                Task { await tracker.reset() }
            }
            return
        }

        guard speakerTask == nil else { return }
        speakerTask = Task(priority: .utility) { [weak self] in
            let hasCoreML = await CoreMLActiveSpeakerEngine.shared.loadIfAvailable()
            await MainActor.run { self?.coreMLSpeakerActive = false }
            let intervalMs = hasCoreML ? 40 : 60

            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard let self, !Task.isCancelled else { break }
                let (snapshot, nowTime, isLocal, mediaPath, audioInfo): (CGImage?, Double, Bool, String, (Int?, Int)) = await MainActor.run {
                    var ffIdx: Int?
                    var ch = 2
                    for i in 0..<(Int(self.surface.read("track-list/count")) ?? 0) {
                        let p = "track-list/\(i)/"
                        if self.surface.read(p + "type") == "audio", self.surface.read(p + "selected") == "yes" {
                            ffIdx = Int(self.surface.read(p + "ff-index"))
                            ch = Int(self.surface.read(p + "demux-channel-count")) ?? 2
                            break
                        }
                    }
                    return (self.surface.copyCurrentVideoSnapshot(), self.time, self.film.url.isFileURL, self.primaryMediaPath, (ffIdx, ch))
                }
                guard let snapshot else { continue }
                async let audioEnvTask: AudioEnvelopeWindow? = isLocal
                    ? AudioSpeechEnvelope.shared.window(mediaPath: mediaPath, audioFFIndex: audioInfo.0, sourceChannels: audioInfo.1, around: nowTime)
                    : nil
                async let mfccTask: MFCCWindow? = (isLocal && hasCoreML)
                    ? NativeMFCCExtractor.shared.window(mediaPath: mediaPath, audioFFIndex: audioInfo.0, sourceChannels: audioInfo.1, around: nowTime)
                    : nil
                let audioEnv = await audioEnvTask
                let mfccWin = await mfccTask
                let next = await self.speakerTracker.process(
                    image: snapshot,
                    playbackTime: nowTime,
                    audioWindow: audioEnv,
                    mfccWindow: mfccWin,
                    useCoreML: hasCoreML
                )
                await MainActor.run {
                    guard !Task.isCancelled, !self.finished, !self.paused, self.subPlacementMode == "speaker" else { return }
                    self.coreMLSpeakerActive = hasCoreML && mfccWin != nil
                    self.speakerLayout = next
                }
            }
        }
    }

    /// Writes a lightweight GPU shader that converts Dolby Vision Profile 5 (IPTPQc2) to BT.2020 PQ
    /// before mpv's 16-bit BT.2390 tone mapper runs, preventing neon green/purple tint.
    private static func dvProfile5ShaderPath() -> String? {
        let file = cache.appendingPathComponent("dv5-ipt-recovery.glsl")
        let source = """
        //!HOOK MAIN
        //!BIND HOOKED
        //!DESC Dolby Vision Profile 5 IPTPQc2 color recovery

        vec3 pqEOTF(vec3 v) {
            v = clamp(v, 0.0, 1.0);
            const float m1 = 0.1593017578125;
            const float m2 = 78.84375;
            const float c1 = 0.8359375;
            const float c2 = 18.8515625;
            const float c3 = 18.6875;
            vec3 p = pow(v, vec3(1.0 / m2));
            return pow(max(p - c1, 0.0) / max(c2 - c3 * p, 1e-6), vec3(1.0 / m1));
        }

        vec3 pqOETF(vec3 v) {
            v = max(v, vec3(0.0));
            const float m1 = 0.1593017578125;
            const float m2 = 78.84375;
            const float c1 = 0.8359375;
            const float c2 = 18.8515625;
            const float c3 = 18.6875;
            vec3 y = pow(v, vec3(m1));
            return pow((c1 + c2 * y) / (1.0 + c3 * y), vec3(m2));
        }

        vec4 hook() {
            vec4 c = HOOKED_texOff(0);
            float I  = 0.2627 * c.r + 0.6780 * c.g + 0.0593 * c.b;
            float Ct = (c.b - I) / 1.8814;
            float Cp = (c.r - I) / 1.4746;

            vec3 lmsPQ = vec3(
                I + 0.0086090370 * Ct + 0.1110296250 * Cp,
                I - 0.0086090370 * Ct - 0.1110296250 * Cp,
                I + 0.5600313357 * Ct - 0.3206271749 * Cp
            );
            vec3 lms = pqEOTF(lmsPQ);

            vec3 rgb = vec3(
                 3.4366066943 * lms.x - 2.5064521187 * lms.y + 0.0698454243 * lms.z,
                -0.7913295556 * lms.x + 1.9836004518 * lms.y - 0.1922708962 * lms.z,
                -0.0259498997 * lms.x - 0.0989137147 * lms.y + 1.1248636143 * lms.z
            );
            return vec4(pqOETF(clamp(rgb, 0.0, 1.0)), c.a);
        }
        """
        do {
            try source.write(to: file, atomically: true, encoding: .utf8)
            return file.path
        } catch {
            return nil
        }
    }

    private func swresampleOption(for device: CoreAudioDevice?) -> String {
        // ITU-R BS.775 clean downmix: zero LFE clipping across all outputs, gentle center-channel dialogue clarity
        // on built-in MacBook or mono projector speakers, and pure neutral 0.707 center on headphones/DACs/HDMI.
        guard let device else { return "lfe_mix_level=0,center_mix_level=0.707,surround_mix_level=0.707" }
        let isSmallOrMonoSpeaker = (device.midiChannels == 1)
            || (!device.isDigitalVideoAudio && !device.isBluetooth && !device.isHeadphones && device.midiChannels <= 2)
        return isSmallOrMonoSpeaker
            ? "lfe_mix_level=0,center_mix_level=0.85,surround_mix_level=0.707"
            : "lfe_mix_level=0,center_mix_level=0.707,surround_mix_level=0.707"
    }

    /// Chooses an appropriate target contrast floor so SDR projectors avoid dark-scene shadow crush
    /// while OLED/XDR/EDR screens preserve true deep blacks.
    private func targetContrastValue(for output: DisplaySync.OutputProfile) -> String {
        switch output.displayClass {
        case .projector: return "1800"
        case .sdrExternal: return "2200"
        default: return "auto"
        }
    }

    /// Computes optimal HDR->SDR target-peak for the active display class & room brightness,
    /// reading the Mac's built-in ambient light sensor when Room Brightness is set to Auto.
    private func resolvedSDRTargetPeak(for output: DisplaySync.OutputProfile) -> (peak: Int, maxBoost: String) {
        let mode = defaults.string(forKey: "hdrBrightness") ?? "auto"
        switch mode {
        case "dim":
            switch output.displayClass {
            case .projector: return (175, "1.25")
            case .sdrExternal: return (185, "1.25")
            default: return (203, "1.15")
            }
        case "bright":
            switch output.displayClass {
            case .projector: return (85, "1.55")
            case .sdrExternal: return (95, "1.50")
            default: return (100, "1.45")
            }
        default:
            if let roomLight = AmbientLightProbe.normalizedRoomBrightness() {
                let darkPeak: Double = output.displayClass == .projector ? 170 : (output.isExternal ? 180 : 200)
                let brightPeak: Double = output.displayClass == .projector ? 90 : (output.isExternal ? 100 : 115)
                let peak = Int((darkPeak + (brightPeak - darkPeak) * roomLight).rounded())
                let boost = String(format: "%.2f", 1.20 + 0.30 * roomLight)
                return (peak, boost)
            }
            if output.displayClass == .projector { return (115, "1.38") }
            if output.isExternal { return (output.potentialEDRHeadroom >= 1.5 ? 203 : 125, "1.35") }
            return (output.potentialEDRHeadroom >= 1.5 ? 400 : 160, "1.30")
        }
    }

    /// Silently re-adapts live playback under the hood when the user switches between
    /// HDMI Dolby Atmos soundbar/AVR, AirPods, wired headphones/IEMs, Mac speakers, or a USB DAC.
    private func handleLiveAudioRouteChange() {
        routeChangeTask?.cancel()
        routeChangeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !Task.isCancelled, !finished, started else { return }
            let storedAudioMode = defaults.string(forKey: "audioMode") ?? (defaults.bool(forKey: "pcm") ? "pcm" : "auto")
            let preferredDevice = defaults.string(forKey: "preferredAudioDevice") ?? "auto"
            let route = await Task.detached(priority: .utility) {
                CoreAudioProbe.resolveRoute(mode: storedAudioMode, preferredDeviceName: preferredDevice)
            }.value
            guard !Task.isCancelled, !finished else { return }
            let previousUID = resolvedAudioDevice?.uid
            let previousHeadphones = resolvedAudioDevice?.isHeadphones
            let previousBitstream = bitstream
            resolvedAudioDevice = route.device
            currentAudioDeviceName = route.device?.name ?? ""
            guard previousUID != route.device?.uid || previousHeadphones != route.device?.isHeadphones || previousBitstream != route.bitstream else { return }
            bitstream = route.bitstream
            configureHDMIChannelLayout()
            surface.send(["set", "audio-swresample-o", swresampleOption(for: route.device)])
            surface.send(["set", "coreaudio-change-physical-format", route.matchMIDIFormat ? "yes" : "no"])
            surface.send(["set", "audio-stream-silence", route.bitstream ? "yes" : "no"])
            surface.send(["set", "audio-wait-open", route.bitstream ? "0.35" : "0"])
            let motionSmoothing = defaults.bool(forKey: "motionSmoothing")
            surface.send(["set", "video-sync", (!route.bitstream || motionSmoothing) ? "display-resample" : "audio"])
            surface.send(["set", "interpolation", (motionSmoothing || (autoCadencePacingActive && !route.bitstream)) ? "yes" : "no"])
            surface.send(["set", "audio-spdif", route.bitstream ? "ac3,dts,eac3,truehd,dts-hd" : ""])
            surface.send(["set", "audio-exclusive", route.bitstream ? "yes" : "no"])
            surface.send(["set", "audio-format", route.bitstream ? "no" : "float"])
            var selectedDevice = "auto"
            if let dev = route.device {
                for i in 0..<(Int(surface.read("audio-device-list/count")) ?? 0) {
                    let prefix = "audio-device-list/\(i)/"
                    let name = surface.read(prefix + "name")
                    let desc = surface.read(prefix + "description")
                    if name.hasPrefix("coreaudio/"), desc == dev.name || name.contains(dev.name) || name.contains(dev.uid) {
                        selectedDevice = route.bitstream ? name.replacingOccurrences(of: "coreaudio/", with: "coreaudio_exclusive/") : name
                        break
                    }
                }
            }
            surface.send(["set", "audio-device", selectedDevice])
            if defaults.object(forKey: "audiodelay." + film.key) == nil {
                audioDelay = route.device.map { defaults.double(forKey: "deviceAudioDelay." + $0.uid) } ?? 0
                surface.send(["set", "audio-delay", String(format: "%.3f", audioDelay)])
            }
            applyAudioFilterChain()
            updateSpatialAudioState(forceRestart: true)
            updateAudiophileDAC()
            if showSpecs { refreshSpecs() }
        }
    }

    /// Automatically routes multichannel 5.1/7.1 and DD+ Atmos audio on AirPods & Beats through
    /// Apple's zero-click `AVSampleBufferAudioRenderer` Spatial Audio pipeline while silently
    /// muting mpv's stereo downmix and falling back cleanly when AirPods disconnect.
    private func updateSpatialAudioState(forceRestart: Bool = false) {
        let enabled = defaults.object(forKey: "enableSpatialAudio") as? Bool ?? true
        let isAirPods = resolvedAudioDevice?.isAirPods == true
        let canUse = enabled && !bitstream && isAirPods && film.url.isFileURL
            && !finished && started

        var audioFFIndex: Int?
        var sourceChannels = 0
        var codec = ""
        var selectedID = ""

        if canUse {
            for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
                let prefix = "track-list/\(i)/"
                if surface.read(prefix + "type") == "audio", surface.read(prefix + "selected") == "yes" {
                    selectedID = surface.read(prefix + "id")
                    audioFFIndex = Int(surface.read(prefix + "ff-index"))
                    sourceChannels = Int(surface.read(prefix + "demux-channel-count")) ?? 0
                    codec = surface.read(prefix + "codec")
                    break
                }
            }
        }

        guard canUse, sourceChannels >= 6 else {
            spatialStartToken &+= 1
            if spatialAudioActive || spatialStarting {
                spatialStarting = false
                spatialAudio.stop()
                spatialAudioMode = .none
                lastSpatialTrackID = ""
                surface.send(["set", "mute", muted ? "yes" : "no"])
                applyAudioFilterChain()
                if showSpecs { refreshSpecs() }
            }
            return
        }

        if (spatialAudioActive || spatialStarting) && !forceRestart && selectedID == lastSpatialTrackID {
            return
        }

        spatialStartToken &+= 1
        let token = spatialStartToken
        spatialStarting = true
        lastSpatialTrackID = selectedID

        if spatialAudioActive {
            spatialAudio.stop()
            spatialAudioMode = .none
            surface.send(["set", "mute", muted ? "yes" : "no"])
        }

        let startAt = max(0.0, time - audioDelay)
        let gain: Float = muted ? 0.0 : Float(volume / 100.0)
        let segments = activeBluRayTitle?.streamPaths ?? [primaryMediaPath]
        spatialAudio.start(
            mediaPath: primaryMediaPath,
            mediaPaths: segments,
            audioFFIndex: audioFFIndex,
            sourceChannels: sourceChannels,
            codec: codec,
            startSeconds: startAt,
            paused: paused,
            volume: gain,
            rate: Float(speed),
            onReady: { [weak self] mode in
                Task { @MainActor [weak self] in
                    guard let self, !self.finished, self.spatialStartToken == token else { return }
                    self.spatialStarting = false
                    self.spatialAudioMode = mode
                    self.surface.send(["set", "mute", "yes"])
                    self.spatialAudio.setVolume(self.muted ? 0.0 : Float(self.volume / 100.0))
                    self.applyAudioFilterChain()
                    if self.showSpecs { self.refreshSpecs() }
                }
            },
            onFailure: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.finished, self.spatialStartToken == token else { return }
                    self.spatialStarting = false
                    self.spatialAudioMode = .none
                    self.lastSpatialTrackID = ""
                    self.surface.send(["set", "mute", self.muted ? "yes" : "no"])
                    self.applyAudioFilterChain()
                    if self.showSpecs { self.refreshSpecs() }
                }
            }
        )
    }

    /// Engages bit-perfect CoreAudio Integer + Hog Mode automatically when playing to an external
    /// USB or Thunderbolt audiophile DAC, and releases cleanly on unplug or playback close.
    private func updateAudiophileDAC() {
        dacTask?.cancel()
        let enabled = defaults.object(forKey: "enableDACIntegerMode") as? Bool ?? true
        guard enabled, !bitstream, !spatialAudioActive, !finished,
              let dev = resolvedAudioDevice,
              (dev.transport == "USB" || dev.transport == "Thunderbolt") else {
            dacController.release()
            if !dacStatus.isEmpty {
                dacStatus = ""
                if showSpecs { refreshSpecs() }
            }
            return
        }

        let sourceRate = Double(surface.read("audio-params/samplerate"))
            ?? Double(surface.read("audio-out-params/samplerate"))
            ?? 48000.0
        let controller = dacController
        let devID = dev.deviceID
        dacTask = Task.detached(priority: .utility) { [weak self] in
            let result = controller.engage(deviceID: devID, preferredSampleRate: sourceRate)
            await MainActor.run {
                guard let self, !self.finished else { return }
                self.dacStatus = result.engaged ? result.summary : ""
                if self.showSpecs { self.refreshSpecs() }
            }
        }
    }

    /// Probes HDR10+ (SMPTE ST 2094-40) and Dolby Vision Profile 5/7/8 RPU side-data off the main
    /// thread and builds a lightweight scene luminance timeline to drive live `CAEDRMetadata` and Metal gain.
    private func startDynamicHDRAnalysis() {
        guard film.url.isFileURL else { return }
        dynamicHDRTask?.cancel()
        dynamicHDRProfile = nil
        dynamicHDRTimeline = []
        lastDynamicSceneIndex = -1
        let path = primaryMediaPath
        dynamicHDRTask = Task(priority: .utility) { [weak self] in
            guard let profile = await DynamicHDRAnalyzer.shared.inspectStaticMetadata(mediaPath: path) else { return }
            guard let self, !Task.isCancelled, !self.finished else { return }
            self.dynamicHDRProfile = profile
            self.checkDolbyVisionProfile5(forceMasteringUpdate: true)
            if self.showSpecs { self.refreshSpecs() }

            guard profile.hasHDR10Plus || profile.hasDV_RPU else { return }
            var dur = self.duration
            if dur <= 30 {
                try? await Task.sleep(for: .milliseconds(700))
                dur = self.duration
            }
            guard dur > 30, !Task.isCancelled, !self.finished else { return }
            let timeline = await DynamicHDRAnalyzer.shared.extractSceneTimeline(
                mediaPath: path,
                duration: dur,
                baseMaxLuma: profile.maxLuma
            )
            guard !Task.isCancelled, !self.finished else { return }
            self.dynamicHDRTimeline = timeline
            self.lastDynamicSceneIndex = -1
            self.updateDynamicHDRForCurrentTime()
        }
    }

    private func updateDynamicHDRForCurrentTime() {
        guard isHDR, let profile = dynamicHDRProfile, !dynamicHDRTimeline.isEmpty else { return }
        let idx = dynamicHDRTimeline.lastIndex(where: { $0.time <= time }) ?? 0
        guard idx != lastDynamicSceneIndex else { return }
        lastDynamicSceneIndex = idx
        let pt = dynamicHDRTimeline[idx]

        let scenePeak = max(100.0, min(10000.0, pt.maxNits))
        let avgNits = max(10.0, pt.avgNits)
        let dynamicGain: Double = {
            if activePQEDR || activeHLGEDR { return 1.0 }
            if avgNits < 35.0 { return 1.04 }
            if avgNits > 240.0 { return 0.96 }
            return 1.0
        }()
        // Gently lower SwiftUI subtitle luminance in dark HDR scenes so captions never bloom or blind viewers.
        let subDim: Double = avgNits < 40.0 ? 0.86 : (avgNits < 120.0 ? 0.93 : 1.0)
        if abs(subDim - hdrSubtitleDimScale) > 0.02 {
            hdrSubtitleDimScale = subDim
        }
        surface.setDynamicHDRMetadata(
            minLuma: profile.minLuma,
            maxLuma: profile.maxLuma,
            scenePeak: scenePeak,
            dynamicGain: dynamicGain,
            isHLG: activeHLGEDR
        )
    }

    func run() async {
        let keepBars = defaults.bool(forKey: "keepBlackBars")
        let ambientBrightness = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let ambientSpread = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(ambientEnabled, brightness: ambientBrightness, spread: ambientSpread)

        var initialVideoCrop: String?
        if !keepBars && film.url.isFileURL {
            if let cached = await Letterbox.shared.cached(for: film) {
                letterboxVerified = true
                if cached.inset > 0 && cached.inset <= cached.height / 4 {
                    preCroppedWidth = cached.width
                    preCroppedHeight = cached.height
                    preCroppedInset = cached.inset
                    cropHeight = cached.height
                    cropInset = cached.inset
                    initialVideoCrop = "\(cached.width)x\(cached.height - 2 * cached.inset)+0+\(cached.inset)"
                    cropped = true
                }
            } else {
                preparingMessage = "Analyzing aspect ratio…"
                if let quick = await Letterbox.shared.quickPrepare(for: film) {
                    letterboxVerified = quick.verified
                    if quick.inset > 0 && quick.inset <= quick.height / 4 {
                        preCroppedWidth = quick.width
                        preCroppedHeight = quick.height
                        preCroppedInset = quick.inset
                        cropHeight = quick.height
                        cropInset = quick.inset
                        initialVideoCrop = "\(quick.width)x\(quick.height - 2 * quick.inset)+0+\(quick.inset)"
                        cropped = true
                    }
                }
                preparingMessage = nil
            }
        }
        guard !Task.isCancelled && !finished else { return }

        // Automatically adapt to the real cinema display—including when mirrored to an HDMI projector/TV.
        let winScreen = surface.window?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let output = DisplaySync.resolveOutput(for: winScreen)
        surface.setEDREnabled(false)
        surface.setColorSpacePQ(false, wideGamut: output.supportsP3)

        // Probe CoreAudio off the main thread so DefuseLoader animates smoothly without a single dropped frame.
        let storedAudioMode = defaults.string(forKey: "audioMode") ?? (defaults.bool(forKey: "pcm") ? "pcm" : "auto")
        let preferredDevice = defaults.string(forKey: "preferredAudioDevice") ?? "auto"
        let route = await Task.detached(priority: .userInitiated) {
            CoreAudioProbe.resolveRoute(mode: storedAudioMode, preferredDeviceName: preferredDevice)
        }.value
        guard !Task.isCancelled && !finished else { return }
        resolvedAudioDevice = route.device
        currentAudioDeviceName = route.device?.name ?? ""
        bitstream = route.bitstream
        configureHDMIChannelLayout()
        let sdrTone = resolvedSDRTargetPeak(for: output)
        let targetPeak = sdrTone.peak

        let motionSmoothing = defaults.bool(forKey: "motionSmoothing")
        let isAnimation = (match?.genreNames ?? []).contains { $0.caseInsensitiveCompare("Animation") == .orderedSame }
        let subSize = subtitleFontSize
        let subMode = subPlacementMode
        let alang = preferredLanguages(forKey: "audioLanguage").joined(separator: ",")
        let slang = preferredLanguages(forKey: "language").joined(separator: ",")
        let hideSubs = subtitle == nil && defaults.bool(forKey: "hideSubs")
        subsVisible = !hideSubs

        var options: [String: String] = [
            "vo": "libmpv", "hwdec": "videotoolbox,videotoolbox-copy",
            "hwdec-codecs": "all", "hwdec-extra-frames": "8", "vd-lavc-threads": "0",
            "osc": "no", "config": "no",
            "keepaspect": "yes", "keepaspect-window": "no",
            // Content-aware cinema vs. animation scaling, refined 0.6 anti-ringing, 16-bit precision & auto deinterlacing
            "deinterlace": "auto",
            "scale": isAnimation ? "ewa_lanczos" : "ewa_lanczossharp",
            "cscale": isAnimation ? "mitchell" : "ewa_lanczossharp",
            "dscale": "mitchell",
            "scale-antiring": isAnimation ? "0.8" : "0.6",
            "cscale-antiring": isAnimation ? "0.8" : "0.6",
            "dscale-antiring": "0.6",
            "correct-downscaling": "yes", "linear-downscaling": "yes", "sigmoid-upscaling": "yes",
            "fbo-format": "rgba16hf", "dither-depth": "auto", "dither": "fruit", "temporal-dither": "yes",
            "video-output-levels": "auto", "gamma-auto": "no",
            "correct-pts": "yes", "demuxer-mkv-probe-start-time": "yes",
            "hr-seek": "yes",
            "interpolation": motionSmoothing ? "yes" : "no",
            "tscale": "oversample",
            // Display-aware color management, projector shadow floor & dynamic HDR10 tone mapping
            "icc-profile-auto": output.isExternal ? "no" : "yes",
            "icc-force-contrast": "no",
            "target-contrast": targetContrastValue(for: output),
            "target-prim": output.isExternal
                ? (output.supportsP3 ? "dci-p3" : "bt.709")
                : (output.supportsP3 ? "display-p3" : "bt.709"),
            "target-trc": output.isExternal ? "bt.1886" : "srgb",
            "target-peak": String(targetPeak),
            "tone-mapping": "bt.2390",
            "tone-mapping-max-boost": output.potentialEDRHeadroom >= 1.5 ? "1.0" : sdrTone.maxBoost,
            "hdr-compute-peak": "yes",
            "hdr-peak-percentile": "99.995",
            "hdr-peak-decay-rate": "100",
            "hdr-scene-threshold-low": "1",
            "hdr-scene-threshold-high": "3",
            "gamut-mapping-mode": "perceptual",
            // 4K UHD remux buffering, zero hidden Dolby DRC, neutral headphone / speaker downmix & CoreAudio integration
            "cache": "yes", "demuxer-max-bytes": "400MiB", "demuxer-max-back-bytes": "100MiB",
            "demuxer-readahead-secs": "30",
            "audio-channels": "auto-safe", "audio-normalize-downmix": "no",
            "ad-lavc-downmix": "no", "ad-lavc-o": "drc_scale=0", "volume-max": "100",
            "audio-pitch-correction": "yes",
            "audio-swresample-o": swresampleOption(for: route.device),
            "audio-stream-silence": route.bitstream ? "yes" : "no",
            "audio-wait-open": route.bitstream ? "0.35" : "0",
            "audio-exclusive": route.bitstream ? "yes" : "no",
            "coreaudio-change-physical-format": route.matchMIDIFormat ? "yes" : "no",
            "video-sync": (!route.bitstream || motionSmoothing) ? "display-resample" : "audio",
            "video-sync-max-video-change": "5",
            // Subtitle defaults
            "sub-auto": "fuzzy", "sub-codepage": "auto", "sub-fix-timing": "yes",
            "demuxer-mkv-subtitle-preroll": "yes", "sub-ass-override": "scale",
            "sub-font": "Helvetica Neue", "sub-bold": "no",
            "sub-color": "#FFFFFFFF", "sub-border-color": "#B8000000", "sub-border-size": "1.6",
            "sub-shadow-color": "#80000000", "sub-shadow-offset": "1.2",
            "sub-use-margins": subMode == "picture" ? "no" : "yes",
            "sub-margin-y": "0", "sub-pos": String(Int((100 - (subMode == "picture" ? subPosPicture : subPosScreen)).rounded())), "sub-align-y": "bottom",
            "sub-file-paths": "Subs:Subtitles:subs:subtitles",
            "sub-font-size": String(subSize),
            "sub-visibility": "no",
            "secondary-sub-visibility": "no",
            "log-file": cache.appendingPathComponent("playback.log").path
        ]
        if defaults.bool(forKey: "enableIVTC") { options["vf"] = "lavfi=[pullup]"; options["deinterlace"] = "no" }
        if !alang.isEmpty { options["alang"] = alang }
        if !slang.isEmpty { options["slang"] = slang }
        // macOS 27 CoreAudio safety: force float PCM on non-bitstream outputs so mono/planar tracks never hit error -50.
        if !route.bitstream {
            options["audio-format"] = "float"
        }
        // Network resilience for Jellyfin / Emby / Plex / WebDAV / M3U / HTTP streams.
        if film.isRemote {
            options["demuxer-lavf-o"] = "reconnect=1,reconnect_streamed=1,reconnect_delay_max=5"
            options["network-timeout"] = "15"
            options["force-seekable"] = "yes"
        }
        if let initialVideoCrop { options["video-crop"] = initialVideoCrop }
        if offset > 0 && offset < 95 { options["start"] = "\(offset)%" }
        if hideSubs { options["sid"] = "no" }
        guard !finished else { return }

        let targetName = (preferredDevice != "auto" || route.bitstream) ? route.device?.name : nil
        let targetPath = playbackTargetPath
        let startedOK = await withCheckedContinuation { cont in
            surface.start(targetPath, options: options, audioDevice: targetName, enableBitstream: route.bitstream) { ok in
                cont.resume(returning: ok)
            }
        }
        guard startedOK, !finished, !Task.isCancelled else {
            if !finished { close(error: true) }
            return
        }

        routeMonitor.start { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleLiveAudioRouteChange()
            }
        }

        nowPlaying.attach(
            title: match?.title ?? match?.name ?? film.title,
            onPlay: { [weak self] in self?.setPausedState(false) },
            onPause: { [weak self] in self?.setPausedState(true) },
            onToggle: { [weak self] in self?.togglePlayPause() },
            onSkipForward: { [weak self] in self?.nudgeSeek(by: 10) },
            onSkipBackward: { [weak self] in self?.nudgeSeek(by: -10) },
            onSeek: { [weak self] target in self?.seek(to: target) }
        )

        airPlay.onExternalPlaybackChanged = { [weak self] active in
            self?.handleAirPlayVideoStateChanged(active)
        }
        airPlay.onTimeUpdate = { [weak self] t, d, isPausedNow in
            guard let self, self.inAirPlayVideo, !self.finished else { return }
            if self.pendingSeek == nil, abs(t - self.time) > 0.05 { self.time = t }
            if d > 0, abs(d - self.duration) > 0.5 { self.duration = d }
            if isPausedNow != self.paused {
                self.paused = isPausedNow
                self.updateSleepAssertion(active: !isPausedNow)
                self.nowPlaying.update(time: self.time, duration: self.duration, paused: isPausedNow)
                self.report(isPausedNow ? "pause" : "start", self.percent)
            }
        }
        airPlay.onPlaybackEnded = { [weak self] in
            self?.close(completed: true)
        }

        while !Task.isCancelled && !finished {
            tick()
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    /// Pre-arms our lossless AirPlay 2 Video stream (Direct Byte-Range or Zero-Reencode fMP4 HLS)
    /// when the user opens the AirPlay route picker.
    func prepareAirPlay() {
        var audioFFIndex: Int?
        var audioCodec = ""
        var audioChannels = 0
        var subPath: String?
        var subFFIndex: Int?

        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let prefix = "track-list/\(i)/"
            let kind = surface.read(prefix + "type")
            let selected = surface.read(prefix + "selected") == "yes"
            if kind == "audio" && selected {
                audioFFIndex = Int(surface.read(prefix + "ff-index"))
                audioCodec = surface.read(prefix + "codec")
                audioChannels = Int(surface.read(prefix + "demux-channel-count")) ?? 0
            } else if kind == "sub" && selected && subsVisible && surface.read(prefix + "image") != "yes" {
                let ext = surface.read(prefix + "external-filename")
                if !ext.isEmpty { subPath = ext }
                else { subFFIndex = Int(surface.read(prefix + "ff-index")) }
            }
        }

        let targetURL = film.url.isFileURL ? URL(fileURLWithPath: primaryMediaPath) : film.url
        airPlay.prepare(
            mediaURL: targetURL,
            videoCodec: surface.read("video-codec-name"),
            audioCodec: audioCodec,
            audioFFIndex: audioFFIndex,
            audioChannels: audioChannels,
            subtitlePath: subPath,
            subtitleFFIndex: subFFIndex,
            startSeconds: time,
            totalDuration: duration
        )
    }

    private func handleAirPlayVideoStateChanged(_ active: Bool) {
        guard !finished else { return }
        if active {
            inAirPlayVideo = true
            airPlayModeLabel = airPlay.qualityLabel
            surface.send(["set", "pause", "yes"])
            spatialAudio.stop()
            spatialAudioMode = .none
            dacController.release()
            dacStatus = ""
            updateSpeakerTracking()
            let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
            let s = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
            surface.setAmbientEnabled(false, brightness: b, spread: s)
            airPlay.activate(at: time, volume: Float(volume / 100.0), muted: muted, rate: Float(speed))
            paused = false
            updateSleepAssertion(active: true)
            if showSpecs { refreshSpecs() }
        } else if inAirPlayVideo {
            let resumeAt = airPlay.currentTime
            inAirPlayVideo = false
            airPlayModeLabel = ""
            let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
            let s = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
            surface.setAmbientEnabled(!inPiP && !fillFrame && ambientEnabled, brightness: b, spread: s)
            seek(to: resumeAt)
            surface.send(["set", "pause", "no"])
            updateSpatialAudioState(forceRestart: true)
            updateAudiophileDAC()
            updateSpeakerTracking()
            if showSpecs { refreshSpecs() }
        }
    }

    func exitAirPlayVideo() {
        guard inAirPlayVideo else { return }
        let resumeAt = airPlay.returnToMac()
        inAirPlayVideo = false
        airPlayModeLabel = ""
        let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let s = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(!inPiP && !fillFrame && ambientEnabled, brightness: b, spread: s)
        seek(to: resumeAt)
        surface.send(["set", "pause", "no"])
        updateSpatialAudioState(forceRestart: true)
        updateAudiophileDAC()
        updateSpeakerTracking()
        if showSpecs { refreshSpecs() }
    }

    func togglePlayPause() {
        if inAirPlayVideo {
            airPlay.togglePlayPause(rate: Float(speed))
        } else {
            surface.send(["cycle", "pause"])
        }
    }

    func setPausedState(_ pause: Bool) {
        if inAirPlayVideo {
            airPlay.setPaused(pause, rate: Float(speed))
        } else {
            surface.send(["set", "pause", pause ? "yes" : "no"])
        }
    }

    func seek(to target: Double) {
        let clamped = max(0, min(max(0, duration), target))
        pendingSeek = (clamped, Date().addingTimeInterval(0.9))
        time = clamped
        if inAirPlayVideo {
            airPlay.seek(to: clamped)
            return
        }
        surface.send(["seek", String(clamped), "absolute"])
        if nativeAppleHDRActive { nativeHDR.seek(to: clamped) }
        if spatialAudioActive {
            spatialAudio.seek(to: max(0, clamped - audioDelay))
        }
        let tracker = speakerTracker
        Task { await tracker.reset() }
    }

    func stepChapter(_ delta: Int) {
        if !chapterMarks.isEmpty {
            let currentIdx = chapterMarks.lastIndex { $0.time <= time + 1.5 } ?? 0
            let nextIdx = max(0, min(chapterMarks.count - 1, currentIdx + delta))
            seek(to: chapterMarks[nextIdx].time)
        } else {
            surface.send(["add", "chapter", String(delta)])
        }
    }

    func setSpeed(_ value: Double) {
        let clamped = max(0.5, min(2.5, (value * 20).rounded() / 20))
        speed = clamped
        if inAirPlayVideo {
            airPlay.setRate(Float(clamped))
        } else {
            surface.send(["set", "speed", String(clamped)])
            spatialAudio.setRate(Float(clamped))
            updateSpatialAudioState()
            updateNativeAppleHDREngine()
        }
        showSyncStatus(String(format: "Speed %.2g×", clamped))
    }

    func setVolume(_ value: Double) {
        guard !bitstream else { return }
        let clamped = min(100, max(0, value))
        volume = clamped
        if inAirPlayVideo {
            airPlay.setVolume(Float(clamped / 100.0), muted: muted)
        } else if spatialAudioActive {
            spatialAudio.setVolume(muted ? 0.0 : Float(clamped / 100.0))
        } else {
            surface.send(["set", "volume", String(clamped)])
        }
    }

    func toggleMute() {
        guard !bitstream else { return }
        muted.toggle()
        if inAirPlayVideo {
            airPlay.setVolume(Float(volume / 100.0), muted: muted)
        } else if spatialAudioActive {
            spatialAudio.setVolume(muted ? 0.0 : Float(volume / 100.0))
        } else {
            surface.send(["set", "mute", muted ? "yes" : "no"])
        }
    }

    func setAudioProfile(_ profile: String) {
        audioProfile = profile
        applyAudioFilterChain()
        showSyncStatus(profile == "dialogue" ? "Audio: Dialogue Boost" : (profile == "night" ? "Audio: Night Mode" : "Audio: Cinema"))
    }

    private func configureHDMIChannelLayout() {
        if !bitstream, let dev = resolvedAudioDevice, dev.isDigitalVideoAudio, dev.midiChannels >= 6 {
            hdmiChannelLayout.apply(deviceID: dev.deviceID, channels: dev.midiChannels)
        } else { hdmiChannelLayout.restore() }
    }

    private func applyAudioFilterChain() {
        guard !bitstream, !spatialAudioActive else { surface.send(["set", "af", ""]); return }
        var filters = [String]()
        if let dev = resolvedAudioDevice {
            if dev.midiChannels == 1 { filters.append("highpass=f=110") }
            if dev.isHeadphones && !dev.isBluetooth {
                if let eq = AutoEQStore.profile(forDeviceUID: dev.uid) { filters.append(eq.filterString) }
                switch defaults.string(forKey: "headphoneSpatialMode") ?? "off" {
                case "crossfeed": filters.append("crossfeed=strength=0.25:range=0.35")
                case "cinema":
                    if let sofa = CinemaShaderCatalog.sofaPath() {
                        let escaped = sofa.replacingOccurrences(of: "'", with: "'\\''")
                        filters.append("sofalizer=sofa='\(escaped)'")
                    } else {
                        filters.append("crossfeed=strength=0.45:range=0.55")
                    }
                default: break
                }
            }
            let lfe = defaults.integer(forKey: "lpcmLfeBoost")
            if dev.midiChannels >= 6 && lfe != 0 {
                filters.append("anequalizer=c3 f=80 w=150 g=\(max(-10, min(10, lfe)))")
            }
        }
        if defaults.bool(forKey: "enableLoudnessNorm"), abs(loudnessGain) >= 0.1 { filters.append(String(format: "volume=%.2fdB", loudnessGain)) }
        switch audioProfile {
        case "dialogue": filters.append("highpass=f=120,equalizer=f=2400:width_type=q:width=1.2:g=4.5,acompressor=threshold=-20dB:ratio=2.5:attack=15:release=180")
        case "night": filters.append("dynaudnorm=f=150:g=15:p=0.9")
        default: break
        }
        surface.send(["set", "af", filters.isEmpty ? "" : "lavfi=[" + filters.joined(separator: ",") + "]"])
    }

    private func startLoudnessAnalysis() {
        guard defaults.bool(forKey: "enableLoudnessNorm"), film.url.isFileURL, !bitstream else { return }
        loudnessTask?.cancel()
        let key = film.key, path = primaryMediaPath, length = duration
        var index: Int?
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let prefix = "track-list/\(i)/"
            if surface.read(prefix + "type") == "audio", surface.read(prefix + "selected") == "yes" { index = Int(surface.read(prefix + "ff-index")); break }
        }
        loudnessTask = Task { [weak self] in
            let measured = await LoudnessAnalyzer.shared.measure(mediaPath: path, filmKey: key, audioFFIndex: index, duration: length)
            guard let self, !Task.isCancelled, !self.finished, let measured else { return }
            self.loudnessGain = LoudnessAnalyzer.gainDB(forIntegratedLUFS: measured)
            self.applyAudioFilterChain()
        }
    }

    func setAudioDelay(_ value: Double) {
        audioDelay = (value * 1000).rounded() / 1000
        defaults.set(audioDelay, forKey: "audiodelay." + film.key)
        surface.send(["set", "audio-delay", String(format: "%.3f", audioDelay)])
        if spatialAudioActive {
            spatialAudio.seek(to: max(0, time - audioDelay))
        }
    }

    func adjustAudioDelay(by delta: Double) {
        setAudioDelay(audioDelay + delta)
    }

    func resetAudioDelay() {
        setAudioDelay(0)
    }

    /// Saves the current Audio Sync (Lip-Sync) offset as the automatic baseline for the active audio device
    /// (e.g., HDMI soundbar, Epson projector, or Bluetooth headphones) across all future movies.
    func saveAudioDelayForCurrentDevice() {
        guard let dev = resolvedAudioDevice else { return }
        if abs(audioDelay) >= 0.005 {
            defaults.set(audioDelay, forKey: "deviceAudioDelay." + dev.uid)
            showSyncStatus(String(format: "Saved %+dms for %@", Int((audioDelay * 1000).rounded()), dev.name))
        } else {
            defaults.removeObject(forKey: "deviceAudioDelay." + dev.uid)
            showSyncStatus("Cleared default delay for \(dev.name)")
        }
    }

    func toggleSpecs() {
        showSpecs.toggle()
        if showSpecs { refreshSpecs() }
    }

    func togglePiP() {
        if inPiP {
            pipController.exit()
        } else {
            pipController.enter(
                movieView: surface,
                aspect: videoAspect,
                paused: paused,
                onTogglePlayPause: { [weak self] in self?.surface.send(["cycle", "pause"]) },
                onStateChange: { [weak self] isActive in
                    guard let self else { return }
                    self.inPiP = isActive
                    let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
                    let s = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
                    self.surface.setAmbientEnabled(!isActive && !self.fillFrame && self.ambientEnabled, brightness: b, spread: s)
                    self.syncNativeSubVisibility()
                    self.updateSpeakerTracking()
                    self.updateNativeAppleHDREngine()
                }
            )
        }
    }

    func toggleFillFrame() {
        fillFrame.toggle()
        nativeHDR.setFillFrame(fillFrame)
        surface.send(["set", "panscan", fillFrame ? "1.0" : "0.0"])
        let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let s = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(!inPiP && !fillFrame && ambientEnabled, brightness: b, spread: s)
        showSyncStatus(fillFrame ? "Zoom to Fill" : "Original Aspect Ratio")
    }

    func setFillFrame(_ enabled: Bool) {
        guard fillFrame != enabled else { return }
        toggleFillFrame()
    }

    func toggleAlwaysOnTop() {
        pinnedOnTop.toggle()
        let win = surface.window ?? NSApp.mainWindow
        win?.level = pinnedOnTop ? .floating : .normal
        showSyncStatus(pinnedOnTop ? "Window pinned on top" : "Window unpinned")
    }

    func chooseSecondarySubtitle(_ id: String) {
        secondaryCaptions = id
        surface.send(["set", "secondary-sid", id])
        if id == "no" || id.isEmpty {
            secondarySubtitleText = ""
        } else {
            showSyncStatus("Dual subtitles enabled")
        }
    }

    /// Apple TV+ style "What Did They Say?": rewinds 10s and temporarily turns subtitles on for 12s.
    func whatDidTheySay() {
        let wasVisible = subsVisible
        let prevTrack = captions
        seek(to: max(0, time - 10))
        whatDidTheySayTask?.cancel()

        guard !wasVisible || prevTrack == "no" || prevTrack.isEmpty else {
            showSyncStatus("Rewound 10s")
            return
        }
        let subTracks = tracks.filter { $0.kind == "sub" }
        guard !subTracks.isEmpty else {
            showSyncStatus("Rewound 10s · No subtitles available")
            return
        }
        let prefs = preferredLanguages(forKey: "language")
        let chosen = subTracks.first { track in
            let l = track.lang.lowercased()
            let base = l.split(separator: "-").first.map(String.init) ?? l
            return !track.isForced && (prefs.contains(l) || prefs.contains(base))
        } ?? subTracks.first(where: { !$0.isForced }) ?? subTracks[0]

        subsVisible = true
        captions = chosen.id
        surface.send(["set", "sid", chosen.id])
        applyStoredSubDelay(for: chosen.id)
        syncNativeSubVisibility()
        updateSpeakerTracking()
        showSyncStatus("What did they say? (Subtitles on for 12s)")

        whatDidTheySayTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled, !finished else { return }
            if !wasVisible {
                subsVisible = false
                subtitleText = ""
            }
            if prevTrack.isEmpty || prevTrack == "no" {
                captions = "no"
                surface.send(["set", "sid", "no"])
            } else {
                captions = prevTrack
                surface.send(["set", "sid", prevTrack])
                applyStoredSubDelay(for: prevTrack)
            }
            syncNativeSubVisibility()
            updateSpeakerTracking()
        }
    }

    func cycleABLoop() {
        if loopA == nil {
            loopA = time
            surface.send(["set", "ab-loop-a", String(time)])
            showSyncStatus("Loop A set")
        } else if loopB == nil {
            let start = loopA ?? 0
            if time > start + 0.5 {
                loopB = time
                surface.send(["set", "ab-loop-b", String(time)])
                showSyncStatus("Looping A → B (press L to clear)")
            } else {
                clearABLoop()
            }
        } else {
            clearABLoop()
        }
    }

    func clearABLoop() {
        loopA = nil
        loopB = nil
        surface.send(["set", "ab-loop-a", "no"])
        surface.send(["set", "ab-loop-b", "no"])
        showSyncStatus("Loop cleared")
    }

    func setSleepTimer(minutes: Int?, endOfTitle: Bool = false) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepAtEndOfTitle = endOfTitle

        if endOfTitle {
            sleepTimerLabel = "End of title"
            showSyncStatus("Sleep timer: pause at end")
            return
        }
        guard let minutes, minutes > 0 else {
            sleepTimerLabel = ""
            showSyncStatus("Sleep timer off")
            return
        }
        sleepTimerLabel = "\(minutes)m"
        showSyncStatus("Sleep timer: \(minutes) min")
        sleepTimerTask = Task { [weak self] in
            var remaining = minutes * 60
            while remaining > 4 && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                remaining -= 1
                if remaining % 60 == 0, let self {
                    sleepTimerLabel = "\(max(1, remaining / 60))m"
                }
            }
            guard let self, !Task.isCancelled, !finished else { return }
            let originalVolume = volume
            if !bitstream {
                for step in stride(from: 10, through: 0, by: -1) {
                    guard !Task.isCancelled else { return }
                    let v = originalVolume * Double(step) / 10.0
                    surface.send(["set", "volume", String(v)])
                    try? await Task.sleep(for: .milliseconds(350))
                }
            }
            surface.send(["set", "pause", "yes"])
            if !bitstream {
                surface.send(["set", "volume", String(originalVolume)])
            }
            sleepTimerLabel = ""
            showSyncStatus("Sleep timer paused playback")
        }
    }

    func takeScreenshot() {
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let safeTitle = (match?.title ?? match?.name ?? film.title)
            .replacingOccurrences(of: "[^A-Za-z0-9 _-]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stamp = Int(time)
        let file = desktop.appendingPathComponent("\(safeTitle.isEmpty ? "Mavlo" : safeTitle) \(stamp)s.png")
        surface.send(["screenshot-to-file", file.path, "video"])
        showSyncStatus("Screenshot saved to Desktop")
    }

    func skipActiveSegment() {
        guard let seg = activeSegment else { return }
        dismissedSegments.insert(seg.id)
        seek(to: seg.end)
    }

    func playNextEpisode(_ next: Film) {
        onPlayNext?(next)
    }

    /// Uses Apple Vision (`VNRecognizeTextRequest`) on the current video frame to copy visible on-screen
    /// text (signs, title cards, books, foreign text) directly to the macOS clipboard.
    func copyOnScreenText() {
        guard film.url.isFileURL else {
            showSyncStatus("Text copy requires a local file")
            return
        }
        let path = primaryMediaPath
        let nowSec = time
        let inset = cropInset
        let cropH = cropHeight
        showSyncStatus("Scanning on-screen text…")
        Task.detached(priority: .userInitiated) { [weak self] in
            var vf = [String]()
            if inset > 0 && cropH > inset * 2 {
                vf.append("crop=iw:\(cropH - 2 * inset):0:\(inset)")
            }
            vf.append("scale=1280:-2:flags=bilinear")
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
            task.qualityOfService = .userInitiated
            task.arguments = [
                "-nostdin", "-v", "error", "-an", "-sn", "-dn",
                "-ss", String(format: "%.2f", max(0, nowSec)),
                "-i", path, "-frames:v", "1",
                "-vf", vf.joined(separator: ","),
                "-f", "image2pipe", "-vcodec", "png", "-"
            ]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch {
                await MainActor.run { self?.showSyncStatus("Could not read frame") }
                return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0,
                  let nsImg = NSImage(data: data),
                  let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                await MainActor.run { self?.showSyncStatus("Could not decode frame for OCR") }
                return
            }

            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
            do {
                try handler.perform([req])
                let lines = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run {
                    if joined.isEmpty {
                        self?.showSyncStatus("No text detected on screen")
                    } else {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(joined, forType: .string)
                        let preview = lines.first.map { String($0.prefix(38)) } ?? "Text"
                        self?.showSyncStatus("Copied: \"\(preview)\"")
                    }
                }
            } catch {
                await MainActor.run { self?.showSyncStatus("Text recognition failed") }
            }
        }
    }

    func loadExternalSubtitle(_ url: URL) {
        subsVisible = true
        surface.send(["sub-add", url.path, "select"])
        syncedTrack = nil
        subDelay = 0
        surface.send(["set", "sub-delay", "0"])
        showSyncStatus("Loaded " + url.lastPathComponent)
    }

    func searchOnlineSubtitles() {
        guard !searchingOnlineSubs else { return }
        onlineSubTask?.cancel()
        searchingOnlineSubs = true
        onlineSubMessage = "Searching OpenSubtitles…"
        let matchID = match?.id
        let isMovie = film.episode == nil
        let season = film.season
        let episode = film.episode
        let prefs = preferredLanguages(forKey: "language")

        onlineSubTask = Task(priority: .userInitiated) { [weak self] in
            var imdbID: String?
            if let matchID {
                if let cached = RatingLookup.cached(id: matchID, movie: isMovie)?.scores.imdbID {
                    imdbID = cached
                } else {
                    imdbID = await RatingLookup.ratings(id: matchID, movie: isMovie).imdbID
                }
            }
            guard let self, !Task.isCancelled, !finished else { return }
            guard let imdbID else {
                searchingOnlineSubs = false
                onlineSubMessage = "No IMDb match found for this title."
                return
            }
            let results = await OnlineSubtitleClient.search(imdbID: imdbID, season: season, episode: episode, preferredLangs: prefs)
            guard !Task.isCancelled, !finished else { return }
            searchingOnlineSubs = false
            onlineSubtitles = results
            onlineSubMessage = results.isEmpty ? "No online subtitles found." : "Found \(results.count) subtitles"
        }
    }

    func loadOnlineSubtitle(_ sub: OnlineSubtitle) {
        let key = film.key
        showSyncStatus("Downloading \(sub.displayLang) subtitles…")
        Task(priority: .userInitiated) { [weak self] in
            guard let file = await OnlineSubtitleClient.download(sub, filmKey: key) else {
                self?.showSyncStatus("Subtitle download failed")
                return
            }
            guard let self, !finished else { return }
            subsVisible = true
            surface.send(["sub-add", file.path, "select"])
            syncedTrack = nil
            subDelay = 0
            surface.send(["set", "sub-delay", "0"])
            showSyncStatus("Loaded \(sub.displayLang) subtitles")
        }
    }

    private func maybeAutoFetchMissingSubtitles() {
        guard !autoSubChecked else { return }
        autoSubChecked = true
        guard subtitle == nil,
              !defaults.bool(forKey: "hideSubs"),
              defaults.object(forKey: "autoFetchMissingSubs") as? Bool ?? true,
              defaults.string(forKey: "sub." + film.key) != "no" else { return }

        let prefs = preferredLanguages(forKey: "language")
        let subTracks = tracks.filter { $0.kind == "sub" }
        let hasPreferred = subTracks.contains { track in
            let l = track.lang.lowercased()
            let base = l.split(separator: "-").first.map(String.init) ?? l
            return prefs.contains(l) || prefs.contains(base)
        }
        guard !hasPreferred else { return }

        let matchID = match?.id
        let isMovie = film.episode == nil
        let season = film.season
        let episode = film.episode
        let key = film.key

        autoSubTask = Task(priority: .utility) { [weak self] in
            var imdbID: String?
            if let matchID {
                if let cached = RatingLookup.cached(id: matchID, movie: isMovie)?.scores.imdbID {
                    imdbID = cached
                } else {
                    imdbID = await RatingLookup.ratings(id: matchID, movie: isMovie).imdbID
                }
            }
            guard let self, let imdbID, !Task.isCancelled, !finished else { return }
            let results = await OnlineSubtitleClient.search(imdbID: imdbID, season: season, episode: episode, preferredLangs: prefs)
            let prefSet = Set(prefs)
            guard let best = results.first(where: { prefSet.contains($0.lang) || prefSet.contains(String($0.lang.prefix(2))) }),
                  !Task.isCancelled, !finished else { return }
            guard let file = await OnlineSubtitleClient.download(best, filmKey: key),
                  !Task.isCancelled, !finished else { return }
            subsVisible = true
            surface.send(["sub-add", file.path, "select"])
            syncedTrack = nil
            subDelay = 0
            surface.send(["set", "sub-delay", "0"])
            showSyncStatus("Auto-loaded \(best.displayLang) subtitles")
        }
    }

    func identifySong() {
        guard !shazamBusy, film.url.isFileURL else {
            if !film.url.isFileURL { showSyncStatus("Song ID works with local files") }
            return
        }
        shazamTask?.cancel()
        shazamBusy = true
        identifiedSong = nil
        showSyncStatus("Listening for song…")
        var audioFFIndex: Int?
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let key = "track-list/\(i)/"
            if surface.read(key + "type") == "audio", surface.read(key + "selected") == "yes" {
                audioFFIndex = Int(surface.read(key + "ff-index"))
                break
            }
        }
        let path = primaryMediaPath
        let at = time
        shazamTask = Task(priority: .userInitiated) { [weak self] in
            let res = await SongIdentifier.shared.identify(mediaPath: path, audioFFIndex: audioFFIndex, at: at)
            guard let self, !Task.isCancelled, !finished else { return }
            shazamBusy = false
            if let song = res.song {
                syncStatus = ""
                identifiedSong = song
                try? await Task.sleep(for: .seconds(9))
                if !Task.isCancelled && identifiedSong == song {
                    identifiedSong = nil
                }
            } else {
                showSyncStatus(res.message)
            }
        }
    }

    private func refreshSpecs() {
        if inAirPlayVideo {
            streamSpecs = airPlayModeLabel.isEmpty ? "AirPlay 2 Video" : airPlayModeLabel
            return
        }
        let w = Int(surface.read("video-params/w")) ?? 0
        let h = Int(surface.read("video-params/h")) ?? 0
        let res = w >= 3800 ? "4K" : (w >= 1900 ? "1080p" : (h > 0 ? "\(h)p" : ""))
        let winScreen = surface.window?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let output = DisplaySync.resolveOutput(for: winScreen)
        let outRes: String = {
            if output.pixelWidth >= 3800 || output.pixelHeight >= 2100 { return "4K" }
            if output.pixelWidth == 1920 || output.pixelHeight == 1080 { return "1080p" }
            if output.pixelWidth == 2560 || output.pixelHeight == 1440 { return "1440p" }
            if output.pixelHeight == 720 { return "720p" }
            if output.pixelWidth > 0 && output.pixelHeight > 0 { return "\(output.pixelWidth)×\(output.pixelHeight)" }
            return ""
        }()
        let resBadge: String = {
            let suffix = output.displayClass == .projector ? "Projector" : "HDMI"
            if output.isExternal && !res.isEmpty && !outRes.isEmpty && res != outRes {
                return "\(res) → \(outRes) \(suffix)"
            }
            return output.isExternal && !res.isEmpty ? "\(res) \(suffix)" : res
        }()
        let codec = surface.read("video-codec-name").uppercased()
        let primaries = surface.read("video-params/primaries").lowercased()
        let gamma = surface.read("video-params/gamma").lowercased()
        let matrix = surface.read("video-params/colormatrix").lowercased()
        let hdr: String = {
            if let dyn = dynamicHDRProfile?.badgeLabel { return dyn }
            if matrix == "dolbyvision" { return dvProfile5Corrected ? "Dolby Vision P5 · Corrected" : "Dolby Vision P5" }
            if surface.read("video-params/dolby-vision") == "yes" { return "Dolby Vision" }
            if gamma == "pq" { return "HDR10" }
            if gamma == "hlg" { return "HLG" }
            if primaries.contains("2020") { return "HDR" }
            return "SDR"
        }()
        let fps = Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0
        let fpsStr = fps > 0 ? String(format: "%.3g fps", fps) : ""
        let interlaced = surface.read("video-frame-info/interlaced") == "yes" ? "Deinterlaced" : ""
        let profileTag = (match?.genreNames ?? []).contains { $0.caseInsensitiveCompare("Animation") == .orderedSame } ? "Animation" : ""
        let activeAudio = tracks.first { $0.kind == "audio" && $0.id == audio }?.title ?? ""
        let outRate = Int((Double(surface.read("audio-out-params/samplerate")) ?? 0).rounded())
        let outSummary: String = {
            let devTag = resolvedAudioDevice.map { " (\($0.name))" } ?? ""
            if bitstream {
                if outRate >= 700_000 { return "HDMI Bitstream · TrueHD Atmos 768kHz" + devTag }
                if outRate >= 170_000 { return "HDMI Bitstream · DD+ Atmos 192kHz" + devTag }
                return "HDMI Bitstream · 48kHz" + devTag
            }
            if spatialAudioMode != .none {
                return spatialAudioMode.rawValue + devTag
            }
            if !dacStatus.isEmpty {
                return "USB DAC · \(dacStatus)"
            }
            if let dev = resolvedAudioDevice {
                return "PCM (\(dev.name) · \(dev.midiSummary))"
            }
            return "PCM"
        }()
        let speakerTag = (subPlacementMode == "speaker")
            ? (coreMLSpeakerActive ? "Speaker: CoreML ANE" : "Speaker: AV-Sync")
            : ""
        let dropped = Int(surface.read("frame-drop-count")) ?? 0
        let cacheSec = Int((Double(surface.read("demuxer-cache-duration")) ?? 0).rounded())
        let telemetry = [
            dropped > 0 ? "Drop: \(dropped)" : nil,
            cacheSec > 0 ? "Buf: \(cacheSec)s" : nil
        ].compactMap { $0 }.joined(separator: " · ")
        let engine: String = {
            if nativeAppleHDRActive && !nativeHDR.activeLabel.isEmpty {
                return nativeHDR.activeLabel
            }
            let shaderSuffix = activeShaderSummary.isEmpty ? "" : " · \(activeShaderSummary)"
            let lutSuffix = activeLUTPath != nil ? " · 3D LUT" : ""
            if activeHLGEDR { return String(format: "Metal HLG %.1f×", activeEDRMultiplier) + shaderSuffix + lutSuffix }
            if activePQEDR { return String(format: "Metal EDR %.1f×", activeEDRMultiplier) + shaderSuffix + lutSuffix }
            return "Metal" + shaderSuffix + lutSuffix
        }()
        streamSpecs = [engine, resBadge, hdr, codec, fpsStr, interlaced, profileTag, activeAudio, outSummary, speakerTag, telemetry]
            .filter { !$0.isEmpty }
            .joined(separator: "  ·  ")
    }

    private func inspectMpvTier3Capabilities() {
        let lp = surface.read("libplacebo-version")
        if !lp.isEmpty { libplaceboVersion = lp }
        // Auto-upgrade tone-mapping to `spline` on mpv/libplacebo builds that support it cleanly.
        let tmChoices = surface.read("option-info/tone-mapping/choices").lowercased()
        if tmChoices.contains("spline") {
            activeToneMapper = "spline"
            surface.send(["set", "tone-mapping", "spline"])
        }
        let spdifChoices = surface.read("option-info/audio-spdif/choices").lowercased()
        mpvSupportsDoP = spdifChoices.contains("dsd") || spdifChoices.contains("dop")
    }

    /// Instantly routes 10-bit H.264 (Hi10P anime, unsupported by VideoToolbox) to multi-threaded CPU decode
    /// without waiting for the 4-second black-screen watchdog, while preserving zero-copy VideoToolbox for HEVC/H264/AV1.
    private func checkHardwareDecodeFastPath() {
        guard !hi10pFallbackApplied else { return }
        let codec = surface.read("video-codec-name").lowercased()
        let fmt = surface.read("video-params/pixelformat").lowercased()
        if (codec == "h264" || codec == "avc") && (fmt.contains("10") || fmt.contains("p010")) {
            hi10pFallbackApplied = true
            surface.send(["set", "hwdec", "no"])
        }
    }


    private func checkDolbyVisionProfile5(forceMasteringUpdate: Bool = false) {
        let matrix = surface.read("video-params/colormatrix").lowercased()
        let gamma = surface.read("video-params/gamma").lowercased()
        let primaries = surface.read("video-params/primaries").lowercased()
        let isHLGStream = (gamma == "hlg")
        let hdrActive = matrix == "dolbyvision" || gamma == "pq" || isHLGStream || primaries.contains("2020")
        let winScreen = surface.window?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let output = DisplaySync.resolveOutput(for: winScreen)

        let canEDR = hdrActive && (output.potentialEDRHeadroom >= 1.4 || output.edrHeadroom >= 1.4)
        let effectiveHeadroom = max(output.edrHeadroom, canEDR ? min(output.potentialEDRHeadroom, 2.0) : 1.0)
        let useHLGEDR = canEDR && isHLGStream
        let usePQEDR = canEDR && !isHLGStream

        let minLuma = Double(surface.read("video-params/min-luma")) ?? 0.005
        let sigPeak = Double(surface.read("video-params/sig-peak")) ?? 0
        let rawMaxLuma = Double(surface.read("video-params/max-luma")) ?? (sigPeak > 1 ? sigPeak * 203.0 : 1000.0)
        let maxLuma = max(100.0, min(10000.0, rawMaxLuma))

        let headroomChanged = abs(effectiveHeadroom - activeEDRMultiplier) >= 0.25
        if forceMasteringUpdate || hdrActive != isHDR || usePQEDR != activePQEDR || useHLGEDR != activeHLGEDR || headroomChanged {
            isHDR = hdrActive
            activePQEDR = usePQEDR
            activeHLGEDR = useHLGEDR
            activeEDRMultiplier = effectiveHeadroom
            surface.setHDRMastering(displayInfo: dynamicHDRProfile?.displayInfo, contentInfo: dynamicHDRProfile?.contentInfo, minLuma: dynamicHDRProfile?.minLuma ?? minLuma, maxLuma: dynamicHDRProfile?.maxLuma ?? maxLuma, isHLG: useHLGEDR)
            surface.setColorSpacePQ(usePQEDR, wideGamut: output.supportsP3)
            surface.setEDREnabled(canEDR)
            surface.send(["set", "target-contrast", targetContrastValue(for: output)])
            surface.send(["set", "blend-subtitles", hdrActive ? "video" : "no"])

            // ITU-R BT.2408 203-nit SDR reference white scaled by display EDR headroom.
            let edrPeak = min(1600, max(250, Int((effectiveHeadroom * 203.0).rounded())))
            if useHLGEDR {
                surface.send(["set", "icc-profile-auto", "no"])
                surface.send(["set", "target-prim", "bt.2020"])
                surface.send(["set", "target-trc", "hlg"])
                surface.send(["set", "target-peak", String(edrPeak)])
                surface.send(["set", "tone-mapping-max-boost", "1.0"])
                surface.send(["set", "sub-color", "#C8C8C8FF"])
            } else if usePQEDR {
                surface.send(["set", "icc-profile-auto", "no"])
                surface.send(["set", "target-prim", "bt.2020"])
                surface.send(["set", "target-trc", "pq"])
                surface.send(["set", "target-peak", String(edrPeak)])
                surface.send(["set", "tone-mapping-max-boost", "1.0"])
                surface.send(["set", "sub-color", "#B8B8B8FF"])
            } else {
                let sdrTone = resolvedSDRTargetPeak(for: output)
                surface.send(["set", "icc-profile-auto", output.isExternal ? "no" : "yes"])
                surface.send(["set", "target-prim", output.isExternal
                    ? (output.supportsP3 ? "dci-p3" : "bt.709")
                    : (output.supportsP3 ? "display-p3" : "bt.709")])
                surface.send(["set", "target-trc", output.isExternal ? "bt.1886" : "srgb"])
                surface.send(["set", "target-peak", String(sdrTone.peak)])
                surface.send(["set", "tone-mapping-max-boost", hdrActive ? sdrTone.maxBoost : "1.0"])
                surface.send(["set", "sub-color", hdrActive ? "#DCDCDCDC" : "#F5F5F5FF"])
            }
            if showSpecs { refreshSpecs() }
        }
        if matrix == "dolbyvision" && !dv5ShaderActive {
            if let shader = Self.dvProfile5ShaderPath() {
                dv5ShaderActive = true
                dvProfile5Corrected = true
                surface.send(["change-list", "glsl-shaders", "set", shader])
                if showSpecs { refreshSpecs() }
            }
        }
        if dynamicHDRProfile?.hasHDR10Plus == true || dynamicHDRProfile?.hasDV_RPU == true { surface.send(["set", "hdr-compute-peak", activePQEDR ? "no" : "yes"]) }
        applyVideoShaderChain()
        updateNativeAppleHDREngine()
    }

    private func applyVideoShaderChain() {
        let output = DisplaySync.resolveOutput(for: surface.window?.screen ?? NSApp.mainWindow?.screen)
        var paths = [String]()
        if dv5ShaderActive, let shader = Self.dvProfile5ShaderPath() { paths.append(shader) }
        if defaults.bool(forKey: "enableCinemaUpscaling") {
            if let shader = CinemaShaderCatalog.cflChromaShaderPath() { paths.append(shader) }
            if let shader = CinemaShaderCatalog.ssimDownscalerShaderPath() { paths.append(shader) }
            if let shader = CinemaShaderCatalog.cinemaUpscalerShaderPath() { paths.append(shader) }
        }
        if paths != lastShaderPaths {
            surface.send(["change-list", "glsl-shaders", "clr"])
            for path in paths { surface.send(["change-list", "glsl-shaders", "append", path]) }
            lastShaderPaths = paths
        }
        activeShaderSummary = defaults.bool(forKey: "enableCinemaUpscaling") ? "Cinema Scaling" : ""
        let lut = CinemaShaderCatalog.lutPath(for: output.displayID)
        if lut != activeLUTPath { activeLUTPath = lut; surface.send(["set", "lut", lut ?? ""]) }
        let width = Int32(surface.read("video-params/w")) ?? 0
        let height = Int32(surface.read("video-params/h")) ?? 0
        let upscale = defaults.bool(forKey: "enableCinemaUpscaling") && width > 0 && height > 0 && Int(width) < output.pixelWidth
        if upscale != metalFXActive { metalFXActive = upscale; surface.setMetalFX(enabled: upscale, sourceWidth: width, sourceHeight: height) }
    }

    private func updateNativeAppleHDREngine() {
        let profile = dynamicHDRProfile
        let dynamic = profile?.hasHDR10Plus == true || profile?.hasDV_RPU == true
        let shouldUse = (defaults.object(forKey: "enableNativeAppleHDR") as? Bool ?? true) && dynamic && (activePQEDR || activeHLGEDR) && film.url.isFileURL && !film.isBluRayDisc && !inPiP && !inAirPlayVideo && abs(speed - 1) < 0.01 && !nativeHDRFailed && !cropped && !currentTrackUsesMpvSubRenderer && subPlacementMode != "speaker"
        if !shouldUse {
            if nativeAppleHDRActive { nativeHDR.stop(); nativeAppleHDRActive = false }
            return
        }
        guard !nativeAppleHDRActive, started, !finished else { return }
        nativeAppleHDRActive = nativeHDR.start(mediaPath: primaryMediaPath, isDolbyVision: profile?.hasDV_RPU == true, displayInfo: profile?.displayInfo, contentInfo: profile?.contentInfo, startSeconds: time, paused: paused) { [weak self] in
            Task { @MainActor in self?.nativeHDRFailed = true; self?.nativeAppleHDRActive = false; self?.nativeHDR.stop() }
        }
        if nativeAppleHDRActive { nativeHDR.setFillFrame(fillFrame) } else { nativeHDRFailed = true }
    }

    private func checkBlackScreenWatchdog() {
        guard !ready, !hwdecFallbackTried, let loadedAt,
              Date().timeIntervalSince(loadedAt) >= 4.0 else { return }
        let hasVideo = (Int(surface.read("video-params/w")) ?? 0) > 0 || !surface.read("vid").isEmpty
        guard hasVideo else { return }
        hwdecFallbackTried = true
        surface.send(["set", "hwdec", "no"])
    }

    private func updateSleepAssertion(active: Bool) {
        if active && sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiatedAllowingIdleSystemSleep],
                reason: "Defuse cinema playback"
            )
        } else if !active, let token = sleepActivity {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivity = nil
        }
    }

    func updateAmbient(brightness: Double, spread: Double) {
        surface.setAmbientEnabled(!inPiP && !fillFrame && ambientEnabled, brightness: brightness, spread: spread)
    }

    func toggleAmbient(brightness: Double, spread: Double) {
        ambientEnabled.toggle()
        surface.setAmbientEnabled(!inPiP && !fillFrame && ambientEnabled, brightness: brightness, spread: spread)
    }

    func toggleSubtitleVisibility() {
        subsVisible.toggle()
        if !subsVisible { subtitleText = "" }
        syncNativeSubVisibility()
        updateSpeakerTracking()
    }

    func cycleSubtitleTrack() {
        let subTracks = tracks.filter { $0.kind == "sub" }
        guard !subTracks.isEmpty else { return }
        if !subsVisible || captions == "no" || captions.isEmpty {
            choose("sid", subTracks[0].id)
        } else if let idx = subTracks.firstIndex(where: { $0.id == captions }), idx + 1 < subTracks.count {
            choose("sid", subTracks[idx + 1].id)
        } else {
            choose("sid", "no")
        }
    }

    func cycleAudioTrack() {
        let audioTracks = tracks.filter { $0.kind == "audio" }
        guard audioTracks.count > 1 else { return }
        let nextIndex = (audioTracks.firstIndex(where: { $0.id == audio }).map { $0 + 1 } ?? 0) % audioTracks.count
        choose("aid", audioTracks[nextIndex].id)
    }

    private func syncNativeSubVisibility() {
        let hasActiveSub = subsVisible && captions != "no" && !captions.isEmpty
        let showInMpv = hasActiveSub && (currentTrackUsesMpvSubRenderer || inPiP)
        surface.send(["set", "sub-visibility", showInMpv ? "yes" : "no"])
        if showInMpv && !subtitleText.isEmpty {
            subtitleText = ""
        }
    }

    private func tick() {
        while true {
            let event = surface.poll()
            if event.isEmpty { break }
            switch event {
            case "file-loaded":
                inspectMpvTier3Capabilities()
                loadedAt = Date()
                chapters = (Int(surface.read("chapters")) ?? 0) > 0
                refreshChapters()
                if let subtitle {
                    subsVisible = true
                    surface.send(["sub-add", subtitle.path, "select"])
                }
                refreshTracks()
                applyPreferredAudio()
                applySavedSubtitleAndAudioDelay()
                applyMpvSubtitleStyle()
                syncNativeSubVisibility()
                maybeAutoFetchMissingSubtitles()
                readVideoAspect()
                checkDolbyVisionProfile5()
                startDynamicHDRAnalysis()
                updateSpeakerTracking()
            case "tracks-changed", "track-switched":
                refreshTracks()
                syncNativeSubVisibility()
                updateNativeAppleHDREngine()
                updateSpeakerTracking()
                updateSpatialAudioState(forceRestart: true)
                updateAudiophileDAC()
                maybeAutoSync()
                if showSpecs { refreshSpecs() }
            case "video-reconfig":
                checkHardwareDecodeFastPath()
                readVideoAspect()
                checkDolbyVisionProfile5()
                if showSpecs { refreshSpecs() }
            case "playback-restart":
                if !started {
                    started = true
                    readTime()
                    updateSleepAssertion(active: true)
                    report("start", percent)
                    startLoudnessAnalysis()
                }
                if !ready { ready = true }
                checkHardwareDecodeFastPath()
                applyAudioFilterChain()
                readVideoAspect()
                checkDolbyVisionProfile5()
                updateSpatialAudioState()
                updateAudiophileDAC()
                updateSpeakerTracking()
                maybeAutoSync()
                if showSpecs { refreshSpecs() }
            case "eof":
                if sleepAtEndOfTitle {
                    sleepAtEndOfTitle = false
                    sleepTimerLabel = ""
                    close(completed: false)
                } else {
                    close(completed: true)
                }
                return
            case "error": close(error: true); return
            default: break
            }
        }
        checkBlackScreenWatchdog()
        guard started else { return }
        if inAirPlayVideo {
            if Date().timeIntervalSince(savedAt) >= 3 {
                savedAt = Date()
                nowPlaying.update(time: time, duration: duration, paused: paused)
                report("progress", percent)
            }
            return
        }
        readTime()
        readVideoAspect()
        if !debandChecked { checkAutoDeband() }
        if !refreshSynced { checkRefreshRate() }
        if !segmentsLoaded && duration > 30 { loadSkipSegments() }
        if !letterboxStarted && !letterboxVerified && duration > 0 { checkLetterbox() }
        if !prewarmStarted && duration > 15 && film.url.isFileURL {
            prewarmStarted = true
            let f = film
            let dur = duration
            let inset = cropInset
            let h = cropHeight
            prewarmTask = Task(priority: .utility) {
                await ThumbnailPreviewer.shared.prewarm(for: f, duration: dur, cropInset: inset, cropHeight: h)
            }
        }
        let isPaused = surface.read("pause") == "yes"
        if isPaused != paused {
            paused = isPaused
            if nativeAppleHDRActive { nativeHDR.setPaused(paused, at: time) }
            updateSleepAssertion(active: !paused)
            updateSpeakerTracking()
            if spatialAudioActive {
                spatialAudio.setPaused(paused, at: max(0, time - audioDelay))
            }
            nowPlaying.update(time: time, duration: duration, paused: paused)
            pipController.update(paused: paused, aspect: videoAspect)
            report(paused ? "pause" : "start", percent)
        }
        if spatialAudioActive {
            spatialAudio.syncToVideoTime(max(0, time - audioDelay), paused: paused)
        }
        if nativeAppleHDRActive { nativeHDR.syncToMasterClock(time, paused: paused) }
        updateDynamicHDRForCurrentTime()
        if Date().timeIntervalSince(savedAt) >= 3 {
            savedAt = Date()
            nowPlaying.update(time: time, duration: duration, paused: paused)
            report("progress", percent)
        }
        let format = surface.read("audio-out-params/format")
        if !format.isEmpty && bitstream != format.contains("spdif") {
            bitstream = format.contains("spdif")
            if showSpecs { refreshSpecs() }
        }

        if subsVisible && !currentTrackUsesMpvSubRenderer && captions != "no" && !captions.isEmpty {
            let text = surface.read("sub-text").trimmingCharacters(in: .whitespacesAndNewlines)
            if text != subtitleText { subtitleText = text }
        } else if !subtitleText.isEmpty {
            subtitleText = ""
        }

        if secondaryCaptions != "no" && !secondaryCaptions.isEmpty {
            let secText = surface.read("secondary-sub-text").trimmingCharacters(in: .whitespacesAndNewlines)
            if secText != secondarySubtitleText { secondarySubtitleText = secText }
        } else if !secondarySubtitleText.isEmpty {
            secondarySubtitleText = ""
        }

        if defaults.bool(forKey: "autoSkipIntro"),
           let seg = activeSegment,
           (seg.kind == .intro || seg.kind == .recap),
           !autoSkippedSegments.contains(seg.id) {
            autoSkippedSegments.insert(seg.id)
            dismissedSegments.insert(seg.id)
            seek(to: seg.end)
            showSyncStatus(seg.kind == .recap ? "Auto-skipped recap" : "Auto-skipped intro")
        }
    }

    private func loadSkipSegments() {
        segmentsLoaded = true
        let matchID = match?.id
        let isMovie = film.episode == nil
        let season = film.season
        let episode = film.episode
        let chs = chapterMarks
        let dur = duration
        segmentTask = Task(priority: .utility) { [weak self] in
            var imdbID: String?
            if let matchID {
                if let cached = RatingLookup.cached(id: matchID, movie: isMovie)?.scores.imdbID {
                    imdbID = cached
                } else {
                    imdbID = await RatingLookup.ratings(id: matchID, movie: isMovie).imdbID
                }
            }
            let list = await SegmentLookup.fetch(imdbID: imdbID, tmdbID: matchID,
                                                 season: season, episode: episode,
                                                 chapters: chs, duration: dur)
            guard let self, !Task.isCancelled, !finished else { return }
            segments = list
        }
    }

    private func refreshChapters() {
        let count = Int(surface.read("chapter-list/count")) ?? 0
        var marks = [ChapterMark]()
        for i in 0..<count {
            let t = Double(surface.read("chapter-list/\(i)/time")) ?? 0
            let title = surface.read("chapter-list/\(i)/title")
            marks.append(ChapterMark(id: i, title: title, time: t))
        }
        if marks.isEmpty, let bdChapters = activeBluRayTitle?.chapters, !bdChapters.isEmpty {
            marks = bdChapters.enumerated().map { idx, t in
                ChapterMark(id: idx, title: "Chapter \(idx + 1)", time: t)
            }
        }
        chapterMarks = marks
        chapters = !marks.isEmpty
    }

    private func checkAutoDeband() {
        let fmt = surface.read("video-params/pixelformat").lowercased()
        guard !fmt.isEmpty else { return }
        debandChecked = true
        let highBitDepth = fmt.contains("10") || fmt.contains("12") || fmt.contains("16") || fmt.contains("p010")
        let isAnimation = (match?.genreNames ?? []).contains { $0.caseInsensitiveCompare("Animation") == .orderedSame }
        if !highBitDepth {
            surface.send(["set", "deband", "yes"])
            surface.send(["set", "deband-iterations", isAnimation ? "3" : "2"])
            surface.send(["set", "deband-threshold", isAnimation ? "42" : "32"])
            surface.send(["set", "deband-range", isAnimation ? "20" : "16"])
            surface.send(["set", "deband-grain", isAnimation ? "6" : "14"])
        }
    }

    private func checkRefreshRate() {
        guard defaults.object(forKey: "matchRefreshRate") as? Bool ?? true else { refreshSynced = true; return }
        let fps = Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0
        guard fps >= 20 else { return }
        refreshSynced = true
        let win = surface.window ?? NSApp.mainWindow
        let fullScreen = win?.styleMask.contains(.fullScreen) ?? false
        let exactMultiple = displaySync.match(fps: fps, on: win?.screen, fullScreen: fullScreen)
        applySmartCadencePacing(exactRefreshMatched: exactMultiple)
    }

    /// When a display/projector cannot lock to a 24p multiple (e.g. 60 Hz 1920×1200 Epson 710Ui),
    /// automatically engages judder-free `oversample` frame pacing (zero soap-opera blur) when not bitstreaming.
    private func applySmartCadencePacing(exactRefreshMatched: Bool) {
        let userSmoothing = defaults.bool(forKey: "motionSmoothing")
        let matchEnabled = defaults.object(forKey: "matchRefreshRate") as? Bool ?? true
        let needOversample = matchEnabled && !exactRefreshMatched && !userSmoothing && !bitstream
        autoCadencePacingActive = needOversample
        if userSmoothing {
            surface.send(["set", "interpolation", "yes"])
            surface.send(["set", "tscale", "oversample"])
        } else if needOversample {
            surface.send(["set", "video-sync", "display-resample"])
            surface.send(["set", "interpolation", "yes"])
            surface.send(["set", "tscale", "oversample"])
        } else {
            surface.send(["set", "interpolation", "no"])
        }
    }


    func updateDisplayEffects() {
        let win = surface.window ?? NSApp.mainWindow
        let blackout = defaults.object(forKey: "blackoutOtherScreens") as? Bool ?? true
        screenBlackout.update(enabled: blackout, activeWindow: win)
        if defaults.object(forKey: "matchRefreshRate") as? Bool ?? true {
            let fps = Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0
            if fps >= 20 {
                let fullScreen = win?.styleMask.contains(.fullScreen) ?? false
                let exact = displaySync.match(fps: fps, on: win?.screen, fullScreen: fullScreen)
                applySmartCadencePacing(exactRefreshMatched: exact)
            }
        }
        checkDolbyVisionProfile5(forceMasteringUpdate: true)
        if showSpecs { refreshSpecs() }
    }

    private var showMemoryKey: String? {
        guard film.episode != nil else { return nil }
        return film.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: - Persistent Per-Track Subtitle Delay Helpers

    private func storedSubDelayMap() -> [String: Double] {
        defaults.dictionary(forKey: "subdelaymap." + film.key) as? [String: Double] ?? [:]
    }

    private func saveSubDelay(_ value: Double, for trackID: String) {
        guard !trackID.isEmpty, trackID != "no" else { return }
        var map = storedSubDelayMap()
        if abs(value) >= 0.01 {
            map[trackID] = value
            defaults.set(value, forKey: "subdelay." + film.key)
        } else {
            map.removeValue(forKey: trackID)
            defaults.removeObject(forKey: "subdelay." + film.key)
        }
        if map.isEmpty {
            defaults.removeObject(forKey: "subdelaymap." + film.key)
        } else {
            defaults.set(map, forKey: "subdelaymap." + film.key)
        }
    }

    private func applyStoredSubDelay(for trackID: String) {
        guard !trackID.isEmpty, trackID != "no" else {
            subDelay = 0
            surface.send(["set", "sub-delay", "0"])
            return
        }
        let map = storedSubDelayMap()
        let saved: Double
        if let perTrack = map[trackID] {
            saved = perTrack
        } else {
            let legacy = defaults.double(forKey: "subdelay." + film.key)
            let legacySub = defaults.string(forKey: "sub." + film.key)
            saved = (legacySub == nil || legacySub == trackID) ? legacy : 0
        }
        subDelay = abs(saved) >= 0.01 ? saved : 0
        surface.send(["set", "sub-delay", String(format: "%.2f", subDelay)])
        if abs(subDelay) >= 0.01 {
            syncedTrack = trackID
        }
    }

    private func applyPreferredAudio() {
        guard !audioPreferenceApplied else { return }
        let audioTracks = tracks.filter { $0.kind == "audio" }
        guard !audioTracks.isEmpty else { return }
        audioPreferenceApplied = true

        if let saved = defaults.string(forKey: "audio." + film.key),
           audioTracks.contains(where: { $0.id == saved }) {
            if audio != saved {
                surface.send(["set", "aid", saved])
                audio = saved
            }
            return
        }

        if let showKey = showMemoryKey,
           let savedShowLang = defaults.string(forKey: "showAudioLang." + showKey),
           !savedShowLang.isEmpty,
           let matched = audioTracks.first(where: {
               $0.lang.lowercased() == savedShowLang && !$0.rawTitle.lowercased().contains("commentary")
           }) {
            if audio != matched.id {
                surface.send(["set", "aid", matched.id])
                audio = matched.id
            }
            return
        }

        let prefs = preferredLanguages(forKey: "audioLanguage")
        guard !prefs.isEmpty else { return }
        func matches(_ track: Track) -> Bool {
            let lang = track.lang.lowercased()
            let title = track.rawTitle.lowercased()
            if !lang.isEmpty {
                let base = lang.split(separator: "-").first.map(String.init) ?? lang
                if prefs.contains(lang) || prefs.contains(base) { return true }
            }
            if prefs.contains("eng") || prefs.contains("en") {
                if title.contains("english") { return true }
            }
            return false
        }
        let nonCommentary = audioTracks.filter { !$0.rawTitle.lowercased().contains("commentary") }
        let chosen = nonCommentary.first(where: matches) ?? audioTracks.first(where: matches)
        if let chosen, chosen.id != audio {
            surface.send(["set", "aid", chosen.id])
            audio = chosen.id
        }
    }

    private func applySavedSubtitleAndAudioDelay() {
        let savedAudioDelay: Double
        if defaults.object(forKey: "audiodelay." + film.key) != nil {
            savedAudioDelay = defaults.double(forKey: "audiodelay." + film.key)
        } else if let uid = resolvedAudioDevice?.uid {
            savedAudioDelay = defaults.double(forKey: "deviceAudioDelay." + uid)
        } else {
            savedAudioDelay = 0
        }
        if abs(savedAudioDelay) >= 0.005 {
            audioDelay = savedAudioDelay
            surface.send(["set", "audio-delay", String(format: "%.3f", savedAudioDelay)])
        }
        if subtitle == nil, let savedSub = defaults.string(forKey: "sub." + film.key) {
            if savedSub == "no" {
                subsVisible = false
                surface.send(["set", "sid", "no"])
                captions = "no"
            } else if tracks.contains(where: { $0.kind == "sub" && $0.id == savedSub }) {
                subsVisible = true
                surface.send(["set", "sid", savedSub])
                captions = savedSub
            }
        } else if subtitle == nil,
                  let showKey = showMemoryKey,
                  let savedShowSub = defaults.string(forKey: "showSubLang." + showKey) {
            if savedShowSub == "no" {
                subsVisible = false
                surface.send(["set", "sid", "no"])
                captions = "no"
            } else if let matched = tracks.first(where: {
                $0.kind == "sub" && $0.lang.lowercased() == savedShowSub && !$0.isForced
            }) {
                subsVisible = true
                surface.send(["set", "sid", matched.id])
                captions = matched.id
            }
        } else if subtitle == nil && !subsVisible {
            let prefs = preferredLanguages(forKey: "language")
            if let forced = tracks.first(where: { track in
                guard track.kind == "sub" && track.isForced else { return false }
                let l = track.lang.lowercased()
                let base = l.split(separator: "-").first.map(String.init) ?? l
                return prefs.contains(l) || prefs.contains(base)
            }) {
                subsVisible = true
                surface.send(["set", "sid", forced.id])
                captions = forced.id
            }
        }
        applyStoredSubDelay(for: captions)
    }

    private func readVideoAspect() {
        if let ar = Double(surface.read("video-out-params/aspect")), ar > 0.2 {
            if abs(ar - videoAspect) > 0.005 {
                videoAspect = ar
                pipController.update(paused: paused, aspect: ar)
            }
            return
        }
        if let dw = Double(surface.read("video-out-params/dw")),
           let dh = Double(surface.read("video-out-params/dh")), dw > 0, dh > 0 {
            let ar = dw / dh
            if abs(ar - videoAspect) > 0.005 {
                videoAspect = ar
                pipController.update(paused: paused, aspect: ar)
            }
        }
    }

    private func applyCropFilter(width: Int, height: Int, inset: Int) {
        surface.send(["set", "video-crop", "\(width)x\(height - 2 * inset)+0+\(inset)"])
        cropHeight = height
        cropInset = inset
        cropped = true
    }

    private func checkLetterbox() {
        guard film.url.isFileURL, !defaults.bool(forKey: "keepBlackBars") else { letterboxStarted = true; return }
        let width = preCroppedWidth ?? Int(surface.read("video-dec-params/w")) ?? Int(surface.read("video-params/w")) ?? 0
        let height = preCroppedHeight ?? Int(surface.read("video-dec-params/h")) ?? Int(surface.read("video-params/h")) ?? 0
        guard width >= 160, height >= 120 else { return }
        let index = Int(surface.read("current-tracks/video/ff-index"))
        letterboxStarted = true
        let currentFilm = film
        let length = duration
        letterboxTask = Task(priority: .background) { [weak self] in
            let verified = await Letterbox.shared.verifyInset(for: currentFilm, stream: index, width: width, height: height, duration: length)
            guard let self, !Task.isCancelled, !finished, !defaults.bool(forKey: "keepBlackBars") else { return }
            letterboxVerified = true
            if verified > 0 && verified <= height / 4 {
                if !cropped || abs(verified - preCroppedInset) > 2 {
                    preCroppedWidth = width
                    preCroppedInset = verified
                    applyCropFilter(width: width, height: height, inset: verified)
                    let f = film
                    let dur = duration
                    Task(priority: .utility) {
                        await ThumbnailPreviewer.shared.prewarm(for: f, duration: dur, cropInset: verified, cropHeight: height)
                    }
                }
            } else if cropped {
                restoreFrame()
            }
        }
    }

    func restoreFrame() {
        guard cropped else { return }
        surface.send(["set", "video-crop", ""])
        cropInset = 0
        cropped = false
    }

    private func readTime() {
        if let seconds = Double(surface.read("time-pos")), seconds.isFinite {
            if let pending = pendingSeek {
                if abs(seconds - pending.target) < 2.5 || Date() > pending.until {
                    pendingSeek = nil
                    if seconds != time { time = seconds }
                }
            } else if seconds != time {
                time = seconds
            }
        }
        if let total = Double(surface.read("duration")), total.isFinite, total != duration {
            duration = total
            if total > 0 && defaults.double(forKey: "duration." + film.key) <= 0 {
                defaults.set(total, forKey: "duration." + film.key)
            }
        }
    }

    private func refreshTracks() {
        var list = [Track]()
        for index in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let key = "track-list/\(index)/"
            let kind = surface.read(key + "type")
            guard kind == "audio" || kind == "sub" else { continue }
            let id = surface.read(key + "id")
            let lang = surface.read(key + "lang")
            let rawTitle = surface.read(key + "title")
            let codec = surface.read(key + "codec")
            let channels = Int(surface.read(key + "demux-channel-count")) ?? 0
            let forced = surface.read(key + "forced") == "yes"
            let isImage = surface.read(key + "image") == "yes"
            let label = kind == "audio"
                ? TrackFormatter.audioLabel(lang: lang, title: rawTitle, codec: codec, channels: channels, fallbackID: id)
                : TrackFormatter.subtitleLabel(lang: lang, title: rawTitle, forced: forced, fallbackID: id)
            list.append(Track(id: id, title: label, kind: kind, lang: lang, rawTitle: rawTitle, codec: codec, isImage: isImage, isForced: forced))
        }
        tracks = list
        audio = surface.read("aid")
        captions = surface.read("sid")
        if let delay = Double(surface.read("sub-delay")) { subDelay = delay }
    }

    func choose(_ property: String, _ id: String) {
        surface.send(["set", property, id])
        if property == "aid" {
            audio = id
            defaults.set(id, forKey: "audio." + film.key)
            if let showKey = showMemoryKey,
               let lang = tracks.first(where: { $0.kind == "audio" && $0.id == id })?.lang.lowercased(),
               !lang.isEmpty {
                defaults.set(lang, forKey: "showAudioLang." + showKey)
            }
            updateSpatialAudioState(forceRestart: true)
            updateAudiophileDAC()
            if showSpecs { refreshSpecs() }
        } else {
            captions = id
            defaults.set(id, forKey: "sub." + film.key)
            if let showKey = showMemoryKey {
                if id == "no" || id.isEmpty {
                    defaults.set("no", forKey: "showSubLang." + showKey)
                } else if let lang = tracks.first(where: { $0.kind == "sub" && $0.id == id })?.lang.lowercased(),
                          !lang.isEmpty {
                    defaults.set(lang, forKey: "showSubLang." + showKey)
                }
            }
            subsVisible = (id != "no" && !id.isEmpty)
            if !subsVisible { subtitleText = "" }
            syncedTrack = nil
            // Restore any previously saved delay for this specific subtitle track instead of wiping it.
            applyStoredSubDelay(for: id)
            syncNativeSubVisibility()
            updateSpeakerTracking()
        }
    }

    func adjustVolume(by delta: Double) {
        guard !bitstream else { return }
        let next = min(100, max(0, (volume + delta).rounded()))
        guard abs(next - volume) >= 1 else { return }
        setVolume(next)
        showSyncStatus("Volume \(Int(next))%")
    }

    func nudgeSeek(by delta: Double) {
        if inAirPlayVideo {
            seek(to: time + delta)
        } else {
            surface.send(["seek", String(delta)])
        }
        let sign = delta >= 0 ? "+" : ""
        showSyncStatus("\(sign)\(Int(delta))s")
    }

    func adjustSubDelay(by delta: Double) {
        subDelay = ((subDelay + delta) * 100).rounded() / 100
        saveSubDelay(subDelay, for: captions)
        // Lock manual timing adjustments so background auto-sync never overwrites them later.
        if !captions.isEmpty && captions != "no" {
            syncedTrack = captions
            markTrackSyncCached(captions)
        }
        surface.send(["set", "sub-delay", String(format: "%.2f", subDelay)])
    }

    func resetSubDelay() {
        subDelay = 0
        saveSubDelay(0, for: captions)
        surface.send(["set", "sub-delay", "0"])
    }

    private func showSyncStatus(_ text: String) {
        statusTask?.cancel()
        syncStatus = text
        statusTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.syncStatus = "" }
        }
    }

    /// Persistent cache of subtitle tracks already verified by auto-sync (or manually adjusted)
    /// for this film so reopening a movie never repeats the background sync check.
    private func isTrackSyncCached(_ trackID: String) -> Bool {
        let cached = defaults.stringArray(forKey: "subsynced." + film.key) ?? []
        return cached.contains(trackID)
    }

    private func markTrackSyncCached(_ trackID: String) {
        var cached = defaults.stringArray(forKey: "subsynced." + film.key) ?? []
        if !cached.contains(trackID) {
            cached.append(trackID)
            defaults.set(cached, forKey: "subsynced." + film.key)
        }
    }

    private func maybeAutoSync() {
        guard started, duration > 45, film.url.isFileURL,
              !defaults.bool(forKey: "disableAutoSyncSubs"),
              subsVisible, !captions.isEmpty, captions != "no",
              captions != syncedTrack,
              !isTrackSyncCached(captions) else { return }
        syncSubtitles(automatic: true)
    }

    func syncSubtitles(automatic: Bool = false) {
        guard film.url.isFileURL, !captions.isEmpty, captions != "no" else { return }
        var subPath: String?
        var subFFIndex: Int?
        var audioFFIndex: Int?
        var isImageSub = false

        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let key = "track-list/\(i)/"
            let kind = surface.read(key + "type")
            let selected = surface.read(key + "selected") == "yes"
            if kind == "audio" && selected {
                audioFFIndex = Int(surface.read(key + "ff-index"))
            } else if kind == "sub" && selected {
                isImageSub = surface.read(key + "image") == "yes"
                let ext = surface.read(key + "external-filename")
                if !ext.isEmpty { subPath = ext }
                else { subFFIndex = Int(surface.read(key + "ff-index")) }
            }
        }
        guard !isImageSub, subPath != nil || subFFIndex != nil else {
            if !automatic { showSyncStatus("Auto-sync supports text subtitles (SRT/ASS/VTT).") }
            return
        }

        let trackID = captions
        syncedTrack = trackID
        syncTask?.cancel()
        // Automatic background sync stays completely silent unless it actually finds and fixes an offset.
        if !automatic {
            syncing = true
            syncStatus = "Syncing subtitles to dialogue…"
        }
        let mediaPath = primaryMediaPath
        let total = duration

        syncTask = Task(priority: .utility) { [weak self] in
            let delay = await SubtitleSync.shared.estimateDelay(
                mediaPath: mediaPath, audioFFIndex: audioFFIndex,
                subtitlePath: subPath, subtitleFFIndex: subFFIndex, duration: total
            )
            guard let self, !Task.isCancelled, !finished, captions == trackID else { return }
            syncing = false
            markTrackSyncCached(trackID)
            if let delay {
                if abs(delay) >= 0.25 {
                    let rounded = (delay * 10).rounded() / 10
                    subDelay = rounded
                    saveSubDelay(rounded, for: trackID)
                    surface.send(["set", "sub-delay", String(format: "%.1f", rounded)])
                    showSyncStatus(String(format: "Subtitles synced (%+.1f s)", rounded))
                } else if !automatic {
                    showSyncStatus("Subtitles are already in sync")
                }
            } else if !automatic {
                showSyncStatus("Could not lock onto dialogue")
            }
        }
    }

    func addSubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt", "ass", "ssa", "vtt", "sub", "idx", "sup"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url {
            loadExternalSubtitle(url)
        }
    }

    func close(completed: Bool = false, error: Bool = false) {
        guard !finished else { return }
        finished = true
        routeMonitor.stop()
        routeChangeTask?.cancel()
        dynamicHDRTask?.cancel()
        dacTask?.cancel()
        airPlay.stop()
        inAirPlayVideo = false
        airPlayModeLabel = ""
        spatialAudio.stop()
        spatialAudioMode = .none
        dacController.release()
        dacStatus = ""
        speakerTask?.cancel()
        surface.setSpeakerTrackingEnabled(false)
        Task { await AudioSpeechEnvelope.shared.reset(); await NativeMFCCExtractor.shared.reset() }
        loudnessTask?.cancel()
        hdmiChannelLayout.restore()
        nativeHDR.stop()
        pipController.exit()
        if pinnedOnTop {
            pinnedOnTop = false
            (surface.window ?? NSApp.mainWindow)?.level = .normal
        }
        sleepTimerTask?.cancel()
        whatDidTheySayTask?.cancel()
        letterboxTask?.cancel()
        segmentTask?.cancel()
        onlineSubTask?.cancel()
        autoSubTask?.cancel()
        prewarmTask?.cancel()
        shazamTask?.cancel()
        syncTask?.cancel()
        statusTask?.cancel()
        updateSleepAssertion(active: false)
        nowPlaying.detach()
        screenBlackout.clear()
        displaySync.restore()
        let position = completed ? 100 : percent
        surface.shutdown()
        if error { report("error", position) }
        else if started { report("stop", position) }
        else { report("cancel", position) }
    }
}

/// Liquid-amber playback timeline scrubber with Apple's native Liquid Glass capsule thumb,
/// chapter ticks, A-B loop range highlight, and hover preview reporting.
private struct LiquidScrubber: View {
    let value: Double
    let duration: Double
    let chapters: [ChapterMark]
    var loopA: Double? = nil
    var loopB: Double? = nil
    @Binding var drag: Double?
    @Binding var hoverPreview: (time: Double, fraction: CGFloat)?
    let onCommit: (Double) -> Void

    @State private var hovering = false

    private var shown: Double { drag ?? value }
    private var fraction: CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, shown / duration)))
    }

    @ViewBuilder
    private func chapterTicks(width: CGFloat, trackH: CGFloat) -> some View {
        if duration > 0 && !chapters.isEmpty {
            ForEach(Array(chapters.dropFirst())) { mark in
                let ratio = min(1.0, max(0.0, mark.time / duration))
                let cx = CGFloat(ratio) * width
                Rectangle()
                    .fill(Color.black.opacity(0.65))
                    .frame(width: 1.5, height: trackH)
                    .position(x: cx, y: trackH / 2)
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let pill = Capsule()
            let dragging = drag != nil
            let active = hovering || dragging
            let trackH: CGFloat = active ? 8 : 6
            let thumbW: CGFloat = 28
            let usable = max(1, w - thumbW)
            let thumbX = thumbW / 2 + usable * fraction
            let fillW = max(trackH, thumbX)

            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    pill.fill(Color.white.opacity(active ? 0.22 : 0.16))
                    if let a = loopA, duration > 0 {
                        let startFrac = CGFloat(min(1, max(0, a / duration)))
                        let endFrac = CGFloat(min(1, max(Double(startFrac), (loopB ?? max(a, shown)) / duration)))
                        Rectangle()
                            .fill(Color.cyan.opacity(0.45))
                            .frame(width: max(3, (endFrac - startFrac) * w))
                            .offset(x: startFrac * w)
                    }
                    if fillW > 0 {
                        LiquidFill()
                            .frame(width: fillW)
                            .shadow(color: amber.opacity(0.55), radius: 5, x: 1)
                    }
                    chapterTicks(width: w, trackH: trackH)
                }
                .frame(height: trackH)
                .clipShape(pill)
                .overlay(pill.strokeBorder(.white.opacity(active ? 0.30 : 0.14), lineWidth: 0.75))

                AppleSliderThumb(dragging: dragging, hovering: hovering, compact: true)
                    .position(x: thumbX, y: geo.size.height / 2)
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    hovering = true
                    let frac = CGFloat(min(1, max(0, (loc.x - thumbW / 2) / usable)))
                    hoverPreview = (Double(frac) * duration, frac)
                case .ended:
                    hovering = false
                    if drag == nil { hoverPreview = nil }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let frac = CGFloat(min(1, max(0, (gesture.location.x - thumbW / 2) / usable)))
                        let target = Double(frac) * duration
                        drag = target
                        hoverPreview = (target, frac)
                    }
                    .onEnded { gesture in
                        let frac = CGFloat(min(1, max(0, (gesture.location.x - thumbW / 2) / usable)))
                        let target = Double(frac) * duration
                        drag = nil
                        if !hovering { hoverPreview = nil }
                        onCommit(target)
                    }
            )
            .animation(.easeOut(duration: 0.12), value: active)
        }
        .frame(height: 22)
    }
}

/// Floating scrubbing preview card rendered above the glass HUD pill so it is never clipped or hidden underneath.
private struct ScrubPreviewCard: View {
    let film: Film
    let time: Double
    let cropInset: Int
    let cropHeight: Int
    let chapter: String?

    @State private var image: NSImage?

    private var bucket: Int { max(0, Int((time / 5.0).rounded()) * 5) }

    private func formatClock(_ s: Double) -> String {
        let secs = max(0, Int(s))
        return secs >= 3600
            ? String(format: "%d:%02d:%02d", secs / 3600, secs / 60 % 60, secs % 60)
            : String(format: "%d:%02d", secs / 60, secs % 60)
    }

    var body: some View {
        let cardW: CGFloat = 192
        let isLocal = film.url.isFileURL
        VStack(spacing: 5) {
            if isLocal {
                ZStack {
                    Color.black.opacity(0.85)
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: cardW, maxHeight: 112)
                    } else {
                        DefuseLoader(size: 24)
                            .frame(width: cardW, height: 96)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.75), radius: 14, y: 5)
            }

            Text(chapter.map { "\(formatClock(time)) · \($0)" } ?? formatClock(time))
                .font(.caption.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .glassEffect(.regular, in: Capsule())
                .frame(maxWidth: cardW + 32)
        }
        .fixedSize()
        .allowsHitTesting(false)
        .task(id: "\(bucket)-\(cropInset)") {
            guard isLocal else { return }
            if let data = await ThumbnailPreviewer.shared.thumbnail(
                for: film, at: Double(bucket), cropInset: cropInset, cropHeight: cropHeight
            ), !Task.isCancelled {
                image = NSImage(data: data)
            }
        }
    }
}

/// Liquid-filled action pill for Skip Intro / Recap / Credits and Next Episode countdowns.
private struct LiquidActionPill: View {
    let label: String
    let systemImage: String
    let progress: Double
    let action: () -> Void
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        let pill = Capsule()
        let clamped = CGFloat(min(1, max(0, progress)))
        HStack(spacing: 6) {
            Button(action: action) {
                Label(label, systemImage: systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                amber.opacity(0.18)
                                if clamped > 0.005 {
                                    LiquidFill(leadingGlow: clamped < 0.98)
                                        .frame(width: max(12, geo.size.width * clamped))
                                        .shadow(color: amber.opacity(0.55), radius: 6, x: 2)
                                        .animation(.linear(duration: 0.15), value: clamped)
                                }
                            }
                        }
                        .clipShape(pill)
                        .glassEffect(.regular, in: pill)
                        .overlay(pill.strokeBorder(.white.opacity(0.28), lineWidth: 0.75))
                    }
                    .contentShape(pill)
            }
            .buttonStyle(.plain)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 26, height: 26)
                        .glassEffect(.regular, in: Circle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        }
    }
}

/// Locked per-cue speaker subtitle anchor so text never wobbles mid-sentence while reading.
private struct PinnedSpeakerPlacement: Equatable {
    let center: CGPoint
    let maxWidth: CGFloat
    let estSize: CGSize
    let slot: Int
    let speakerID: Int
    let speakerCenter: CGPoint
}

struct Screening: View {
    @ObservedObject var player: Playback
    private var subSize: Int { player.subtitleFontSize }
    private var subPlacementMode: String { player.subPlacementMode }
    private var subBackdrop: Bool { player.subBackdrop }
    @AppStorage("ambientBrightness") private var ambientBrightness = 0.75
    @AppStorage("ambientSpread") private var ambientSpread = 0.95
    @AppStorage("autoplayNextEpisode") private var autoplayNextEpisode = true
    @State private var audioOpen = false
    @State private var ambientOpen = false
    @State private var subOpen = false
    @State private var chaptersOpen = false
    @State private var hudVisible = true
    @State private var controlsHovered = false
    @State private var popoverHovered = false
    @State private var pinchHandled = false
    @State private var lastCursor: CGPoint?
    @State private var hideTask: Task<Void, Never>?
    @State private var drag: Double?
    @State private var hoverPreview: (time: Double, fraction: CGFloat)?
    @State private var nextCountdown: Double = 0
    @State private var nextCountdownDismissed = false
    @State private var countdownTask: Task<Void, Never>?
    @State private var scrollMonitor: Any?
    @State private var keyMonitor: Any?
    @State private var spaceHoldTask: Task<Void, Never>?
    @State private var spaceDown = false
    @State private var spaceHoldSpeedActive = false
    @State private var preHoldSpeed = 1.0
    @State private var horizontalScrubActive = false
    @State private var containerSize: CGSize = .zero
    @State private var pinnedPlacement: PinnedSpeakerPlacement?
    @FocusState private var focused: Bool

    private var anyPopoverOpen: Bool { audioOpen || subOpen || ambientOpen || chaptersOpen }
    private var isHUDShown: Bool { hudVisible || player.paused || drag != nil }
    private var activeSubPosition: Double { subPlacementMode == "picture" ? player.subPosPicture : player.subPosScreen }

    private func dismissPopovers() {
        audioOpen = false
        subOpen = false
        ambientOpen = false
        chaptersOpen = false
        popoverHovered = false
    }

    private func setCursorHidden(_ hidden: Bool) {
        NSCursor.setHiddenUntilMouseMoves(hidden)
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        guard !player.paused, drag == nil, !controlsHovered, !popoverHovered else { return }
        hideTask = Task {
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            if !player.paused && drag == nil && !controlsHovered && !popoverHovered {
                dismissPopovers()
                withAnimation(.smooth(duration: 0.28)) { hudVisible = false }
                setCursorHidden(true)
            }
        }
    }

    private func showHUD() {
        setCursorHidden(false)
        if !hudVisible {
            withAnimation(.smooth(duration: 0.22)) { hudVisible = true }
        }
        scheduleAutoHide()
    }

    private func hideHUD() {
        hideTask?.cancel()
        dismissPopovers()
        withAnimation(.smooth(duration: 0.24)) { hudVisible = false }
        if !player.paused { setCursorHidden(true) }
    }

    private func clock(_ value: Double) -> String {
        let seconds = max(0, Int(value))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func command(_ symbol: String, _ label: String, _ args: [String]) -> some View {
        Button { player.surface.send(args) } label: { Image(systemName: symbol).frame(width: 28, height: 28) }
            .help(label).accessibilityLabel(label)
    }

    private var audioPopoverButton: some View {
        let audioTracks = player.tracks.filter { $0.kind == "audio" }
        let listHeight = min(CGFloat(max(1, audioTracks.count)) * 30, 190)
        return Button {
            subOpen = false
            ambientOpen = false
            chaptersOpen = false
            audioOpen.toggle()
        } label: {
            Image(systemName: "waveform").frame(width: 28, height: 28)
        }
        .help("Audio").accessibilityLabel("Audio")
        .popover(isPresented: $audioOpen) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Audio").font(.caption).foregroundStyle(.secondary)
                if audioTracks.isEmpty {
                    Text("No audio tracks").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(audioTracks) { track in
                                Button {
                                    player.choose("aid", track.id)
                                    audioOpen = false
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(track.title).lineLimit(1)
                                        Spacer()
                                        if player.audio == track.id {
                                            Image(systemName: "checkmark").foregroundStyle(.orange)
                                        }
                                    }
                                    .padding(.vertical, 3)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .frame(height: listHeight)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Audio Sync (Lip-Sync)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(abs(player.audioDelay) >= 0.005
                             ? String(format: "%+dms", Int((player.audioDelay * 1000).rounded()))
                             : "0ms")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    LiquidSlider(
                        value: Binding(
                            get: { player.audioDelay },
                            set: { val in player.setAudioDelay(val) }
                        ),
                        range: -0.50...0.50,
                        step: 0.025,
                        stops: [0.0]
                    )
                    HStack(spacing: 6) {
                        Button("-50ms") { player.adjustAudioDelay(by: -0.05) }
                        Button("Reset") { player.resetAudioDelay() }
                        Button("+50ms") { player.adjustAudioDelay(by: 0.05) }
                    }
                    .controlSize(.small)
                    if !player.currentAudioDeviceName.isEmpty && abs(player.audioDelay) >= 0.005 {
                        Button("Save default for \(player.currentAudioDeviceName)") {
                            player.saveAudioDelayForCurrentDevice()
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Playback Speed").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        ForEach(Playback.speedPresets, id: \.self) { rate in
                            let active = abs(player.speed - rate) < 0.01
                            Button(rate == 1.0 ? "1×" : String(format: "%g×", rate)) {
                                player.setSpeed(rate)
                            }
                            .buttonStyle(.bordered)
                            .tint(active ? .orange : .secondary)
                            .controlSize(.small)
                        }
                    }
                }

                if !player.bitstream {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Sound Profile").font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            ForEach([("normal", "Cinema"), ("dialogue", "Dialogue"), ("night", "Night")], id: \.0) { id, label in
                                Button(label) { player.setAudioProfile(id) }
                                    .buttonStyle(.bordered)
                                    .tint(player.audioProfile == id ? .orange : .secondary)
                                    .controlSize(.small)
                            }
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Sleep Timer").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if !player.sleepTimerLabel.isEmpty {
                            Text(player.sleepTimerLabel).font(.caption.monospacedDigit()).foregroundStyle(.orange)
                        }
                    }
                    HStack(spacing: 5) {
                        Button("Off") { player.setSleepTimer(minutes: nil) }
                            .buttonStyle(.bordered)
                            .tint(player.sleepTimerLabel.isEmpty ? .orange : .secondary)
                        ForEach([15, 30, 60], id: \.self) { mins in
                            Button("\(mins)m") { player.setSleepTimer(minutes: mins) }
                                .buttonStyle(.bordered)
                                .tint(player.sleepTimerLabel == "\(mins)m" ? .orange : .secondary)
                        }
                        Button("End") { player.setSleepTimer(minutes: nil, endOfTitle: true) }
                            .buttonStyle(.bordered)
                            .tint(player.sleepAtEndOfTitle ? .orange : .secondary)
                    }
                    .controlSize(.small)
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 274)
            .tint(.orange)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }

    private var subtitlePopoverButton: some View {
        let subTracks = player.tracks.filter { $0.kind == "sub" }
        let listHeight = min(CGFloat(subTracks.count + 1) * 30, 176)
        return Button {
            audioOpen = false
            ambientOpen = false
            chaptersOpen = false
            subOpen.toggle()
        } label: {
            Image(systemName: player.subsVisible && player.captions != "no" && !player.captions.isEmpty
                  ? "captions.bubble.fill" : "captions.bubble")
                .frame(width: 28, height: 28)
        }
        .help("Subtitles").accessibilityLabel("Subtitles")
        .popover(isPresented: $subOpen) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Subtitles").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Load File…") {
                        subOpen = false
                        player.addSubtitle()
                    }
                    .controlSize(.small)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            player.choose("sid", "no")
                            subOpen = false
                        } label: {
                            HStack {
                                Text("Off")
                                Spacer()
                                if !player.subsVisible || player.captions == "no" || player.captions.isEmpty {
                                    Image(systemName: "checkmark").foregroundStyle(.orange)
                                }
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        ForEach(subTracks) { track in
                            Button {
                                player.choose("sid", track.id)
                                subOpen = false
                            } label: {
                                HStack(spacing: 8) {
                                    Text(track.title).lineLimit(1)
                                    Spacer()
                                    if player.subsVisible && player.captions == track.id {
                                        Image(systemName: "checkmark").foregroundStyle(.orange)
                                    }
                                }
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.trailing, 4)
                }
                .frame(height: listHeight)

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Placement").font(.caption).foregroundStyle(.secondary)
                    Picker("Placement", selection: Binding(get: { player.subPlacementMode }, set: { player.subPlacementMode = $0; player.saveSubtitleStyle() })) {
                        Text("Default").tag("screen")
                        Text("Picture").tag("picture")
                        Text("Speaker").tag("speaker")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    HStack {
                        Text("Size").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(subSize) pt").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    LiquidSlider(
                        value: Binding(
                            get: { Double(subSize) },
                            set: {
                                player.subtitleFontSize = Int($0.rounded())
                                player.saveSubtitleStyle()
                            }
                        ),
                        range: 22...64,
                        step: 1,
                        stops: [28]
                    )

                    HStack {
                        Text(subPlacementMode == "speaker" ? "Fallback height" : "Height from bottom").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int(activeSubPosition.rounded()))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    LiquidSlider(value: Binding(get: { activeSubPosition }, set: { value in
                        if subPlacementMode == "picture" { player.subPosPicture = value } else { player.subPosScreen = value }
                        player.saveSubtitleStyle()
                    }), range: 0...100, step: 1, stops: [0, 50, 100])
                    Toggle("Readable dark backdrop", isOn: Binding(get: { player.subBackdrop }, set: { player.subBackdrop = $0; player.saveSubtitleStyle() })).font(.caption)
                    if player.hasCustomSubtitleStyle { Button("Reset to global defaults") { player.resetSubtitleStyle() }.font(.caption) }
                }

                if subTracks.count > 1 {
                    Divider()
                    HStack {
                        Text("Dual Subtitle (Top)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Menu {
                            Button("Off") { player.chooseSecondarySubtitle("no") }
                            ForEach(subTracks) { track in
                                Button {
                                    player.chooseSecondarySubtitle(track.id)
                                } label: {
                                    if player.secondaryCaptions == track.id {
                                        Label(track.title, systemImage: "checkmark")
                                    } else {
                                        Text(track.title)
                                    }
                                }
                            }
                        } label: {
                            let label = subTracks.first { $0.id == player.secondaryCaptions }?.title ?? "Off"
                            Text(label).lineLimit(1).frame(maxWidth: 130, alignment: .trailing)
                        }
                        .controlSize(.small)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Timing").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(abs(player.subDelay) >= 0.05
                             ? String(format: "%+.1f s", player.subDelay)
                             : "0.0 s")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        Button("-0.1s") { player.adjustSubDelay(by: -0.1) }
                        Button("Reset") { player.resetSubDelay() }
                        Button("+0.1s") { player.adjustSubDelay(by: 0.1) }
                        Spacer()
                        Button {
                            player.syncSubtitles(automatic: false)
                        } label: {
                            HStack(spacing: 5) {
                                if player.syncing { DefuseLoader(size: 13) }
                                Text("Auto-Sync")
                            }
                        }
                        .disabled(player.syncing || !player.film.url.isFileURL || !player.subsVisible || player.captions == "no")
                    }
                    .controlSize(.small)
                    Button {
                        subOpen = false
                        player.whatDidTheySay()
                    } label: {
                        Label("What Did They Say? (-10s)", systemImage: "gobackward.10")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Online Subtitles").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            player.searchOnlineSubtitles()
                        } label: {
                            HStack(spacing: 5) {
                                if player.searchingOnlineSubs { DefuseLoader(size: 13) }
                                Text(player.onlineSubtitles.isEmpty ? "Search Online" : "Refresh")
                            }
                        }
                        .controlSize(.small)
                        .disabled(player.searchingOnlineSubs)
                    }
                    if !player.onlineSubMessage.isEmpty {
                        Text(player.onlineSubMessage)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if !player.onlineSubtitles.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(player.onlineSubtitles.prefix(20).enumerated()), id: \.element.id) { idx, sub in
                                    Button {
                                        player.loadOnlineSubtitle(sub)
                                        subOpen = false
                                    } label: {
                                        HStack {
                                            Text("\(sub.displayLang) #\(idx + 1)").lineLimit(1)
                                            Spacer()
                                            Image(systemName: "arrow.down.circle")
                                                .foregroundStyle(.orange)
                                        }
                                        .padding(.vertical, 2)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.trailing, 4)
                        }
                        .frame(height: min(CGFloat(min(player.onlineSubtitles.count, 20)) * 26, 120))
                    }
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 288)
            .tint(.orange)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }

    private var ambientPopoverButton: some View {
        Button {
            audioOpen = false
            subOpen = false
            chaptersOpen = false
            ambientOpen.toggle()
        } label: {
            Image(systemName: (!player.fillFrame && player.ambientEnabled) ? "light.max" : "light.min").frame(width: 28, height: 28)
        }
        .help("Ambient glow").accessibilityLabel("Ambient glow")
        .popover(isPresented: $ambientOpen) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Ambient Glow", isOn: Binding(
                    get: { player.ambientEnabled },
                    set: { enabled in
                        player.ambientEnabled = enabled
                        player.updateAmbient(brightness: ambientBrightness, spread: ambientSpread)
                    }
                ))
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Brightness")
                        Spacer()
                        Text("\(Int((ambientBrightness * 100).rounded()))%").foregroundStyle(.secondary).monospacedDigit()
                    }
                    LiquidSlider(value: $ambientBrightness, range: 0.15...1.50, stops: [0.75], disabled: !player.ambientEnabled) { val in
                        player.updateAmbient(brightness: val, spread: ambientSpread)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Spread")
                        Spacer()
                        Text("\(Int((ambientSpread * 100).rounded()))%").foregroundStyle(.secondary).monospacedDigit()
                    }
                    LiquidSlider(value: $ambientSpread, range: 0.25...1.60, stops: [0.95], disabled: !player.ambientEnabled) { val in
                        player.updateAmbient(brightness: ambientBrightness, spread: val)
                    }
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 238)
            .tint(.orange)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }

    private var chapterPopoverButton: some View {
        let currentIdx = player.chapterMarks.lastIndex { $0.time <= player.time + 1.5 } ?? 0
        return Button {
            audioOpen = false
            subOpen = false
            ambientOpen = false
            chaptersOpen.toggle()
        } label: {
            Image(systemName: "list.bullet").frame(width: 28, height: 28)
        }
        .help("Chapters (K)").accessibilityLabel("Chapters")
        .popover(isPresented: $chaptersOpen) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Chapters").font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(player.chapterMarks.enumerated()), id: \.element.id) { idx, mark in
                            let label = mark.title.trimmingCharacters(in: .whitespacesAndNewlines)
                            Button {
                                player.seek(to: mark.time)
                                chaptersOpen = false
                            } label: {
                                HStack(spacing: 10) {
                                    Text(clock(mark.time))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 48, alignment: .leading)
                                    Text(label.isEmpty ? "Chapter \(idx + 1)" : label)
                                        .lineLimit(1)
                                    Spacer()
                                    if idx == currentIdx {
                                        Image(systemName: "checkmark").foregroundStyle(.orange)
                                    }
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.trailing, 4)
                }
                .frame(height: min(CGFloat(max(1, player.chapterMarks.count)) * 30, 260))
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 270)
            .tint(.orange)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }


    private func chapterName(at seconds: Double) -> String? {
        guard !player.chapterMarks.isEmpty else { return nil }
        let name = player.chapterMarks.last { $0.time <= seconds }?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    private var controls: some View {
        let displayTime = drag ?? player.time
        let remaining = max(0, player.duration - displayTime)
        return VStack(spacing: 12) {
            ZStack {
                HStack(spacing: 10) {
                    Button { player.toggleMute() } label: {
                        Image(systemName: player.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .frame(width: 28, height: 28)
                    }
                    .help("Mute").accessibilityLabel("Mute").disabled(player.bitstream)
                    LiquidSlider(value: $player.volume, range: 0...100, trackHeight: 5, disabled: player.bitstream) { value in
                        player.setVolume(value)
                    }
                    .frame(width: 84)
                    audioPopoverButton
                    subtitlePopoverButton
                    Spacer(minLength: 0)
                }

                HStack(spacing: 10) {
                    if player.chapters {
                        Button { player.stepChapter(-1) } label: {
                            Image(systemName: "backward.end.fill").frame(width: 28, height: 28)
                        }.help("Previous chapter")
                    }
                    Button { player.nudgeSeek(by: -10) } label: {
                        Image(systemName: "gobackward.10").frame(width: 28, height: 28)
                    }.help("Back 10 seconds")
                    Button { player.togglePlayPause() } label: {
                        Image(systemName: player.paused ? "play.fill" : "pause.fill")
                            .font(.title)
                            .frame(width: 34, height: 30)
                    }.help("Play or pause")
                    Button { player.nudgeSeek(by: 10) } label: {
                        Image(systemName: "goforward.10").frame(width: 28, height: 28)
                    }.help("Forward 10 seconds")
                    if player.chapters {
                        Button { player.stepChapter(1) } label: {
                            Image(systemName: "forward.end.fill").frame(width: 28, height: 28)
                        }.help("Next chapter")
                    }
                }

                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if player.chapters { chapterPopoverButton }
                    ambientPopoverButton
                    Button { player.toggleFillFrame() } label: {
                        Image(systemName: player.fillFrame ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .frame(width: 28, height: 28)
                    }
                    .help(player.fillFrame ? "Original Aspect Ratio (E)" : "Zoom to Fill (E)")
                    Button { player.togglePiP() } label: {
                        Image(systemName: player.inPiP ? "pip.exit" : "pip.enter")
                            .frame(width: 28, height: 28)
                    }
                    .help("Picture in Picture (P)")
                    Button { player.surface.window?.toggleFullScreen(nil) } label: {
                        Image(systemName: "rectangle.inset.filled").frame(width: 28, height: 28)
                    }
                    .help("Full Screen (F)")
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.white.opacity(0.92))

            HStack(spacing: 10) {
                Text(clock(displayTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.80))
                    .frame(minWidth: 44, alignment: .leading)
                LiquidScrubber(
                    value: player.time,
                    duration: player.duration,
                    chapters: player.chapterMarks,
                    loopA: player.loopA,
                    loopB: player.loopB,
                    drag: $drag,
                    hoverPreview: $hoverPreview
                ) { target in
                    player.seek(to: target)
                }
                Text("-\(clock(remaining))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.80))
                    .frame(minWidth: 48, alignment: .trailing)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
        .frame(maxWidth: 660)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        .overlay(alignment: .top) {
            if let preview = hoverPreview, player.duration > 0 {
                GeometryReader { geo in
                    let trackLeft: CGFloat = 72
                    let trackWidth = max(1, geo.size.width - 148)
                    let rawX = trackLeft + trackWidth * preview.fraction
                    let clampedX = min(geo.size.width - 104, max(104, rawX))
                    ScrubPreviewCard(
                        film: player.film,
                        time: preview.time,
                        cropInset: player.cropInset,
                        cropHeight: player.cropHeight,
                        chapter: chapterName(at: preview.time)
                    )
                    .position(x: clampedX, y: -76)
                }
                .allowsHitTesting(false)
            }
        }
        .onHover { hovering in
            controlsHovered = hovering
            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
        }
    }

    private func videoRect(in size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        if player.fillFrame { return CGRect(origin: .zero, size: size) }
        let va = max(0.3, player.videoAspect)
        let wa = size.width / size.height
        if va > wa {
            let h = size.width / va
            return CGRect(x: 0, y: (size.height - h) / 2, width: size.width, height: h)
        } else {
            let w = size.height * va
            return CGRect(x: (size.width - w) / 2, y: 0, width: w, height: size.height)
        }
    }

    private func computeSubtitleBottom(containerHeight: CGFloat, videoFrame: CGRect, estimatedHeight: CGFloat) -> CGFloat {
        let picture = subPlacementMode == "picture"
        let bottom = picture ? max(0, containerHeight - videoFrame.maxY) : 0
        let available = max(0, (picture ? videoFrame.height : containerHeight) - estimatedHeight - 16)
        let base = bottom + 8 + available * CGFloat(activeSubPosition / 100)
        return min(max(0, containerHeight - estimatedHeight - 8), isHUDShown ? max(base, 126) : base)
    }

    private func estimateSubtitleSize(text: String, maxWidth: CGFloat) -> CGSize {
        let font = NSFont.systemFont(ofSize: CGFloat(subSize), weight: .semibold)
        let rect = (text as NSString).boundingRect(
            with: NSSize(width: max(120, maxWidth - 28), height: 420),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        return CGSize(
            width: min(maxWidth, ceil(rect.width) + 34),
            height: ceil(rect.height) + (subBackdrop ? 22 : 12)
        )
    }

    private func isDualSpeakerCue(_ text: String) -> Bool {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 2 else { return false }
        let dashed = lines.filter { $0.hasPrefix("-") || $0.hasPrefix("–") || $0.hasPrefix("—") }
        return dashed.count >= 2
    }

    private func resolveSpeakerPosition(container: CGSize,
                                        videoFrame: CGRect,
                                        text: String,
                                        layout: SpeakerLayout,
                                        speaker: ActiveSpeaker,
                                        preferredSlot: Int?) -> PinnedSpeakerPlacement {
        let maxW = min(container.width * 0.44, max(240, videoFrame.width * 0.42))
        let est = estimateSubtitleSize(text: text, maxWidth: maxW)

        let sideMargin: CGFloat = 28
        let topMargin: CGFloat = player.secondarySubtitleText.isEmpty ? 64 : 132
        let bottomMargin: CGFloat = isHUDShown ? 136 : 32

        let minCX = sideMargin + est.width / 2
        let maxCX = max(minCX, container.width - sideMargin - est.width / 2)
        let minCY = topMargin + est.height / 2
        let maxCY = max(minCY, container.height - bottomMargin - est.height / 2)

        func clampPoint(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(maxCX, max(minCX, p.x)), y: min(maxCY, max(minCY, p.y)))
        }

        func toScreenRect(_ norm: CGRect) -> CGRect {
            let r = CGRect(
                x: videoFrame.minX + norm.minX * videoFrame.width,
                y: videoFrame.minY + norm.minY * videoFrame.height,
                width: norm.width * videoFrame.width,
                height: norm.height * videoFrame.height
            )
            return r.insetBy(dx: -14, dy: -16)
        }

        let speakerRect = toScreenRect(speaker.speakerBox)
        let faceRects = layout.allFaceBoxes.map(toScreenRect)
        let mouthPt = CGPoint(
            x: videoFrame.minX + speaker.mouthPoint.x * videoFrame.width,
            y: videoFrame.minY + speaker.mouthPoint.y * videoFrame.height
        )

        let leftSpace = speakerRect.minX - sideMargin
        let rightSpace = (container.width - sideMargin) - speakerRect.maxX
        let openSideRight = rightSpace >= leftSpace
        let sideOffset = speakerRect.width * 0.5 + est.width * 0.5 + 16

        // 8-zone candidate grid around the active speaker (never covering any visible face).
        let rawCandidates: [(slot: Int, pt: CGPoint)] = [
            (0, CGPoint(x: mouthPt.x, y: speakerRect.maxY + est.height * 0.5 + 14)),
            (1, CGPoint(x: openSideRight ? speakerRect.midX + sideOffset : speakerRect.midX - sideOffset, y: mouthPt.y + 18)),
            (2, CGPoint(x: openSideRight ? speakerRect.midX - sideOffset : speakerRect.midX + sideOffset, y: mouthPt.y + 18)),
            (3, CGPoint(x: mouthPt.x, y: speakerRect.maxY + est.height * 0.5 + 52)),
            (4, CGPoint(x: openSideRight ? speakerRect.midX + sideOffset : speakerRect.midX - sideOffset, y: speakerRect.maxY + est.height * 0.45)),
            (5, CGPoint(x: openSideRight ? speakerRect.midX - sideOffset : speakerRect.midX + sideOffset, y: speakerRect.maxY + est.height * 0.45)),
            (6, CGPoint(x: speakerRect.midX, y: speakerRect.minY - est.height * 0.5 - 14)),
            (7, CGPoint(x: container.width * 0.5, y: maxCY))
        ]

        func overlapsAnyFace(_ center: CGPoint) -> Bool {
            let subRect = CGRect(x: center.x - est.width / 2, y: center.y - est.height / 2, width: est.width, height: est.height)
            return faceRects.contains { $0.intersects(subRect) }
        }

        if let preferredSlot,
           let pref = rawCandidates.first(where: { $0.slot == preferredSlot }) {
            let clamped = clampPoint(pref.pt)
            if !overlapsAnyFace(clamped) {
                return PinnedSpeakerPlacement(
                    center: clamped, maxWidth: maxW, estSize: est,
                    slot: preferredSlot, speakerID: speaker.speakerID,
                    speakerCenter: CGPoint(x: speakerRect.midX, y: speakerRect.midY)
                )
            }
        }

        for cand in rawCandidates {
            let clamped = clampPoint(cand.pt)
            if !overlapsAnyFace(clamped) {
                return PinnedSpeakerPlacement(
                    center: clamped, maxWidth: maxW, estSize: est,
                    slot: cand.slot, speakerID: speaker.speakerID,
                    speakerCenter: CGPoint(x: speakerRect.midX, y: speakerRect.midY)
                )
            }
        }

        let fallback = CGPoint(x: container.width * 0.5, y: maxCY)
        return PinnedSpeakerPlacement(
            center: fallback, maxWidth: maxW, estSize: est,
            slot: 7, speakerID: speaker.speakerID,
            speakerCenter: CGPoint(x: speakerRect.midX, y: speakerRect.midY)
        )
    }

    private func refreshPinnedPlacement(forceRelock: Bool) {
        guard subPlacementMode == "speaker",
              !player.subtitleText.isEmpty,
              !isDualSpeakerCue(player.subtitleText),
              let layout = player.speakerLayout,
              let speaker = layout.activeSpeaker,
              containerSize.width > 100, containerSize.height > 100 else {
            if pinnedPlacement != nil { pinnedPlacement = nil }
            return
        }

        let vFrame = videoRect(in: containerSize)
        if !forceRelock, !layout.isSceneCut, let current = pinnedPlacement, current.speakerID == speaker.speakerID {
            let subRect = CGRect(
                x: current.center.x - current.estSize.width / 2,
                y: current.center.y - current.estSize.height / 2,
                width: current.estSize.width,
                height: current.estSize.height
            )
            let faceIntruded = layout.allFaceBoxes.contains { norm in
                let r = CGRect(
                    x: vFrame.minX + norm.minX * vFrame.width,
                    y: vFrame.minY + norm.minY * vFrame.height,
                    width: norm.width * vFrame.width,
                    height: norm.height * vFrame.height
                ).insetBy(dx: -8, dy: -8)
                return r.intersects(subRect)
            }
            if !faceIntruded { return }
        }

        let preferredSlot = (pinnedPlacement?.speakerID == speaker.speakerID) ? pinnedPlacement?.slot : nil
        let next = resolveSpeakerPosition(
            container: containerSize,
            videoFrame: vFrame,
            text: player.subtitleText,
            layout: layout,
            speaker: speaker,
            preferredSlot: preferredSlot
        )
        withAnimation(.easeOut(duration: 0.16)) {
            pinnedPlacement = next
        }
    }

    private func updateNextCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        guard autoplayNextEpisode,
              player.showNextEpisodePill,
              !player.paused,
              !nextCountdownDismissed,
              let next = player.nextEpisode else {
            nextCountdown = 0
            return
        }
        nextCountdown = 0.01
        countdownTask = Task {
            let totalSteps = 80
            for step in 1...totalSteps {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, !player.paused, player.showNextEpisodePill, !nextCountdownDismissed else { return }
                nextCountdown = Double(step) / Double(totalSteps)
            }
            if !Task.isCancelled {
                player.playNextEpisode(next)
            }
        }
    }

    private var pipOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "pip.fill")
                .font(.system(size: 38))
                .foregroundStyle(.white.opacity(0.6))
            Text("Playing in Picture in Picture")
                .font(.headline)
                .foregroundStyle(.white.opacity(0.85))
            Button("Return to Window") { player.togglePiP() }
                .buttonStyle(.glass)
                .controlSize(.large)
        }
    }

    private var airPlayOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "airplayvideo")
                .font(.system(size: 44))
                .foregroundStyle(amber)
            Text("Playing on AirPlay")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            if !player.airPlayModeLabel.isEmpty {
                Text(player.airPlayModeLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.70))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .glassEffect(.regular, in: Capsule())
            }
            Button("Return to Mac") { player.exitAirPlayVideo() }
                .buttonStyle(.glass)
                .controlSize(.large)
                .padding(.top, 4)
        }
    }

    private var loadingOverlay: some View {
        VStack(spacing: 16) {
            DefuseLoader(size: 56)
            if let msg = player.preparingMessage, !msg.isEmpty {
                Text(msg)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.78))
            }
        }
        .allowsHitTesting(false)
    }

    private func secondarySubtitleOverlay(topInset: CGFloat, subColor: Color) -> some View {
        VStack {
            Text(player.secondarySubtitleText)
                .font(.system(size: max(18, CGFloat(subSize) * 0.84), weight: .semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(subColor.opacity(0.92))
                .shadow(color: .black.opacity(0.95), radius: 2, x: 0, y: 1.5)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(subBackdrop ? Color.black.opacity(0.56) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                .padding(.top, max(28, topInset + 18))
                .padding(.horizontal, 56)
            Spacer()
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func primarySubtitleOverlay(subtitleBottom: CGFloat, subColor: Color) -> some View {
        let subtitleBody = Text(player.subtitleText)
            .font(.system(size: CGFloat(subSize), weight: .semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(subColor)
            .shadow(color: .black.opacity(0.95), radius: 2.2, x: 0, y: 1.6)
            .shadow(color: .black.opacity(0.70), radius: 5.5, x: 0, y: 2.2)
            .padding(.horizontal, subBackdrop ? 14 : 6)
            .padding(.vertical, subBackdrop ? 7 : 2)
            .background(subBackdrop ? Color.black.opacity(0.58) : Color.clear, in: RoundedRectangle(cornerRadius: 9))

        if subPlacementMode == "speaker", let pinned = pinnedPlacement {
            subtitleBody
                .frame(maxWidth: pinned.maxWidth)
                .position(pinned.center)
                .allowsHitTesting(false)
        } else {
            VStack {
                Spacer()
                subtitleBody
                    .padding(.horizontal, 56)
                    .padding(.bottom, subtitleBottom)
            }
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func skipAndNextOverlay(bottomInset: CGFloat) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                VStack(alignment: .trailing, spacing: 10) {
                    if let seg = player.activeSegment {
                        let span = max(1, seg.end - seg.start)
                        let frac = min(1, max(0, (player.time - seg.start) / span))
                        LiquidActionPill(
                            label: seg.kind.rawValue,
                            systemImage: "forward.fill",
                            progress: frac,
                            action: { player.skipActiveSegment() },
                            onDismiss: { player.dismissedSegments.insert(seg.id) }
                        )
                    }
                    if player.showNextEpisodePill, !nextCountdownDismissed, let next = player.nextEpisode {
                        LiquidActionPill(
                            label: "Next · \(next.label)",
                            systemImage: "play.fill",
                            progress: nextCountdown > 0 ? nextCountdown : 0.15,
                            action: { player.playNextEpisode(next) },
                            onDismiss: {
                                nextCountdownDismissed = true
                                countdownTask?.cancel()
                            }
                        )
                    }
                }
                .padding(.trailing, 28)
                .padding(.bottom, isHUDShown ? 124 : max(28, bottomInset + 24))
            }
        }
        .animation(.easeOut(duration: 0.2), value: player.activeSegment?.id)
        .animation(.easeOut(duration: 0.2), value: isHUDShown)
    }

    @ViewBuilder
    private var topStatusOverlay: some View {
        if let song = player.identifiedSong {
            VStack {
                HStack(spacing: 10) {
                    Image(systemName: "shazam.logo.fill")
                        .font(.title3)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(song.title).font(.callout.weight(.semibold))
                        if !song.artist.isEmpty {
                            Text(song.artist).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let url = song.webURL {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                        .help("Open song")
                    }
                    Button { player.identifiedSong = nil } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .glassEffect(.regular, in: Capsule())
                .padding(.top, 26)
                Spacer()
            }
        } else if player.showSpecs && !player.streamSpecs.isEmpty {
            VStack {
                Text(player.streamSpecs)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .glassEffect(.regular, in: Capsule())
                    .padding(.top, 26)
                Spacer()
            }
            .allowsHitTesting(false)
        } else if !player.syncStatus.isEmpty || player.syncing {
            VStack {
                HStack(spacing: 8) {
                    if player.syncing { DefuseLoader(size: 18) }
                    Text(player.syncStatus.isEmpty ? "Syncing subtitles…" : player.syncStatus)
                        .font(.callout.weight(.medium))
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .glassEffect(.regular, in: Capsule())
                .padding(.top, 28)
                Spacer()
            }
            .allowsHitTesting(false)
        }
    }

    /// Pure native Apple Liquid Glass HUD wrapped in `GlassEffectContainer` without custom
    /// `.transition(.opacity)` overrides so macOS 26/27's real glass materialize/dissolve plays natively.
    private var hudOverlay: some View {
        GlassEffectContainer(spacing: 16) {
            if isHUDShown {
                VStack {
                    HStack(spacing: 10) {
                        Button { player.close() } label: {
                            Label("Close", systemImage: "xmark")
                                .font(.callout.weight(.medium))
                                .padding(.horizontal, 4)
                                .frame(minHeight: 24)
                        }
                        .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large).tint(nil)
                        .help("Close")
                        .onHover { hovering in
                            controlsHovered = hovering
                            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                        }
                        Spacer()
                        Button { player.toggleAlwaysOnTop() } label: {
                            Image(systemName: player.pinnedOnTop ? "pin.fill" : "pin")
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large).tint(nil)
                        .help("Float Window on Top (T)")
                        .onHover { hovering in
                            controlsHovered = hovering
                            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                        }
                        AirPlayRouteButton(engine: player.airPlay) {
                            player.prepareAirPlay()
                        }
                        .frame(width: 24, height: 24)
                        .padding(8)
                        .glassEffect(.regular, in: Circle())
                        .help("AirPlay Video & Audio")
                        .onHover { hovering in
                            controlsHovered = hovering
                            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                        }
                        Button { player.toggleSpecs() } label: {
                            Image(systemName: player.showSpecs ? "info.circle.fill" : "info.circle")
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large).tint(nil)
                        .help("Stream Info (I)")
                        .onHover { hovering in
                            controlsHovered = hovering
                            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                        }
                        Button { player.identifySong() } label: {
                            Group {
                                if player.shazamBusy {
                                    DefuseLoader(size: 18)
                                } else {
                                    Image(systemName: "shazam.logo")
                                }
                            }
                            .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large).tint(nil)
                        .disabled(player.shazamBusy)
                        .help("Identify Song with Shazam (M)")
                        .onHover { hovering in
                            controlsHovered = hovering
                            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                        }
                        Button { player.takeScreenshot() } label: {
                            Image(systemName: "camera")
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large).tint(nil)
                        .help("Save Screenshot (C)")
                        .onHover { hovering in
                            controlsHovered = hovering
                            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                        }
                    }
                    Spacer()
                    controls
                }
                .padding(24).padding(.top, 20)
            }
        }
        .animation(.smooth(duration: 0.28), value: isHUDShown)
    }

    var body: some View {
        GeometryReader { geo in
            let vFrame = videoRect(in: geo.size)
            let bottomInset = max(0, geo.size.height - vFrame.maxY)
            let estimatedHeight = estimateSubtitleSize(text: player.subtitleText, maxWidth: max(120, geo.size.width * 0.82)).height
            let subtitleBottom = computeSubtitleBottom(containerHeight: geo.size.height, videoFrame: vFrame, estimatedHeight: estimatedHeight)
            let baseSubWhite: Double = (player.activePQEDR || player.activeHLGEDR)
                ? 0.72
                : (player.isHDR ? 0.85 : 0.97)
            let subColor = Color(white: baseSubWhite * player.hdrSubtitleDimScale)

            ZStack {
                Color.black.ignoresSafeArea()

                MovieSurface(surface: player.surface, inPiP: player.inPiP)
                    .ignoresSafeArea()
                    .opacity(player.ready && !player.inPiP && !player.inAirPlayVideo ? 1 : 0)
                    .animation(.easeOut(duration: 0.22), value: player.ready)
                if player.nativeAppleHDRActive && !player.inPiP && !player.inAirPlayVideo {
                    NativeHDRSurface(engine: player.nativeHDR).ignoresSafeArea().allowsHitTesting(false)
                }

                if !player.inPiP && !player.inAirPlayVideo {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            player.surface.window?.toggleFullScreen(nil)
                        }
                        .onTapGesture(count: 1) {
                            if hudVisible || anyPopoverOpen {
                                hideHUD()
                            } else {
                                showHUD()
                            }
                        }
                        .gesture(
                            MagnifyGesture()
                                .onChanged { value in
                                    guard !pinchHandled else { return }
                                    if value.magnification > 1.18 {
                                        pinchHandled = true
                                        player.setFillFrame(true)
                                    } else if value.magnification < 0.85 {
                                        pinchHandled = true
                                        player.setFillFrame(false)
                                    }
                                }
                                .onEnded { _ in pinchHandled = false }
                        )
                }

                if player.inPiP {
                    pipOverlay
                } else if player.inAirPlayVideo {
                    airPlayOverlay
                } else if !player.ready {
                    loadingOverlay
                }

                if !player.inPiP && !player.inAirPlayVideo && !player.secondarySubtitleText.isEmpty {
                    secondarySubtitleOverlay(topInset: vFrame.minY, subColor: subColor)
                }

                if !player.inPiP && !player.inAirPlayVideo && !player.subtitleText.isEmpty {
                    primarySubtitleOverlay(subtitleBottom: subtitleBottom, subColor: subColor)
                }

                if player.ready && !player.inPiP {
                    skipAndNextOverlay(bottomInset: bottomInset)
                }

                topStatusOverlay
                hudOverlay
            }
            .onAppear {
                containerSize = geo.size
            }
            .onChange(of: geo.size) { _, newSize in
                containerSize = newSize
                refreshPinnedPlacement(forceRelock: true)
            }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .preferredColorScheme(.dark)
        .focusable().focusEffectDisabled().focused($focused)
        .onContinuousHover { phase in
            if case .active(let point) = phase {
                if let prev = lastCursor {
                    let moved = hypot(point.x - prev.x, point.y - prev.y)
                    if moved > 4 { showHUD() }
                }
                lastCursor = point
            }
        }
        .onChange(of: player.paused) { _, isPaused in
            if isPaused { showHUD() } else { scheduleAutoHide() }
            updateNextCountdown()
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: hudVisible) { _, _ in
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: player.subtitleText) { _, _ in
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: player.speakerLayout) { _, _ in
            refreshPinnedPlacement(forceRelock: false)
        }
        .onChange(of: subPlacementMode) { _, _ in
            player.updateSpeakerTracking()
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: activeSubPosition) { _, _ in refreshPinnedPlacement(forceRelock: true) }
        .onChange(of: subSize) { _, _ in
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: player.showNextEpisodePill) { _, _ in updateNextCountdown() }
        .onChange(of: audioOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onChange(of: subOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onChange(of: ambientOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onChange(of: chaptersOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            player.updateDisplayEffects()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            player.updateDisplayEffects()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            player.updateDisplayEffects()
        }
        .onKeyPress { key in
            showHUD()
            switch key.key {
            case .space: return .handled // Handled by keyMonitor for Tap = Play/Pause & Hold = 2× Speed
            case .tab: player.skipActiveSegment()
            case .escape, "q": player.close()
            case .leftArrow:
                player.nudgeSeek(by: key.modifiers.contains(.shift) ? -5 : -10)
            case .rightArrow:
                player.nudgeSeek(by: key.modifiers.contains(.shift) ? 5 : 10)
            case .upArrow:
                player.adjustVolume(by: 5)
            case .downArrow:
                player.adjustVolume(by: -5)
            case ".": player.surface.send(["frame-step"])
            case ",": player.surface.send(["frame-back-step"])
            case "f": player.surface.window?.toggleFullScreen(nil)
            case "p": player.togglePiP()
            case "t": player.toggleAlwaysOnTop()
            case "w": player.whatDidTheySay()
            case "e": player.toggleFillFrame()
            case "l": player.cycleABLoop()
            case "k": if player.chapters { chaptersOpen.toggle() }
            case "c":
                if key.modifiers.contains(.shift) {
                    player.copyOnScreenText()
                } else {
                    player.takeScreenshot()
                }
            case "m": player.identifySong()
            case "b": player.toggleAmbient(brightness: ambientBrightness, spread: ambientSpread)
            case "a": player.cycleAudioTrack()
            case "s": player.cycleSubtitleTrack()
            case "v": player.toggleSubtitleVisibility()
            case "i": player.toggleSpecs()
            case "n": if let next = player.nextEpisode { player.playNextEpisode(next) }
            case "[": player.setSpeed(player.speed - 0.25)
            case "]": player.setSpeed(player.speed + 0.25)
            case "z": player.adjustSubDelay(by: -0.1)
            case "x": player.adjustSubDelay(by: 0.1)
            default: return .ignored
            }
            return .handled
        }
        .task {
            focused = true
            scheduleAutoHide()
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
                    guard event.keyCode == 49, event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
                        return event
                    }
                    let isDown = event.type == .keyDown
                    let isRepeat = event.isARepeat
                    let winNum = event.windowNumber
                    let consumed = MainActor.assumeIsolated { () -> Bool in
                        guard let targetWin = player.surface.window,
                              winNum == targetWin.windowNumber,
                              !(targetWin.firstResponder is NSTextView) else { return false }
                        if isDown {
                            if !isRepeat && !spaceDown {
                                spaceDown = true
                                spaceHoldSpeedActive = false
                                spaceHoldTask?.cancel()
                                spaceHoldTask = Task {
                                    try? await Task.sleep(for: .milliseconds(260))
                                    guard !Task.isCancelled, spaceDown else { return }
                                    spaceHoldSpeedActive = true
                                    preHoldSpeed = player.speed
                                    if player.paused { player.setPausedState(false) }
                                    player.setSpeed(2.0)
                                }
                            }
                            return true
                        } else {
                            guard spaceDown else { return false }
                            spaceDown = false
                            spaceHoldTask?.cancel()
                            spaceHoldTask = nil
                            if spaceHoldSpeedActive {
                                spaceHoldSpeedActive = false
                                player.setSpeed(preHoldSpeed)
                            } else {
                                showHUD()
                                player.togglePlayPause()
                            }
                            return true
                        }
                    }
                    return consumed ? nil : event
                }
            }
            if scrollMonitor == nil {
                scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                    let deltaY = Double(event.scrollingDeltaY)
                    let deltaX = Double(event.scrollingDeltaX)
                    let isPrecise = event.hasPreciseScrollingDeltas
                    let phase = event.phase
                    let winNum = event.windowNumber
                    let consumed = MainActor.assumeIsolated { () -> Bool in
                        guard let targetWin = player.surface.window,
                              winNum == targetWin.windowNumber,
                              !anyPopoverOpen, !controlsHovered else { return false }

                        // Two-finger horizontal trackpad scrub with live ScrubPreviewCard
                        if isPrecise && player.duration > 0 {
                            if (phase == .ended || phase == .cancelled) && horizontalScrubActive {
                                horizontalScrubActive = false
                                if let target = drag {
                                    drag = nil
                                    hoverPreview = nil
                                    player.seek(to: target)
                                }
                                scheduleAutoHide()
                                return true
                            }
                            if abs(deltaX) > abs(deltaY) * 1.4 && abs(deltaX) > 0.4 {
                                horizontalScrubActive = true
                                showHUD()
                                let base = drag ?? player.time
                                let next = min(player.duration, max(0, base - deltaX * 0.45))
                                drag = next
                                let frac = CGFloat(min(1, max(0, next / player.duration)))
                                hoverPreview = (next, frac)
                                return true
                            }
                        }

                        if !player.bitstream && abs(deltaY) > abs(deltaX) * 1.4 {
                            let scale: Double = isPrecise ? 0.35 : 3.5
                            player.adjustVolume(by: deltaY * scale)
                            return true
                        }
                        return false
                    }
                    return consumed ? nil : event
                }
            }
            await player.run()
        }
        .onDisappear {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
            spaceHoldTask?.cancel()
            spaceHoldTask = nil
            if let monitor = scrollMonitor {
                NSEvent.removeMonitor(monitor)
                scrollMonitor = nil
            }
            hideTask?.cancel()
            countdownTask?.cancel()
            setCursorHidden(false)
            player.close()
        }
    }
}
