import Accelerate
import AppKit
import AudioToolbox
import AVFoundation
import os
import AVKit
import CoreAudio
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import MediaPlayer
import Metal
import QuartzCore
import ShazamKit
import SwiftUI
import Translation
import UniformTypeIdentifiers
import VideoToolbox
import Vision
import VisionKit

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
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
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
    let hardwareLatencySeconds: Double
    let supportsBitstream: Bool
    let supportsTrueHDAtmos: Bool
    let supportsEAC3Atmos: Bool
    let supportsEAC3: Bool
    let supportsDTS: Bool

    var id: String { uid }

    /// Classic ARC receiver (supports compressed AC-3/DD+ bitstream but not 768 kHz TrueHD MAT / multichannel LPCM).
    /// Requires `supportsBitstream` so stereo HDMI projectors (like the Epson 710Ui) are never misclassified.
    var isClassicARC: Bool {
        isDigitalVideoAudio && supportsBitstream && !supportsTrueHDAtmos && midiChannels <= 2
    }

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

/// Inspects macOS CoreAudio & Audio MIDI Setup automatically so Mavlo adapts to any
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

    private static func outputLatencySeconds(_ id: AudioDeviceID, sampleRate: Double) -> Double {
        let rate = sampleRate > 1000 ? sampleRate : 48000.0
        var totalFrames: UInt32 = 0
        totalFrames &+= uint32Property(id, selector: kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeOutput) ?? 0
        totalFrames &+= uint32Property(id, selector: kAudioDevicePropertySafetyOffset, scope: kAudioDevicePropertyScopeOutput) ?? 0
        totalFrames &+= uint32Property(id, selector: kAudioDevicePropertyBufferFrameSize, scope: kAudioDevicePropertyScopeOutput) ?? 0
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(id, &streamsAddr, 0, nil, &streamsSize) == noErr, streamsSize > 0 {
            let count = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
            var streams = [AudioStreamID](repeating: 0, count: count)
            if AudioObjectGetPropertyData(id, &streamsAddr, 0, nil, &streamsSize, &streams) == noErr,
               let firstStream = streams.first {
                totalFrames &+= uint32Property(firstStream, selector: kAudioStreamPropertyLatency, scope: kAudioObjectPropertyScopeGlobal) ?? 0
            }
        }
        return min(1.0, max(0.0, Double(totalFrames) / rate))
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

    private static func bitstreamCapabilities(_ id: AudioDeviceID) -> (anyBitstream: Bool, trueHDAtmos: Bool, eac3Atmos: Bool, eac3: Bool, dts: Bool) {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &streamsAddr, 0, nil, &streamsSize) == noErr,
              streamsSize > 0 else { return (false, false, false, false, false) }
        let streamCount = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        var streams = [AudioStreamID](repeating: 0, count: streamCount)
        guard AudioObjectGetPropertyData(id, &streamsAddr, 0, nil, &streamsSize, &streams) == noErr else {
            return (false, false, false, false, false)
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

        let dtsIDs: Set<UInt32> = [
            0x64747363, // 'dtsc'
            0x64747368, // 'dtsh'
            0x64747365, // 'dtse'
            0x6474736c, // 'dtsl'
            0x63647473  // 'cdts'
        ]
        var anyB = false
        var hasTrueHD = false
        var hasEAC3Atmos = false
        var hasEAC3 = false
        var hasDTS = false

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
                else if eac3AtmosIDs.contains(fid) { hasEAC3Atmos = true; hasEAC3 = true; anyB = true }
                else if fid == 0x63656333 { hasEAC3 = true; anyB = true }
                else if dtsIDs.contains(fid) { hasDTS = true; anyB = true }
                else if legacyIDs.contains(fid) { anyB = true }
                else if fid == kAudioFormatLinearPCM,
                        (desc.mFormat.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0 {
                    // HDMI HBR IEC 61937 containers on Apple Silicon (e.g. Onn 5.1.2 / eARC soundbars & AVRs)
                    let maxRate = max(desc.mFormat.mSampleRate, desc.mSampleRateRange.mMaximum)
                    if maxRate >= 176_000 && desc.mFormat.mChannelsPerFrame >= 8 {
                        hasTrueHD = true; hasEAC3Atmos = true; hasEAC3 = true; anyB = true
                    } else if maxRate >= 176_000 && desc.mFormat.mChannelsPerFrame >= 2 {
                        hasEAC3Atmos = true; hasEAC3 = true; anyB = true
                    }
                }
            }
        }
        return (anyB, hasTrueHD, hasEAC3Atmos, hasEAC3, hasDTS)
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
        let hwLatency = outputLatencySeconds(id, sampleRate: rate)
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
            hardwareLatencySeconds: hwLatency,
            supportsBitstream: caps.anyBitstream,
            supportsTrueHDAtmos: caps.trueHDAtmos,
            supportsEAC3Atmos: caps.eac3Atmos,
            supportsEAC3: caps.eac3,
            supportsDTS: caps.dts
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
            // In Automatic mode, if macOS default is plain built-in Mac speakers (not AirPods/headphones/DAC/AirPlay)
            // while a Home Theater HDMI soundbar/AVR (bitstream or 5.1/7.1) is connected, route to HDMI automatically.
            if mode == "auto",
               let def = systemDefault,
               def.transport == "Built-In" && !def.isHeadphones,
               let homeTheaterHDMI = all.first(where: { $0.isDigitalVideoAudio && ($0.supportsBitstream || $0.midiChannels >= 6) }) {
                return homeTheaterHDMI
            }
            return systemDefault ?? all.first
        }()

        guard let target = chosen else { return (nil, false, false) }

        switch mode {
        case "pcm":
            let shouldMatch = target.isDigitalVideoAudio || target.transport == "USB" || target.transport == "Thunderbolt"
            return (target, false, shouldMatch)
        case "bitstream":
            let canPass = target.supportsBitstream || target.isDigitalVideoAudio
            return (target, canPass, !canPass && (target.transport == "USB" || target.transport == "Thunderbolt"))
        default:
            let autoBitstream = target.isDigitalVideoAudio && target.supportsBitstream
            let shouldMatch = !autoBitstream && (target.isDigitalVideoAudio || target.transport == "USB" || target.transport == "Thunderbolt")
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
    private let queue = DispatchQueue(label: "com.mavlo.coreaudio.monitor", qos: .utility)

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
final class PiPLayerHostView: NSView {
    private(set) var displayLayer = AVSampleBufferDisplayLayer()
    var isPiPActive = false

    override init(frame: NSRect) {
        let safeFrame = (frame.width >= 2 && frame.height >= 2 && frame.width.isFinite && frame.height.isFinite)
            ? frame
            : NSRect(x: 0, y: 0, width: 320, height: 180)
        super.init(frame: safeFrame)
        wantsLayer = true
        configureDisplayLayer(size: safeFrame.size)
    }

    /// A retired AVKit controller can still be observing its old sample-buffer
    /// layer. A new session must never enqueue video on that layer.
    func prepareDisplayLayer(size: CGSize) {
        displayLayer = AVSampleBufferDisplayLayer()
        configureDisplayLayer(size: size)
    }

    private func configureDisplayLayer(size: CGSize) {
        // MovieView fits the cropped picture into a stable canvas for this PiP session.
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = CGColor.clear
        displayLayer.anchorPoint = .zero
        displayLayer.position = .zero
        displayLayer.bounds = CGRect(origin: .zero, size: size)
        var tb: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb) == noErr, let tb {
            CMTimebaseSetTime(tb, time: .zero)
            CMTimebaseSetRate(tb, rate: 1.0)
            displayLayer.controlTimebase = tb
        }
        // Make the actual sample-buffer layer the source view's backing layer,
        // so the native compositor has no extra layer rectangle to display.
        layer = displayLayer
    }

    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setRenderSize(_ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isPiPActive && frame.size != size { super.setFrameSize(size) }
        displayLayer.anchorPoint = .zero
        displayLayer.position = .zero
        displayLayer.bounds = CGRect(origin: .zero, size: size)
        CATransaction.commit()
    }

    override func setFrameSize(_ newSize: NSSize) {
        guard newSize.width.isFinite, newSize.height.isFinite, newSize.width > 0, newSize.height > 0 else { return }
        super.setFrameSize(newSize)
    }

    override func layout() {
        super.layout()
        guard !isPiPActive, displayLayer === self.layer else { return }
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width >= 2, bounds.height >= 2 else { return }
        setRenderSize(bounds.size)
    }
}

final class SurfaceHostView: NSView {
    weak var movieView: MovieView?
    let pipLayerHost = PiPLayerHostView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))

    override init(frame: NSRect) {
        super.init(frame: frame)
        pipLayerHost.translatesAutoresizingMaskIntoConstraints = true
        pipLayerHost.autoresizingMask = []
        pipLayerHost.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        addSubview(pipLayerHost)
    }

    required init?(coder: NSCoder) { fatalError() }

    func attach(_ view: MovieView) {
        movieView = view
        if view.superview !== self {
            view.removeFromSuperview()
            view.translatesAutoresizingMaskIntoConstraints = true
            view.autoresizingMask = [.width, .height]
            view.frame = (bounds.width >= 2 && bounds.height >= 2) ? bounds : NSRect(x: 0, y: 0, width: 320, height: 180)
            addSubview(view, positioned: .above, relativeTo: pipLayerHost)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width >= 2, bounds.height >= 2 else { return }
        if !pipLayerHost.isPiPActive {
            pipLayerHost.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        }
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

private final class PiPFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private final class PiPOverlayState: ObservableObject {
    @Published var paused = false
    @Published var hovered = false
    @Published var tuckedSide = 0 // 0 = visible, -1 = tucked left, 1 = tucked right
    @Published var backPulse = 0
    @Published var fwdPulse = 0
    @Published var subtitleText = ""
    @Published var subtitleItalic = false
    @Published var subtitleBackdrop = false
    @Published var subtitleFontDesign: Font.Design = .default
    @Published var subtitleFontSize = CGFloat(SubtitlePresets.minimumSize)
    @Published var subtitlePosition = 0.05
    var subtitleInPicture = false

}

private struct PiPSwiftUIOverlay: View {
    @ObservedObject var state: PiPOverlayState
    let onClose: () -> Void
    let onReturn: () -> Void
    let onTogglePlayPause: () -> Void
    let onSeekBackTen: () -> Void
    let onSeekForwardTen: () -> Void
    let onUntuck: () -> Void

    private func glassCircle<Content: View>(size: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        content()
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .glassEffect(.clear.interactive(), in: Circle())
            .overlay(
                Circle().strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.42), .white.opacity(0.10), .white.opacity(0.24)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
            )
            .shadow(color: .black.opacity(0.32), radius: 8, y: 3)
            .contentShape(Circle())
    }

    var body: some View {
        ZStack {
            if state.tuckedSide != 0 {
                HStack(spacing: 0) {
                    if state.tuckedSide < 0 { Spacer(minLength: 0) }
                    Button(action: onUntuck) {
                        Image(systemName: state.tuckedSide < 0 ? "chevron.right" : "chevron.left")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 60)
                            .glassEffect(.clear.interactive(), in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.34), lineWidth: 0.75))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(state.tuckedSide < 0 ? .trailing : .leading, 4)
                    if state.tuckedSide > 0 { Spacer(minLength: 0) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !state.subtitleText.isEmpty {
                    GeometryReader { container in
                        let position = CGFloat(state.subtitlePosition)
                        let base = state.subtitleItalic ? Text(state.subtitleText).italic() : Text(state.subtitleText)
                        base
                            .font(.system(size: state.subtitleFontSize, weight: .semibold, design: state.subtitleFontDesign))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.95), radius: 2.2, x: 0, y: 1.2)
                            .padding(.horizontal, state.subtitleBackdrop ? 10 : 4)
                            .padding(.vertical, state.subtitleBackdrop ? 5 : 2)
                            .background(state.subtitleBackdrop ? Color.black.opacity(0.62) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                            .padding(.horizontal, 14)
                            .frame(maxWidth: .infinity)
                            .visualEffect { content, text in
                                content.offset(y: 8 + max(0, container.size.height - text.size.height - 16) * (1 - position))
                            }
                    }
                    .allowsHitTesting(false)
                }

                GlassEffectContainer(spacing: 16) {
                    if state.hovered {
                        ZStack {
                            VStack {
                                HStack {
                                    Button(action: onClose) {
                                        glassCircle(size: 36) {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 13.5, weight: .semibold))
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .help("Close Picture in Picture")
                                    Spacer()
                                    Button(action: onReturn) {
                                        glassCircle(size: 36) {
                                            Image(systemName: "pip.exit")
                                                .font(.system(size: 14, weight: .semibold))
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .help("Return to Window")
                                }
                                .padding(14)
                                Spacer()
                            }

                            HStack(spacing: 18) {
                                Button {
                                    state.backPulse += 1
                                    onSeekBackTen()
                                } label: {
                                    glassCircle(size: 42) {
                                        Image(systemName: "gobackward.10")
                                            .font(.system(size: 18, weight: .semibold))
                                            .symbolEffect(.rotate.counterClockwise.byLayer, value: state.backPulse)
                                    }
                                }
                                .buttonStyle(.plain)
                                .help("Back 10 seconds")

                                Button(action: onTogglePlayPause) {
                                    glassCircle(size: 58) {
                                        Image(systemName: state.paused ? "play.fill" : "pause.fill")
                                            .font(.system(size: 24, weight: .semibold))
                                            .contentTransition(.symbolEffect(.replace))
                                    }
                                }
                                .buttonStyle(.plain)
                                .help(state.paused ? "Play" : "Pause")

                                Button {
                                    state.fwdPulse += 1
                                    onSeekForwardTen()
                                } label: {
                                    glassCircle(size: 42) {
                                        Image(systemName: "goforward.10")
                                            .font(.system(size: 18, weight: .semibold))
                                            .symbolEffect(.rotate.clockwise.byLayer, value: state.fwdPulse)
                                    }
                                }
                                .buttonStyle(.plain)
                                .help("Forward 10 seconds")
                            }
                        }
                    }
                }
                .animation(.smooth(duration: 0.20), value: state.hovered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
    }
}

@MainActor
private final class PiPContainerView: NSView {
    enum ResizeZone {
        case none, topLeft, topRight, bottomLeft, bottomRight, top, bottom, left, right
    }

    var state: PiPOverlayState
    weak var movieView: MovieView?
    weak var hostingView: NSView?
    var aspectRatio: CGFloat = 16.0 / 9.0
    var minPanelWidth: CGFloat = 260
    var maxPanelWidth: CGFloat = 860
    var onDragFinished: (() -> Void)?
    var onUntuck: (() -> Void)?
    var onDoubleClickReturn: (() -> Void)?

    private var tracking: NSTrackingArea?
    private var lastZone: ResizeZone = .none

    init(frame: NSRect, state: PiPOverlayState) {
        self.state = state
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        movieView?.frame = bounds
        hostingView?.frame = bounds
    }

    private func resizeZone(at pt: NSPoint) -> ResizeZone {
        guard state.tuckedSide == 0 else { return .none }
        let corner: CGFloat = 18
        let edge: CGFloat = 10
        let nearLeft = pt.x <= corner
        let nearRight = pt.x >= bounds.width - corner
        let nearBottom = pt.y <= corner
        let nearTop = pt.y >= bounds.height - corner

        if nearLeft && nearTop { return .topLeft }
        if nearRight && nearTop { return .topRight }
        if nearLeft && nearBottom { return .bottomLeft }
        if nearRight && nearBottom { return .bottomRight }
        if pt.x <= edge { return .left }
        if pt.x >= bounds.width - edge { return .right }
        if pt.y <= edge { return .bottom }
        if pt.y >= bounds.height - edge { return .top }
        return .none
    }

    private func cursor(for zone: ResizeZone) -> NSCursor {
        if #available(macOS 15.0, *) {
            switch zone {
            case .topLeft: return NSCursor.frameResize(position: .topLeft, directions: .all)
            case .topRight: return NSCursor.frameResize(position: .topRight, directions: .all)
            case .bottomLeft: return NSCursor.frameResize(position: .bottomLeft, directions: .all)
            case .bottomRight: return NSCursor.frameResize(position: .bottomRight, directions: .all)
            case .left: return NSCursor.frameResize(position: .left, directions: .all)
            case .right: return NSCursor.frameResize(position: .right, directions: .all)
            case .top: return NSCursor.frameResize(position: .top, directions: .all)
            case .bottom: return NSCursor.frameResize(position: .bottom, directions: .all)
            case .none: return NSCursor.arrow
            }
        }
        switch zone {
        case .left, .right: return NSCursor.resizeLeftRight
        case .top, .bottom: return NSCursor.resizeUpDown
        default: return NSCursor.arrow
        }
    }

    private func isOverInteractiveButton(_ pt: NSPoint) -> Bool {
        if state.tuckedSide != 0 { return true }
        guard state.hovered else { return false }
        let w = bounds.width, h = bounds.height
        let closeRect = CGRect(x: 10, y: h - 54, width: 44, height: 44)
        let returnRect = CGRect(x: w - 54, y: h - 54, width: 44, height: 44)
        let centerBar = CGRect(x: w / 2 - 110, y: h / 2 - 36, width: 220, height: 72)
        return closeRect.contains(pt) || returnRect.contains(pt) || centerBar.contains(pt)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if state.tuckedSide != 0 { return self }
        if resizeZone(at: local) != .none { return self }
        if isOverInteractiveButton(local), let host = hostingView {
            return host.hitTest(host.convert(local, from: self)) ?? self
        }
        return self
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard state.tuckedSide == 0 else { return }
        let w = bounds.width, h = bounds.height
        let c: CGFloat = 18, e: CGFloat = 10
        guard w > c * 2, h > c * 2 else { return }
        addCursorRect(NSRect(x: 0, y: h - c, width: c, height: c), cursor: cursor(for: .topLeft))
        addCursorRect(NSRect(x: w - c, y: h - c, width: c, height: c), cursor: cursor(for: .topRight))
        addCursorRect(NSRect(x: 0, y: 0, width: c, height: c), cursor: cursor(for: .bottomLeft))
        addCursorRect(NSRect(x: w - c, y: 0, width: c, height: c), cursor: cursor(for: .bottomRight))
        addCursorRect(NSRect(x: 0, y: c, width: e, height: h - c * 2), cursor: cursor(for: .left))
        addCursorRect(NSRect(x: w - e, y: c, width: e, height: h - c * 2), cursor: cursor(for: .right))
        addCursorRect(NSRect(x: c, y: h - e, width: w - c * 2, height: e), cursor: cursor(for: .top))
        addCursorRect(NSRect(x: c, y: 0, width: w - c * 2, height: e), cursor: cursor(for: .bottom))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func cursorUpdate(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        let z = resizeZone(at: loc)
        lastZone = z
        cursor(for: z).set()
    }

    override func mouseMoved(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        let z = resizeZone(at: loc)
        if z != lastZone || z != .none {
            lastZone = z
            cursor(for: z).set()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        state.hovered = true
        let loc = convert(event.locationInWindow, from: nil)
        let z = resizeZone(at: loc)
        lastZone = z
        cursor(for: z).set()
    }

    override func mouseExited(with event: NSEvent) {
        state.hovered = false
        lastZone = .none
        NSCursor.arrow.set()
    }

    private func performAspectResize(zone: ResizeZone, in win: NSWindow) {
        let startMouse = NSEvent.mouseLocation
        let startFrame = win.frame
        let ratio = max(0.5, min(3.5, aspectRatio))
        let activeCursor = cursor(for: zone)
        activeCursor.set()
        movieView?.setLiveResizing(true)

        win.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: .greatestFiniteMagnitude, mode: .eventTracking) { event, stop in
            guard let event else { stop.pointee = true; return }
            if event.type == .leftMouseUp { stop.pointee = true; return }
            let cur = NSEvent.mouseLocation
            let dx = cur.x - startMouse.x
            let dy = cur.y - startMouse.y

            var newW = startFrame.width
            switch zone {
            case .right, .topRight, .bottomRight: newW = startFrame.width + dx
            case .left, .topLeft, .bottomLeft: newW = startFrame.width - dx
            case .top: newW = (startFrame.height + dy) * ratio
            case .bottom: newW = (startFrame.height - dy) * ratio
            case .none: break
            }

            newW = min(maxPanelWidth, max(minPanelWidth, round(newW)))
            let newH = max(120, round(newW / ratio))

            var originX = startFrame.origin.x
            var originY = startFrame.origin.y
            switch zone {
            case .left, .topLeft, .bottomLeft: originX = startFrame.maxX - newW
            case .top, .bottom: originX = startFrame.midX - newW / 2
            default: break
            }
            switch zone {
            case .bottom, .bottomLeft, .bottomRight: originY = startFrame.maxY - newH
            case .left, .right: originY = startFrame.midY - newH / 2
            default: break
            }

            win.setFrame(NSRect(x: originX, y: originY, width: newW, height: newH), display: true)
            activeCursor.set()
        }

        movieView?.setLiveResizing(false)
        win.invalidateCursorRects(for: self)
        defaults.set(Double(win.frame.width), forKey: "pipSavedWidth")
        onDragFinished?()
    }

    private func performWindowDrag(in win: NSWindow) {
        let startMouse = NSEvent.mouseLocation
        let startOrigin = win.frame.origin
        var moved = false

        win.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: .greatestFiniteMagnitude, mode: .eventTracking) { event, stop in
            guard let event else { stop.pointee = true; return }
            if event.type == .leftMouseUp { stop.pointee = true; return }
            let cur = NSEvent.mouseLocation
            let dx = cur.x - startMouse.x
            let dy = cur.y - startMouse.y
            if abs(dx) > 2 || abs(dy) > 2 { moved = true }
            win.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
        }

        if moved {
            onDragFinished?()
        } else if state.tuckedSide != 0 {
            onUntuck?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let win = window else { return }
        if state.tuckedSide != 0 {
            performWindowDrag(in: win)
            return
        }
        let loc = convert(event.locationInWindow, from: nil)
        let zone = resizeZone(at: loc)
        if zone != .none {
            performAspectResize(zone: zone, in: win)
            return
        }
        if event.clickCount == 2 {
            onDoubleClickReturn?()
            return
        }
        performWindowDrag(in: win)
    }
}

/// Apple's REAL public macOS Picture-in-Picture (`AVPictureInPictureController` + `AVSampleBufferDisplayLayer`)
/// delivering authentic macOS 26/27 Liquid Glass buttons, native edge tucking, native resize cursors,
/// zero stretch frames (`MovieView` never leaves the window), and automatic fallback panel if unavailable.
private final class PiPBufferFeeder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.mavlo.pip.feed", qos: .userInteractive)
    private weak var layer: AVSampleBufferDisplayLayer?
    private var enqueuedFrames = 0

    var hasEnqueuedFrame: Bool {
        queue.sync { enqueuedFrames > 0 }
    }

    func attach(_ layer: AVSampleBufferDisplayLayer?) {
        queue.sync {
            self.layer = layer
            self.enqueuedFrames = 0
        }
    }

    func flush() {
        queue.async { [weak self] in
            self?.enqueuedFrames = 0
            self?.layer?.sampleBufferRenderer.flush()
        }
    }

    func enqueue(_ pb: CVPixelBuffer) {
        queue.async { [weak self] in
            guard let self, let layer = self.layer else { return }
            guard CVPixelBufferGetWidth(pb) >= 16, CVPixelBufferGetHeight(pb) >= 16 else { return }
            let renderer = layer.sampleBufferRenderer
            if renderer.status == .failed { renderer.flush() }
            var fmtDesc: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pb,
                formatDescriptionOut: &fmtDesc
            ) == noErr, let fmtDesc else { return }
            let nowCM: CMTime = {
                if let tb = layer.controlTimebase {
                    let t = CMTimebaseGetTime(tb)
                    if t.isValid && t.isNumeric { return t }
                }
                return .zero
            }()
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 30),
                presentationTimeStamp: nowCM,
                decodeTimeStamp: .invalid
            )
            var sampleBuf: CMSampleBuffer?
            guard CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pb,
                formatDescription: fmtDesc,
                sampleTiming: &timing,
                sampleBufferOut: &sampleBuf
            ) == noErr, let sampleBuf else { return }
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuf, createIfNecessary: true) as? [NSMutableDictionary],
               let first = attachments.first {
                first[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
            }
            renderer.enqueue(sampleBuf)
            self.enqueuedFrames += 1
        }
    }
}

@MainActor
final class PiPController: NSObject {
    private var avPiP: AVPictureInPictureController?
    private struct RetiringPiP {
        let controller: AVPictureInPictureController
        let layer: AVSampleBufferDisplayLayer?
    }
    private var retiringAVPiP: [ObjectIdentifier: RetiringPiP] = [:]
    private weak var pipDisplayLayer: AVSampleBufferDisplayLayer?
    private var pipFeeder = PiPBufferFeeder()
    private var usingSystemAVPiP = false
    private var startPollTask: Task<Void, Never>?
    private var viewportTask: Task<Void, Never>?
    private var viewportResizeObserver: NSObjectProtocol?
    private var windowsBeforePiP = Set<CGWindowID>()
    private(set) var viewportWindowID: CGWindowID?
    private var programmaticStop = false

    // Fallback custom panel (used only if AVKit reports PiP unavailable)
    private var panel: PiPFloatingPanel?
    private var containerView: PiPContainerView?
    private var overlayState = PiPOverlayState()

    private weak var hostView: SurfaceHostView?
    private weak var movieView: MovieView?
    private var onTogglePlayPause: (() -> Void)?
    private var onSetPaused: ((Bool) -> Void)?
    private var onSeekDelta: ((Double) -> Void)?
    private var onPause: (() -> Void)?
    private var onStateChange: ((Bool) -> Void)?
    private var timeProvider: (() -> (time: Double, duration: Double, speed: Double))?
    private struct PiPSyncSnapshot: Sendable {
        var paused: Bool = false
        var duration: Double = 60.0
        var controllerID: ObjectIdentifier?
    }
    private let pipSyncState = OSAllocatedUnfairLock(initialState: PiPSyncSnapshot())
    private var isPausedState = false
    private var currentAspect = 16.0 / 9.0
    private var systemCanvasAspect = 16.0 / 9.0
    private var subtitleBaseSize: CGFloat = 28
    private var subtitleScale: CGFloat = 28.0 / 720.0
    private var isTransitioning = false

    private(set) var active = false
    private(set) var lastRenderSize: CGSize = .zero
    private(set) var debugWindowSource: String = ""
    var mainWindow: NSWindow? { hostView?.window }

    private func syncTimebase(time: Double, paused: Bool, speed: Double) {
        guard let tb = pipDisplayLayer?.controlTimebase else { return }
        let target = CMTime(seconds: max(0, time), preferredTimescale: 600)
        let current = CMTimebaseGetTime(tb)
        if !current.isValid || abs(current.seconds - target.seconds) > 0.35 {
            CMTimebaseSetTime(tb, time: target)
        }
        let targetRate: Float64 = paused ? 0.0 : Float64(max(0.25, speed))
        if abs(CMTimebaseGetRate(tb) - targetRate) > 0.01 {
            CMTimebaseSetRate(tb, rate: targetRate)
        }
    }


    private func updateSubtitleScale() {
        let screen = hostView?.window?.screen ?? NSScreen.main
        let screenSize = screen?.frame.size ?? CGSize(width: 1440, height: 900)
        let naturalScale = PiPSubtitleSizing.scale(baseSize: subtitleBaseSize, screenSize: screenSize,
                                                     aspect: currentAspect)
        let viewport = panel?.contentView?.bounds.size ?? lastRenderSize
        let videoHeight = min(viewport.height, viewport.width / max(0.5, currentAspect))
        subtitleScale = naturalScale
        if videoHeight >= 16 {
            let pointSize = PiPSubtitleSizing.pointSize(baseSize: subtitleBaseSize, scale: naturalScale,
                                                         videoHeight: videoHeight)
            overlayState.subtitleFontSize = pointSize
            // The subtitle bitmap spans the whole session canvas, even when
            // a wider scene leaves space above and below the active picture.
            subtitleScale = pointSize / viewport.height
        }
        let design = overlayState.subtitleFontDesign
        let designTag = design == .serif ? "serif" : (design == .rounded ? "rounded" : "sans")
        let pictureHeight = overlayState.subtitleInPicture
            ? movieView?.piPPictureHeightFraction(forAspect: systemCanvasAspect) ?? 1
            : 1
        movieView?.setPiPSubtitleText(overlayState.subtitleText, italic: overlayState.subtitleItalic,
                                      backdrop: overlayState.subtitleBackdrop, fontDesign: designTag,
                                      fontScale: Double(subtitleScale), position: overlayState.subtitlePosition,
                                      pictureAspect: overlayState.subtitleInPicture ? systemCanvasAspect / pictureHeight : 0)
    }

    func updateSubtitle(_ text: String, italic: Bool, backdrop: Bool, fontDesign: Font.Design = .default,
                        baseSize: CGFloat = 28, position: Double = 0.05, inPicture: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        overlayState.subtitleText = trimmed
        overlayState.subtitleItalic = italic
        overlayState.subtitleBackdrop = backdrop
        overlayState.subtitleFontDesign = fontDesign
        overlayState.subtitlePosition = position
        overlayState.subtitleInPicture = inPicture
        subtitleBaseSize = baseSize
        updateSubtitleScale()
    }

    func enter(movieView: MovieView,
               aspect: Double,
               paused: Bool,
               time: Double = 0,
               duration: Double = 60,
               speed: Double = 1.0,
               timeProvider: (() -> (time: Double, duration: Double, speed: Double))? = nil,
               onTogglePlayPause: @escaping () -> Void,
               onSetPaused: ((Bool) -> Void)? = nil,
               onSeekDelta: ((Double) -> Void)? = nil,
               onPause: (() -> Void)? = nil,
               onStateChange: @escaping (Bool) -> Void) {
        guard !active, !isTransitioning else { return }
        self.movieView = movieView
        self.hostView = movieView.superview as? SurfaceHostView
        self.onTogglePlayPause = onTogglePlayPause
        self.onSetPaused = onSetPaused
        self.onSeekDelta = onSeekDelta
        self.onPause = onPause
        self.onStateChange = onStateChange
        self.timeProvider = timeProvider
        self.isPausedState = paused
        let safeDur = duration.isFinite ? max(1.0, duration) : 60.0
        let safeAspect = aspect.isFinite ? max(0.5, min(3.5, aspect)) : (16.0 / 9.0)
        self.pipSyncState.withLock { $0.paused = paused; $0.duration = safeDur }
        self.currentAspect = safeAspect
        self.programmaticStop = false

        if AVPictureInPictureController.isPictureInPictureSupported(),
           let host = self.hostView,
           host.window != nil {
            let pipHost = host.pipLayerHost
            windowsBeforePiP = Set(visiblePiPWindows().map(\.id))
            viewportWindowID = nil
            let canvasAspect = max(0.75, min(3, safeAspect))
            // AVKit can keep an opaque placeholder at the source size. Use a
            // small, on-screen source that survives its coordinate rounding.
            let initialSize = CGSize(width: max(2, 2 * canvasAspect), height: 2)
            pipHost.isPiPActive = true
            pipHost.frame = NSRect(origin: .zero, size: initialSize)
            let reusable = avPiP.flatMap { controller in
                abs(systemCanvasAspect - canvasAspect) < 0.005
                    && controller.contentSource?.sampleBufferDisplayLayer === pipHost.displayLayer
                    && !controller.isPictureInPictureActive ? controller : nil
            }
            systemCanvasAspect = canvasAspect
            if reusable == nil {
                releaseSystemController(awaitingStop: false)
                pipHost.prepareDisplayLayer(size: initialSize)
            } else {
                pipHost.setRenderSize(initialSize)
            }
            pipFeeder = PiPBufferFeeder()
            self.lastRenderSize = initialSize
            self.debugWindowSource = "initial"
            let layer = pipHost.displayLayer
            self.pipDisplayLayer = layer
            syncTimebase(time: time, paused: paused, speed: speed)

            // Reuse the native session after a confirmed stop, as in 1.0.0.
            // Interrupted transitions still retire their controller and layer.
            let controller = reusable ?? AVPictureInPictureController(contentSource: .init(
                sampleBufferDisplayLayer: layer,
                playbackDelegate: self
            ))
            controller.delegate = self
            controller.requiresLinearPlayback = false
            avPiP = controller
            pipSyncState.withLock { $0.controllerID = ObjectIdentifier(controller) }

            isTransitioning = true
            usingSystemAVPiP = true
            pipFeeder.attach(layer)
            let feeder = pipFeeder
            movieView.setPiPFrameHandler { pb in
                feeder.enqueue(pb)
            }
            movieView.renderNextFrame {}

            startPollTask?.cancel()
            startPollTask = Task { @MainActor [weak self] in
                for _ in 0..<60 {
                    guard let self, !Task.isCancelled else { return }
                    let validLayerBounds = layer.bounds.width.isFinite && layer.bounds.height.isFinite
                        && layer.bounds.width > 0 && layer.bounds.height > 0
                    if controller.isPictureInPicturePossible && self.pipFeeder.hasEnqueuedFrame && validLayerBounds && pipHost.window != nil {
                        try? await Task.sleep(for: .milliseconds(35))
                        guard !Task.isCancelled, self.usingSystemAVPiP, pipHost.window != nil else { return }
                        controller.invalidatePlaybackState()
                        controller.startPictureInPicture()
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled, self.avPiP === controller, !self.active else { return }
                        if controller.isPictureInPictureActive {
                            self.completeSystemEntry(controller)
                        } else {
                            self.cancelSystemEntry(controller, awaitingStop: true)
                        }
                        return
                    }
                    self.movieView?.renderNextFrame {}
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard let self, !Task.isCancelled, !self.active else { return }
                self.cancelSystemEntry(controller, awaitingStop: false)
            }
            return
        }

        onStateChange(false)
    }

    private func completeSystemEntry(_ controller: AVPictureInPictureController) {
        guard usingSystemAVPiP, avPiP === controller, !programmaticStop, !active else { return }
        startPollTask?.cancel()
        startPollTask = nil
        isTransitioning = false
        active = true
        debugWindowSource = "AVKit"
        startViewportTracking(controller)
        onStateChange?(true)
    }

    private struct PiPWindow {
        let id: CGWindowID
        let size: CGSize
        let own: Bool
    }

    /// Public WindowServer geometry is expressed in screen points. AVKit's
    /// render-size delegate describes media demand, which may remain much
    /// smaller than the actual floating window on Retina displays.
    private func visiblePiPWindows() -> [PiPWindow] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var result: [CGWindowID: PiPWindow] = [:]
        // AVKit can host PiP in our own AppKit window or a separate system process.
        // AppKit window geometry remains available even when Screen Recording is off.
        for window in NSApp.windows where window.isVisible && window !== hostView?.window && window.windowNumber > 0 {
            let id = CGWindowID(window.windowNumber)
            let size = window.contentView?.bounds.size ?? window.frame.size
            if validViewportSize(size) {
                result[id] = PiPWindow(id: id, size: size, own: true)
            }
        }
        if let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] {
            for info in windows {
                let pid = info[kCGWindowOwnerPID as String] as? pid_t
                let owner = info[kCGWindowOwnerName as String] as? String
                let own = pid == ownPID
                guard own || owner == "PIPAgent",
                      let id = info[kCGWindowNumber as String] as? CGWindowID,
                      Int(id) != hostView?.window?.windowNumber, result[id] == nil,
                      let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds),
                      validViewportSize(rect.size),
                      (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05 else { continue }
                result[id] = PiPWindow(id: id, size: rect.size, own: own)
            }
        }
        return Array(result.values)
    }

    private func validViewportSize(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width >= 120 && size.height >= 60
    }

    private func updateSystemViewport() {
        guard usingSystemAVPiP, active, let host = hostView?.pipLayerHost else { return }
        let candidates = visiblePiPWindows()
        let window: PiPWindow?
        if let id = viewportWindowID, let bound = candidates.first(where: { $0.id == id }) {
            window = bound
        } else {
            // AVKit may replace its initial window. A stale ID also blocks render-size callbacks.
            if let viewportResizeObserver {
                NotificationCenter.default.removeObserver(viewportResizeObserver)
                self.viewportResizeObserver = nil
            }
            viewportWindowID = nil
            let newWindows = candidates.filter { !windowsBeforePiP.contains($0.id) }
            let matching = newWindows.filter {
                abs(log(Double($0.size.width / $0.size.height) / systemCanvasAspect)) < 0.35
            }
            if matching.filter(\.own).count == 1 {
                window = matching.first(where: \.own)
            } else {
                window = matching.count == 1 ? matching.first : nil
            }
            viewportWindowID = window?.id
        }
        guard let window else { return }
        if viewportResizeObserver == nil,
           let localWindow = NSApp.windows.first(where: { $0.windowNumber == Int(window.id) }) {
            viewportResizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: localWindow, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateSystemViewport() }
            }
        }
        let size = window.size
        if abs(host.displayLayer.bounds.width - size.width) >= 1
            || abs(host.displayLayer.bounds.height - size.height) >= 1
            || abs(host.frame.width - size.width) >= 1
            || abs(host.frame.height - size.height) >= 1
            || host.displayLayer.position != .zero {
            host.setRenderSize(size)
        }
        if lastRenderSize != size {
            lastRenderSize = size
            updateSubtitleScale()
        }
        debugWindowSource = "AVKit window"
    }

    private func startViewportTracking(_ controller: AVPictureInPictureController) {
        viewportTask?.cancel()
        updateSystemViewport()
        viewportTask = Task { @MainActor [weak self, weak controller] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, let controller, !Task.isCancelled,
                      self.usingSystemAVPiP, self.active, self.avPiP === controller else { return }
                self.updateSystemViewport()
            }
        }
    }

    private func stopViewportTracking() {
        viewportTask?.cancel()
        viewportTask = nil
        if let viewportResizeObserver {
            NotificationCenter.default.removeObserver(viewportResizeObserver)
            self.viewportResizeObserver = nil
        }
        viewportWindowID = nil
        windowsBeforePiP.removeAll()
    }

    private func cancelSystemEntry(_ controller: AVPictureInPictureController, awaitingStop: Bool) {
        guard usingSystemAVPiP, avPiP === controller, !active, let movieView else { return }
        startPollTask?.cancel()
        startPollTask = nil
        stopViewportTracking()
        usingSystemAVPiP = false
        isTransitioning = false
        releaseSystemController(awaitingStop: awaitingStop)
        hostView?.pipLayerHost.isPiPActive = false
        movieView.setPiPFrameHandler(nil)
        pipFeeder.flush()
        pipFeeder.attach(nil)
        onStateChange?(false)
    }

    var transitioning: Bool { isTransitioning }

    func update(paused: Bool, aspect: Double, time: Double? = nil, duration: Double? = nil, speed: Double = 1.0) {
        let changedPause = (isPausedState != paused)
        isPausedState = paused
        let nextDur = duration ?? timeProvider?().duration
        pipSyncState.withLock {
            $0.paused = paused
            if let d = nextDur, d > 1.0 { $0.duration = d }
        }
        if usingSystemAVPiP {
            if aspect.isFinite, abs(aspect - currentAspect) > 0.005 {
                currentAspect = max(0.5, min(3.5, aspect))
                updateSubtitleScale()
            }
            if let time { syncTimebase(time: time, paused: paused, speed: speed) }
            if changedPause { avPiP?.invalidatePlaybackState() }
            return
        }
        guard active else { return }
        overlayState.paused = paused
        guard aspect.isFinite else { return }
        let safeAspect = max(0.5, min(3.5, aspect))
        guard safeAspect != currentAspect, let p = panel else { return }
        currentAspect = safeAspect
        containerView?.aspectRatio = CGFloat(safeAspect)
        p.aspectRatio = NSSize(width: safeAspect * 100.0, height: 100.0)
        p.minSize = NSSize(width: 260, height: round(260 / CGFloat(safeAspect)))
        p.maxSize = NSSize(width: 860, height: max(260, round(860 / CGFloat(safeAspect))))
        let cur = p.frame
        let newH = round(cur.width / CGFloat(safeAspect))
        guard newH != cur.height else { return }
        let visible = (p.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 20
        let newY = min(visible.maxY - newH - margin, max(visible.minY + margin, cur.midY - newH / 2))
        p.setFrame(NSRect(x: cur.origin.x, y: newY, width: cur.width, height: newH), display: true)
    }

    func exit(activateWindow: Bool = false, immediate: Bool = false) {
        startPollTask?.cancel()
        startPollTask = nil

        if usingSystemAVPiP {
            programmaticStop = true
            if let avPiP, avPiP.isPictureInPictureActive {
                avPiP.stopPictureInPicture()
                if immediate {
                    finishSystemAVPiPStop(awaitingStop: true)
                } else {
                    isTransitioning = true
                    startPollTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(3))
                        guard let self, !Task.isCancelled, self.avPiP === avPiP else { return }
                        self.finishSystemAVPiPStop(awaitingStop: true)
                    }
                }
            } else {
                finishSystemAVPiPStop(awaitingStop: true)
            }
            if activateWindow, let targetWin = hostView?.window {
                NSApp.activate(ignoringOtherApps: true)
                targetWin.makeKeyAndOrderFront(nil)
            }
            return
        }

        guard active, !isTransitioning else { return }
        let targetWin = hostView?.window
        let mv = movieView
        let hv = hostView
        let oldPanel = panel

        if immediate || oldPanel == nil {
            active = false
            isTransitioning = false
            NSCursor.arrow.set()
            mv?.setLiveResizing(false)
            mv?.alphaValue = 1.0
            if let hv, let mv { hv.attach(mv) }
            containerView = nil
            panel = nil
            oldPanel?.delegate = nil
            oldPanel?.orderOut(nil)
            oldPanel?.contentView = nil
            oldPanel?.close()
            onStateChange?(false)
            if activateWindow, let targetWin {
                NSApp.activate(ignoringOtherApps: true)
                targetWin.makeKeyAndOrderFront(nil)
            }
            return
        }

        isTransitioning = true
        active = false
        NSCursor.arrow.set()
        mv?.setLiveResizing(false)
        if activateWindow, let targetWin {
            NSApp.activate(ignoringOtherApps: true)
            targetWin.makeKeyAndOrderFront(nil)
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.13
            oldPanel?.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.containerView = nil
                self.panel = nil
                oldPanel?.delegate = nil
                oldPanel?.orderOut(nil)
                oldPanel?.contentView = nil
                oldPanel?.close()

                mv?.alphaValue = 0
                if let hv, let mv { hv.attach(mv) }
                self.onStateChange?(false)
                self.isTransitioning = false
                guard let mv else { return }
                var restored = false
                let fadeInMain = { [weak mv] in
                    guard !restored, let mv else { return }
                    restored = true
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.16
                        mv.animator().alphaValue = 1.0
                    }
                }
                mv.renderNextFrame { fadeInMain() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { fadeInMain() }
            }
        })
    }

    private func releaseSystemController(awaitingStop: Bool) {
        guard let controller = avPiP else { return }
        avPiP = nil
        let retiringLayer = pipDisplayLayer
        pipDisplayLayer = nil
        pipSyncState.withLock { $0.controllerID = nil }
        guard awaitingStop else {
            controller.delegate = nil
            return
        }
        // AVKit can deliver didStart/didStop after an immediate teardown. Keep
        // the old controller alive briefly so a late native window can close.
        let id = ObjectIdentifier(controller)
        retiringAVPiP[id] = RetiringPiP(controller: controller, layer: retiringLayer)
        Task { @MainActor [weak self, weak controller] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, let controller, self.retiringAVPiP[id]?.controller === controller else { return }
            if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
            controller.delegate = nil
            self.retiringAVPiP.removeValue(forKey: id)
        }
    }

    private func finishSystemAVPiPStop(awaitingStop: Bool = false) {
        startPollTask?.cancel()
        startPollTask = nil
        stopViewportTracking()
        let wasActive = active
        usingSystemAVPiP = false
        isTransitioning = false
        active = false
        programmaticStop = false
        if awaitingStop {
            releaseSystemController(awaitingStop: true)
        } else {
            pipSyncState.withLock { $0.controllerID = nil }
        }
        hostView?.pipLayerHost.isPiPActive = false
        movieView?.setPiPFrameHandler(nil)
        pipFeeder.flush()
        pipFeeder.attach(nil)
        // AVKit can close a window during a host transition without a user
        // pause. Only the native playback delegate changes the play state.
        if wasActive { onStateChange?(false) }
    }

    // MARK: - Fallback Floating Panel (only if AVPictureInPictureController is unavailable)

    private func snapPanelToEdgeOrTuck(_ panel: NSPanel) {
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let cur = panel.frame
        let margin: CGFloat = 20
        let peek: CGFloat = 36
        let minY = visible.minY + margin
        let maxY = max(minY, visible.maxY - cur.height - margin)

        let targetY: CGFloat
        if abs(cur.origin.y - minY) <= 72 { targetY = minY }
        else if abs(cur.origin.y - maxY) <= 72 { targetY = maxY }
        else { targetY = min(maxY, max(minY, cur.origin.y)) }

        let tuckedLeft = cur.minX < visible.minX - cur.width * 0.24
        let tuckedRight = cur.maxX > visible.maxX + cur.width * 0.24

        let targetX: CGFloat
        if tuckedLeft {
            targetX = visible.minX - cur.width + peek
            overlayState.tuckedSide = -1
            overlayState.hovered = false
            movieView?.alphaValue = 0.22
        } else if tuckedRight {
            targetX = visible.maxX - peek
            overlayState.tuckedSide = 1
            overlayState.hovered = false
            movieView?.alphaValue = 0.22
        } else {
            overlayState.tuckedSide = 0
            movieView?.alphaValue = 1.0
            let distLeft = abs(cur.minX - (visible.minX + margin))
            let distRight = abs(cur.maxX - (visible.maxX - margin))
            let onRight = distRight <= distLeft
            targetX = onRight ? (visible.maxX - cur.width - margin) : (visible.minX + margin)
            defaults.set(onRight ? 1 : 0, forKey: "pipSideRight")
            defaults.set(Double((targetY - minY) / max(1, maxY - minY)), forKey: "pipYFraction")
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(NSRect(origin: NSPoint(x: targetX, y: targetY), size: cur.size), display: true)
        }
    }

    private func untuckPanel(_ panel: NSPanel) {
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let cur = panel.frame
        let margin: CGFloat = 20
        let side = overlayState.tuckedSide != 0 ? overlayState.tuckedSide : 1
        let targetX = side < 0 ? (visible.minX + margin) : (visible.maxX - cur.width - margin)
        overlayState.tuckedSide = 0
        movieView?.alphaValue = 1.0
        defaults.set(side < 0 ? 0 : 1, forKey: "pipSideRight")
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            panel.animator().setFrame(NSRect(origin: NSPoint(x: targetX, y: cur.origin.y), size: cur.size), display: true)
        }
    }

    private func enterFallbackPanel(movieView: MovieView, aspect: Double, paused: Bool) {
        debugWindowSource = "fallback"
        overlayState.paused = paused
        overlayState.hovered = false
        overlayState.tuckedSide = 0

        let safeAspect = max(0.5, min(3.5, aspect))
        currentAspect = safeAspect
        let ratio = NSSize(width: safeAspect * 100.0, height: 100.0)
        let savedW = defaults.double(forKey: "pipSavedWidth")
        let width: CGFloat = savedW >= 260 && savedW <= 860 ? CGFloat(savedW) : 460
        let height = round(width / CGFloat(safeAspect))
        let size = NSSize(width: width, height: height)
        let screenFrame = (hostView?.window?.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 20
        let onRight = (defaults.object(forKey: "pipSideRight") as? Int ?? 1) != 0
        let yFrac = min(1.0, max(0.0, defaults.object(forKey: "pipYFraction") as? Double ?? 0.0))
        let minY = screenFrame.minY + margin
        let maxY = max(minY, screenFrame.maxY - height - margin)
        let origin = NSPoint(
            x: onRight ? (screenFrame.maxX - width - margin) : (screenFrame.minX + margin),
            y: minY + CGFloat(yFrac) * (maxY - minY)
        )

        let p = PiPFloatingPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.acceptsMouseMovedEvents = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.aspectRatio = ratio
        p.minSize = NSSize(width: 260, height: round(260 / CGFloat(safeAspect)))
        p.maxSize = NSSize(width: 860, height: max(260, round(860 / CGFloat(safeAspect))))
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = false
        p.delegate = self

        let container = PiPContainerView(frame: NSRect(origin: .zero, size: size), state: overlayState)
        container.movieView = movieView
        container.aspectRatio = CGFloat(safeAspect)
        container.layer?.cornerRadius = 16
        container.layer?.masksToBounds = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        container.layer?.borderWidth = 1.0
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor

        movieView.removeFromSuperview()
        movieView.translatesAutoresizingMaskIntoConstraints = true
        movieView.autoresizingMask = [.width, .height]
        movieView.frame = container.bounds
        movieView.alphaValue = 1.0
        container.addSubview(movieView)

        let swiftUIOverlay = PiPSwiftUIOverlay(
            state: overlayState,
            onClose: { [weak self] in self?.onPause?(); self?.exit(activateWindow: false) },
            onReturn: { [weak self] in self?.exit(activateWindow: true) },
            onTogglePlayPause: { [weak self] in self?.onTogglePlayPause?() },
            onSeekBackTen: { [weak self] in self?.onSeekDelta?(-10) },
            onSeekForwardTen: { [weak self] in self?.onSeekDelta?(10) },
            onUntuck: { [weak self, weak p] in guard let self, let p else { return }; self.untuckPanel(p) }
        )
        let host = NSHostingView(rootView: swiftUIOverlay)
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        host.frame = container.bounds
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        container.hostingView = host
        container.addSubview(host)

        container.onDragFinished = { [weak self, weak p] in guard let self, let p else { return }; self.snapPanelToEdgeOrTuck(p) }
        container.onUntuck = { [weak self, weak p] in guard let self, let p else { return }; self.untuckPanel(p) }
        container.onDoubleClickReturn = { [weak self] in self?.exit(activateWindow: true) }

        p.contentView = container
        p.setFrame(NSRect(origin: origin, size: size), display: false)
        p.alphaValue = 0
        p.orderFrontRegardless()
        p.invalidateCursorRects(for: container)

        self.panel = p
        self.containerView = container
        viewportWindowID = p.windowNumber > 0 ? CGWindowID(p.windowNumber) : nil
        lastRenderSize = size
        updateSubtitleScale()
        self.active = true
        onStateChange?(true)

        var revealed = false
        let revealPanel = { [weak p] in
            guard !revealed, let p else { return }
            revealed = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                p.animator().alphaValue = 1
            }
        }
        movieView.renderNextFrame { revealPanel() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { revealPanel() }
    }
}

extension PiPController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self, self.usingSystemAVPiP, self.avPiP === pictureInPictureController,
                  !self.programmaticStop else {
                if pictureInPictureController.isPictureInPictureActive {
                    pictureInPictureController.stopPictureInPicture()
                }
                return
            }
            self.completeSystemEntry(pictureInPictureController)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.cancelSystemEntry(pictureInPictureController, awaitingStop: false)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        Task { @MainActor [weak self] in
            guard let self, self.usingSystemAVPiP, self.avPiP === pictureInPictureController else {
                completionHandler(true)
                return
            }
            if let win = self.hostView?.window {
                NSApp.activate(ignoringOtherApps: true)
                win.makeKeyAndOrderFront(nil)
            }
            completionHandler(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.usingSystemAVPiP, self.avPiP === pictureInPictureController {
                guard self.active || self.programmaticStop,
                      !pictureInPictureController.isPictureInPictureActive else { return }
                self.finishSystemAVPiPStop()
            } else if let retired = self.retiringAVPiP.removeValue(forKey: ObjectIdentifier(pictureInPictureController)) {
                retired.controller.delegate = nil
            }
        }
    }
}

extension PiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        let accepted = pipSyncState.withLock { state in
            guard state.controllerID == ObjectIdentifier(pictureInPictureController) else { return false }
            state.paused = !playing
            return true
        }
        guard accepted else { return }
        Task { @MainActor [weak self] in
            guard let self, self.usingSystemAVPiP, self.avPiP === pictureInPictureController else { return }
            self.isPausedState = !playing
            if let setP = self.onSetPaused { setP(!playing) }
            else { self.onTogglePlayPause?() }
            self.avPiP?.invalidatePlaybackState()
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        let dur = pipSyncState.withLock { max(1.0, $0.duration) }
        return CMTimeRange(start: .zero, duration: CMTime(seconds: dur, preferredTimescale: 600))
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        pipSyncState.withLock { $0.paused }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        Task { @MainActor [weak self] in
            guard let self, self.usingSystemAVPiP,
                  self.avPiP === pictureInPictureController else { return }
            self.updateSystemViewport()
            guard self.viewportWindowID == nil, self.active,
                  let host = self.hostView?.pipLayerHost,
                  newRenderSize.width >= 16, newRenderSize.height >= 16 else { return }
            let scale = max(1, host.window?.backingScaleFactor ?? 1)
            let size = CGSize(width: max(150, round(CGFloat(newRenderSize.width) / scale)),
                              height: max(80, round(CGFloat(newRenderSize.height) / scale)))
            host.setRenderSize(size)
            self.lastRenderSize = size
            self.updateSubtitleScale()
            self.debugWindowSource = "AVKit render demand"
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        let delta = skipInterval.seconds
        Task { @MainActor [weak self] in
            defer { completionHandler() }
            guard let self, self.usingSystemAVPiP, self.avPiP === pictureInPictureController else { return }
            self.onSeekDelta?(delta)
            if let st = self.timeProvider?() {
                self.syncTimebase(time: max(0, st.time + delta), paused: self.isPausedState, speed: st.speed)
            }
        }
    }
}

extension PiPController: NSWindowDelegate {
    func windowDidResize(_ notification: Notification) {
        guard let panel, notification.object as? NSWindow === panel else { return }
        lastRenderSize = panel.contentView?.bounds.size ?? panel.frame.size
        updateSubtitleScale()
    }

    func windowWillClose(_ notification: Notification) {
        if active { exit(activateWindow: false, immediate: true) }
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

        let matchedScreen = NSScreen.screens.first { displayID(for: $0) == targetID }
            ?? (targetID == primaryID ? fallbackScreen : nil)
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
        if let previous = originalDisplay, previous != id { restore() }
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

/// Dims secondary monitors with black curtains when playing full-screen in a dark room.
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

/// Integrates Mavlo with macOS hardware media keys, AirPods play/pause, and Control Center Now Playing.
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

    func updateArtwork(data: Data) {
        guard let img = NSImage(data: data) else { return }
        let artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in NSImage(data: data) ?? NSImage() }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyArtwork] = artwork
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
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
    var isForced: Bool = false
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

    static func subtitleLabel(lang: String, title: String, forced: Bool, fallbackID: String, external: Bool) -> String {
        let language = SubtitleTrackMetadata.languageName(lang)
        let lowerTitle = title.lowercased()
        var qualifiers = [String]()
        if forced || lowerTitle.contains("forced") { qualifiers.append("Forced") }
        if lowerTitle.contains("sdh") || lowerTitle.contains("hearing") { qualifiers.append("SDH") }
        if lowerTitle.contains("commentary") { qualifiers.append("Commentary") }
        if lowerTitle.contains("signs") || lowerTitle.contains("songs") { qualifiers.append("Signs & Songs") }
        if lowerTitle.contains("(translated)") { qualifiers.append("Translated") }

        var parts = [language ?? SubtitleTrackMetadata.readableTitle(title, external: external, fallbackID: fallbackID)]
        parts.append(contentsOf: qualifiers)
        return parts.joined(separator: " · ")
    }
}

private extension VideoInsets {
    var ffmpegFilters: [String] {
        isZero ? [] : ["crop=iw-\(2 * horizontal):ih-\(2 * vertical):\(horizontal):\(vertical)"]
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

    private static let hasZscaleTonemap: Bool = {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
        task.arguments = ["-hide_banner", "-filters"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        task.waitUntilExit()
        return out.contains(" zscale ") && out.contains(" tonemap ")
    }()

    private func cacheKey(filmKey: String, cropInset: Int, isHDR: Bool) -> String {
        "\(filmKey)-0-\(isHDR && Self.hasZscaleTonemap ? "hdr" : "sdr")"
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
        await prewarm(
            for: film,
            duration: dur,
            cropInset: 0,
            cropHeight: 0
        )
    }

    func prewarm(for film: Film, duration: Double, cropInset: Int, cropHeight: Int, isHDR: Bool = false) async {
        guard film.url.isFileURL, duration > 15 else { return }
        let useTonemap = isHDR && Self.hasZscaleTonemap
        let cKey = cacheKey(filmKey: film.key, cropInset: cropInset, isHDR: useTonemap)
        let step = computeStep(for: duration)
        stepSeconds[cKey] = step

        guard !prewarmedKeys.contains(cKey) else { return }
        prewarmedKeys.insert(cKey)

        let dir = cache.appendingPathComponent("thumbs-\(cKey)", isDirectory: true)
        let loaded = loadDiskThumbnails(into: cKey, dir: dir, step: step)
        if loaded >= max(16, Int(duration / step) - 2) { return }

        let filmPath = film.url.path
        let result = await Task.detached(priority: .utility) { () -> Bool in
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            func runPass(tonemap: Bool) -> Bool {
                var vfParts = ["fps=1/\(Int(step))", "scale=240:-2:flags=fast_bilinear"]
                if tonemap {
                    vfParts.append("zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p")
                }
                let task = Process()
                task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
                task.qualityOfService = .utility
                task.arguments = [
                    "-nostdin", "-v", "error", "-an", "-sn", "-dn", "-threads", "2",
                    "-skip_frame", "nokey",
                    "-i", filmPath,
                    "-filter_threads", "1", "-vf", vfParts.joined(separator: ","),
                    "-q:v", "11", "-y",
                    dir.appendingPathComponent("%04d.jpg").path
                ]
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                do { try task.run() } catch { return false }
                task.waitUntilExit()
                return task.terminationStatus == 0
            }
            if useTonemap, runPass(tonemap: true) { return true }
            return runPass(tonemap: false)
        }.value

        if result {
            _ = loadDiskThumbnails(into: cKey, dir: dir, step: step)
        } else {
            prewarmedKeys.remove(cKey)
        }
    }

    func thumbnail(for film: Film, at seconds: Double, cropInset: Int, cropHeight: Int, isHDR: Bool = false) async -> Data? {
        guard film.url.isFileURL else { return nil }
        let useTonemap = isHDR && Self.hasZscaleTonemap
        let cKey = cacheKey(filmKey: film.key, cropInset: cropInset, isHDR: useTonemap)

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

        // Existing prewarm strips are usable before the background pass completes.
        let stripPrefix = "\(cKey)-"
        if let step = stepSeconds[cKey], step > 0 {
            for offset in [-2, 2, -3, 3] {
                let point = max(0, Int((seconds / step).rounded()) + offset)
                if let hit = memory["\(stripPrefix)\(point * Int(step))"] { return hit }
                let file = cache.appendingPathComponent("thumbs-\(cKey)", isDirectory: true)
                    .appendingPathComponent(String(format: "%04d.jpg", point + 1))
                if let hit = try? Data(contentsOf: file), !hit.isEmpty { return hit }
            }
        }

        // 2. Instant lookup from exact on-demand memory cache.
        let bucket = max(0, Int((seconds / 5.0).rounded()) * 5)
        let key = "\(cKey)-exact-\(bucket)"
        if let hit = memory[key] { return hit }
        guard !Task.isCancelled else { return nil }

        // 3. Fast single-keyframe extraction run detached so concurrent hovers never block each other.
        let filmPath = film.url.path
        let data = await Task.detached(priority: .userInitiated) { () -> Data? in
            func runSingle(tonemap: Bool) -> Data? {
                var vfParts = [String]()
                vfParts.append("scale=240:-2:flags=fast_bilinear")
                if tonemap {
                    vfParts.append("zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p")
                }
                let task = Process()
                task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
                task.qualityOfService = .userInitiated
                task.arguments = [
                    "-nostdin", "-v", "error", "-an", "-sn", "-dn",
                    "-threads", "2", "-noaccurate_seek", "-ss", String(bucket), "-i", filmPath,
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
            }
            if useTonemap, let mapped = runSingle(tonemap: true) { return mapped }
            return runSingle(tonemap: false)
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
        task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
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
            } else if (lower.contains("intro") || lower.contains("opening") || lower == "op" || lower.contains("title sequence")),
                      nextTime - ch.time <= 210 {
                found.append(SkipSegment(id: "ch-intro-\(idx)", kind: .intro, start: ch.time, end: nextTime))
            } else if !found.contains(where: { $0.kind == .credits }),
                      TraktPlaybackPolicy.chapterStartsCredits(ch.title),
                      ch.time > duration * 0.65 {
                found.append(SkipSegment(id: "ch-credits-\(idx)", kind: .credits, start: ch.time, end: nextTime))
            }
        }
        return mergedOpenings(found)
    }

    static func mergedOpenings(_ segments: [SkipSegment]) -> [SkipSegment] {
        var openings: [SkipSegment] = []
        for item in segments.filter({ $0.kind == .intro }).sorted(by: { $0.start < $1.start }) {
            if let previous = openings.last, item.start <= previous.end + 1.5 {
                openings[openings.count - 1] = SkipSegment(id: previous.id, kind: .intro,
                    start: previous.start, end: max(previous.end, item.end))
            } else {
                openings.append(item)
            }
        }
        return segments.filter { $0.kind != .intro } + openings
    }
}

/// Free, zero-API-key OpenSubtitles v3 search and download (ordered by popularity within preferred languages).
enum OnlineSubtitleClient {
    private struct Response: Decodable {
        struct Item: Decodable {
            let id: String
            let url: String
            let lang: String
            let forced: Bool?
            let foreign_parts_only: Bool?
            let title: String?
            let name: String?
            let filename: String?
        }
        let subtitles: [Item]?
    }

    /// Detects forced / foreign-parts-only labels in track titles, filenames, URLs, or headers.
    static func isForcedMetadata(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        guard !lower.isEmpty else { return false }
        if lower.contains("non-forced") || lower.contains("non forced") || lower.contains("unforced") || lower.contains("no forced") {
            return false
        }
        let pattern = #"(?:^|[\s._\-\(\[\{/=])(forced|foreign[\s._\-]*(parts|only|audio|dialogue)|signs[\s._\-]*(&|and|/)[\s._\-]*songs|signs[\s._\-]*only)(?:$|[\s._\-\)\]\}/&])"#
        return lower.range(of: pattern, options: .regularExpression) != nil
    }

    /// Classifies downloaded subtitle content as forced vs. full using headers + cue density.
    /// Returns `nil` if the file contains no valid subtitle cues.
    private static func classifyForcedContent(data: Data, headerHint: String, mediaDuration: Double, isMovie: Bool) -> Bool? {
        let text = DownloadedSubtitleText.prepared(data).text
            ?? String(data: data, encoding: .isoLatin1)
            ?? String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline)

        let isAss = text.contains("[Script Info]") || text.contains("Dialogue:")
        var cueCount = 0
        for line in lines {
            if isAss {
                if line.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("dialogue:") {
                    cueCount += 1
                }
            } else if line.contains("-->") {
                cueCount += 1
            }
        }
        guard cueCount > 0 else { return nil }

        if isForcedMetadata(headerHint) { return true }
        let topHeader = lines.prefix(12).joined(separator: "\n")
        if isForcedMetadata(topHeader) { return true }

        let effectiveSec = mediaDuration > 60 ? mediaDuration : (isMovie ? 5700.0 : 2400.0)
        let minutes = max(5.0, effectiveSec / 60.0)
        let cuesPerMin = Double(cueCount) / minutes
        return cueCount <= 95 && cuesPerMin <= 1.25
    }

    static func search(imdbID: String, season: Int?, episode: Int?, preferredLangs: [String]) async -> [OnlineSubtitle] {
        await searchAvailable(imdbID: imdbID, season: season, episode: episode, preferredLangs: preferredLangs) ?? []
    }

    // A failed request is different from a successful search without a preferred language.
    static func searchAvailable(imdbID: String, season: Int?, episode: Int?, preferredLangs: [String]) async -> [OnlineSubtitle]? {
        let type = (season != nil && episode != nil) ? "series" : "movie"
        let idPath = (season != nil && episode != nil) ? "\(imdbID):\(season!):\(episode!)" : imdbID
        guard let url = URL(string: "https://opensubtitles-v3.strem.io/subtitles/\(type)/\(idPath).json"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(Response.self, from: data),
              decoded.subtitles != nil else { return nil }

        let items = (decoded.subtitles ?? []).compactMap { item -> OnlineSubtitle? in
            guard let subURL = URL(string: item.url) else { return nil }
            let language = SubtitleTrackMetadata.languageTag(item.lang) ?? ""
            let name = SubtitleTrackMetadata.languageName(language) ?? "Unknown language"
            let metaText = [item.title, item.name, item.filename, item.url].compactMap { $0 }.joined(separator: " ")
            let forced = (item.forced == true) || (item.foreign_parts_only == true) || isForcedMetadata(metaText)
            return OnlineSubtitle(id: item.id, lang: language, displayLang: name, url: subURL, isForced: forced)
        }

        func rankStyledFirst(_ list: [OnlineSubtitle]) -> [OnlineSubtitle] {
            let styled = list.filter { let e = $0.url.pathExtension.lowercased(); return e == "ass" || e == "ssa" }
            let plain = list.filter { let e = $0.url.pathExtension.lowercased(); return e != "ass" && e != "ssa" }
            return styled + plain
        }
        let preferred = rankStyledFirst(items.filter { SubtitleTrackMetadata.matches($0.lang, preferences: preferredLangs) })
        let others = rankStyledFirst(items.filter { !SubtitleTrackMetadata.matches($0.lang, preferences: preferredLangs) })
        return preferred + others
    }

    private static func writeSubtitleData(_ data: Data, for sub: OnlineSubtitle, filmKey: String, suffix: String = "") -> URL? {
        let safeID = sub.id.filter { $0.isLetter || $0.isNumber }
        let urlExt = sub.url.pathExtension.lowercased()
        let prepared = DownloadedSubtitleText.prepared(data)
        let preview = prepared.text.map { String($0.prefix(2048)) } ?? String(decoding: data.prefix(2048), as: UTF8.self)
        let ext: String
        if urlExt == "ass" || urlExt == "ssa" || preview.contains("[Script Info]") || preview.contains("Dialogue:") {
            ext = urlExt == "ssa" ? "ssa" : "ass"
        } else if urlExt == "vtt" || preview.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("WEBVTT") {
            ext = "vtt"
        } else {
            ext = "srt"
        }
        let language = SubtitleTrackMetadata.languageTag(sub.lang) ?? "und"
        let dest = cache.appendingPathComponent("osub-\(filmKey)-\(safeID)\(suffix).\(language).\(ext)")
        do {
            try prepared.data.write(to: dest, options: .atomic)
            return dest
        } catch { return nil }
    }

    static func download(_ sub: OnlineSubtitle, filmKey: String) async -> URL? {
        guard let (data, resp) = try? await URLSession.shared.data(from: sub.url),
              (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return nil }
        return writeSubtitleData(data, for: sub, filmKey: filmKey)
    }

    /// Downloads the first preferred candidate matching the requested forced vs. full mode,
    /// strictly excluding forced tracks when full subs are requested and vice versa.
    static func downloadMatching(_ candidates: [OnlineSubtitle],
                                 filmKey: String,
                                 forcedOnly: Bool,
                                 mediaDuration: Double,
                                 isMovie: Bool) async -> (sub: OnlineSubtitle, url: URL)? {
        let ordered: [OnlineSubtitle]
        if forcedOnly {
            let tagged = candidates.filter(\.isForced)
            let untagged = candidates.filter { !$0.isForced }
            ordered = tagged + untagged
        } else {
            ordered = candidates.filter { !$0.isForced }
        }

        let maxAttempts = forcedOnly ? 8 : 6
        for sub in ordered.prefix(maxAttempts) {
            if Task.isCancelled { return nil }
            guard let (data, resp) = try? await URLSession.shared.data(from: sub.url),
                  let http = resp as? HTTPURLResponse,
                  http.statusCode == 200, !data.isEmpty else { continue }
            let disposition = http.value(forHTTPHeaderField: "Content-Disposition") ?? ""
            let hint = disposition + " " + sub.url.absoluteString
            guard let detectedForced = classifyForcedContent(
                data: data,
                headerHint: hint,
                mediaDuration: mediaDuration,
                isMovie: isMovie
            ) else { continue }
            let effectiveForced = sub.isForced || detectedForced
            guard effectiveForced == forcedOnly else { continue }
            if let file = writeSubtitleData(data, for: sub, filmKey: filmKey, suffix: forcedOnly ? "-forced" : "") {
                return (sub, file)
            }
        }
        return nil
    }
}

struct SubtitleSyncResult: Sendable {
    let delay: Double
    let speed: Double

    static func consensus(_ samples: [(time: Double, lag: Double)]) -> Self? {
        guard samples.count >= 2 else { return nil }
        // Fit only common frame-rate conversions, with a third window for drift.
        let rates: [Double] = [1.0, 24/25.0, 25/24.0, 1000/1001.0, 1001/1000.0,
                     24000/25025.0, 25025/24000.0]
        var best: Self?
        var support = 0
        for rate in rates {
            let offsets = samples.map { $0.lag - $0.time * (1 - 1 / rate) }
            for center in offsets {
                let agreeing = offsets.filter { abs($0 - center) <= 0.45 }.sorted()
                guard let low = agreeing.first, let high = agreeing.last, agreeing.count > support, agreeing.count * 2 > samples.count,
                      agreeing.count >= (rate == 1 && abs(center) < 2 && high - low <= 0.45 ? 2 : 3) else { continue }
                support = agreeing.count
                let mid = support / 2
                let delay = (agreeing[mid] + agreeing[(support - 1) / 2]) / 2
                best = Self(delay: rate == 1 && abs(delay) < 0.25 ? 0 : delay, speed: rate)
            }
        }
        return best
    }
}

/// Aligns text subtitle cues to spoken dialogue using multi-window speech-band envelope
/// cross-correlation, automatically fixing both constant offsets (sub-delay) and PAL/NTSC
/// framerate drift (sub-speed).
actor SubtitleSync {
    static let shared = SubtitleSync()
    private let binHz = 10.0

    func estimateSync(mediaPath: String, audioFFIndex: Int?, subtitlePath: String?,
                      subtitleFFIndex: Int?, duration: Double) async -> SubtitleSyncResult? {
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

        func correlateWindow(start: Double, length: Double) -> Double? {
            guard !Task.isCancelled, length >= 40,
                  let audioEnv = extractSpeechEnvelope(mediaPath: mediaPath, audioFFIndex: audioFFIndex,
                                                       start: start, length: length) else { return nil }
            let subEnv = buildSubtitleEnvelope(cues: cues, start: start, count: audioEnv.count)
            let activeBins = subEnv.reduce(0) { $0 + ($1 > 0.5 ? 1 : 0) }
            guard activeBins >= 25 else { return nil }
            return bestLag(audio: audioEnv, subs: subEnv, maxLagBins: Int(60.0 * binHz))
        }

        if duration >= 125 {
            // Require independent stretches of dialogue to agree after correction.
            let length = min(240.0, duration * (duration >= 900 ? 0.12 : 0.32))
            var samples: [(time: Double, lag: Double)] = []
            let starts = duration >= 900 ? [0.32, 0.74, 0.12, 0.58, 0.46] : [0.01, 0.67, 0.34]
            for fraction in starts {
                if Task.isCancelled { return nil }
                let start = duration * fraction
                if let lag = correlateWindow(start: start, length: length), abs(lag) < 59 {
                    samples.append((start + length / 2, lag))
                }
                if samples.count >= 3, let result = SubtitleSyncResult.consensus(samples),
                   result.speed == 1, result.delay == 0 { return result }
            }
            return SubtitleSyncResult.consensus(samples)
        }

        let windowLen = min(600.0, max(120.0, duration - 40.0))
        let candidateFractions = [0.15, 0.35, 0.55]
        let windowStart: Double = candidateFractions
            .map { min(max(20.0, duration * $0), max(20.0, duration - windowLen - 15.0)) }
            .max(by: { a, b in
                let countA = cues.filter { $0.0 >= a && $0.0 <= a + windowLen }.count
                let countB = cues.filter { $0.0 >= b && $0.0 <= b + windowLen }.count
                return countA < countB
            }) ?? max(20.0, duration * 0.15)
        guard let lag = correlateWindow(start: windowStart, length: windowLen) else { return nil }
        return SubtitleSyncResult(delay: lag, speed: 1.0)
    }

    private func extractSubtitle(mediaPath: String, streamIndex: Int) -> URL? {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mavlo-sync-\(UUID().uuidString).srt")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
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
        task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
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


/// Aligns an external audio track (dub / commentary) to the video's primary audio track using
/// speech-band envelope cross-correlation (up to ±30 s offset).
actor AudioTrackSync {
    static let shared = AudioTrackSync()
    private let binHz = 20.0

    func estimateDelay(mediaPath: String, externalAudioPath: String, duration: Double) async -> Double? {
        guard duration > 45,
              FileManager.default.fileExists(atPath: mediaPath),
              FileManager.default.fileExists(atPath: externalAudioPath) else { return nil }
        let start = max(20.0, min(duration * 0.20, duration - 200.0))
        let length = min(180.0, max(60.0, duration - start - 10.0))
        guard length >= 60 else { return nil }
        async let refTask = extractEnvelope(path: mediaPath, map: "0:a:0", start: start, length: length)
        async let extTask = extractEnvelope(path: externalAudioPath, map: "0:a:0", start: start, length: length)
        guard let ref = await refTask, let ext = await extTask, !Task.isCancelled else { return nil }
        return bestLag(ref: ref, ext: ext, maxLagBins: Int(30.0 * binHz))
    }

    private func extractEnvelope(path: String, map: String, start: Double, length: Double) async -> [Float]? {
        let hz = binHz
        return await Task.detached(priority: .utility) { () -> [Float]? in
            let sampleRate = 4000
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            task.qualityOfService = .utility
            task.arguments = [
                "-nostdin", "-v", "error", "-drc_scale", "0",
                "-ss", String(format: "%.2f", start), "-t", String(format: "%.2f", length),
                "-i", path, "-map", map, "-vn", "-sn", "-dn",
                "-af", "highpass=f=220,lowpass=f=3400",
                "-ac", "1", "-ar", String(sampleRate), "-f", "f32le", "-"
            ]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0, data.count >= sampleRate * 20 else { return nil }
            let spb = max(1, Int(Double(sampleRate) / hz))
            let sampleCount = data.count / MemoryLayout<Float>.size
            let bins = sampleCount / spb
            guard bins >= 300 else { return nil }
            var env = [Float](repeating: 0, count: bins)
            data.withUnsafeBytes { raw in
                let floats = raw.bindMemory(to: Float.self)
                var absBuf = [Float](repeating: 0, count: spb)
                for b in 0..<bins {
                    let off = b * spb
                    vDSP_vabs(floats.baseAddress! + off, 1, &absBuf, 1, vDSP_Length(spb))
                    var mean: Float = 0
                    vDSP_meanv(absBuf, 1, &mean, vDSP_Length(spb))
                    env[b] = log1pf(mean * 60.0)
                }
            }
            return env
        }.value
    }

    private func bestLag(ref: [Float], ext: [Float], maxLagBins: Int) -> Double? {
        let n = min(ref.count, ext.count)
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
        let r = normalize(ref)
        let e = normalize(ext)
        var scores = [Double]()
        scores.reserveCapacity(lagLimit * 2 + 1)
        var bestScore = -Double.infinity
        var bestBin = 0
        r.withUnsafeBufferPointer { rPtr in
            e.withUnsafeBufferPointer { ePtr in
                for lag in -lagLimit...lagLimit {
                    let count = n - abs(lag)
                    let rStart = lag >= 0 ? lag : 0
                    let eStart = lag >= 0 ? 0 : -lag
                    var dot: Float = 0
                    vDSP_dotpr(rPtr.baseAddress! + rStart, 1, ePtr.baseAddress! + eStart, 1, &dot, vDSP_Length(count))
                    let score = Double(dot) * (Double(n) / Double(count))
                    scores.append(score)
                    if score > bestScore { bestScore = score; bestBin = lag }
                }
            }
        }
        let mean = scores.reduce(0, +) / Double(scores.count)
        let variance = scores.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(scores.count)
        let zScore = variance > 1e-9 ? (bestScore - mean) / sqrt(variance) : 0
        guard bestScore >= 0.12, zScore >= 3.5 else { return nil }
        return Double(bestBin) / binHz
    }
}

/// Verified active on-screen speaker in normalized video coordinates (0..1, top-left origin).
struct ActiveSpeaker: Equatable, Sendable {
    let speakerID: Int
    let speakerBox: CGRect
    let mouthPoint: CGPoint
    let confidence: Double
    var yaw: Double = 0.0
}

/// Frame-level or lookahead face & active-speaker layout used for speaker-following subtitles.
/// `activeSpeaker` is strictly `nil` when dialogue is off-screen, split across a shot cut, or
/// only silent listeners appear on screen.
struct SpeakerLayout: Equatable, Sendable {
    let activeSpeaker: ActiveSpeaker?
    let allFaceBoxes: [CGRect]
    let isSceneCut: Bool
    var clutterGrid: [Float]? = nil
    var motionGrid: [Float]? = nil
    var gridCols: Int = 0
    var gridRows: Int = 0
    var isLookahead: Bool = false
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
        var yaw: Double = 0.0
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
        return meanAbsDiff(grid, prev) >= 0.24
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
            tracks.removeAll { now - $0.lastSeenTime >= 0.65 }
            if tracks.isEmpty {
                activeSpeakerID = nil
                return SpeakerLayout(activeSpeaker: nil, allFaceBoxes: [], isSceneCut: globalCut)
            }
            let held = activeSpeakerID.flatMap { id in tracks.first(where: { $0.id == id }) }.map {
                ActiveSpeaker(speakerID: $0.id, speakerBox: $0.box, mouthPoint: $0.mouthPoint, confidence: $0.speechConfidence, yaw: $0.yaw)
            }
            return SpeakerLayout(activeSpeaker: held, allFaceBoxes: tracks.map(\.box), isSceneCut: false)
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
            var bestDist = 0.22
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
                if let obsYaw = obs.yaw?.doubleValue {
                    tr.yaw = tr.yaw * 0.65 + obsYaw * 0.35
                }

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

                // 1. Run Apple Neural Engine CoreML LR-ASD when model is installed & temporal buffer is filled.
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
                    yaw: obs.yaw?.doubleValue ?? 0.0,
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

        if matchedAnyPrevious {
            for (idx, tr) in tracks.enumerated() where !matchedTrackIndices.contains(idx) && (now - tr.lastSeenTime) < 0.45 {
                updatedTracks.append(tr)
            }
        }
        let isSceneCut = globalCut || (!tracks.isEmpty && !matchedAnyPrevious)
        tracks = updatedTracks
        if isSceneCut {
            activeSpeakerID = nil
        }

        let allBoxes = tracks.map(\.box)
        let promoteThreshold = useCoreML ? 0.54 : 0.56
        let holdThreshold = 0.20
        let activeCandidates = tracks.filter { $0.speechConfidence >= promoteThreshold }

        if let currentID = activeSpeakerID,
           let current = tracks.first(where: { $0.id == currentID }) {
            let stillSpeaking = current.speechConfidence >= holdThreshold || (now - current.lastHighConfTime) < 0.85
            if let challenger = activeCandidates
                .filter({ $0.id != currentID })
                .max(by: { $0.speechConfidence < $1.speechConfidence }),
               (!stillSpeaking || current.speechConfidence < 0.28 || challenger.speechConfidence > current.speechConfidence * 1.15 + 0.06) {
                activeSpeakerID = challenger.id
                return SpeakerLayout(
                    activeSpeaker: ActiveSpeaker(
                        speakerID: challenger.id,
                        speakerBox: challenger.box,
                        mouthPoint: challenger.mouthPoint,
                        confidence: challenger.speechConfidence,
                        yaw: challenger.yaw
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
                        confidence: current.speechConfidence,
                        yaw: current.yaw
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
                    confidence: best.speechConfidence,
                    yaw: best.yaw
                ),
                allFaceBoxes: allBoxes,
                isSceneCut: isSceneCut
            )
        }

        return SpeakerLayout(activeSpeaker: nil, allFaceBoxes: allBoxes, isSceneCut: isSceneCut)
    }
}

struct CueLookaheadPlan: Sendable {
    let cueStart: Double
    let cueEnd: Double
    let normalizedKey: String
    let layout: SpeakerLayout
}

/// Pre-analyzes upcoming subtitle cues `[t_start, t_end]` 2–7 s ahead of playback:
/// - Builds a temporal union face keep-out envelope so captions never cover a face now OR later.
/// - Identifies the active speaker across the full cue before Frame 0 (eliminating onset lag & mid-cue jumps).
/// - Detects mid-cue shot cuts (falling back cleanly when a cut splits the cue or shifts faces into the box).
/// - Computes `24×14` background clutter (gradient saliency) & future motion energy grids.
actor SpeakerLookaheadPlanner {
    private struct SampledFrame {
        let time: Double
        let width: Int
        let height: Int
        let bgra: Data
        let luma12x8: [Float]
        let grid24x14: [Float]
        let clutter24x14: [Float]
    }

    private struct FrameFace {
        let box: CGRect
        let mouth: CGPoint
        let innerMAR: Double
        let outerMAR: Double
        let yaw: Double
        let mouthGrid: [Float]?
        let rigidGrid: [Float]?
    }

    private var cachedPlans = [CueLookaheadPlan]()
    private var analyzedCueKeys = Set<String>()
    private var lastDecodedWindowEnd: Double = -100.0
    private var lastMediaPath: String = ""

    private static let ffmpegExecutable: String? = {
        var candidates = [String]()
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(execDir.deletingLastPathComponent().appendingPathComponent("Helpers/ffmpeg").path)
            candidates.append(execDir.appendingPathComponent("ffmpeg").path)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg"
        ])
        let fm = FileManager.default
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }()

    static func cueKey(start: Double, text: String) -> String {
        let bucket = Int((start * 4.0).rounded())
        let compact = text.lowercased()
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\{[^}]+\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(bucket)|\(compact.prefix(48))"
    }

    static func normalizedText(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\{[^}]+\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func reset() {
        cachedPlans.removeAll()
        analyzedCueKeys.removeAll()
        lastDecodedWindowEnd = -100.0
        lastMediaPath = ""
    }

    func lookup(text: String, at time: Double) -> SpeakerLayout? {
        let target = Self.normalizedText(text)
        guard !target.isEmpty else { return nil }
        var best: (plan: CueLookaheadPlan, dist: Double)?
        for plan in cachedPlans {
            guard time >= plan.cueStart - 1.2 && time <= plan.cueEnd + 1.2 else { continue }
            let textMatch = plan.normalizedKey == target
                || plan.normalizedKey.contains(target.prefix(24))
                || target.contains(plan.normalizedKey.prefix(24))
            let dist = abs(time - plan.cueStart) + (textMatch ? 0.0 : 2.5)
            if textMatch || (time >= plan.cueStart - 0.35 && time <= plan.cueEnd + 0.35) {
                if best == nil || dist < best!.dist {
                    best = (plan, dist)
                }
            }
        }
        return best?.plan.layout
    }

    func planUpcoming(mediaPath: String,
                      cues: [SubtitleCueItem],
                      subDelay: Double,
                      currentTime: Double,
                      videoAspect: Double,
                      cropInsets: VideoInsets,
                      audioFFIndex: Int?,
                      audioChannels: Int) async -> [CueLookaheadPlan] {
        if mediaPath != lastMediaPath {
            reset()
            lastMediaPath = mediaPath
        }
        cachedPlans.removeAll { $0.cueEnd < currentTime - 12.0 }
        if currentTime + 1.5 < lastDecodedWindowEnd - 8.0 {
            analyzedCueKeys.removeAll()
            cachedPlans.removeAll()
            lastDecodedWindowEnd = -100.0
        }

        let windowStart = max(0.0, currentTime - 0.2)
        let windowEnd = currentTime + 7.5

        let upcoming = cues.filter { cue in
            let s = cue.start + subDelay
            let e = cue.end + subDelay
            guard e > windowStart && s <= windowEnd else { return false }
            let k = Self.cueKey(start: s, text: cue.text)
            return !analyzedCueKeys.contains(k)
        }
        guard !upcoming.isEmpty else { return cachedPlans }

        let decodeStart = max(0.0, (upcoming.map { $0.start + subDelay }.min() ?? windowStart) - 0.25)
        let decodeEnd = min(decodeStart + 9.0, (upcoming.map { $0.end + subDelay }.max() ?? windowEnd) + 0.25)
        guard decodeEnd > decodeStart + 0.1 else { return cachedPlans }

        let aspect = max(1.1, min(2.8, videoAspect))
        let outW = 352
        let outH = max(120, (Int((Double(outW) / aspect).rounded()) / 2) * 2)

        let frames = await decodeFrames(
            mediaPath: mediaPath,
            startTime: decodeStart,
            endTime: decodeEnd,
            width: outW,
            height: outH,
            cropInsets: cropInsets
        )
        guard !frames.isEmpty else { return cachedPlans }
        lastDecodedWindowEnd = max(lastDecodedWindowEnd, decodeEnd)

        let audioEnv = await AudioSpeechEnvelope.shared.window(
            mediaPath: mediaPath,
            audioFFIndex: audioFFIndex,
            sourceChannels: audioChannels,
            around: (decodeStart + decodeEnd) * 0.5
        )

        var facesByFrame = [[FrameFace]](repeating: [], count: frames.count)
        for idx in frames.indices {
            if Task.isCancelled { return cachedPlans }
            facesByFrame[idx] = detectFaces(in: frames[idx])
        }

        for cue in upcoming {
            if Task.isCancelled { break }
            let s = cue.start + subDelay
            let e = max(s + 0.35, cue.end + subDelay)
            let key = Self.cueKey(start: s, text: cue.text)
            analyzedCueKeys.insert(key)

            let idxs = frames.indices.filter { frames[$0].time >= s - 0.22 && frames[$0].time <= e + 0.22 }
            guard !idxs.isEmpty else { continue }

            let layout = buildLookaheadLayout(
                frameIndices: idxs,
                frames: frames,
                facesByFrame: facesByFrame,
                audioWindow: audioEnv
            )
            cachedPlans.append(CueLookaheadPlan(
                cueStart: s,
                cueEnd: e,
                normalizedKey: Self.normalizedText(cue.text),
                layout: layout
            ))
        }

        return cachedPlans
    }

    private func decodeFrames(mediaPath: String,
                              startTime: Double,
                              endTime: Double,
                              width: Int,
                              height: Int,
                              cropInsets: VideoInsets) async -> [SampledFrame] {
        let span = max(0.4, endTime - startTime)
        let fps = 2.5

        if let ffmpeg = Self.ffmpegExecutable {
            return await Task.detached(priority: .utility) {
                var vfParts = cropInsets.ffmpegFilters
                vfParts.append("fps=\(fps)")
                vfParts.append("scale=\(width):\(height):flags=fast_bilinear")

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: ffmpeg)
                proc.arguments = [
                    "-hide_banner", "-loglevel", "error", "-nostdin",
                    "-ss", String(format: "%.3f", startTime),
                    "-i", mediaPath,
                    "-t", String(format: "%.3f", span),
                    "-an", "-sn", "-dn",
                    "-vf", vfParts.joined(separator: ","),
                    "-f", "rawvideo", "-pix_fmt", "bgra",
                    "pipe:1"
                ]
                let outPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                } catch {
                    return []
                }
                let raw = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                let frameBytes = width * height * 4
                guard frameBytes > 0 else { return [] }
                let count = raw.count / frameBytes
                guard count > 0 else { return [] }

                var result = [SampledFrame]()
                result.reserveCapacity(count)
                for i in 0..<count {
                    let lo = i * frameBytes
                    let slice = raw.subdata(in: lo..<(lo + frameBytes))
                    let t = startTime + Double(i) / fps
                    let (l12, g24, c24) = Self.extractFrameMaps(bgra: slice, width: width, height: height)
                    result.append(SampledFrame(time: t, width: width, height: height, bgra: slice, luma12x8: l12, grid24x14: g24, clutter24x14: c24))
                }
                return result
            }.value
        }

        let ext = URL(fileURLWithPath: mediaPath).pathExtension.lowercased()
        guard ["mp4", "m4v", "mov"].contains(ext) else { return [] }
        let asset = AVURLAsset(url: URL(fileURLWithPath: mediaPath))
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: width, height: height)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.15, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.15, preferredTimescale: 600)

        var frames = [SampledFrame]()
        var t = startTime
        while t <= endTime && !Task.isCancelled {
            let cm = CMTime(seconds: t, preferredTimescale: 600)
            if let cg = try? await gen.image(at: cm).image,
               let bgra = Self.rasterizeBGRA(cg, width: width, height: height) {
                let (l12, g24, c24) = Self.extractFrameMaps(bgra: bgra, width: width, height: height)
                frames.append(SampledFrame(time: t, width: width, height: height, bgra: bgra, luma12x8: l12, grid24x14: g24, clutter24x14: c24))
            }
            t += 1.0 / fps
        }
        return frames
    }

    private static func rasterizeBGRA(_ image: CGImage, width: Int, height: Int) -> Data? {
        var data = Data(count: width * height * 4)
        let ok = data.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let cs = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: cs,
                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                  ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? data : nil
    }

    private static func extractFrameMaps(bgra: Data, width: Int, height: Int) -> ([Float], [Float], [Float]) {
        let bpr = width * 4
        var l12 = [Float](repeating: 0, count: 12 * 8)
        var g24 = [Float](repeating: 0, count: 24 * 14)
        var c24 = [Float](repeating: 0, count: 24 * 14)

        bgra.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            func luma(_ x: Int, _ y: Int) -> Float {
                let cx = min(width - 1, max(0, x))
                let cy = min(height - 1, max(0, y))
                let idx = cy * bpr + cx * 4
                return (0.114 * Float(base[idx]) + 0.587 * Float(base[idx + 1]) + 0.299 * Float(base[idx + 2])) / 255.0
            }

            for r in 0..<8 {
                let py = Int((Double(r) + 0.5) / 8.0 * Double(height))
                for c in 0..<12 {
                    let px = Int((Double(c) + 0.5) / 12.0 * Double(width))
                    l12[r * 12 + c] = luma(px, py)
                }
            }

            let cellW = max(2, width / 24)
            let cellH = max(2, height / 14)
            for r in 0..<14 {
                let y0 = r * cellH
                for c in 0..<24 {
                    let x0 = c * cellW
                    let cx = x0 + cellW / 2
                    let cy = y0 + cellH / 2
                    let center = luma(cx, cy)
                    g24[r * 24 + c] = center
                    let dx = abs(luma(cx + cellW / 3, cy) - luma(cx - cellW / 3, cy))
                    let dy = abs(luma(cx, cy + cellH / 3) - luma(cx, cy - cellH / 3))
                    let diag = abs(luma(x0 + 1, y0 + 1) - luma(x0 + cellW - 2, y0 + cellH - 2))
                    c24[r * 24 + c] = min(1.0, (dx + dy + diag * 0.7) * 0.85)
                }
            }
        }
        return (l12, g24, c24)
    }

    private func samplePatch(bgra: Data, width: Int, height: Int, normRect: CGRect, cols: Int = 8, rows: Int = 6) -> [Float]? {
        let bpr = width * 4
        let x0 = max(0.0, min(1.0, Double(normRect.minX)))
        let y0 = max(0.0, min(1.0, Double(normRect.minY)))
        let rw = max(0.005, min(1.0 - x0, Double(normRect.width)))
        let rh = max(0.005, min(1.0 - y0, Double(normRect.height)))
        var grid = [Float]()
        grid.reserveCapacity(cols * rows)
        bgra.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            for r in 0..<rows {
                let py = min(height - 1, max(0, Int(((y0 + (Double(r) + 0.5) / Double(rows) * rh) * Double(height)).rounded(.down))))
                let rowOff = py * bpr
                for c in 0..<cols {
                    let px = min(width - 1, max(0, Int(((x0 + (Double(c) + 0.5) / Double(cols) * rw) * Double(width)).rounded(.down))))
                    let idx = rowOff + px * 4
                    grid.append((0.114 * Float(base[idx]) + 0.587 * Float(base[idx + 1]) + 0.299 * Float(base[idx + 2])) / 255.0)
                }
            }
        }
        return grid.count == cols * rows ? grid : nil
    }

    private func makeCGImage(from frame: SampledFrame) -> CGImage? {
        let cfData = frame.bgra as CFData
        guard let provider = CGDataProvider(data: cfData),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        return CGImage(
            width: frame.width,
            height: frame.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: frame.width * 4,
            space: cs,
            bitmapInfo: info,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func detectFaces(in frame: SampledFrame) -> [FrameFace] {
        guard let cg = makeCGImage(from: frame) else { return [] }
        let req = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
        try? handler.perform([req])
        let obsList = (req.results ?? []).filter { $0.boundingBox.width >= 0.032 && $0.boundingBox.height >= 0.042 }
        var out = [FrameFace]()
        out.reserveCapacity(obsList.count)

        for obs in obsList {
            let bbox = obs.boundingBox
            let box = CGRect(
                x: max(0, min(1, bbox.origin.x)),
                y: max(0, min(1, 1.0 - bbox.origin.y - bbox.size.height)),
                width: max(0, min(1, bbox.size.width)),
                height: max(0, min(1, bbox.size.height))
            )
            var mouthLocal = CGPoint(x: 0.5, y: 0.25)
            var innerMAR = 0.0
            var outerMAR = 0.0

            if let landmarks = obs.landmarks,
               let outerPts = landmarks.outerLips?.normalizedPoints,
               outerPts.count >= 6 {
                let leftCorner = outerPts.min(by: { $0.x < $1.x }) ?? outerPts[0]
                let rightCorner = outerPts.max(by: { $0.x < $1.x }) ?? outerPts[0]
                let dx = Double(rightCorner.x - leftCorner.x)
                let dy = Double(rightCorner.y - leftCorner.y)
                let mouthWidth = hypot(dx, dy)
                if mouthWidth >= 0.08 {
                    let vx = -dy / mouthWidth
                    let vy = dx / mouthWidth
                    let oProjs = outerPts.map { Double($0.x) * vx + Double($0.y) * vy }
                    if let oMin = oProjs.min(), let oMax = oProjs.max() {
                        outerMAR = max(0.0, (oMax - oMin) / mouthWidth)
                    }
                    if let innerPts = landmarks.innerLips?.normalizedPoints, innerPts.count >= 4 {
                        let iProjs = innerPts.map { Double($0.x) * vx + Double($0.y) * vy }
                        if let iMin = iProjs.min(), let iMax = iProjs.max() {
                            innerMAR = max(0.0, (iMax - iMin) / mouthWidth)
                        }
                    }
                    let cx = outerPts.reduce(0.0) { $0 + Double($1.x) } / Double(outerPts.count)
                    let cy = outerPts.reduce(0.0) { $0 + Double($1.y) } / Double(outerPts.count)
                    mouthLocal = CGPoint(x: cx, y: cy)
                }
            }

            let mouth = CGPoint(
                x: bbox.origin.x + mouthLocal.x * bbox.size.width,
                y: 1.0 - (bbox.origin.y + mouthLocal.y * bbox.size.height)
            )
            let mouthROI = CGRect(x: mouth.x - box.width * 0.21, y: mouth.y - box.height * 0.11, width: box.width * 0.42, height: box.height * 0.22)
            let rigidROI = CGRect(x: box.midX - box.width * 0.22, y: box.minY + box.height * 0.12, width: box.width * 0.44, height: box.height * 0.20)
            let mGrid = samplePatch(bgra: frame.bgra, width: frame.width, height: frame.height, normRect: mouthROI)
            let rGrid = samplePatch(bgra: frame.bgra, width: frame.width, height: frame.height, normRect: rigidROI)

            out.append(FrameFace(
                box: box,
                mouth: mouth,
                innerMAR: innerMAR,
                outerMAR: outerMAR,
                yaw: obs.yaw?.doubleValue ?? 0.0,
                mouthGrid: mGrid,
                rigidGrid: rGrid
            ))
        }
        return out
    }

    private func meanAbsDiff(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var s = 0.0
        for i in 0..<a.count { s += abs(Double(a[i] - b[i])) }
        return s / Double(a.count)
    }

    private func buildLookaheadLayout(frameIndices: [Int],
                                      frames: [SampledFrame],
                                      facesByFrame: [[FrameFace]],
                                      audioWindow: AudioEnvelopeWindow?) -> SpeakerLayout {
        let cellCount = 24 * 14
        var clutterAvg = [Float](repeating: 0, count: cellCount)
        var motionAvg = [Float](repeating: 0, count: cellCount)
        let nFrames = Float(frameIndices.count)
        for fi in frameIndices {
            let c = frames[fi].clutter24x14
            for k in 0..<cellCount { clutterAvg[k] += c[k] / nFrames }
        }
        if frameIndices.count >= 2 {
            let pairs = Float(frameIndices.count - 1)
            for p in 1..<frameIndices.count {
                let a = frames[frameIndices[p - 1]].grid24x14
                let b = frames[frameIndices[p]].grid24x14
                for k in 0..<cellCount { motionAvg[k] += abs(b[k] - a[k]) / pairs }
            }
        }

        var shots = [[Int]]()
        var currentShot = [frameIndices[0]]
        for p in 1..<frameIndices.count {
            let prevIdx = frameIndices[p - 1]
            let currIdx = frameIndices[p]
            let diff = meanAbsDiff(frames[prevIdx].luma12x8, frames[currIdx].luma12x8)
            if diff >= 0.24 {
                shots.append(currentShot)
                currentShot = [currIdx]
            } else {
                currentShot.append(currIdx)
            }
        }
        shots.append(currentShot)

        let allCueFaceBoxes = frameIndices.flatMap { facesByFrame[$0].map(\.box) }
        let hasCut = shots.count > 1

        guard let dominantShot = shots.max(by: { $0.count < $1.count }) else {
            return SpeakerLayout(activeSpeaker: nil, allFaceBoxes: allCueFaceBoxes, isSceneCut: hasCut, clutterGrid: clutterAvg, motionGrid: motionAvg, gridCols: 24, gridRows: 14, isLookahead: true)
        }

        if hasCut && Double(dominantShot.count) / Double(frameIndices.count) < 0.65 {
            return SpeakerLayout(activeSpeaker: nil, allFaceBoxes: allCueFaceBoxes, isSceneCut: true, clutterGrid: clutterAvg, motionGrid: motionAvg, gridCols: 24, gridRows: 14, isLookahead: true)
        }

        struct CueTrack {
            var boxes: [CGRect]
            var mouths: [CGPoint]
            var innerMARs: [Double]
            var outerMARs: [Double]
            var yaws: [Double]
            var mouthGrids: [[Float]]
            var rigidGrids: [[Float]]
        }

        var tracks = [CueTrack]()
        for fi in dominantShot {
            let fList = facesByFrame[fi]
            var used = Set<Int>()
            for f in fList {
                var bestIdx: Int?
                var bestDist = Double.greatestFiniteMagnitude
                for (ti, tr) in tracks.enumerated() where !used.contains(ti) {
                    guard let last = tr.boxes.last else { continue }
                    let d = hypot(Double(f.box.midX - last.midX), Double(f.box.midY - last.midY))
                    let thresh = max(0.16, Double(max(f.box.width, last.width)) * 1.4)
                    if d < thresh && d < bestDist {
                        bestDist = d
                        bestIdx = ti
                    }
                }
                if let ti = bestIdx {
                    used.insert(ti)
                    tracks[ti].boxes.append(f.box)
                    tracks[ti].mouths.append(f.mouth)
                    tracks[ti].innerMARs.append(f.innerMAR)
                    tracks[ti].outerMARs.append(f.outerMAR)
                    tracks[ti].yaws.append(f.yaw)
                    if let mg = f.mouthGrid { tracks[ti].mouthGrids.append(mg) }
                    if let rg = f.rigidGrid { tracks[ti].rigidGrids.append(rg) }
                } else {
                    tracks.append(CueTrack(
                        boxes: [f.box],
                        mouths: [f.mouth],
                        innerMARs: [f.innerMAR],
                        outerMARs: [f.outerMAR],
                        yaws: [f.yaw],
                        mouthGrids: f.mouthGrid.map { [$0] } ?? [],
                        rigidGrids: f.rigidGrid.map { [$0] } ?? []
                    ))
                }
            }
        }

        if let audioWindow {
            let speechPeak = dominantShot.compactMap { audioWindow.sample(at: frames[$0].time) }.max() ?? 0.0
            if speechPeak < 0.07 {
                return SpeakerLayout(activeSpeaker: nil, allFaceBoxes: allCueFaceBoxes, isSceneCut: hasCut, clutterGrid: clutterAvg, motionGrid: motionAvg, gridCols: 24, gridRows: 14, isLookahead: true)
            }
        }

        var scored = [(track: CueTrack, score: Double, unionBox: CGRect, meanMouth: CGPoint, meanYaw: Double)]()
        for tr in tracks {
            let minNeeded = max(1, Int(ceil(Double(dominantShot.count) * 0.45)))
            guard tr.boxes.count >= minNeeded else { continue }

            let combined = zip(tr.innerMARs, tr.outerMARs).map { $0 * 0.72 + $1 * 0.28 }
            let peakInner = tr.innerMARs.max() ?? 0.0
            let marSpread = (combined.max() ?? 0.0) - (combined.min() ?? 0.0)

            var avgMouthFlux = 0.0
            var avgRelFlux = 0.0
            if tr.mouthGrids.count >= 2 {
                var mfSum = 0.0
                var rfSum = 0.0
                let pairs = tr.mouthGrids.count - 1
                for i in 1..<tr.mouthGrids.count {
                    let mf = meanAbsDiff(tr.mouthGrids[i], tr.mouthGrids[i - 1])
                    let rf = (i < tr.rigidGrids.count) ? meanAbsDiff(tr.rigidGrids[i], tr.rigidGrids[i - 1]) : 0.015
                    mfSum += mf
                    rfSum += mf / max(0.014, rf * 1.15)
                }
                avgMouthFlux = mfSum / Double(pairs)
                avgRelFlux = rfSum / Double(pairs)
            }

            let speakingVisual = (peakInner >= 0.055 && marSpread >= 0.032)
                || (avgMouthFlux >= 0.018 && avgRelFlux >= 1.38 && (peakInner >= 0.042 || marSpread >= 0.022))

            var conf = 0.0
            if speakingVisual {
                conf = min(1.0, 0.50 + marSpread * 2.5 + min(0.32, max(0.0, (avgRelFlux - 1.25) * 0.20)) + min(0.15, peakInner * 0.8))
            } else if tracks.count == 1 && peakInner >= 0.048 && avgMouthFlux >= 0.014 {
                conf = min(0.75, 0.48 + marSpread * 2.0 + avgMouthFlux * 4.0)
            }

            guard conf >= 0.48 else { continue }

            var unionBox = tr.boxes[0]
            for b in tr.boxes.dropFirst() { unionBox = unionBox.union(b) }
            let meanMouth = CGPoint(
                x: tr.mouths.reduce(0.0) { $0 + $1.x } / CGFloat(tr.mouths.count),
                y: tr.mouths.reduce(0.0) { $0 + $1.y } / CGFloat(tr.mouths.count)
            )
            let meanYaw = tr.yaws.reduce(0.0, +) / Double(tr.yaws.count)
            scored.append((tr, conf, unionBox, meanMouth, meanYaw))
        }

        var envelopes = [CGRect]()
        for b in allCueFaceBoxes {
            if let idx = envelopes.firstIndex(where: { $0.insetBy(dx: -0.02, dy: -0.02).intersects(b) }) {
                envelopes[idx] = envelopes[idx].union(b)
            } else {
                envelopes.append(b)
            }
        }

        guard let winner = scored.max(by: { $0.score < $1.score }) else {
            return SpeakerLayout(activeSpeaker: nil, allFaceBoxes: envelopes, isSceneCut: hasCut, clutterGrid: clutterAvg, motionGrid: motionAvg, gridCols: 24, gridRows: 14, isLookahead: true)
        }

        let spatialID = Int((winner.meanMouth.x * 10.0).rounded()) * 100 + Int((winner.meanMouth.y * 10.0).rounded())
        let active = ActiveSpeaker(
            speakerID: spatialID,
            speakerBox: winner.unionBox,
            mouthPoint: winner.meanMouth,
            confidence: winner.score,
            yaw: winner.meanYaw
        )

        return SpeakerLayout(
            activeSpeaker: active,
            allFaceBoxes: envelopes,
            isSceneCut: hasCut,
            clutterGrid: clutterAvg,
            motionGrid: motionAvg,
            gridCols: 24,
            gridRows: 14,
            isLookahead: true
        )
    }
}

@MainActor
final class Playback: ObservableObject {
    let surface = MovieView()
    let film: Film
    let isAudioSyncTest: Bool
    let match: Match?
    @Published var nextEpisode: Film?
    let bluRayTitle: BluRayTitle?
    private let offset: Double
    private let resumeRewindSeconds: Double
    private let subtitle: URL?
    private let onPlayNext: ((Film) -> Void)?
    private let report: (String, Double) -> Void
    private let displaySync = DisplaySync()
    private let screenBlackout = ScreenBlackout()
    private let nowPlaying = NowPlayingController()
    private let pipController = PiPController()
    private let routeMonitor = CoreAudioRouteMonitor()
    private let speakerTracker = SpeakerSubtitleTracker()
    private let lookaheadPlanner = SpeakerLookaheadPlanner()
    private var lookaheadTask: Task<Void, Never>?
    private var lookaheadCues: [SubtitleCueItem] = []
    private var lookaheadCuesKey: String = ""
    private var cachedLookaheadPlans: [CueLookaheadPlan] = []
    private let spatialAudio = SpatialAudioEngine()
    private let hdmiChannelLayout = HDMIAutoChannelLayout()
    private let gameController = GameControllerBridge()
    let airPlay = AirPlayVideoEngine()
    let nativeHDR = NativeAppleHDREngine()
    let watchParty = WatchPartySession()
    let movieStreamHost = MovieStreamHost()
    @Published var movieStreamHostSheetOpen = false
    var allowsMovieStreamHosting = false
    var isDirectMovieShareGuest = false
    var startOriginalMovieShare: (() -> Void)?
    var stopOriginalMovieShare: (() -> Void)?
    private var movieStreamGuestTask: Task<Void, Never>?
    private var movieStreamInitialPosition: Double?

    var canHostMovieStream: Bool {
        allowsMovieStreamHosting && film.url.isFileURL && film.offlineDownloadID == nil &&
            MovieStreamInvite.formats.contains(film.url.pathExtension.lowercased()) &&
            !film.isBluRayDisc && !film.isDVDDisc && !isBluRayISOFile && !isDVDISOFile &&
            !film.isProtected(from: Set(defaults.stringArray(forKey: "privateFolders") ?? []))
    }

    let sharePlay = SharePlayController()
    let couchRemote = CouchRemoteServer()
    private var privateListeningPreMute: Bool?
    let chromecast = ChromecastEngine()
    let dlna = DLNACastEngine()
    private let servers: [MediaServer]
    private var activeChromecastDevice: DiscoveredChromecast?
    private var activeDLNADevice: DiscoveredDLNADevice?

    private var sleepActivity: NSObjectProtocol?
    private var started = false
    private var sceneCropEnabled = false
    private var sceneCropSuspended = false
    private var sceneCropMapComplete = false
    private var pausedCropScan: Task<Void, Never>?
    private var fadeProbe: Task<Void, Never>?
    private var lastFadeProbe: Double?
    private var sceneCropFilterInstalled = false
    private var resolvedAudioDevice: CoreAudioDevice?
    private var dv5ShaderActive = false
    private var hwdecFallbackTried = false
    private var loadedAt: Date?
    private var sleepTimerTask: Task<Void, Never>?
    private var whatDidTheySayTask: Task<Void, Never>?
    private var autoSkippedSegments = Set<String>()
    private var syncedTrack: String?
    private var automaticSubtitlePath: String?
    private var triedSubtitleFallback = false
    private var pendingSeek: (target: Double, until: Date)?
    private var syncTask: Task<Void, Never>?
    private var segmentTask: Task<Void, Never>?
    private var onlineSubTask: Task<Void, Never>?
    private var autoSubTask: Task<Void, Never>?
    private var externalSubtitleTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var shazamTask: Task<Void, Never>?
    private var speakerTask: Task<Void, Never>?
    private var routeChangeTask: Task<Void, Never>?
    private var dynamicHDRTask: Task<Void, Never>?
    private var nativeHDRTask: Task<Void, Never>?
    private var nativeHDRToken: UInt64 = 0
    private var loudnessTask: Task<Void, Never>?
    private var sofaDownloadTask: Task<Void, Never>?
    private var airPlaySubTask: Task<Void, Never>?
    private var aiSubTask: Task<Void, Never>?
    private var aiRecapTask: Task<Void, Never>?
    private var aiChaptersTask: Task<Void, Never>?
    private var gpuNextActive = false
    private var dynamicHDRProfile: DynamicHDRProfile?
    private var dynamicHDRTimeline: [DynamicHDRScenePoint] = []
    private var lastDynamicSceneIndex = -1
    private var lastSpatialTrackID = ""
    private var failedSpatialTrackID: String?
    private var spatialStartToken: UInt64 = 0
    private var spatialStarting = false
    private var spatialCandidate: (mode: SpatialAudioEngine.Mode, ready: Double, clock: Double?)?
    private var activeLUTPath: String?
    private var activeShaderSummary = ""
    private var metalFXActive = false
    private var autoCadencePacingActive = false
    private var lastAppliedCadence: (sync: String, interpolation: Bool)?
    private var coreMLSpeakerActive = false
    private var hi10pFallbackApplied = false
    private var mpvSupportsDoP = false
    private var mpvSupportsSubHDRPeak = false
    @Published private var visuallyDetectedCreditsStart: Double?
    private var creditsDetectionTask: Task<Void, Never>?
    private var creditsDetectionStarted = false
    private var creditsAutoplayScheduled = false
    private var skippedMovieCredits = Set<Double>()
    @Published private var creditsCompletedSent = false
    private var nearEndCompletionObserved = false
    private var lastEDRCheckAt = Date.distantPast
    private var assPlayRes = CGSize(width: 384, height: 288)
    private var libplaceboVersion = ""
    private var activeToneMapper = "bt.2390"
    private var loudnessGain = 0.0
    private var lastShaderPaths = [String]()
    private var nativeHDRFailed = false
    private var debandChecked = false
    private var bwdifApplied = false
    private var segmentsLoaded = false
    private var autoSubChecked = false
    private var refreshSynced = false
    private var audioPreferenceApplied = false
    private var prewarmStarted = false
    private var audioSyncTask: Task<Void, Never>?
    private var audioTransitionTask: Task<Void, Never>?
    private var audioFilterDebounceTask: Task<Void, Never>?
    private var mpvSupportsST2094 = false
    private var mpvSupportsContrastRecovery = false
    private var mpvSupportsDelayedPeakOpt = false
    private var lastReportedDisplayFPS = 0.0
    private var lastAppliedSoxrBypass: Bool?
    private var lastAppliedAF: String?
    private var lastAppliedSwresample: String?
    private var lastAppliedColorSignature = ""
    private var lastSeekAt = Date.distantPast
    private var replayBoundary: Double?
    private var lastPauseCommandAt = Date.distantPast
    private var droppedFramesBaseline = 0
    private var lastRawDroppedFrames = 0
    private var isScrubMuting = false
    private var lastContourBucket = 8
    private var telecineProbeTask: Task<Void, Never>?
    private var intermissionTask: Task<Void, Never>?
    private var rawSubtitleText = ""
    private var rawSubtitleAss = ""
    private var autoPausedForHeadphoneDisconnectAt: Date?
    private var lowBatteryCinemaMode = false
    private var lastBatteryCheckAt = Date.distantPast
    private var intermissionChecked = false
    private var workspaceObservers = [NSObjectProtocol]()
    private var screenChangeObserver: NSObjectProtocol?
    private var screenChangeTask: Task<Void, Never>?
    private var monoRepairChannel: String? = nil
    private var monoRepairChecked = false
    private var monoRepairTask: Task<Void, Never>?
    private var isMonochromeFilm = false
    private var monochromeChecked = false
    private var stingerNotified = false
    private var stingerDismissTask: Task<Void, Never>?

    var stingerLabel: String? {
        guard film.episode == nil else { return nil }
        let mid = match?.has_mid_credits == true
        let post = match?.has_post_credits == true
        if mid && post { return "Mid & Post-Credits Scenes" }
        if mid { return "Mid-Credits Scene" }
        if post { return "Post-Credits Scene" }
        return nil
    }

    func creditsEndEstimate(at time: Double) -> Double? {
        guard film.episode == nil else { return nil }
        let chapters = chapterMarks.filter { TraktPlaybackPolicy.chapterStartsCredits($0.title) }
        return PlaybackEndEstimate.creditsStart(duration: duration, position: time,
            starts: playbackCreditsStarts, chapters: chapterMarks.map(\.title),
            midCredits: match?.has_mid_credits, postCredits: match?.has_post_credits,
            chapterStarts: chapters.map(\.time), detectedStart: visuallyDetectedCreditsStart)
    }

    func dismissStingerBanner() {
        stingerDismissTask?.cancel()
        stingerDismissTask = nil
        stingerBannerText = ""
    }

    private func triggerStingerBannerIfAvailable() {
        guard !stingerNotified, let label = stingerLabel else { return }
        stingerNotified = true
        stingerBannerText = label
        stingerDismissTask?.cancel()
        stingerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(14))
            guard let self, !Task.isCancelled else { return }
            self.stingerBannerText = ""
        }
    }
    private var finished = false
    private var savedAt = Date.distantPast

    @Published var preparingMessage: String?
    @Published private(set) var reconnectingStream = false
    private var reconnectPolicy = ServerReconnect()
    private var reconnectTask: Task<Void, Never>?
    private var reconnectPosition: Double?
    private var reconnectStableSince: Date?
    @Published var ready = false
    @Published private(set) var cropInsets = VideoInsets.zero
    private(set) var cropWidth = 0
    private(set) var cropHeight = 0
    var cropInset: Int { cropInsets.vertical }
    @Published var paused = false
    @Published var muted = false
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var volume = 100.0
    @Published private(set) var volumeBoostDB = 0.0
    @Published var speed = 1.0
    @Published var audioDelay = 0.0
    @Published var audioProfile = "normal"
    @Published private(set) var dialogueAmount = DialogueEnhancement.amount(defaults.object(forKey: "dialogueBoost") as? Double ?? DialogueEnhancement.defaultAmount)
    @Published var eqBands: [Double] = Array(repeating: 0.0, count: 10)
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
    @Published var nativeAppleHDRActive = false
    @Published var spatialAudioMode: SpatialAudioEngine.Mode = .none
    @Published var dacStatus = ""
    @Published var inAirPlayVideo = false
    @Published var airPlayModeLabel = ""
    @Published var inChromecast = false
    @Published var chromecastDeviceName = ""
    @Published var inDLNA = false
    @Published var dlnaDeviceName = ""
    @Published var streamQuality: RemoteStreamQuality = RemoteStreamQuality(rawValue: defaults.string(forKey: "remoteStreamQuality") ?? "original") ?? .original
    @Published private(set) var serverPlaybackDecision: ServerPlaybackDecision?
    private var serverDecisionTask: Task<Void, Never>?
    private var nextServerDecisionCheck = Date.distantFuture
    private var serverDecisionGeneration = 0
    @Published var shazamBusy = false
    @Published var identifiedSong: IdentifiedSong?
    @Published var tracks: [Track] = []
    @Published var chapterMarks: [ChapterMark] = []
    @Published var bookmarks: [SceneBookmark] = []
    @Published var subSpeed = 1.0
    @Published var segments: [SkipSegment] = []
    @Published var dismissedSegments = Set<String>()
    @Published var onlineSubtitles: [OnlineSubtitle] = []
    @Published var searchingOnlineSubs = false
    @Published var onlineSubMessage = ""
    @Published var showSpecs = false
    @Published private(set) var playbackDiagnostics: PlaybackDiagnostics?
    @Published var audio = ""
    @Published var captions = ""
    @Published var secondaryCaptions = "no"
    @Published var subsVisible = true
    @Published var subtitleText = ""
    @Published var subtitleRawAss = "" {
        didSet {
            if !complexASSTrackActive && !subtitleRawAss.isEmpty && Self.isComplexASSTypesetting(subtitleRawAss) {
                complexASSTrackActive = true
                subtitleText = ""
                surface.send(["set", "sub-ass-override", "no"])
                surface.send(["set", "sub-visibility", subsVisible ? "yes" : "no"])
                updateNativeAppleHDREngine()
            }
        }
    }
    @Published var subtitleCueStyle = EmbeddedSubCueStyle()
    @Published var secondarySubtitleText = ""
    @Published var secondarySubtitleRawAss = ""
    @Published var editions: [(id: Int, title: String)] = []
    @Published var currentEdition = 0
    @Published var aspectOverride = "auto"
    @Published var videoRotation = 0
    @Published var picBrightness = 0.0
    @Published var picContrast = 0.0
    @Published var picSaturation = 0.0
    @Published var picGamma = 0.0
    @Published var aiGeneratingSubs = false
    @Published var aiTranslatingSubs = false
    @Published var aiRecapBusy = false
    @Published var aiChaptersBusy = false
    @Published var aiRecapText = ""
    @Published var showRecapSheet = false
    @Published var speakerLayout: SpeakerLayout?
    @Published var pinnedOnTop = false
    @Published var videoAspect = 16.0 / 9.0
    private var sourceVideoAspect = 16.0 / 9.0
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
    @Published var hardwareAudioLatencyMs = 0
    @Published var discMenuActive = false
    @Published var stingerBannerText = ""
    @Published var hdrSubtitleDimScale = 1.0

    static let speedPresets: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]

    private var activeBluRayTitle: BluRayTitle? {
        bluRayTitle ?? film.bluRayTitles.first
    }

    private var primaryMediaPath: String {
        if let firstStream = activeBluRayTitle?.streamPaths.first {
            return firstStream
        }
        return film.url.isFileURL ? film.url.path : film.url.absoluteString
    }

    var liveTextMediaPath: String { primaryMediaPath }

    private static func isBluRayISO(_ url: URL) -> Bool {
        guard url.isFileURL,
              ["iso", "img"].contains(url.pathExtension.lowercased()),
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 2 * 1024 * 1024)) ?? Data()
        return header.range(of: Data("BDMV".utf8)) != nil
    }

    private static func isDVDISO(_ url: URL) -> Bool {
        guard url.isFileURL,
              ["iso", "img"].contains(url.pathExtension.lowercased()),
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 2 * 1024 * 1024)) ?? Data()
        return header.range(of: Data("VIDEO_TS".utf8)) != nil
    }

    private lazy var isBluRayISOFile: Bool = Self.isBluRayISO(film.url)
    private lazy var isDVDISOFile: Bool = !isBluRayISOFile && Self.isDVDISO(film.url)
    var hasDiscMenu: Bool { film.isBluRayDisc || film.isDVDDisc || isBluRayISOFile || isDVDISOFile }
    var supportsServerTranscode: Bool { RemoteStreamTranscoder.supportsTranscoding(film, servers: servers) }

    private var playbackTargetPath: String {
        if let bd = activeBluRayTitle, !bd.streamPaths.isEmpty {
            if bd.streamPaths.count == 1 { return bd.streamPaths[0] }
            let clips = bd.streamPaths.map { path -> String in
                "%\(path.utf8.count)%\(path)"
            }
            return "edl://" + clips.joined(separator: ";")
        }
        if isBluRayISOFile { return "bd://longest" }
        if film.isDVDDisc || isDVDISOFile { return "dvd://" }
        if supportsServerTranscode {
            return RemoteStreamTranscoder.streamURL(for: film, servers: servers, quality: streamQuality).absoluteString
        }
        return film.url.isFileURL ? film.url.path : film.url.absoluteString
    }

    var serverDeliveryLabel: String? {
        if film.remoteServerID != nil, !film.isRemote { return "Downloaded copy" }
        guard supportsServerTranscode else { return nil }
        return serverPlaybackDecision?.rawValue
            ?? (streamQuality == .original ? "Direct Play requested" : "Transcode requested")
    }

    private func resetServerDecision() {
        serverDecisionGeneration += 1
        serverDecisionTask?.cancel()
        serverDecisionTask = nil
        serverPlaybackDecision = nil
        nextServerDecisionCheck = .distantFuture
    }

    private func refreshServerDecisionIfNeeded() {
        guard supportsServerTranscode, serverDecisionTask == nil, Date() >= nextServerDecisionCheck,
              !finished, !reconnectingStream, castDiagnosticsRoute == nil else { return }
        nextServerDecisionCheck = Date().addingTimeInterval(10)
        let generation = serverDecisionGeneration
        serverDecisionTask = Task { [weak self] in
            guard let self else { return }
            let decision = await MediaServerClient.shared.playbackDecision(for: film, servers: servers)
            guard !Task.isCancelled, !finished, generation == serverDecisionGeneration else { return }
            serverDecisionTask = nil
            if serverPlaybackDecision != decision {
                serverPlaybackDecision = decision
                if showSpecs { refreshSpecs() }
            }
        }
    }

    func setStreamQuality(_ quality: RemoteStreamQuality) {
        guard supportsServerTranscode, !reconnectingStream, quality != streamQuality else { return }
        resetServerDecision()
        streamQuality = quality
        defaults.set(quality.rawValue, forKey: "remoteStreamQuality")
        let newURL = RemoteStreamTranscoder.streamURL(for: film, servers: servers, quality: quality)
        let resumeAt = max(0, time)
        surface.send(["set", "start", String(format: "%.2f", resumeAt)])
        surface.send(["loadfile", newURL.absoluteString, "replace"])
        showSyncStatus("Stream quality: \(quality.shortLabel)")
    }

    private var spatialAudioActive: Bool {
        spatialAudioMode != .none
    }

    init(film: Film,
         match: Match? = nil,
         nextEpisode: Film? = nil,
         servers: [MediaServer] = [],
         offset: Double,
         resumeRewindSeconds: Double = 0.0,
         subtitle: URL?,
         bluRayTitle: BluRayTitle? = nil,
         isAudioSyncTest: Bool = false,
         onPlayNext: ((Film) -> Void)? = nil,
         report: @escaping (String, Double) -> Void) {
        self.film = film
        self.isAudioSyncTest = isAudioSyncTest
        self.match = match
        self.nextEpisode = nextEpisode
        self.servers = servers
        self.offset = offset
        self.resumeRewindSeconds = resumeRewindSeconds
        self.subtitle = subtitle
        self.bluRayTitle = bluRayTitle
        self.onPlayNext = onPlayNext
        self.report = report
        bookmarks = SceneBookmarkStore.load(for: film.key)
        loadSubtitleStyle()
    }

    private var percent: Double {
        PlaybackResume.percentage(elapsed: time, duration: duration) ?? offset
    }

    var activeSegment: SkipSegment? {
        guard defaults.object(forKey: "enableSkipSegments") as? Bool ?? true else { return nil }
        if let segment = segments.first(where: {
            $0.kind != .credits && !dismissedSegments.contains($0.id) && time >= $0.start && time < $0.end - 1.5
        }) { return segment }
        guard duration > 0, time >= duration * 0.65 else { return nil }
        let credits = segments.filter { $0.kind == .credits && $0.end > $0.start &&
            TraktPlaybackPolicy.validCreditsStart($0.start, duration: duration)
        }.sorted { $0.start < $1.start }
        guard let start = playbackCreditsStarts.min(), time >= start else { return nil }
        // Extend only the first skip range. Preserve later segments and known bonus scenes.
        let boundary = chapterMarks.first { $0.time > start && PlaybackEndEstimate.chapterHasBonusScene($0.title) }
        let end = min(duration, credits.first?.end ?? duration, boundary?.time ?? duration)
        if time < end - 1.5 {
            let id = "first-credits"
            guard !dismissedSegments.contains(id) else { return nil }
            return SkipSegment(id: id, kind: .credits, start: start, end: end)
        }
        return credits.dropFirst().first {
            !dismissedSegments.contains($0.id) && time >= $0.start && time < $0.end - 1.5
        }
    }

    private var episodeAutoplayEnabled: Bool {
        !finished && EpisodeAutoplay.allows(enabled: defaults.bool(forKey: "autoplayNextEpisode"),
            currentEpisode: film.episode, nextEpisode: nextEpisode?.episode)
    }

    var showNextEpisodePill: Bool {
        guard episodeAutoplayEnabled, duration > 120 else { return false }
        if activeSegment?.kind == .credits { return true }
        return duration - time <= 45
    }

    private var currentTrackIsImageSub: Bool {
        tracks.first { $0.kind == "sub" && $0.id == captions }?.isImage ?? false
    }

    private func updateAssPlayRes() {
        let extra = surface.read("sub-ass-extradata")
        var w = 384.0
        var h = 288.0
        for rawLine in extra.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces).lowercased()
            if line.hasPrefix("playresx:"), let val = Double(line.dropFirst(9).trimmingCharacters(in: .whitespaces)), val > 0 {
                w = val
            } else if line.hasPrefix("playresy:"), let val = Double(line.dropFirst(9).trimmingCharacters(in: .whitespaces)), val > 0 {
                h = val
            }
        }
        assPlayRes = CGSize(width: w, height: h)
    }

    private func parseCueStyle(from rawAss: String) -> EmbeddedSubCueStyle {
        guard !rawAss.isEmpty else { return EmbeddedSubCueStyle() }
        var style = EmbeddedSubCueStyle()
        if rawAss.contains("\\i1") { style.italic = true }
        if let m = rawAss.firstMatch(of: /\\an([1-9])/), let an = Int(m.1) {
            style.alignment = an
        }
        if let m = rawAss.firstMatch(of: /\\(?:pos|move)\(\s*([0-9]+(?:\.[0-9]+)?)\s*,\s*([0-9]+(?:\.[0-9]+)?)/),
           let x = Double(m.1), let y = Double(m.2), assPlayRes.width > 0, assPlayRes.height > 0 {
            let nx = min(0.94, max(0.06, x / Double(assPlayRes.width)))
            let ny = min(0.94, max(0.06, y / Double(assPlayRes.height)))
            style.normPosition = CGPoint(x: nx, y: ny)
        }
        return style
    }

    /// Bitmap tracks (PGS/VobSub) render via mpv; all text tracks (SRT/VTT/ASS/SSA) render crisply
    /// in SwiftUI with native \pos/\move/\an parsing, avoiding Apple Silicon OpenGL libass atlas corruption.
        private var complexASSTrackActive = false

    private static func isComplexASSTypesetting(_ rawAss: String) -> Bool {
        guard !rawAss.isEmpty else { return false }
        let markers = ["\\p1", "\\p2", "\\p4", "\\move(", "\\clip(", "\\iclip(", "\\org(", "\\t(", "\\frz", "\\frx", "\\fry", "\\fad(", "\\fade(", "\\k", "\\kf", "\\ko"]
        for m in markers {
            if rawAss.contains(m) { return true }
        }
        return false
    }

    private var currentTrackUsesMpvSubRenderer: Bool {
        if complexASSTrackActive { return true }
        return tracks.first(where: { $0.kind == "sub" && $0.id == captions })?.isImage ?? false
    }

    private var subtitleStylePrefixes: [String] {
        ["subMode.", "subSize.", "subPosScreen.", "subPosPicture.", "subBackdrop."]
    }

    private func loadSubtitleStyle() {
        let key = film.key
        hasCustomSubtitleStyle = subtitleStylePrefixes.contains { defaults.object(forKey: $0 + key) != nil }
        subPlacementMode = defaults.string(forKey: "subMode." + key)
            ?? defaults.string(forKey: "subPlacementMode")
            ?? "screen"
        subtitleFontSize = min(64, max(SubtitlePresets.minimumSize,
            defaults.object(forKey: "subSize." + key) as? Int
            ?? defaults.object(forKey: "size") as? Int
            ?? 28
        ))
        subPosPicture = min(100, max(0,
            defaults.object(forKey: "subPosPicture." + key) as? Double
            ?? defaults.object(forKey: "subPosPercentPicture") as? Double
            ?? 4.0
        ))
        // Default and Speaker modes always read the single shared height variable
        subPosScreen = min(100, max(0,
            defaults.object(forKey: "subPosPercentScreen") as? Double
            ?? defaults.object(forKey: "subPosScreen." + key) as? Double
            ?? 5.0
        ))
        subBackdrop = defaults.object(forKey: "subBackdrop." + key) as? Bool
            ?? defaults.bool(forKey: "subBackdrop")
    }

    /// Refreshes global subtitle defaults live if this movie hasn't been given custom per-movie overrides.
    func reloadGlobalSubtitleStyleIfUnset() {
        guard !hasCustomSubtitleStyle else { return }
        loadSubtitleStyle()
        applyMpvSubtitleStyle()
        syncNativeSubVisibility()
        syncPiPSubtitle()
        updateSpeakerTracking()
        updateNativeAppleHDREngine()
    }

    func saveSubtitleStyle() {
        let key = film.key
        defaults.set(subPlacementMode, forKey: "subMode." + key)
        defaults.set(subtitleFontSize, forKey: "subSize." + key)
        defaults.set(subPosPicture, forKey: "subPosPicture." + key)
        defaults.set(subPosScreen, forKey: "subPosScreen." + key)
        // Keep Default & Speaker height unified globally across both modes, Settings, and titles
        defaults.set(subPosScreen, forKey: "subPosPercentScreen")
        defaults.set(subPosPicture, forKey: "subPosPercentPicture")
        defaults.set(subBackdrop, forKey: "subBackdrop." + key)
        hasCustomSubtitleStyle = true
        applyMpvSubtitleStyle()
        syncNativeSubVisibility()
        syncPiPSubtitle()
        updateSpeakerTracking()
        updateNativeAppleHDREngine()
    }

    func resetSubtitleStyle() {
        for prefix in subtitleStylePrefixes {
            defaults.removeObject(forKey: prefix + film.key)
        }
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
        surface.send(["set", "sub-pos", String(Int((100.0 - position).rounded()))])
        surface.send(["set", "sub-back-color", subBackdrop ? "#90000000" : "#00000000"])
    }

    /// Returns a pre-analyzed future-frame lookahead layout for the subtitle cue at `currentTime`, if ready.
    func lookaheadLayout(for text: String, at currentTime: Double) -> SpeakerLayout? {
        let target = SpeakerLookaheadPlanner.normalizedText(text)
        guard !target.isEmpty else { return nil }
        var best: (plan: CueLookaheadPlan, dist: Double)?
        for plan in cachedLookaheadPlans {
            guard currentTime >= plan.cueStart - 1.2 && currentTime <= plan.cueEnd + 1.2 else { continue }
            let textMatch = plan.normalizedKey == target
                || plan.normalizedKey.contains(target.prefix(24))
                || target.contains(plan.normalizedKey.prefix(24))
            let dist = abs(currentTime - plan.cueStart) + (textMatch ? 0.0 : 2.5)
            if textMatch || (currentTime >= plan.cueStart - 0.35 && currentTime <= plan.cueEnd + 0.35) {
                if best == nil || dist < best!.dist {
                    best = (plan, dist)
                }
            }
        }
        return best?.plan.layout
    }

    /// Starts or stops the lightweight CoreML LR-ASD / Apple Vision lip-movement loop + future-frame lookahead planner.
    func updateSpeakerTracking() {
        let modeActive = subPlacementMode == "speaker"
        let hasTextSubs = subsVisible && !captions.isEmpty && captions != "no" && !currentTrackUsesMpvSubRenderer
        let shouldRun = started && !finished && !paused && !inPiP && !inAirPlayVideo && modeActive && hasTextSubs

        surface.setSpeakerTrackingEnabled(shouldRun)

        if !shouldRun {
            speakerTask?.cancel()
            speakerTask = nil
            lookaheadTask?.cancel()
            lookaheadTask = nil
            if !modeActive || inPiP || !hasTextSubs {
                speakerLayout = nil
                cachedLookaheadPlans = []
                let tracker = speakerTracker
                let planner = lookaheadPlanner
                Task {
                    await tracker.reset()
                    await planner.reset()
                }
            }
            return
        }

        if lookaheadTask == nil && film.url.isFileURL {
            lookaheadTask = Task(priority: .utility) { [weak self] in
                while !Task.isCancelled {
                    guard let self else { break }
                    let state = await MainActor.run {
                        (
                            path: self.primaryMediaPath,
                            cap: self.captions,
                            subDelay: self.subDelay,
                            nowT: self.time,
                            aspect: self.videoAspect,
                            crop: self.cropInsets,
                            src: self.activeSubtitleSource(),
                            cachedKey: self.lookaheadCuesKey,
                            cues: self.lookaheadCues
                        )
                    }
                    let desiredKey = "\(state.path)|\(state.cap)|\(state.src.path ?? "")|\(state.src.ffIndex ?? -1)"
                    var activeCues = state.cues
                    if desiredKey != state.cachedKey || activeCues.isEmpty {
                        let loaded = await SubtitleCueIO.loadCues(mediaPath: state.path, subPath: state.src.path, subFFIndex: state.src.ffIndex)
                        activeCues = loaded
                        await self.lookaheadPlanner.reset()
                        await MainActor.run {
                            self.lookaheadCuesKey = desiredKey
                            self.lookaheadCues = loaded
                            self.cachedLookaheadPlans = []
                        }
                    }
                    if !activeCues.isEmpty {
                        let plans = await self.lookaheadPlanner.planUpcoming(
                            mediaPath: state.path,
                            cues: activeCues,
                            subDelay: state.subDelay,
                            currentTime: state.nowT,
                            videoAspect: state.aspect,
                            cropInsets: state.crop,
                            audioFFIndex: state.src.audioFFIndex,
                            audioChannels: state.src.audioChannels
                        )
                        await MainActor.run {
                            guard !Task.isCancelled, self.subPlacementMode == "speaker" else { return }
                            self.cachedLookaheadPlans = plans
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(1600))
                }
            }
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
    /// before mpv's 16-bit tone mapper runs, preventing neon green/purple tint.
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

    private static let hasRubberband: Bool = {
        let frameworks = Bundle.main.privateFrameworksURL
        let bundled = (try? FileManager.default.contentsOfDirectory(atPath: frameworks?.path ?? "")) ?? []
        return bundled.contains { $0.hasPrefix("librubberband") && $0.hasSuffix(".dylib") }
            || FileManager.default.fileExists(atPath: "/opt/homebrew/opt/rubberband/lib/librubberband.dylib")
            || FileManager.default.fileExists(atPath: "/opt/homebrew/lib/librubberband.dylib")
    }()

    private static let hasSoxr: Bool = {
        let manager = FileManager.default
        if let frameworks = Bundle.main.privateFrameworksURL,
           let bundled = try? manager.contentsOfDirectory(atPath: frameworks.path) {
            if bundled.contains(where: { $0.hasPrefix("libsoxr.") && $0.hasSuffix(".dylib") }) { return true }
            // Standalone builds use their bundled FFmpeg, regardless of local Homebrew packages.
            if bundled.contains(where: { $0.hasPrefix("libswresample.") && $0.hasSuffix(".dylib") }) { return false }
        }
        return manager.fileExists(atPath: "/opt/homebrew/opt/libsoxr/lib/libsoxr.dylib")
            || manager.fileExists(atPath: "/opt/homebrew/lib/libsoxr.dylib")
    }()

    private func deviceVolumeKey(for device: CoreAudioDevice) -> String {
        "deviceVolume.\(device.uid)|\(device.isHeadphones ? "hp" : "spk")"
    }

    private func rememberedVolume(for device: CoreAudioDevice?, maxVol: Double) -> Double {
        guard let device else { return 100.0 }
        let key = deviceVolumeKey(for: device)
        guard defaults.object(forKey: key) != nil else { return min(maxVol, 100.0) }
        return min(maxVol, max(10.0, defaults.double(forKey: key)))
    }

    private func swresampleOption(for device: CoreAudioDevice?, bypassSoxr: Bool = false) -> String {
        let soxr = (Self.hasSoxr && !bypassSoxr) ? ",resampler=soxr,precision=28" : ""
        guard let device else { return "lfe_mix_level=0,center_mix_level=0.707,surround_mix_level=0.707" + soxr }
        let isSmallOrMonoSpeaker = (device.midiChannels == 1)
            || (!device.isDigitalVideoAudio && !device.isBluetooth && !device.isHeadphones && device.midiChannels <= 2)
        let isFullRangeStereoHiFi = (device.isHeadphones && !device.isBluetooth)
            || ((device.transport == "USB" || device.transport == "Thunderbolt") && device.midiChannels <= 2)
        let lfe = isFullRangeStereoHiFi ? "0.5" : "0"
        let center = isSmallOrMonoSpeaker ? "0.85" : "0.707"
        return "lfe_mix_level=\(lfe),center_mix_level=\(center),surround_mix_level=0.707" + soxr
    }

    private func updateResamplerMode() {
        guard !bitstream, !spatialAudioActive, started, !finished else { return }
        let srcRate = Double(surface.read("audio-params/samplerate")) ?? 0
        let devRate = resolvedAudioDevice?.midiSampleRate ?? 0
        let ratesMatch = srcRate > 1000 && devRate > 1000 && abs(srcRate - devRate) < 1.5
        let videoSync = surface.read("video-sync")
        let exclusiveDAC = shouldUseExclusiveDAC(device: resolvedAudioDevice, bitstream: bitstream)
        let shouldBypass = ratesMatch && abs(speed - 1.0) < 0.001 && (exclusiveDAC || videoSync == "audio")
        if shouldBypass != lastAppliedSoxrBypass {
            lastAppliedSoxrBypass = shouldBypass
            let opt = swresampleOption(for: resolvedAudioDevice, bypassSoxr: shouldBypass)
            if opt != lastAppliedSwresample {
                lastAppliedSwresample = opt
                surface.send(["set", "audio-swresample-o", opt])
            }
        }
    }

    private func scheduleAudioFilterChain(delayMs: Int = 160) {
        audioFilterDebounceTask?.cancel()
        audioFilterDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled, !self.finished else { return }
            self.applyAudioFilterChain()
        }
    }

    private func softAudioTransition(_ action: @escaping @MainActor () -> Void) {
        guard !bitstream, !inAirPlayVideo, !spatialAudioActive, !paused, !muted, volume > 5 else {
            action()
            return
        }
        audioTransitionTask?.cancel()
        audioFilterDebounceTask?.cancel()
        surface.send(["set", "volume", String(format: "%.1f", max(1.0, volume * 0.35))])
        audioTransitionTask = Task { [weak self] in
            defer {
                if let self, !self.finished {
                    self.surface.send(["set", "volume", String(format: "%.1f", self.volume)])
                }
            }
            try? await Task.sleep(for: .milliseconds(18))
            guard let self, !Task.isCancelled, !self.finished else { return }
            action()
            try? await Task.sleep(for: .milliseconds(32))
        }
    }

    private func spdifCodecs(for device: CoreAudioDevice?) -> String {
        guard let dev = device else { return "ac3,eac3" }
        var codecs = ["ac3"]
        if dev.supportsEAC3 || dev.supportsEAC3Atmos || dev.isClassicARC { codecs.append("eac3") }
        if dev.supportsTrueHDAtmos && !dev.isClassicARC { codecs.append("truehd") }
        if dev.supportsDTS { codecs.append("dts") }
        return codecs.joined(separator: ",")
    }

    private func shouldUseExclusiveDAC(device: CoreAudioDevice?, bitstream: Bool) -> Bool {
        guard !bitstream,
              defaults.object(forKey: "enableDACIntegerMode") as? Bool ?? true,
              let dev = device else { return false }
        return dev.transport == "USB" || dev.transport == "Thunderbolt"
    }

    private var isDSDSource: Bool {
        ["dsf", "dff"].contains(film.url.pathExtension.lowercased())
    }

    /// Preserves true 0.0-nit inky blacks (`inf`) on all SDR content and on OLED/XDR/HDR displays
    /// (in libmpv, `auto` assumes a 1000:1 panel and lifts the black floor into milky gray).
    /// Only applies a gentle contrast floor when tone-mapping HDR -> SDR onto a projector.
    private func targetContrastValue(for output: DisplaySync.OutputProfile, isHDR: Bool = false) -> String {
        guard isHDR else { return "inf" }
        if CinemaDisplayIdentity.preset(for: output.displayID)?.mode.forcesSDR == true { return "2000" }
        switch output.displayClass {
        case .projector: return "2000"
        default: return "inf"
        }
    }

    /// Computes optimal HDR->SDR `target-peak` for the active display class and selected room preset.
    /// In mpv's bt.2390/spline tone mapper, a lower `target-peak` lifts midtones brighter (Bright Room)
    /// and a higher `target-peak` preserves deeper cinema contrast (Dark Room).
    private var currentCinemaPreset: CinemaPreset? {
        let output = DisplaySync.resolveOutput(for: surface.window?.screen ?? NSApp.mainWindow?.screen)
        return CinemaDisplayIdentity.preset(for: output.displayID)
    }

    private var cinemaSettings: CinemaPreset {
        currentCinemaPreset ?? CinemaPreset.global(from: defaults)
    }

    private func effectiveRoomBrightness(for output: DisplaySync.OutputProfile) -> String {
        CinemaDisplayIdentity.preset(for: output.displayID)?.mode.roomBrightness
            ?? defaults.string(forKey: "hdrBrightness") ?? "auto"
    }

    private func resolvedSDRTargetPeak(for output: DisplaySync.OutputProfile) -> (peak: Int, maxBoost: String) {
        let mode = effectiveRoomBrightness(for: output)
        let projector = CinemaDisplayIdentity.preset(for: output.displayID)?.mode.forcesSDR == true
        let displayClass: DisplayClass = projector ? .projector : output.displayClass
        switch mode {
        case "dim":
            switch displayClass {
            case .projector: return (175, "1.25")
            case .sdrExternal: return (185, "1.25")
            default: return (203, "1.15")
            }
        case "bright":
            switch displayClass {
            case .projector: return (85, "1.55")
            case .sdrExternal: return (95, "1.50")
            default: return (100, "1.45")
            }
        default:
            if displayClass == .projector { return (115, "1.38") }
            if output.isExternal { return (output.potentialEDRHeadroom >= 1.5 ? 203 : 125, "1.35") }
            return (output.potentialEDRHeadroom >= 1.5 ? 400 : 160, "1.30")
        }
    }

    func switchToStandardAudio() {
        defaults.set("pcm", forKey: "audioMode")
        handleLiveAudioRouteChange()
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
            // Prevent macOS CoreAudio Hog-Mode / non-mixable bounce loop:
            // When Mavlo holds exclusive/bitstream control over a connected HDMI AVR/soundbar or USB DAC,
            // macOS (or virtual audio daemons like Background Music) temporarily redirect System Default Output
            // to Built-In Speakers for UI sounds. Never abandon an active, still-connected exclusive device
            // to chase that OS bounce; only switch if it was unplugged or the user chose headphones/another device.
            if let activeDev = resolvedAudioDevice,
               !(storedAudioMode == "pcm" && bitstream),
               (bitstream || shouldUseExclusiveDAC(device: activeDev, bitstream: bitstream)),
               let nextDev = route.device,
               nextDev.uid != activeDev.uid,
               nextDev.transport == "Built-In" && !nextDev.isHeadphones {
                let stillConnected = await Task.detached(priority: .utility) {
                    CoreAudioProbe.allOutputDevices().contains { $0.uid == activeDev.uid }
                }.value
                if stillConnected {
                    return
                }
            }

            let previousUID = resolvedAudioDevice?.uid
            let previousHeadphones = resolvedAudioDevice?.isHeadphones
            let previousBitstream = bitstream
            resolvedAudioDevice = route.device
            currentAudioDeviceName = route.device?.name ?? ""
            hardwareAudioLatencyMs = Int(((route.device?.hardwareLatencySeconds ?? 0) * 1000.0).rounded())
            eqBands = GraphicEQStore.load(forDeviceUID: route.device?.uid ?? "")
            lastAppliedSoxrBypass = nil
            guard previousUID != route.device?.uid
                || previousHeadphones != route.device?.isHeadphones
                || previousBitstream != route.bitstream else { return }

            bitstream = route.bitstream
            volumeBoostDB = 0
            let exclusiveDAC = shouldUseExclusiveDAC(device: route.device, bitstream: route.bitstream)
            let wantExclusive = route.bitstream || exclusiveDAC
            configureHDMIChannelLayout()
            let nextSwr = swresampleOption(for: route.device)
            lastAppliedSwresample = nextSwr
            lastAppliedAF = nil
            surface.send(["set", "audio-swresample-o", nextSwr])
            let isAirPlayAudio = route.device?.transport == "AirPlay"
            surface.send(["set", "audio-buffer", isAirPlayAudio ? "1.0" : (route.device?.isBluetooth == true ? "0.5" : "0.2")])
            surface.send(["set", "audio-stream-silence", (route.bitstream || isAirPlayAudio) ? "yes" : "no"])
            surface.send(["set", "audio-wait-open", route.bitstream ? "0.35" : (isAirPlayAudio ? "0.25" : "0")])
            let motionSmoothing = cinemaSettings.smoothingEnabled(bitstream: route.bitstream)
            let wirelessAudio = isAirPlayAudio || route.device?.isBluetooth == true
            let interpolate = !wirelessAudio && (motionSmoothing || (autoCadencePacingActive && !route.bitstream))
            applyCadence(sync: wirelessAudio || useSourceCadence || (route.bitstream && !motionSmoothing) ? "audio" : "display-resample",
                         interpolation: interpolate && !useSourceCadence)

            var selectedDevice = "auto"
            if let dev = route.device {
                var fallbackMatch: String?
                for i in 0..<(Int(surface.read("audio-device-list/count")) ?? 0) {
                    let prefix = "audio-device-list/\(i)/"
                    let name = surface.read(prefix + "name")
                    let desc = surface.read(prefix + "description")
                    guard name.hasPrefix("coreaudio/") else { continue }
                    if name.contains(dev.uid) || desc.caseInsensitiveCompare(dev.name) == .orderedSame || name.contains(dev.name) {
                        selectedDevice = wantExclusive
                            ? name.replacingOccurrences(of: "coreaudio/", with: "coreaudio_exclusive/")
                            : name
                        fallbackMatch = nil
                        break
                    }
                    if fallbackMatch == nil,
                       (desc.localizedCaseInsensitiveContains(dev.name) || dev.name.localizedCaseInsensitiveContains(desc)) {
                        fallbackMatch = wantExclusive
                            ? name.replacingOccurrences(of: "coreaudio/", with: "coreaudio_exclusive/")
                            : name
                    }
                }
                if selectedDevice == "auto", let fb = fallbackMatch { selectedDevice = fb }
            }

            let spdifVal = route.bitstream ? spdifCodecs(for: route.device) : (exclusiveDAC && isDSDSource && mpvSupportsDoP ? "dsd" : "")
            if wantExclusive {
                surface.send(["set", "coreaudio-change-physical-format", "yes"])
                surface.send(["set", "audio-exclusive", "yes"])
                surface.send(["set", "audio-format", "no"])
                surface.send(["set", "audio-device", selectedDevice])
                surface.send(["set", "audio-spdif", spdifVal])
            } else {
                surface.send(["set", "audio-spdif", ""])
                surface.send(["set", "audio-exclusive", "no"])
                surface.send(["set", "coreaudio-change-physical-format", route.matchMIDIFormat ? "yes" : "no"])
                surface.send(["set", "audio-format", "float"])
                surface.send(["set", "audio-device", selectedDevice])
            }

            let droppedToBuiltInSpeakers = (previousHeadphones == true)
                && (route.device?.isHeadphones != true)
                && (route.device?.transport == "Built-In")
            let reconnectedHeadphones = (previousHeadphones != true) && (route.device?.isHeadphones == true)

            if droppedToBuiltInSpeakers && !paused && !inAirPlayVideo && !inChromecast && !inDLNA {
                autoPausedForHeadphoneDisconnectAt = Date()
                setPausedState(true)
                showSyncStatus("Paused · Headphones disconnected")
            } else if reconnectedHeadphones, paused, !inAirPlayVideo, !inChromecast, !inDLNA,
                      let pausedAt = autoPausedForHeadphoneDisconnectAt,
                      Date().timeIntervalSince(pausedAt) <= 15.0 {
                autoPausedForHeadphoneDisconnectAt = nil
                setPausedState(false)
                showSyncStatus("Resumed · Headphones reconnected")
            }

            if !route.bitstream, let dev = route.device {
                let maxVol: Double = 100.0
                let restoredVol = rememberedVolume(for: dev, maxVol: maxVol)
                volume = restoredVol
                surface.send(["set", "volume", String(format: "%.1f", restoredVol)])
                lastContourBucket = restoredVol < 40.0 ? Int((restoredVol / 5.0).rounded()) : 8
            }

            let devBase = route.device.map { defaults.double(forKey: "deviceAudioDelay." + $0.uid) } ?? 0
            let movieOff = defaults.double(forKey: "movieAudioOffset." + film.key)
            audioDelay = ((devBase + movieOff) * 1000).rounded() / 1000
            surface.send(["set", "audio-delay", String(format: "%.3f", audioDelay)])
            applyAudioFilterChain()
            monoRepairChannel = nil
            monoRepairChecked = false
            loudnessGain = 0
            applyAudioFilterChain()
            startLoudnessAnalysis()
            updateSpatialAudioState(forceRestart: true)
            updateAudiophileDAC()
            if inAirPlayVideo || inChromecast || inDLNA {
                rearmActiveCastTracks(reason: "Switching cast audio…", audioChanged: true)
            }
            if showSpecs { refreshSpecs() }
        }
    }

    /// Re-applies live audio filter/engine settings when toggled in Settings mid-movie.
    func refreshLiveAudioSettings() {
        guard started, !finished else { return }
        applyAudioFilterChain()
        updateSpatialAudioState()
        updateAudiophileDAC()
        if defaults.bool(forKey: "enableLoudnessNorm"), loudnessGain == 0 {
            startLoudnessAnalysis()
        }
        if showSpecs { refreshSpecs() }
    }

    /// Automatically routes multichannel 5.1/7.1 and DD+ Atmos audio on AirPods & Beats through
    /// Apple's zero-click `AVSampleBufferAudioRenderer` Spatial Audio pipeline while silently
    /// muting mpv's stereo downmix and falling back cleanly when AirPods disconnect.
    private func returnToPrimaryAudio() {
        guard spatialStarting || spatialAudioActive else { return }
        spatialStartToken &+= 1
        spatialCandidate = nil
        spatialStarting = false
        spatialAudioMode = .none
        spatialAudio.retireForHandoff()
        surface.send(["set", "volume", String(volume)])
        surface.send(["set", "mute", muted || isScrubMuting ? "yes" : "no"])
    }

    private var spatialDisplayDelay: Double {
        let hz = surface.measuredDisplayFPS()
        return gpuNextActive ? 0 : 1.5 / ((23...245).contains(hz) ? hz : 60)
    }

    private func checkSpatialHandoff() {
        guard spatialStarting, let candidate = spatialCandidate, !paused, pendingSeek == nil else { return }
        let elapsed = CACurrentMediaTime() - candidate.ready
        guard elapsed >= 1.5 else { return }
        if elapsed > 4 {
            failedSpatialTrackID = lastSpatialTrackID
            returnToPrimaryAudio()
            return
        }
        guard let clock = spatialAudio.currentAudioTime(),
              let video = Double(surface.read("time-pos")) else { return }
        spatialCandidate?.clock = clock
        guard let previous = candidate.clock, clock > previous,
              abs(clock - video + audioDelay + spatialDisplayDelay) < 0.070 else { return }
        spatialCandidate = nil
        spatialStarting = false
        spatialAudioMode = candidate.mode
        surface.send(["set", "mute", "yes"])
        spatialAudio.setVolume(muted || isScrubMuting ? 0 : Float(volume / 100))
        applyAudioFilterChain()
        if showSpecs { refreshSpecs() }
    }

    private func updateSpatialAudioState(forceRestart: Bool = false) {
        let enabled = defaults.object(forKey: "enableSpatialAudio") as? Bool ?? true
        let isAirPods = resolvedAudioDevice?.isAirPods == true
        let canUse = enabled && !bitstream && isAirPods && film.url.isFileURL
            && !finished && started && !paused && surface.read("pause") != "yes"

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
            if spatialAudioActive || spatialStarting {
                returnToPrimaryAudio()
                lastSpatialTrackID = ""
                applyAudioFilterChain()
                if showSpecs { refreshSpecs() }
            }
            return
        }

        if forceRestart { failedSpatialTrackID = nil }
        guard failedSpatialTrackID != selectedID else { return }
        if (spatialAudioActive || spatialStarting) && !forceRestart && selectedID == lastSpatialTrackID {
            return
        }

        returnToPrimaryAudio()
        spatialStartToken &+= 1
        let token = spatialStartToken
        spatialStarting = true
        lastSpatialTrackID = selectedID
        volumeBoostDB = 0
        let trackID = selectedID
        // playback-restart precedes the first advancing Bluetooth clock sample.
        Task { @MainActor [weak self] in
            guard let self else { return }
            var previous = self.time
            var sampled = CACurrentMediaTime()
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(350))
                guard !self.finished, self.spatialStartToken == token else { return }
                let now = CACurrentMediaTime()
                let current = Double(self.surface.read("time-pos")) ?? self.time
                if self.pendingSeek == nil, current > previous,
                   abs(current - previous - (now - sampled) * self.speed) < 0.065 {
                    self.primeSpatialAudio(token: token, trackID: trackID, audioFFIndex: audioFFIndex,
                                           sourceChannels: sourceChannels, codec: codec,
                                           startAt: max(0, current - self.audioDelay - self.spatialDisplayDelay))
                    return
                }
                previous = current
                sampled = now
            }
            self.returnToPrimaryAudio()
        }
    }

    private func primeSpatialAudio(token: UInt64, trackID: String, audioFFIndex: Int?,
                                   sourceChannels: Int, codec: String, startAt: Double) {
        let segments = activeBluRayTitle?.streamPaths ?? [primaryMediaPath]
        spatialAudio.start(
            mediaPath: primaryMediaPath,
            mediaPaths: segments,
            audioFFIndex: audioFFIndex,
            sourceChannels: sourceChannels,
            codec: codec,
            startSeconds: startAt,
            paused: paused,
            volume: 0,
            rate: Float(speed),
            onReady: { [weak self] mode in
                Task { @MainActor [weak self] in
                    guard let self, !self.finished, self.spatialStartToken == token else { return }
                    self.spatialCandidate = (mode, CACurrentMediaTime(), nil)
                }
            },
            onFailure: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.finished, self.spatialStartToken == token else { return }
                    self.spatialCandidate = nil
                    self.spatialStarting = false
                    self.spatialAudioMode = .none
                    self.failedSpatialTrackID = trackID
                    self.lastSpatialTrackID = ""
                    self.surface.send(["set", "volume", String(self.volume)])
                    self.surface.send(["set", "mute", self.muted || self.isScrubMuting ? "yes" : "no"])
                    self.applyAudioFilterChain()
                    if self.showSpecs { self.refreshSpecs() }
                }
            }
        )
    }

    /// Reports bit-perfect Exclusive Integer / DoP status managed natively by libmpv's `coreaudio_exclusive`
    /// without double-hogging the USB/Thunderbolt DAC.
    private func updateAudiophileDAC() {
        guard shouldUseExclusiveDAC(device: resolvedAudioDevice, bitstream: bitstream),
              !spatialAudioActive, !finished else {
            if !dacStatus.isEmpty {
                dacStatus = ""
                if showSpecs { refreshSpecs() }
            }
            return
        }

        let outRate = Double(surface.read("audio-out-params/samplerate"))
            ?? Double(surface.read("audio-params/samplerate"))
            ?? 48000.0
        let rateStr = String(format: "%.1f kHz", outRate / 1000.0).replacingOccurrences(of: ".0 ", with: " ")
        let nextStatus = (isDSDSource && mpvSupportsDoP)
            ? "Exclusive DoP · \(rateStr)"
            : "Exclusive Integer · \(rateStr)"
        if dacStatus != nextStatus {
            dacStatus = nextStatus
            if showSpecs { refreshSpecs() }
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
        let dynamicGain: Double = 1.0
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
        let keepBars = isAudioSyncTest || defaults.bool(forKey: "keepBlackBars")
        let ambientBrightness = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let ambientSpread = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(ambientEnabled, brightness: ambientBrightness, spread: ambientSpread)

        sceneCropEnabled = !isAudioSyncTest && !film.isBluRayDisc && !film.isDVDDisc
        sceneCropSuspended = keepBars
        let cropMapPath = MovieSceneCropScanner.cachePath(in: cache, key: film.key)
        let source = film.url
        let cropMap = sceneCropEnabled && !keepBars && source.isFileURL
            ? await MovieSceneCropScanner.shared.cached(source: source, at: cropMapPath)
            : nil
        sceneCropMapComplete = cropMap?.isComplete == true
        guard !Task.isCancelled && !finished else { return }

        // Automatically adapt to the real cinema display—including when mirrored to an HDMI projector/TV.
        let winScreen = surface.window?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let output = DisplaySync.resolveOutput(for: winScreen)
        surface.setEDREnabled(false)
        surface.setColorSpacePQ(false, wideGamut: output.supportsP3 && !cinemaSettings.mode.forcesSDR)

        // Probe CoreAudio off the main thread so MavloLoader animates smoothly without a single dropped frame.
        let storedAudioMode = defaults.string(forKey: "audioMode") ?? (defaults.bool(forKey: "pcm") ? "pcm" : "auto")
        let preferredDevice = defaults.string(forKey: "preferredAudioDevice") ?? "auto"
        let route = await Task.detached(priority: .userInitiated) {
            CoreAudioProbe.resolveRoute(mode: storedAudioMode, preferredDeviceName: preferredDevice)
        }.value
        guard !Task.isCancelled && !finished else { return }
        resolvedAudioDevice = route.device
        currentAudioDeviceName = route.device?.name ?? ""
        hardwareAudioLatencyMs = Int(((route.device?.hardwareLatencySeconds ?? 0) * 1000.0).rounded())
        eqBands = GraphicEQStore.load(forDeviceUID: route.device?.uid ?? "")
        bitstream = route.bitstream
        if !route.bitstream, let dev = route.device {
            let maxVol: Double = 100.0
            volume = rememberedVolume(for: dev, maxVol: maxVol)
            lastContourBucket = volume < 40.0 ? Int((volume / 5.0).rounded()) : 8
        }
        configureHDMIChannelLayout()
        let initialTargetPrim = output.supportsP3 && !cinemaSettings.mode.forcesSDR ? "display-p3" : "bt.709"

        let motionSmoothing = cinemaSettings.smoothingEnabled(bitstream: route.bitstream)
        let isAnimation = (match?.genreNames ?? []).contains { $0.caseInsensitiveCompare("Animation") == .orderedSame }
        let subSize = subtitleFontSize
        let subMode = subPlacementMode
        let alang = PreferredLanguage.audioCodes(
            for: defaults.string(forKey: "audioLanguage") ?? "eng,en", originalLanguage: match?.original_language)
        let slang = preferredLanguages(forKey: "language").joined(separator: ",")
        let hideSubs = subtitle == nil && defaults.bool(forKey: "hideSubs")
        subsVisible = !hideSubs

        let av1HW = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        let exclusiveDAC = shouldUseExclusiveDAC(device: route.device, bitstream: route.bitstream)
        let isAirPlayAudio = route.device?.transport == "AirPlay"
        let isBluetoothAudio = route.device?.isBluetooth == true
        let initialCadence = (sync: isBluetoothAudio || isAirPlayAudio || useSourceCadence || (route.bitstream && !motionSmoothing) ? "audio" : "display-resample",
                              interpolation: motionSmoothing && !isBluetoothAudio && !isAirPlayAudio)
        lastAppliedCadence = initialCadence
        var options: [String: String] = [
            "vo": "libmpv", "opengl-pbo": "no", "hwdec": "videotoolbox-copy,videotoolbox",
            "hwdec-codecs": av1HW ? "all" : "h264,hevc,vp9,prores,mpeg2video", "hwdec-extra-frames": "8", "vd-lavc-threads": "0",
            "osc": "no", "config": "no",
            "screenshot-format": "png", "screenshot-high-bit-depth": "yes", "screenshot-tag-colorspace": "yes",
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
            "video-output-levels": "full", "gamma-auto": "no",
            "correct-pts": "yes", "demuxer-mkv-probe-start-time": "yes",
            "hr-seek": "yes", "hr-seek-framedrop": "yes",
            "interpolation": initialCadence.interpolation ? "yes" : "no",
            "tscale": "oversample",
            // Clean single-pass color management: CAMetalLayer tags CGColorSpace for macOS ColorSync,
            // while libmpv outputs exact matched primaries/TRC with true infinite-contrast 0.0 blacks.
            "icc-profile-auto": "no",
            "icc-force-contrast": "no",
            "target-contrast": "inf",
            "target-prim": initialTargetPrim,
            "target-trc": "srgb",
            "target-peak": "auto",
            "tone-mapping": "bt.2390",
            "tone-mapping-max-boost": "1.0",
            "hdr-compute-peak": "no",
            "hdr-peak-percentile": "99.995",
            "hdr-peak-decay-rate": "100",
            "hdr-scene-threshold-low": "5.5",
            "hdr-scene-threshold-high": "10.0",
            "display-fps-override": String(format: "%.3f", output.refreshRate >= 23.0 ? output.refreshRate : 60.0),
            "gamut-mapping-mode": "perceptual",
            // 4K UHD remux buffering, zero hidden Dolby DRC, neutral headphone / speaker downmix & CoreAudio integration
            "cache": "yes", "demuxer-max-bytes": "400MiB", "demuxer-max-back-bytes": "100MiB",
            "demuxer-readahead-secs": "30",
            "audio-channels": "auto-safe", "audio-normalize-downmix": "no", "audio-buffer": isAirPlayAudio ? "1.0" : (isBluetoothAudio ? "0.5" : "0.2"),
            "ad-lavc-downmix": "no", "ad-lavc-o": "drc_scale=0", "replaygain": "no", "volume-max": "100", "volume": String(format: "%.1f", volume),
            "audio-pitch-correction": "yes",
            "audio-swresample-o": swresampleOption(for: route.device),
            "audio-stream-silence": (route.bitstream || isAirPlayAudio) ? "yes" : "no",
            "audio-wait-open": route.bitstream ? "0.25" : (isAirPlayAudio ? "0.25" : "0"),
            "audio-exclusive": (route.bitstream || exclusiveDAC) ? "yes" : "no",
            "coreaudio-change-physical-format": (route.bitstream || route.matchMIDIFormat || exclusiveDAC) ? "yes" : "no",
            "video-sync": initialCadence.sync,
            "video-sync-max-video-change": "5",
            // Subtitle defaults
            "sub-auto": "fuzzy", "sub-codepage": "auto", "sub-fix-timing": "yes",
            "demuxer-mkv-subtitle-preroll": "yes", "demuxer-mkv-subtitle-preroll-secs": "2",
            "embeddedfonts": "yes", "sub-ass-use-video-data": "all", "sub-ass-vsfilter-aspect-compat": "yes",
            "ordered-chapters": "yes", "audio-display": "embedded-first", "sub-ass-override": "scale",
            "sub-font": "Helvetica Neue", "sub-bold": "no",
            "sub-color": "#FFFFFFFF", "sub-border-color": "#B8000000", "sub-border-size": "1.6",
            "sub-shadow-color": "#80000000", "sub-shadow-offset": "1.2",
            "sub-use-margins": subMode == "picture" ? "no" : "yes",
            "sub-margin-y": "0",
            "sub-pos": String(Int((100.0 - (subMode == "picture" ? subPosPicture : subPosScreen)).rounded())),
            "sub-align-y": "bottom",
            "sub-file-paths": "Subs:Subtitles:subs:subtitles",
            "sub-font-size": String(subSize),
            "sub-visibility": "no",
            "secondary-sub-visibility": "no",
            "log-file": cache.appendingPathComponent("playback.log").path
        ]
        if defaults.bool(forKey: "enableIVTC") {
            options["vf"] = "lavfi=[pullup]"
            options["deinterlace"] = "no"
        }
        if sceneCropEnabled { options["mavlo-verify-crop"] = "yes" }
        if sceneCropEnabled && !keepBars {
            options["mavlo-auto-crop"] = "yes"
            if let cropMap {
                options["mavlo-crop-map"] = cropMap.mpvValue
            }
            if cropMap?.isComplete != true {
                sceneCropFilterInstalled = true
                options["vf"] = [options["vf"], LiveLetterbox.filter].compactMap { $0 }.joined(separator: ",")
            }
        }
        if !alang.isEmpty { options["alang"] = alang }
        if !slang.isEmpty { options["slang"] = slang }
        if route.bitstream {
            options["audio-spdif"] = spdifCodecs(for: route.device)
        } else if exclusiveDAC {
            options["audio-format"] = "no"
        } else {
            // macOS 27 CoreAudio safety: force float PCM on non-bitstream outputs so mono/planar tracks never hit error -50.
            options["audio-format"] = "float"
        }
        // Network resilience for Jellyfin / Emby / Plex / WebDAV / M3U / HTTP streams.
        if film.isRemote {
            options["ytdl"] = "yes"
            options["ytdl-format"] = "bestvideo[height<=2160]+bestaudio/best"
            options["demuxer-lavf-o"] = "reconnect=1,reconnect_streamed=1,reconnect_delay_max=5"
            options["network-timeout"] = "15"
            options["force-seekable"] = "yes"
            if supportsServerTranscode {
                options["stream-lavf-o"] = ServerReconnect.httpOptions
                options["demuxer-lavf-o"] = ServerReconnect.httpOptions
            }
        }
        if film.isBluRayDisc && (activeBluRayTitle?.streamPaths.count ?? 0) > 1 {
            options["gapless-audio"] = "yes"
            options["audio-stream-silence"] = "yes"
        }
        if isBluRayISOFile { options["bluray-device"] = film.url.path }
        if let dvd = film.dvdRoot { options["dvd-device"] = dvd.path }
        else if isDVDISOFile { options["dvd-device"] = film.url.path }
        if offset > 0 && offset < 95 {
            let knownDur = defaults.double(forKey: "duration." + film.key)
            if knownDur > 30 && resumeRewindSeconds > 0 {
                let startSec = max(0, knownDur * (offset / 100.0) - resumeRewindSeconds)
                options["start"] = String(format: "%.2f", startSec)
            } else {
                options["start"] = "\(offset)%"
            }
        }
        if let movieStreamInitialPosition {
            options["pause"] = "yes"
            options["start"] = String(format: "%.3f", movieStreamInitialPosition)
            options["ytdl"] = "no"
            options["access-references"] = "no"
            options["autoload-files"] = "no"
            options["log-file"] = nil
        }
        if hideSubs { options["sid"] = "no" }
        if isAudioSyncTest {
            options["loop-file"] = "inf"
            options["sub-auto"] = "no"
        }
        guard !finished else { return }

        lastAppliedSwresample = swresampleOption(for: route.device)
        lastAppliedAF = ""
        let targetName = (preferredDevice != "auto" || route.bitstream || exclusiveDAC)
            ? route.device.map { "\($0.uid)||\($0.name)" }
            : nil
        let targetPath = playbackTargetPath
        let wantGpuNext = defaults.bool(forKey: "enableGpuNext")
        let (startedOK, usingGpuNext): (Bool, Bool) = await withCheckedContinuation { cont in
            surface.start(targetPath, options: options, audioDevice: targetName, enableBitstream: route.bitstream, useGpuNext: wantGpuNext) { ok, usedGN in
                cont.resume(returning: (ok, usedGN))
            }
        }
        gpuNextActive = usingGpuNext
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
        let posterPath = match?.poster_path
        let currentFilmForArt = film
        Task(priority: .utility) { [weak self] in
            var imgData: Data?
            if let posterPath {
                if posterPath.hasPrefix("file://"), let u = URL(string: posterPath) {
                    imgData = try? Data(contentsOf: u)
                } else if let u = URL(string: "https://image.tmdb.org/t/p/w342" + posterPath),
                          let (d, r) = try? await URLSession.shared.data(from: u),
                          (r as? HTTPURLResponse)?.statusCode == 200 {
                    imgData = d
                }
            }
            if imgData == nil {
                imgData = await Artwork.shared.still(currentFilmForArt)
            }
            if let imgData {
                await MainActor.run { self?.nowPlaying.updateArtwork(data: imgData) }
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        for noteName in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            let tok = wsCenter.addObserver(forName: noteName, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.finished, !self.paused, !self.inAirPlayVideo, !self.inChromecast, !self.inDLNA else { return }
                    self.setPausedState(true)
                    self.report("pause", self.percent)
                }
            }
            workspaceObservers.append(tok)
        }
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.finished, self.started else { return }
                self.screenChangeTask?.cancel()
                self.screenChangeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(350))
                    guard let self, !Task.isCancelled, !self.finished else { return }
                    self.lastReportedDisplayFPS = 0.0
                    self.updateDisplayEffects()
                }
            }
        }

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
        chromecast.onDevicesChanged = { [weak self] in
            self?.objectWillChange.send()
        }
        chromecast.onStatusToast = { [weak self] msg in
            self?.showSyncStatus(msg)
            self?.objectWillChange.send()
        }
        chromecast.onTimeUpdate = { [weak self] t, isPausedNow in
            guard let self, self.inChromecast, !self.finished else { return }
            if self.pendingSeek == nil, abs(t - self.time) > 0.25 { self.time = t }
            if isPausedNow != self.paused {
                self.paused = isPausedNow
                self.updateSleepAssertion(active: !isPausedNow)
                self.nowPlaying.update(time: self.time, duration: self.duration, paused: isPausedNow)
                self.report(isPausedNow ? "pause" : "start", self.percent)
            }
        }
        chromecast.onEnded = { [weak self] in
            self?.close(completed: true)
        }
        dlna.onDevicesChanged = { [weak self] in
            self?.objectWillChange.send()
        }
        dlna.onStatusToast = { [weak self] msg in
            self?.showSyncStatus(msg)
            self?.objectWillChange.send()
        }
        dlna.onTimeUpdate = { [weak self] t, isPausedNow in
            guard let self, self.inDLNA, !self.finished else { return }
            if self.pendingSeek == nil, abs(t - self.time) > 0.25 { self.time = t }
            if isPausedNow != self.paused {
                self.paused = isPausedNow
                self.updateSleepAssertion(active: !isPausedNow)
                self.nowPlaying.update(time: self.time, duration: self.duration, paused: isPausedNow)
                self.report(isPausedNow ? "pause" : "start", self.percent)
            }
        }
        dlna.onEnded = { [weak self] in
            self?.close(completed: true)
        }
        gameController.attach(
            onToggle: { [weak self] in self?.togglePlayPause() },
            onSeek: { [weak self] d in self?.nudgeSeek(by: d) },
            onChapter: { [weak self] d in self?.stepChapter(d) },
            onVolume: { [weak self] d in self?.adjustVolume(by: d) },
            onHUD: {}
        )
        watchParty.onRoomsChanged = { [weak self] in
            self?.objectWillChange.send()
        }
        sharePlay.onStatusToast = { [weak self] msg in self?.showSyncStatus(msg) }
        sharePlay.currentStateProvider = { [weak self] in
            guard let self else { return (0, true, 1.0) }
            return (self.time, self.paused, self.speed)
        }
        sharePlay.onRemoteSync = { [weak self] targetTime, remotePaused, remoteSpeed, isHeartbeat in
            self?.watchParty.onRemoteSync?(targetTime, remotePaused, remoteSpeed, isHeartbeat)
        }
        sharePlay.startListening()
        watchParty.onStatusToast = { [weak self] msg in
            self?.showSyncStatus(msg)
            self?.objectWillChange.send()
            if self?.showSpecs == true { self?.refreshSpecs() }
        }
        watchParty.onRemoteSync = { [weak self] targetTime, remotePaused, remoteSpeed, isHeartbeat in
            guard let self, !self.finished else { return }
            if abs(self.speed - remoteSpeed) > 0.02 {
                self.speed = remoteSpeed
                self.surface.send(["set", "speed", String(remoteSpeed)])
                self.spatialAudio.setRate(Float(remoteSpeed))
            }
            if (!isHeartbeat || self.paused != remotePaused) && self.paused != remotePaused {
                self.setPausedState(remotePaused)
            }
            let drift = abs(self.time - targetTime)
            if (!isHeartbeat && drift > 0.20) || (isHeartbeat && drift > 0.45) {
                self.seek(to: targetTime)
            }
        }

        while !Task.isCancelled && !finished {
            tick()
            if movieStreamHost.invite != nil || movieStreamHost.starting {
                if canHostMovieStream { movieStreamHost.publish(movieStreamState) }
                else { movieStreamHost.stop() }
            }
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    /// Pre-arms our lossless AirPlay 2 Video stream (Direct Byte-Range or Zero-Reencode fMP4 HLS)
    /// when the user opens the AirPlay route picker.
    func prepareAirPlay(forceRestart: Bool = false, resumeAt: Double? = nil) {
        var audioFFIndex: Int?
        var audioCodec = ""
        var audioChannels = 0
        var subPath: String?
        var subFFIndex: Int?
        var selectedImageSubLang: String?

        let trackCount = Int(surface.read("track-list/count")) ?? 0
        for i in 0..<trackCount {
            let prefix = "track-list/\(i)/"
            let kind = surface.read(prefix + "type")
            let selected = surface.read(prefix + "selected") == "yes"
            if kind == "audio" && selected {
                audioFFIndex = Int(surface.read(prefix + "ff-index"))
                audioCodec = surface.read(prefix + "codec")
                audioChannels = Int(surface.read(prefix + "demux-channel-count")) ?? 0
            } else if kind == "sub" && selected && subsVisible {
                if surface.read(prefix + "image") == "yes" {
                    selectedImageSubLang = surface.read(prefix + "lang").lowercased()
                } else {
                    let ext = surface.read(prefix + "external-filename")
                    if !ext.isEmpty { subPath = ext }
                    else { subFFIndex = Int(surface.read(prefix + "ff-index")) }
                }
            }
        }

        // If a Blu-ray bitmap PGS/VobSub track is active, first try matching an embedded text track in the same language.
        if subPath == nil && subFFIndex == nil, let imgLang = selectedImageSubLang {
            let base = imgLang.split(separator: "-").first.map(String.init) ?? imgLang
            for i in 0..<trackCount {
                let prefix = "track-list/\(i)/"
                guard surface.read(prefix + "type") == "sub",
                      surface.read(prefix + "image") != "yes" else { continue }
                let l = surface.read(prefix + "lang").lowercased()
                let lBase = l.split(separator: "-").first.map(String.init) ?? l
                if imgLang.isEmpty || l == imgLang || lBase == base {
                    let ext = surface.read(prefix + "external-filename")
                    if !ext.isEmpty { subPath = ext }
                    else { subFFIndex = Int(surface.read(prefix + "ff-index")) }
                    break
                }
            }
        }

        let targetURL = film.url.isFileURL ? URL(fileURLWithPath: primaryMediaPath) : film.url
        let vCodec = surface.read("video-codec-name")
        let isDV = dynamicHDRProfile?.hasDV_RPU == true || surface.read("video-params/dolby-vision") == "yes"
        airPlay.prepare(
            mediaURL: targetURL,
            videoCodec: vCodec,
            audioCodec: audioCodec,
            audioFFIndex: audioFFIndex,
            audioChannels: audioChannels,
            subtitlePath: subPath,
            subtitleFFIndex: subFFIndex,
            isDolbyVision: isDV,
            startSeconds: resumeAt ?? time,
            totalDuration: duration,
            forceRestart: forceRestart
        )

        // If Blu-ray PGS had no text fallback locally, silently fetch the top OpenSubtitles text track for AirPlay WebVTT.
        if subPath == nil && subFFIndex == nil, let imgLang = selectedImageSubLang, let matchID = match?.id {
            airPlaySubTask?.cancel()
            let isMovie = film.episode == nil
            let season = film.season
            let episode = film.episode
            let key = film.key
            let langs = imgLang.isEmpty ? preferredLanguages(forKey: "language") : [imgLang, String(imgLang.prefix(2))]
            let aIdx = audioFFIndex
            let aCodec = audioCodec
            let aCh = audioChannels
            airPlaySubTask = Task(priority: .userInitiated) { [weak self] in
                let imdbID: String?
                if let cached = RatingLookup.cached(id: matchID, movie: isMovie)?.scores.imdbID {
                    imdbID = cached
                } else {
                    imdbID = await RatingLookup.ratings(id: matchID, movie: isMovie).imdbID
                }
                guard let self, let imdbID, !Task.isCancelled, !self.finished else { return }
                let results = await OnlineSubtitleClient.search(imdbID: imdbID, season: season, episode: episode, preferredLangs: langs)
                let prefSet = Set(langs.map { $0.lowercased() })
                let matchingLangs = results.filter { prefSet.contains($0.lang) || prefSet.contains(String($0.lang.prefix(2))) }
                let dur = await MainActor.run { self.duration }
                let wantForced = await MainActor.run { self.wantsForcedOnlySubtitles }
                guard let picked = await OnlineSubtitleClient.downloadMatching(
                          matchingLangs.isEmpty ? results : matchingLangs,
                          filmKey: key,
                          forcedOnly: wantForced,
                          mediaDuration: dur,
                          isMovie: isMovie
                      ),
                      !Task.isCancelled, !self.finished else { return }
                let file = picked.url
                self.airPlay.prepare(
                    mediaURL: targetURL,
                    videoCodec: vCodec,
                    audioCodec: aCodec,
                    audioFFIndex: aIdx,
                    audioChannels: aCh,
                    subtitlePath: file.path,
                    subtitleFFIndex: nil,
                    isDolbyVision: isDV,
                    startSeconds: self.time,
                    totalDuration: self.duration,
                    forceRestart: true
                )
            }
        }
    }

    private func handleAirPlayVideoStateChanged(_ active: Bool) {
        guard !finished else { return }
        if active {
            inAirPlayVideo = true
            setVolumeBoost(0)
            airPlayModeLabel = airPlay.qualityLabel
            surface.send(["set", "pause", "yes"])
            spatialStartToken &+= 1
            spatialStarting = false
            spatialCandidate = nil
            spatialAudio.stop()
            spatialAudioMode = .none
            dacStatus = ""
            updateSpeakerTracking()
            updateNativeAppleHDREngine()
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
            surface.setAmbientEnabled(!fillFrame && ambientEnabled, brightness: b, spread: s)
            seek(to: resumeAt)
            surface.send(["set", "pause", "no"])
            updateSpatialAudioState(forceRestart: true)
            updateAudiophileDAC()
            updateSpeakerTracking()
            updateNativeAppleHDREngine()
            if showSpecs { refreshSpecs() }
        }
    }

    func startChromecast(to device: DiscoveredChromecast, resumeAt: Double? = nil) {
        activeChromecastDevice = device
        var audioFFIndex: Int?
        var audioCodec = ""
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let prefix = "track-list/\(i)/"
            if surface.read(prefix + "type") == "audio", surface.read(prefix + "selected") == "yes" {
                audioFFIndex = Int(surface.read(prefix + "ff-index"))
                audioCodec = surface.read(prefix + "codec")
                break
            }
        }
        inChromecast = true
        setVolumeBoost(0)
        chromecastDeviceName = device.name
        surface.send(["set", "pause", "yes"])
        spatialStartToken &+= 1
        spatialStarting = false
        spatialCandidate = nil
        spatialAudio.stop()
        spatialAudioMode = .none
        dacStatus = ""
        updateSpeakerTracking()
        updateNativeAppleHDREngine()
        let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let sp = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(false, brightness: b, spread: sp)
        let targetURL = film.url.isFileURL ? URL(fileURLWithPath: primaryMediaPath) : film.url
        chromecast.cast(
            to: device,
            mediaURL: targetURL,
            title: match?.title ?? match?.name ?? film.title,
            videoCodec: surface.read("video-codec-name"),
            audioCodec: audioCodec,
            audioFFIndex: audioFFIndex,
            startSeconds: resumeAt ?? time
        )
        paused = false
        updateSleepAssertion(active: true)
        if showSpecs { refreshSpecs() }
    }

    func exitChromecast() {
        guard inChromecast else { return }
        let resumeAt = chromecast.currentTime
        chromecast.stop(stopReceiver: true)
        activeChromecastDevice = nil
        inChromecast = false
        chromecastDeviceName = ""
        let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let sp = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(!fillFrame && ambientEnabled, brightness: b, spread: sp)
        seek(to: resumeAt)
        surface.send(["set", "pause", "no"])
        updateSpatialAudioState(forceRestart: true)
        updateAudiophileDAC()
        updateSpeakerTracking()
        updateNativeAppleHDREngine()
        if showSpecs { refreshSpecs() }
    }

    func startDLNA(to device: DiscoveredDLNADevice, resumeAt: Double? = nil, forceAudioRemux: Bool = false) {
        var audioFFIndex: Int?
        var audioCodec = ""
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let prefix = "track-list/\(i)/"
            if surface.read(prefix + "type") == "audio", surface.read(prefix + "selected") == "yes" {
                audioFFIndex = Int(surface.read(prefix + "ff-index"))
                audioCodec = surface.read(prefix + "codec")
                break
            }
        }
        activeDLNADevice = device
        inDLNA = true
        setVolumeBoost(0)
        dlnaDeviceName = device.name
        surface.send(["set", "pause", "yes"])
        spatialStartToken &+= 1
        spatialStarting = false
        spatialCandidate = nil
        spatialAudio.stop()
        spatialAudioMode = .none
        dacStatus = ""
        updateSpeakerTracking()
        updateNativeAppleHDREngine()
        let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let sp = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(false, brightness: b, spread: sp)
        let targetURL = film.url.isFileURL ? URL(fileURLWithPath: primaryMediaPath) : film.url
        dlna.cast(
            to: device,
            mediaURL: targetURL,
            title: match?.title ?? match?.name ?? film.title,
            videoCodec: surface.read("video-codec-name"),
            audioCodec: audioCodec,
            audioFFIndex: audioFFIndex,
            forceAudioRemux: forceAudioRemux,
            startSeconds: resumeAt ?? time
        )
        paused = false
        updateSleepAssertion(active: true)
        if showSpecs { refreshSpecs() }
    }

    func exitDLNA() {
        guard inDLNA else { return }
        let resumeAt = dlna.currentTime
        dlna.stop(stopReceiver: true)
        activeDLNADevice = nil
        inDLNA = false
        dlnaDeviceName = ""
        let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let sp = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(!fillFrame && ambientEnabled, brightness: b, spread: sp)
        seek(to: resumeAt)
        surface.send(["set", "pause", "no"])
        updateSpatialAudioState(forceRestart: true)
        updateAudiophileDAC()
        updateSpeakerTracking()
        updateNativeAppleHDREngine()
        if showSpecs { refreshSpecs() }
    }

    func exitAirPlayVideo() {
        guard inAirPlayVideo else { return }
        let resumeAt = airPlay.returnToMac()
        inAirPlayVideo = false
        airPlayModeLabel = ""
        let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
        let s = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
        surface.setAmbientEnabled(!fillFrame && ambientEnabled, brightness: b, spread: s)
        seek(to: resumeAt)
        surface.send(["set", "pause", "no"])
        updateSpatialAudioState(forceRestart: true)
        updateAudiophileDAC()
        updateSpeakerTracking()
        updateNativeAppleHDREngine()
        if showSpecs { refreshSpecs() }
    }

    func togglePlayPause() {
        autoPausedForHeadphoneDisconnectAt = nil
        if inAirPlayVideo {
            airPlay.togglePlayPause(rate: Float(speed))
        } else if inChromecast || inDLNA {
            setPausedState(!paused)
        } else {
            let nextPaused = !paused
            lastPauseCommandAt = Date()
            if nativeAppleHDRActive {
                nativeHDR.setPaused(nextPaused, at: time)
            }
            surface.send(["set", "pause", nextPaused ? "yes" : "no"])
        }
    }

    func setPausedState(_ pause: Bool) {
        if inAirPlayVideo {
            airPlay.setPaused(pause, rate: Float(speed))
        } else if inChromecast || inDLNA {
            if paused != pause {
                paused = pause
                updateSleepAssertion(active: !pause)
                nowPlaying.update(time: time, duration: duration, paused: pause)
                report(pause ? "pause" : "start", percent)
            }
            if inChromecast { chromecast.setPaused(pause) }
            else { dlna.setPaused(pause) }
        } else {
            lastPauseCommandAt = Date()
            if nativeAppleHDRActive {
                nativeHDR.setPaused(pause, at: time)
            }
            surface.send(["set", "pause", pause ? "yes" : "no"])
        }
    }

    func seek(to target: Double) {
        let clamped = duration > 0 ? max(0, min(duration, target)) : max(0, target)
        if creditsCompletedSent {
            replayBoundary = min(time, playbackCreditsStarts.filter {
                TraktPlaybackPolicy.validCreditsStart($0, duration: duration)
            }.min() ?? duration)
        }
        lastSeekAt = Date()
        nearEndCompletionObserved = false
        pendingSeek = (clamped, Date().addingTimeInterval(0.9))
        time = clamped
        if inAirPlayVideo {
            airPlay.seek(to: clamped)
            return
        }
        if inChromecast {
            chromecast.seek(to: clamped)
            return
        }
        if inDLNA {
            dlna.seek(to: clamped)
            return
        }
        surface.send(["seek", String(clamped), "absolute+exact"])
        watchParty.broadcastLocalAction(time: clamped, paused: paused, speed: speed)
        sharePlay.broadcastLocalAction(time: clamped, paused: paused, speed: speed)
        if nativeAppleHDRActive { nativeHDR.seek(to: clamped) }
        // playback-restart supplies the actual seek landing position.
        returnToPrimaryAudio()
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

    func setSpeed(_ value: Double, announce: Bool = true) {
        let wasNormal = abs(speed - 1.0) < 0.01
        let clamped = max(0.5, min(2.5, (value * 20).rounded() / 20))
        speed = clamped
        if inAirPlayVideo {
            airPlay.setRate(Float(clamped))
        } else {
            surface.send(["set", "speed", String(clamped)])
            spatialAudio.setRate(Float(clamped))
            if wasNormal != (abs(clamped - 1.0) < 0.01) {
                applyAudioFilterChain()
            }
            updateResamplerMode()
            updateSpatialAudioState()
            updateNativeAppleHDREngine()
        }
        if announce {
            watchParty.broadcastLocalAction(time: time, paused: paused, speed: clamped)
            sharePlay.broadcastLocalAction(time: time, paused: paused, speed: clamped)
            showSyncStatus(String(format: "Speed %.2g×", clamped))
        }
    }

    func setVolume(_ value: Double) {
        guard !bitstream else { return }
        let maxVol: Double = 100
        let clamped = min(maxVol, max(0, value))
        volume = clamped
        if !isScrubMuting && clamped >= 1.0, let dev = resolvedAudioDevice {
            defaults.set(clamped, forKey: deviceVolumeKey(for: dev))
        }
        if inAirPlayVideo {
            airPlay.setVolume(Float(clamped / 100.0), muted: muted)
        } else if inChromecast {
            chromecast.setVolume(min(1.0, clamped / 100.0), muted: muted)
        } else if inDLNA {
            dlna.setVolume(min(1.0, clamped / 100.0), muted: muted)
        } else if spatialAudioActive {
            spatialAudio.setVolume(muted ? 0.0 : Float(clamped / 100.0))
        } else {
            surface.send(["set", "volume", String(clamped)])
            let contourBucket = clamped < 40.0 ? Int((clamped / 5.0).rounded()) : 8
            if contourBucket != lastContourBucket {
                lastContourBucket = contourBucket
                scheduleAudioFilterChain(delayMs: 180)
            }
        }
    }

    var volumeBoostAvailable: Bool {
        !isAudioSyncTest && !bitstream && !spatialAudioActive && !spatialStarting &&
            !inAirPlayVideo && !inChromecast && !inDLNA &&
            resolvedAudioDevice?.transport != "AirPlay" &&
            !shouldUseExclusiveDAC(device: resolvedAudioDevice, bitstream: bitstream)
    }

    func setVolumeBoost(_ decibels: Double) {
        let gain = volumeBoostAvailable ? PlaybackVolumeBoost.clamped(decibels) : 0
        guard gain != volumeBoostDB else { return }
        volumeBoostDB = gain
        if gain == 0 {
            audioFilterDebounceTask?.cancel()
            applyAudioFilterChain()
        } else {
            scheduleAudioFilterChain()
        }
    }

    func setScrubMuting(_ active: Bool) {
        guard !bitstream else { return }
        if active {
            guard !isScrubMuting else { return }
            isScrubMuting = true
            if inAirPlayVideo { airPlay.setVolume(0, muted: true) }
            else if spatialAudioActive { spatialAudio.setVolume(0) }
            else { surface.send(["set", "mute", "yes"]) }
        } else {
            guard isScrubMuting else { return }
            isScrubMuting = false
            if inAirPlayVideo { airPlay.setVolume(Float(volume / 100.0), muted: muted) }
            else if spatialAudioActive { spatialAudio.setVolume(muted ? 0.0 : Float(volume / 100.0)) }
            else { surface.send(["set", "mute", muted ? "yes" : "no"]) }
        }
    }

    func toggleMute() {
        guard !bitstream else { return }
        muted.toggle()
        if inAirPlayVideo {
            airPlay.setVolume(Float(volume / 100.0), muted: muted)
        } else if inChromecast {
            chromecast.setVolume(min(1.0, volume / 100.0), muted: muted)
        } else if inDLNA {
            dlna.setVolume(min(1.0, volume / 100.0), muted: muted)
        } else if spatialAudioActive {
            spatialAudio.setVolume(muted ? 0.0 : Float(volume / 100.0))
        } else {
            surface.send(["set", "mute", muted ? "yes" : "no"])
        }
    }

    func setEQBand(_ index: Int, gain: Double) {
        guard index >= 0 && index < 10 else { return }
        let rounded = (min(12.0, max(-12.0, gain)) * 2.0).rounded() / 2.0
        guard abs(eqBands[index] - rounded) >= 0.05 else { return }
        eqBands[index] = rounded
        GraphicEQStore.save(eqBands, forDeviceUID: resolvedAudioDevice?.uid ?? "")
        scheduleAudioFilterChain(delayMs: 140)
    }

    func applyEQPreset(_ bands: [Double], name: String) {
        guard bands.count == 10 else { return }
        eqBands = bands
        GraphicEQStore.save(eqBands, forDeviceUID: resolvedAudioDevice?.uid ?? "")
        applyAudioFilterChain()
        showSyncStatus("EQ: \(name)")
    }

    func setDialogueAmount(_ value: Double) {
        dialogueAmount = DialogueEnhancement.amount(value)
        defaults.set(dialogueAmount, forKey: "dialogueBoost")
        scheduleAudioFilterChain(delayMs: 140)
    }

    var dialogueProcessingAvailable: Bool { !bitstream && !spatialAudioActive }

    func setAudioProfile(_ profile: String) {
        audioProfile = profile
        softAudioTransition { [weak self] in self?.applyAudioFilterChain() }
        showSyncStatus(profile == "dialogue" ? "Audio: Dialogue Boost" : (profile == "night" ? "Audio: Night Mode" : "Audio: Cinema"))
    }

    private func configureHDMIChannelLayout() {
        if !bitstream, let dev = resolvedAudioDevice, dev.isDigitalVideoAudio, dev.midiChannels >= 6 {
            hdmiChannelLayout.apply(deviceID: dev.deviceID, channels: dev.midiChannels)
        } else {
            hdmiChannelLayout.restore()
        }
    }

    private func applyAudioFilterChain() {
        var sourceChannels = 0
        var sourceCodec = ""
        var sourceLayout = ""
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let prefix = "track-list/\(i)/"
            if surface.read(prefix + "type") == "audio", surface.read(prefix + "selected") == "yes" {
                sourceChannels = Int(surface.read(prefix + "demux-channel-count")) ?? 0
                sourceCodec = surface.read(prefix + "codec").lowercased()
                sourceLayout = surface.read(prefix + "demux-channels")
                break
            }
        }

        func commitAF(_ next: String) {
            guard next != lastAppliedAF else { return }
            lastAppliedAF = next
            surface.send(["set", "af", next])
        }
        if bitstream {
            let alreadyCompressed = ["ac3", "eac3", "dts"].contains(sourceCodec)
            if resolvedAudioDevice?.isClassicARC == true && sourceChannels >= 6 && !alreadyCompressed {
                commitAF("lavcac3enc=yes:640:3")
            } else {
                commitAF("")
            }
            return
        }
        guard !spatialAudioActive else {
            commitAF("")
            return
        }
        var filters = [String]()
        // Enhance the original channels before optional stereo downmixing or virtualization.
        if audioProfile == "dialogue" {
            filters.append(contentsOf: DialogueEnhancement.filters(layout: sourceLayout,
                channels: sourceChannels, strength: dialogueAmount))
        }
        if let dev = resolvedAudioDevice {
            if dev.midiChannels == 1 {
                filters.append("highpass=f=110")
            } else if dev.transport == "Built-In" && !dev.isHeadphones && !dev.isBluetooth {
                filters.append("highpass=f=85:poles=2")
            }
            if dev.isHeadphones && !dev.isBluetooth {
                if let eq = AutoEQStore.profile(forDeviceUID: dev.uid) {
                    filters.append(eq.filterString)
                }
                switch defaults.string(forKey: "headphoneSpatialMode") ?? "off" {
                case "crossfeed":
                    filters.append("crossfeed=strength=0.25:range=0.35")
                case "cinema":
                    if let sofa = CinemaShaderCatalog.effectiveSOFAPath() {
                        let escaped = sofa.replacingOccurrences(of: "'", with: "'\\''")
                        filters.append("sofalizer=sofa='\(escaped)'")
                    } else {
                        filters.append("crossfeed=strength=0.45:range=0.55")
                        if sofaDownloadTask == nil {
                            sofaDownloadTask = Task(priority: .utility) { [weak self] in
                                let path = await CinemaShaderCatalog.ensureBuiltInSOFA()
                                await MainActor.run {
                                    guard let self else { return }
                                    self.sofaDownloadTask = nil
                                    if path != nil, !self.finished {
                                        self.applyAudioFilterChain()
                                    }
                                }
                            }
                        }
                    }
                default:
                    break
                }
            }
            let lfe = defaults.integer(forKey: "lpcmLfeBoost")
            if dev.midiChannels >= 6 && sourceChannels >= 6 && lfe != 0 {
                filters.append("anequalizer=c3 f=80 w=150 g=\(max(-10, min(10, lfe)))")
            }
        }
        if let liveCh = monoRepairChannel {
            filters.append(liveCh == "left" ? "pan=stereo|FL=FL|FR=FL" : "pan=stereo|FL=FR|FR=FR")
        }
        if let geq = GraphicEQStore.filterString(for: eqBands) {
            filters.append(geq)
        }
        if defaults.bool(forKey: "enableLoudnessNorm"), abs(loudnessGain) >= 0.1 {
            filters.append(String(format: "volume=%.2fdB", loudnessGain))
        }
        if audioProfile == "night" {
            filters.append("lowshelf=f=90:g=-3,dynaudnorm=f=250:g=31:r=0.35:m=8:s=15:c=1")
        }
        let bitPerfectDAC = shouldUseExclusiveDAC(device: resolvedAudioDevice, bitstream: bitstream)
        if !bitPerfectDAC && resolvedAudioDevice?.isDigitalVideoAudio != true && volume > 0.5 && volume < 40.0 {
            let t = min(1.0, max(0.0, (40.0 - volume) / 30.0))
            let lowBoost = (4.5 * t * 10.0).rounded() / 10.0
            let highBoost = (2.5 * t * 10.0).rounded() / 10.0
            if lowBoost >= 0.4 {
                filters.append(String(format: "lowshelf=f=85:t=q:w=0.7:g=%.1f,highshelf=f=10000:t=q:w=0.7:g=%.1f", lowBoost, highBoost))
            }
        }
        if volumeBoostAvailable {
            filters.append(contentsOf: PlaybackVolumeBoost.filters(decibels: volumeBoostDB))
        }
        var afParts = [String]()
        if abs(speed - 1.0) >= 0.01 && Self.hasRubberband {
            afParts.append("rubberband=pitch=quality:transients=crisp:detector=compound")
        }
        if !filters.isEmpty {
            afParts.append("lavfi=[" + filters.joined(separator: ",") + "]")
        }
        commitAF(afParts.joined(separator: ","))
    }

    private func startLoudnessAnalysis() {
        guard defaults.bool(forKey: "enableLoudnessNorm"), film.url.isFileURL, !bitstream else { return }
        loudnessTask?.cancel()
        let key = film.key
        let path = primaryMediaPath
        let length = duration
        var index: Int?
        var ch = 2
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let prefix = "track-list/\(i)/"
            if surface.read(prefix + "type") == "audio", surface.read(prefix + "selected") == "yes" {
                index = Int(surface.read(prefix + "ff-index"))
                ch = Int(surface.read(prefix + "demux-channel-count")) ?? 2
                break
            }
        }
        loudnessTask = Task { [weak self] in
            let measured = await LoudnessAnalyzer.shared.measure(mediaPath: path, filmKey: key, audioFFIndex: index, sourceChannels: ch, duration: length)
            guard let self, !Task.isCancelled, !self.finished, let measured else { return }
            self.loudnessGain = LoudnessAnalyzer.gainDB(forIntegratedLUFS: measured)
            self.applyAudioFilterChain()
        }
    }

    func setAudioDelay(_ value: Double) {
        guard value.isFinite else { return }
        let adjusted = isAudioSyncTest ? min(0.5, max(-0.5, value)) : value
        audioDelay = (adjusted * 1000).rounded() / 1000
        if !isAudioSyncTest {
            let devBase = resolvedAudioDevice.map { defaults.double(forKey: "deviceAudioDelay." + $0.uid) } ?? 0
            let movieDelta = ((audioDelay - devBase) * 1000).rounded() / 1000
            if abs(movieDelta) >= 0.005 {
                defaults.set(movieDelta, forKey: "movieAudioOffset." + film.key)
            } else {
                defaults.removeObject(forKey: "movieAudioOffset." + film.key)
            }
            defaults.removeObject(forKey: "audiodelay." + film.key)
        }
        surface.send(["set", "audio-delay", String(format: "%.3f", audioDelay)])
        if spatialAudioActive || spatialStarting { updateSpatialAudioState(forceRestart: true) }
    }

    func adjustAudioDelay(by delta: Double) {
        setAudioDelay(audioDelay + delta)
    }

    func resetAudioDelay() {
        let devBase = resolvedAudioDevice.map { defaults.double(forKey: "deviceAudioDelay." + $0.uid) } ?? 0
        setAudioDelay(devBase)
    }

    /// Saves the current Audio Sync (Lip-Sync) offset as the automatic baseline for the active audio device
    /// (e.g., HDMI soundbar, Epson projector, or Bluetooth headphones) across all future movies.
    func saveAudioDelayForCurrentDevice() {
        guard let dev = resolvedAudioDevice else { return }
        defaults.removeObject(forKey: "movieAudioOffset." + film.key)
        defaults.removeObject(forKey: "audiodelay." + film.key)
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

    var mainWindow: NSWindow? {
        pipController.mainWindow
            ?? surface.window
            ?? NSApp.mainWindow
            ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
    }

    private func resolvedSubtitleFontDesign() -> Font.Design {
        switch defaults.string(forKey: "subFontDesign") ?? "sans" {
        case "serif": return .serif
        case "rounded": return .rounded
        default: return .default
        }
    }

    fileprivate func syncPiPSubtitle() {
        guard inPiP else { return }
        let showText = subsVisible && !currentTrackUsesMpvSubRenderer && captions != "no" && !captions.isEmpty
        let cue = subtitleCueStyle.placed(mode: subPlacementMode, alwaysBottom: defaults.bool(forKey: "subAlwaysBottom"))
        let inPicture = subPlacementMode == "picture"
        pipController.updateSubtitle(
            showText ? subtitleText : "",
            italic: subtitleCueStyle.italic,
            backdrop: subBackdrop,
            fontDesign: resolvedSubtitleFontDesign(),
            baseSize: CGFloat(subtitleFontSize),
            position: cue.pipPosition(percent: inPicture ? subPosPicture : subPosScreen),
            inPicture: inPicture
        )
    }

    var pipTransitioning: Bool { pipController.transitioning }

    func togglePiP() {
        if inPiP || pipTransitioning {
            pipController.exit()
        } else {
            let pictureAspect = surface.videoAspect()
            pipController.enter(
                movieView: surface,
                aspect: pictureAspect > 0.2 ? pictureAspect : videoAspect,
                paused: paused,
                time: time,
                duration: max(1, duration),
                speed: speed,
                timeProvider: { [weak self] in
                    guard let self else { return (0, 60, 1) }
                    return (self.time, max(1, self.duration), self.speed)
                },
                onTogglePlayPause: { [weak self] in self?.togglePlayPause() },
                onSetPaused: { [weak self] p in self?.setPausedState(p) },
                onSeekDelta: { [weak self] delta in self?.nudgeSeek(by: delta) },
                onPause: { [weak self] in self?.setPausedState(true) },
                onStateChange: { [weak self] isActive in
                    guard let self else { return }
                    self.inPiP = isActive
                    let b = defaults.object(forKey: "ambientBrightness") as? Double ?? 0.75
                    let s = defaults.object(forKey: "ambientSpread") as? Double ?? 0.95
                    self.surface.setAmbientEnabled(!self.fillFrame && self.ambientEnabled, brightness: b, spread: s)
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
        surface.setAmbientEnabled(!fillFrame && ambientEnabled, brightness: b, spread: s)
        updateWindowAspectHug()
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
                    setVolume(v)
                    try? await Task.sleep(for: .milliseconds(350))
                }
            }
            setPausedState(true)
            if !bitstream {
                setVolume(originalVolume)
            }
            sleepTimerLabel = ""
            showSyncStatus("Sleep timer paused playback")
        }
    }

    func addBookmark() {
        bookmarks = SceneBookmarkStore.add(time: time, for: film.key)
        showSyncStatus("Bookmarked scene")
    }

    func removeBookmark(_ id: UUID) {
        bookmarks = SceneBookmarkStore.remove(id: id, for: film.key)
    }

    func refreshSDHSubtitleCleaning() {
        let cleanSDH = defaults.bool(forKey: "cleanSDHSubs")
        if rawSubtitleText.isEmpty {
            subtitleText = ""
            subtitleRawAss = ""
            subtitleCueStyle = EmbeddedSubCueStyle()
        } else if cleanSDH {
            subtitleText = SDHSubtitleCleaner.clean(DownloadedSubtitleText.repairPunctuation(rawSubtitleText), isAss: false)
            subtitleRawAss = SDHSubtitleCleaner.clean(DownloadedSubtitleText.repairPunctuation(rawSubtitleAss), isAss: true)
            subtitleCueStyle = subtitleText.isEmpty ? EmbeddedSubCueStyle() : parseCueStyle(from: rawSubtitleAss)
        } else {
            subtitleText = DownloadedSubtitleText.repairPunctuation(rawSubtitleText)
            subtitleRawAss = DownloadedSubtitleText.repairPunctuation(rawSubtitleAss)
            subtitleCueStyle = parseCueStyle(from: rawSubtitleAss)
        }
        syncPiPSubtitle()
    }

    private func loadBluRaySidecarSubtitles() {
        guard let root = film.bdmvRoot else { return }
        let fm = FileManager.default
        let subExts: Set<String> = ["srt", "ass", "ssa", "vtt"]
        let dirs = [root, root.deletingLastPathComponent()]
        var added = Set<String>()
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for u in items where subExts.contains(u.pathExtension.lowercased()) {
                if dir != root {
                    let normRoot = root.lastPathComponent.lowercased()
                    if !u.deletingPathExtension().lastPathComponent.lowercased().contains(normRoot) { continue }
                }
                if added.insert(u.path).inserted {
                    surface.send(["sub-add", u.path, "auto"])
                }
            }
        }
    }

    private func checkIntermissionIfNeeded() {
        guard !intermissionChecked, film.url.isFileURL, duration >= 8400 else { return }
        intermissionChecked = true
        if chapterMarks.contains(where: { $0.title.lowercased().contains("intermission") || $0.title.lowercased().contains("interval") }) {
            return
        }
        let path = primaryMediaPath
        let key = film.key
        let dur = duration
        intermissionTask?.cancel()
        intermissionTask = Task(priority: .background) { [weak self] in
            guard let ts = await IntermissionDetector.shared.detect(mediaPath: path, filmKey: key, duration: dur) else { return }
            await MainActor.run {
                guard let self, !Task.isCancelled, !self.finished else { return }
                guard !self.chapterMarks.contains(where: { abs($0.time - ts) < 60 }) else { return }
                var updated = self.chapterMarks
                updated.append(ChapterMark(id: 9000, title: "Intermission", time: ts))
                updated.sort { $0.time < $1.time }
                self.chapterMarks = updated
                self.chapters = true
            }
        }
    }

    func saveSyncedSubtitles() {
        let src = activeSubtitleSource()
        guard src.path != nil || src.ffIndex != nil else {
            showSyncStatus("No active text subtitle track to save")
            return
        }
        let media = primaryMediaPath
        let delayVal = subDelay
        let speedVal = subSpeed
        let movieURL = film.url
        showSyncStatus("Saving synced subtitles…")
        Task { [weak self] in
            let cues = await SubtitleCueIO.loadCues(mediaPath: media, subPath: src.path, subFFIndex: src.ffIndex)
            guard let self, !self.finished else { return }
            guard !cues.isEmpty else {
                self.showSyncStatus("Could not read subtitle cues")
                return
            }
            let adjusted = cues.compactMap { cue -> SubtitleCueItem? in
                let ns = max(0, cue.start * speedVal + delayVal)
                let ne = max(ns + 0.3, cue.end * speedVal + delayVal)
                return SubtitleCueItem(start: ns, end: ne, text: cue.text)
            }
            let stem = movieURL.deletingPathExtension().lastPathComponent
            let preferredDest = movieURL.isFileURL
                ? movieURL.deletingLastPathComponent().appendingPathComponent("\(stem).synced.srt")
                : FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0].appendingPathComponent("\(stem).synced.srt")
            if (try? SubtitleCueIO.writeSRT(adjusted, to: preferredDest)) != nil {
                self.showSyncStatus("Saved \(preferredDest.lastPathComponent)")
            } else {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "\(stem).synced.srt"
                panel.allowedContentTypes = [UTType(filenameExtension: "srt")].compactMap { $0 }
                if panel.runModal() == .OK, let dest = panel.url {
                    do {
                        try SubtitleCueIO.writeSRT(adjusted, to: dest)
                        self.showSyncStatus("Saved \(dest.lastPathComponent)")
                    } catch {
                        self.showSyncStatus("Could not save synced .srt")
                    }
                }
            }
        }
    }

    func startSharePlay() {
        let displayTitle = match?.title ?? match?.name ?? film.title
        let itemID: String
        if let mid = match?.id {
            if let s = film.season, let e = film.episode {
                itemID = "tmdb:tv:\(mid):s\(s)e\(e)"
            } else {
                itemID = "tmdb:movie:\(mid)"
            }
        } else {
            let slug = displayTitle.lowercased().filter { $0.isLetter || $0.isNumber }
            itemID = "title:\(slug):\(film.year)"
        }
        var subParts = [String]()
        if film.episode != nil { subParts.append(film.label) }
        if !film.year.isEmpty { subParts.append(film.year) }
        sharePlay.start(itemID: itemID, title: displayTitle, subtitle: subParts.joined(separator: " · "))
    }

    var directMovieSample: MovieStreamState? {
        canHostMovieStream && !finished ? movieStreamState : nil
    }

    private var movieStreamState: MovieStreamState {
        MovieStreamState(title: String((match?.title ?? match?.name ?? film.title).prefix(200)),
                         time: max(0, time), paused: paused, speed: speed)
    }

    func startMovieStream(address: String) async {
        guard canHostMovieStream, !finished else { return }
        await movieStreamHost.start(file: film.url, address: address, state: movieStreamState)
    }

    func followMovieStream(_ guest: MovieStreamGuest, initialPosition: Double) {
        movieStreamInitialPosition = initialPosition
        movieStreamGuestTask?.cancel()
        movieStreamGuestTask = Task { [weak self] in
            var hadConnection = true
            var lastSeek = -Double.infinity
            while !Task.isCancelled {
                do {
                    let sample = try await guest.connect()
                    guard let self, !self.finished, !Task.isCancelled else { return }
                    if self.ready {
                        if !hadConnection { self.showSyncStatus("Reconnected to movie share") }
                        let target = min(max(0, self.duration - 0.1), sample.state.position(estimatedLatency: sample.latency))
                        let now = ProcessInfo.processInfo.systemUptime
                        let drift = abs(self.time - target)
                        if self.duration > 0, drift > (sample.state.paused ? 0.35 : 1.5),
                           now - lastSeek > 2 {
                            self.seek(to: target)
                            lastSeek = now
                        }
                        if abs(self.speed - sample.state.speed) > 0.025 { self.setSpeed(sample.state.speed, announce: false) }
                        if self.paused != sample.state.paused { self.setPausedState(sample.state.paused) }
                    }
                    hadConnection = true
                } catch {
                    guard let self, !self.finished, !Task.isCancelled else { return }
                    if hadConnection { self.showSyncStatus("Movie share disconnected · retrying") }
                    if self.ready && !self.paused { self.setPausedState(true) }
                    hadConnection = false
                }
                try? await Task.sleep(for: .milliseconds(hadConnection ? 800 : 2200))
            }
        }
    }

    func startWatchPartyHost() {
        let title = match?.title ?? match?.name ?? film.title
        watchParty.host(title: title) { [weak self] in
            guard let self else { return (0, true, 1.0) }
            return (self.time, self.paused, self.speed)
        }
        if showSpecs { refreshSpecs() }
    }

    func startCouchRemote() {
        couchRemote.stateProvider = { [weak self] in
            guard let self else {
                return CouchRemoteServer.StateSnapshot(title: "Mavlo", time: 0, duration: 0, paused: true, volume: 100, muted: false, speed: 1, subsVisible: false, bitstream: false, skipLabel: "")
            }
            var parts = [String]()
            if self.film.episode != nil {
                parts.append(self.film.label)
            }
            if !self.film.year.isEmpty {
                parts.append(self.film.year)
            }
            return CouchRemoteServer.StateSnapshot(
                title: self.match?.title ?? self.match?.name ?? self.film.title,
                subtitle: parts.joined(separator: " · "),
                time: self.time,
                duration: self.duration,
                paused: self.paused,
                volume: self.volume,
                muted: self.muted,
                speed: self.speed,
                subsVisible: self.subsVisible && self.captions != "no" && !self.captions.isEmpty,
                bitstream: self.bitstream,
                skipLabel: self.activeSegment?.kind.rawValue ?? "",
                audioTrackID: self.audio,
                canListen: self.film.url.isFileURL && self.duration > 1 && CouchRemoteServer.ffmpegExecutable != nil
            )
        }
        couchRemote.audioStreamProvider = { [weak self] in
            guard let self, self.film.url.isFileURL, self.duration > 1 else { return nil }
            let src = self.activeSubtitleSource()
            return CouchRemoteServer.AudioStreamInfo(
                mediaPath: self.primaryMediaPath,
                audioFFIndex: src.audioFFIndex,
                duration: self.duration,
                trackID: self.audio
            )
        }
        couchRemote.onPrivateListeningChanged = { [weak self] active in
            guard let self, !self.finished else { return }
            if active {
                if self.privateListeningPreMute == nil {
                    self.privateListeningPreMute = self.muted
                }
                if !self.muted { self.toggleMute() }
            } else if let wasMuted = self.privateListeningPreMute {
                self.privateListeningPreMute = nil
                if self.muted != wasMuted { self.toggleMute() }
            }
        }
        couchRemote.onCommand = { [weak self] action, value in
            guard let self, !self.finished else { return }
            switch action {
            case "toggle": self.togglePlayPause()
            case "play": if self.paused { self.togglePlayPause() }
            case "pause": if !self.paused { self.togglePlayPause() }
            case "seek": if let v = value.flatMap(Double.init) { self.nudgeSeek(by: v) }
            case "seekTo": if let v = value.flatMap(Double.init) { self.seek(to: v) }
            case "chap": if let v = value.flatMap(Int.init) { self.stepChapter(v) }
            case "vol": if let v = value.flatMap(Double.init) { self.setVolume(v) }
            case "mute": self.toggleMute()
            case "sub": self.toggleSubtitleVisibility()
            case "audio": self.cycleAudioTrack()
            case "skip": self.skipActiveSegment()
            default: break
            }
        }
        couchRemote.start()

        let backdrop = match?.backdrop_path
        let poster = match?.poster_path
        let remoteRef = couchRemote
        Task.detached(priority: .userInitiated) {
            let candidates: [(String, String)] = [
                backdrop.map { ("w1280", $0) },
                poster.map { ("w780", $0) }
            ].compactMap { $0 }
            for (size, rawPath) in candidates where !rawPath.isEmpty {
                let clean = rawPath.hasPrefix("/") ? rawPath : "/" + rawPath
                guard let url = URL(string: "https://image.tmdb.org/t/p/\(size)\(clean)"),
                      let (data, resp) = try? await URLSession.shared.data(from: url),
                      let http = resp as? HTTPURLResponse,
                      http.statusCode == 200, !data.isEmpty else { continue }
                let mime = http.mimeType ?? "image/jpeg"
                await MainActor.run {
                    remoteRef.setArtwork(data: data, contentType: mime)
                }
                return
            }
        }
    }

    func exportClip() {
        guard film.url.isFileURL else {
            showSyncStatus("Clip export requires a local file")
            return
        }
        let startSec: Double
        let endSec: Double
        if let a = loopA, let b = loopB, b > a + 0.5 {
            startSec = a; endSec = b
        } else {
            endSec = max(1.0, time)
            startSec = max(0.0, endSec - 15.0)
        }
        let span = max(0.5, endSec - startSec)
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let safeTitle = (match?.title ?? match?.name ?? film.title)
            .replacingOccurrences(of: "[^A-Za-z0-9 _-]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let srcExt = URL(fileURLWithPath: primaryMediaPath).pathExtension.lowercased()
        let outExt = ["mp4", "m4v", "mov", "mkv"].contains(srcExt) ? srcExt : "mkv"
        let outFile = desktop.appendingPathComponent("\(safeTitle.isEmpty ? "Mavlo" : safeTitle) \(Int(startSec))s-\(Int(endSec))s.\(outExt)")
        let srcPath = primaryMediaPath
        showSyncStatus("Exporting lossless clip…")
        let reportStatus: @MainActor @Sendable (String) -> Void = { [weak self] msg in self?.showSyncStatus(msg) }
        Task.detached(priority: .userInitiated) {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            task.qualityOfService = .userInitiated
            task.arguments = [
                "-nostdin", "-v", "error", "-y",
                "-ss", String(format: "%.2f", startSec), "-t", String(format: "%.2f", span),
                "-i", srcPath, "-map", "0:v:0", "-map", "0:a?", "-map", "0:s?",
                "-c", "copy", "-avoid_negative_ts", "make_zero", outFile.path
            ]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            do { try task.run(); task.waitUntilExit() } catch {
                await reportStatus("Clip export failed")
                return
            }
            await reportStatus(task.terminationStatus == 0 ? "Saved lossless clip to Desktop" : "Clip export failed")
        }
    }

    func toggleDiscMenu() {
        guard hasDiscMenu else { return }
        discMenuActive.toggle()
        surface.send(["discnav", "menu"])
        showSyncStatus(discMenuActive ? "Disc Menu (Arrows + Return)" : "Exited Disc Menu")
    }

    func sendDiscNav(_ action: String) {
        surface.send(["discnav", action])
    }

    /// Exports the active A->B loop (or last 15s) as a shareable H.264 MP4 with burned-in subtitles for iMessage/WhatsApp.
    func exportClipWithSubtitles() {
        guard film.url.isFileURL else {
            showSyncStatus("Subtitled clip export requires a local file")
            return
        }
        let srcSub = activeSubtitleSource()
        let startSec: Double
        let endSec: Double
        if let a = loopA, let b = loopB, b > a + 0.5 {
            startSec = a; endSec = b
        } else {
            endSec = max(1.0, time)
            startSec = max(0.0, endSec - 15.0)
        }
        let span = max(0.5, endSec - startSec)
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let safeTitle = (match?.title ?? match?.name ?? film.title)
            .replacingOccurrences(of: "[^A-Za-z0-9 _-]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let outFile = desktop.appendingPathComponent("\(safeTitle.isEmpty ? "Mavlo" : safeTitle) \(Int(startSec))s-\(Int(endSec))s Sub.mp4")
        let srcPath = primaryMediaPath
        let hdrFlag = isHDR
        let insets = cropInsets
        let delayVal = subDelay
        let speedVal = subSpeed
        showSyncStatus("Exporting shareable subtitled clip…")
        let reportStatus: @MainActor @Sendable (String) -> Void = { [weak self] msg in self?.showSyncStatus(msg) }

        Task.detached(priority: .userInitiated) {
            let cues = await SubtitleCueIO.loadCues(mediaPath: srcPath, subPath: srcSub.path, subFFIndex: srcSub.ffIndex)
            let clippedCues = cues.compactMap { c -> SubtitleCueItem? in
                let cs = c.start * speedVal + delayVal
                let ce = c.end * speedVal + delayVal
                guard ce > startSec && cs < endSec else { return nil }
                return SubtitleCueItem(start: max(0, cs - startSec), end: min(span, ce - startSec), text: c.text)
            }
            let tempSRT = FileManager.default.temporaryDirectory.appendingPathComponent("mavlo-clip-\(UUID().uuidString).srt")
            defer { try? FileManager.default.removeItem(at: tempSRT) }
            var vf = insets.ffmpegFilters
            if hdrFlag {
                vf.append("zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p")
            }
            if !clippedCues.isEmpty, (try? SubtitleCueIO.writeSRT(clippedCues, to: tempSRT)) != nil {
                let esc = tempSRT.path
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: ":", with: "\\:")
                    .replacingOccurrences(of: "'", with: "\\'")
                vf.append("subtitles='\(esc)':force_style='FontName=Helvetica Neue,FontSize=20,Outline=1.5,Shadow=1'")
            }

            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            task.qualityOfService = .userInitiated
            var args = [
                "-nostdin", "-v", "error", "-y",
                "-ss", String(format: "%.2f", startSec), "-t", String(format: "%.2f", span),
                "-i", srcPath, "-map", "0:v:0", "-map", "0:a:0?"
            ]
            if !vf.isEmpty { args.append(contentsOf: ["-vf", vf.joined(separator: ",")]) }
            args.append(contentsOf: [
                "-c:v", "h264_videotoolbox", "-b:v", "12M", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-b:a", "256k", "-ac", "2", "-movflags", "+faststart",
                outFile.path
            ])
            task.arguments = args
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            do { try task.run(); task.waitUntilExit() } catch {
                await reportStatus("Subtitled clip export failed")
                return
            }
            await reportStatus(task.terminationStatus == 0 ? "Saved subtitled MP4 clip to Desktop" : "Subtitled clip export failed")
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

        // On HDR10/Dolby Vision local files, tone-map cleanly to accurate sRGB/BT.709 so shared PNGs never look dark/washed out.
        if isHDR && film.url.isFileURL {
            let srcPath = primaryMediaPath
            let at = max(0, time)
            let insets = cropInsets
            showSyncStatus("Saving tone-mapped HDR screenshot…")
            let reportStatus: @MainActor @Sendable (String) -> Void = { [weak self] msg in self?.showSyncStatus(msg) }
            let fallback: @MainActor @Sendable () -> Void = { [weak self] in
                self?.surface.send(["screenshot-to-file", file.path, "video"])
                self?.showSyncStatus("Screenshot saved to Desktop")
            }
            Task.detached(priority: .userInitiated) {
                var vf = insets.ffmpegFilters
                vf.append("zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=rgb24")
                let task = Process()
                task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
                task.qualityOfService = .userInitiated
                task.arguments = [
                    "-nostdin", "-v", "error", "-y", "-an", "-sn", "-dn",
                    "-ss", String(format: "%.3f", at), "-i", srcPath,
                    "-frames:v", "1", "-vf", vf.joined(separator: ","), file.path
                ]
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                let ok: Bool = {
                    do { try task.run(); task.waitUntilExit(); return task.terminationStatus == 0 }
                    catch { return false }
                }()
                if ok {
                    await reportStatus("Tone-mapped screenshot saved to Desktop")
                } else {
                    await fallback()
                }
            }
            return
        }

        surface.send(["screenshot-to-file", file.path, "video"])
        showSyncStatus("Screenshot saved to Desktop")
    }

    func skipActiveSegment() {
        guard let seg = activeSegment else { return }
        dismissedSegments.insert(seg.id)
        seek(to: seg.end)
    }

    func playNextEpisode(_ next: Film) {
        guard next.id == nextEpisode?.id else { return }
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
        let insets = cropInsets
        showSyncStatus("Scanning on-screen text…")
        let reportStatus: @MainActor @Sendable (String) -> Void = { [weak self] msg in
            self?.showSyncStatus(msg)
        }
        Task.detached(priority: .userInitiated) {
            var vf = insets.ffmpegFilters
            vf.append("scale=1280:-2:flags=bilinear")
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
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
                await reportStatus("Could not read frame")
                return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0,
                  let nsImg = NSImage(data: data),
                  let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                await reportStatus("Could not decode frame for OCR")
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
                        reportStatus("No text detected on screen")
                    } else {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(joined, forType: .string)
                        let preview = lines.first.map { String($0.prefix(38)) } ?? "Text"
                        reportStatus("Copied: \"\(preview)\"")
                    }
                }
            } catch {
                await reportStatus("Text recognition failed")
            }
        }
    }

    func loadExternalSubtitle(_ url: URL, notify: Bool = true) {
        autoSubTask?.cancel()
        externalSubtitleTask?.cancel()
        let tag = SubtitleTrackMetadata.languageFromFilename(url.path) ?? "und"
        let qualifiedName = ServerCatalogueTitle.hash(url.path) + "." + tag + "." + url.pathExtension
        let destination = cache.appendingPathComponent("repaired-subtitle-" + qualifiedName)
        externalSubtitleTask = Task { [weak self] in
            let file = await Task.detached(priority: .utility) {
                DownloadedSubtitleText.preparedFile(url, destination: destination)
            }.value
            guard let self, !finished, !Task.isCancelled else { return }
            subsVisible = true
            let lang = SubtitleTrackMetadata.languageFromFilename(url.path) ?? ""
            let title = SubtitleTrackMetadata.languageName(lang) ?? url.deletingPathExtension().lastPathComponent
            surface.send(["sub-add", file.path, "select", title, lang])
            syncedTrack = nil
            subDelay = 0
            surface.send(["set", "sub-delay", "0"])
            if notify { showSyncStatus("Loaded " + url.lastPathComponent) }
        }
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
        autoSubTask?.cancel()
        externalSubtitleTask?.cancel()
        let key = film.key
        showSyncStatus("Downloading \(sub.displayLang) subtitles…")
        Task(priority: .userInitiated) { [weak self] in
            guard let file = await OnlineSubtitleClient.download(sub, filmKey: key) else {
                self?.showSyncStatus("Subtitle download failed")
                return
            }
            guard let self, !finished else { return }
            subsVisible = true
            let title = sub.isForced ? "\(sub.displayLang) Forced" : sub.displayLang
            surface.send(["sub-add", file.path, "select", title, sub.lang])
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
        let wantsForced = wantsForcedOnlySubtitles
        let subTracks = tracks.filter { $0.kind == "sub" }
        let hasMatchingLocal = subTracks.contains { track in
            guard track.isForced == wantsForced else { return false }
            return SubtitleTrackMetadata.matches(track.lang, preferences: prefs)
        }
        guard !hasMatchingLocal else { return }

        let matchID = match?.id
        let isMovie = film.episode == nil
        let season = film.season
        let episode = film.episode
        let key = film.key
        let knownDuration = duration > 0 ? duration : (Double(surface.read("duration")) ?? 0)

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
            guard let results = await OnlineSubtitleClient.searchAvailable(imdbID: imdbID, season: season, episode: episode, preferredLangs: prefs),
                  !Task.isCancelled, !finished else { return }
            let langMatches = results.filter { SubtitleTrackMetadata.matches($0.lang, preferences: prefs) }
            let liveDur = self.duration > 0 ? self.duration : knownDuration
            if langMatches.isEmpty {
                if #available(macOS 26.0, *),
                   !prefs.isEmpty,
                   !wantsForced,
                   defaults.object(forKey: "autoTranslateMissingSubs") as? Bool ?? true,
                   defaults.string(forKey: "sub." + key) == nil,
                   showMemoryKey.flatMap({ defaults.string(forKey: "showSubLang." + $0) }) == nil {
                    await autoTranslateMissingSubtitle(prefs: prefs, alternatives: results, mediaDuration: liveDur, isMovie: isMovie)
                }
                return
            }
            guard let picked = await OnlineSubtitleClient.downloadMatching(
                      langMatches,
                      filmKey: key,
                      forcedOnly: wantsForced,
                      mediaDuration: liveDur,
                      isMovie: isMovie
                  ),
                  !Task.isCancelled, !finished else { return }
            subsVisible = true
            let title = wantsForced ? "\(picked.sub.displayLang) Forced" : picked.sub.displayLang
            automaticSubtitlePath = picked.url.path
            surface.send(["sub-add", picked.url.path, "select", title, picked.sub.lang])
            syncedTrack = nil
            subDelay = 0
            surface.send(["set", "sub-delay", "0"])

        }
    }

    @available(macOS 26.0, *)
    private func autoTranslateMissingSubtitle(prefs: [String], alternatives: [OnlineSubtitle], mediaDuration: Double, isMovie: Bool) async {
        guard !Task.isCancelled, !finished, !aiTranslatingSubs, !aiGeneratingSubs else { return }
        guard let targetCode = prefs.first(where: { $0.count == 2 }) ?? prefs.first else { return }
        let target = Locale.Language(identifier: targetCode)
        let availability = LanguageAvailability()
        let path = primaryMediaPath
        let key = film.key
        let selectedSid = captions
        var candidates: [(language: String, sourcePath: String?, ffIndex: Int?)] = []
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let prefix = "track-list/\(i)/"
            guard surface.read(prefix + "type") == "sub",
                  let track = tracks.first(where: { $0.kind == "sub" && $0.id == surface.read(prefix + "id") }),
                  !track.isImage, !track.isForced,
                  let language = SubtitleTrackMetadata.languageTag(track.lang),
                  !SubtitleTrackMetadata.matches(language, preferences: prefs) else { continue }
            let external = surface.read(prefix + "external-filename")
            let candidate = (language, external.isEmpty ? nil : external, external.isEmpty ? Int(surface.read(prefix + "ff-index")) : nil)
            if track.id == selectedSid { candidates.insert(candidate, at: 0) }
            else { candidates.append(candidate) }
        }

        aiTranslatingSubs = true
        defer { aiTranslatingSubs = false }
        func translate(language: String, sourcePath: String?, ffIndex: Int?) async -> Bool {
            guard !Task.isCancelled, !finished else { return false }
            let source = Locale.Language(identifier: language)
            guard await availability.status(from: source, to: target) == .installed,
                  !Task.isCancelled, !finished else { return false }
            let identity = sourcePath ?? "\(path)#\(ffIndex ?? -1)"
            let stamp = (try? FileManager.default.attributesOfItem(atPath: sourcePath ?? path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let hash = ServerCatalogueTitle.hash("\(identity):\(stamp):\(language)")
            let dest = cache.appendingPathComponent("auto-trans-\(key)-\(hash).\(targetCode).srt")
            if !FileManager.default.fileExists(atPath: dest.path) {
                let cues = await SubtitleCueIO.loadCues(mediaPath: path, subPath: sourcePath, subFFIndex: ffIndex)
                guard !cues.isEmpty, !Task.isCancelled, !finished else { return false }
                let session = TranslationSession(installedSource: source, target: target)
                var translated: [SubtitleCueItem] = []
                translated.reserveCapacity(cues.count)
                do {
                    for start in stride(from: 0, to: cues.count, by: 48) {
                        guard !Task.isCancelled, !finished else { return false }
                        let batch = cues[start..<min(start + 48, cues.count)]
                        let requests = batch.enumerated().map { offset, cue in
                            TranslationSession.Request(sourceText: cue.text, clientIdentifier: String(offset))
                        }
                        let responses = try await session.translations(from: requests)
                        for (offset, cue) in batch.enumerated() {
                            guard let response = responses.first(where: { $0.clientIdentifier == String(offset) }),
                                  !response.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                            translated.append(SubtitleCueItem(start: cue.start, end: cue.end, text: response.targetText))
                        }
                    }
                    guard !Task.isCancelled, !finished else { return false }
                    try SubtitleCueIO.writeSRT(translated, to: dest)
                } catch { return false }
            }
            guard !Task.isCancelled, !finished,
                  !tracks.contains(where: { $0.kind == "sub" && !$0.isForced && SubtitleTrackMetadata.matches($0.lang, preferences: prefs) }) else { return false }
            let title = (SubtitleTrackMetadata.languageName(targetCode) ?? targetCode) + " (Translated)"
            subsVisible = true
            surface.send(["sub-add", dest.path, "select", title, targetCode])
            syncedTrack = nil
            subDelay = 0
            surface.send(["set", "sub-delay", "0"])
            return true
        }
        for candidate in candidates {
            if await translate(language: candidate.language, sourcePath: candidate.sourcePath, ffIndex: candidate.ffIndex) { return }
            if Task.isCancelled || finished { return }
        }

        // Prefer existing local text tracks. Only download a different language if its
        // translation model is already installed and no local source could be translated.
        var compatible: [OnlineSubtitle] = []
        var checked: [String: Bool] = [:]
        for sub in alternatives where !sub.isForced {
            guard !Task.isCancelled, !finished else { return }
            guard let language = SubtitleTrackMetadata.languageTag(sub.lang) else { continue }
            if checked[language] == nil {
                checked[language] = await availability.status(from: Locale.Language(identifier: language), to: target) == .installed
            }
            if checked[language] == true { compatible.append(sub) }
        }
        guard !compatible.isEmpty, !Task.isCancelled, !finished,
              let picked = await OnlineSubtitleClient.downloadMatching(compatible, filmKey: key, forcedOnly: false, mediaDuration: mediaDuration, isMovie: isMovie),
              !Task.isCancelled, !finished else { return }
        _ = await translate(language: picked.sub.lang, sourcePath: picked.url.path, ffIndex: nil)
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
        writeLiveStatusSnapshot()
    }

    private var castDiagnosticsRoute: String? {
        if inAirPlayVideo { return airPlayModeLabel.isEmpty ? "AirPlay 2 Video" : airPlayModeLabel }
        if inChromecast { return "Chromecast · \(chromecastDeviceName)" }
        if inDLNA { return "DLNA · \(dlnaDeviceName)" }
        return nil
    }

    private func writeLiveStatusSnapshot() {
        guard started, !finished else { return }
        let winScreen = mainWindow?.screen ?? NSScreen.main
        let out = DisplaySync.resolveOutput(for: winScreen)
        let rawDropped = Int(surface.read("frame-drop-count")) ?? 0
        let engineName: String = {
            if gpuNextActive { return "libmpv-gpu-next" }
            if nativeAppleHDRActive { return nativeHDR.activeLabel.isEmpty ? "Apple VideoToolbox HDR" : nativeHDR.activeLabel }
            if activePQEDR { return "libmpv-Metal-PQ-EDR" }
            if activeHLGEDR { return "libmpv-Metal-HLG-EDR" }
            return isHDR ? "libmpv-Metal-HDR-to-SDR" : "libmpv-Metal-SDR"
        }()
        let dev = resolvedAudioDevice
        var spatialClockOffsetMs = 0
        if spatialAudioActive || spatialCandidate != nil, let audioTime = spatialAudio.currentAudioTime() {
            let difference = audioTime - time + audioDelay
            if abs(difference) < 60 { spatialClockOffsetMs = Int((difference * 1000).rounded()) }
        }
        let payload: [String: Any] = [
            "updatedAt": Date().timeIntervalSince1970,
            "title": match?.title ?? match?.name ?? film.title,
            "mediaPath": film.isRemote ? "Remote media" : primaryMediaPath,
            "serverDelivery": serverDeliveryLabel ?? "",
            "time": time,
            "duration": duration,
            "paused": paused,
            "display": [
                "name": out.displayName,
                "class": out.displayClass.rawValue,
                "cinemaPreset": CinemaDisplayIdentity.preset(for: out.displayID)?.mode.title ?? "",
                "isExternal": out.isExternal,
                "isMirrored": out.isMirroredToExternal,
                "width": out.pixelWidth,
                "height": out.pixelHeight,
                "refreshRate": out.refreshRate,
                "supportsP3": out.supportsP3,
                "edrHeadroom": out.edrHeadroom,
                "potentialEDR": out.potentialEDRHeadroom
            ],
            "video": [
                "engine": engineName,
                "codec": surface.read("video-codec-name"),
                "width": Int(surface.read("video-params/w")) ?? 0,
                "height": Int(surface.read("video-params/h")) ?? 0,
                "fps": Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0,
                "pixelFormat": surface.read("video-params/pixelformat"),
                "hwPixelFormat": surface.read("video-params/hw-pixelformat"),
                "hwdecCurrent": surface.read("hwdec-current"),
                "colorMatrix": surface.read("video-params/colormatrix"),
                "colorGamma": surface.read("video-params/gamma"),
                "colorPrimaries": surface.read("video-params/primaries"),
                "isHDR": isHDR,
                "activePQEDR": activePQEDR,
                "activeHLGEDR": activeHLGEDR,
                "dvProfile": dynamicHDRProfile?.dvProfile ?? 0,
                "hasDVRPU": dynamicHDRProfile?.hasDV_RPU ?? false,
                "hasHDR10Plus": dynamicHDRProfile?.hasHDR10Plus ?? false,
                "targetPrim": surface.read("target-prim"),
                "targetTRC": surface.read("target-trc"),
                "targetPeak": surface.read("target-peak"),
                "targetContrast": surface.read("target-contrast"),
                "toneMapping": surface.read("tone-mapping"),
                "iccAuto": surface.read("icc-profile-auto"),
                "shaders": lastShaderPaths.map { URL(fileURLWithPath: $0).lastPathComponent },
                "droppedFrames": max(0, rawDropped - droppedFramesBaseline)
            ],
            "audio": [
                "selectedTrack": tracks.first { $0.kind == "audio" && $0.id == audio }?.title ?? "",
                "sourceCodec": surface.read("current-tracks/audio/codec"),
                "sourceChannels": Int(surface.read("current-tracks/audio/demux-channel-count")) ?? 0,
                "deviceName": dev?.name ?? "",
                "deviceUID": dev?.uid ?? "",
                "transport": dev?.transport ?? "",
                "isAirPods": dev?.isAirPods ?? false,
                "midiChannels": dev?.midiChannels ?? 0,
                "midiSampleRate": dev?.midiSampleRate ?? 0,
                "supportsBitstream": dev?.supportsBitstream ?? false,
                "supportsTrueHDAtmos": dev?.supportsTrueHDAtmos ?? false,
                "supportsEAC3Atmos": dev?.supportsEAC3Atmos ?? false,
                "bitstreamActive": bitstream,
                "mpvAudioDevice": surface.read("audio-device"),
                "mpvOutFormat": surface.read("audio-out-params/format"),
                "mpvOutChannels": Int(surface.read("audio-out-params/channel-count")) ?? 0,
                "mpvOutSampleRate": Int(surface.read("audio-out-params/samplerate")) ?? 0,
                "mpvAF": surface.read("af"),
                "mpvMuted": surface.read("mute") == "yes",
                "spatialAudioMode": spatialAudioMode.rawValue,
                "spatialClockOffsetMs": spatialClockOffsetMs,
                "dacStatus": dacStatus
            ],
            "pip": [
                "active": inPiP,
                "renderWidth": Int(pipController.lastRenderSize.width),
                "renderHeight": Int(pipController.lastRenderSize.height),
                "source": pipController.debugWindowSource
            ]
        ]
        if showSpecs {
            let updated: PlaybackDiagnostics?
            if let castDiagnosticsRoute {
                updated = PlaybackDiagnostics(castRoute: castDiagnosticsRoute)
            } else if let display = payload["display"] as? [String: Any],
                      let video = payload["video"] as? [String: Any],
                      let audio = payload["audio"] as? [String: Any] {
                updated = PlaybackDiagnostics(display: display, video: video, audio: audio, serverDelivery: serverDeliveryLabel)
            } else {
                updated = nil
            }
            if playbackDiagnostics != updated { playbackDiagnostics = updated }
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: cache.appendingPathComponent("live_status.json"), options: .atomic)
        }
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
        mpvSupportsSubHDRPeak = !surface.read("option-info/sub-hdr-peak/name").isEmpty
        if isDSDSource && mpvSupportsDoP && shouldUseExclusiveDAC(device: resolvedAudioDevice, bitstream: bitstream) {
            surface.send(["set", "audio-spdif", "dsd"])
        }
    }

    /// Instantly routes 10-bit H.264 (Hi10P anime, unsupported by VideoToolbox) to multi-threaded CPU decode
    /// without waiting for the 4-second black-screen watchdog, while preserving zero-copy VideoToolbox for HEVC/H264/AV1.
    private func checkHardwareDecodeFastPath() {
        guard !hi10pFallbackApplied else { return }
        let codec = surface.read("video-codec-name").lowercased()
        let fmt = (surface.read("video-params/pixelformat") + " " + surface.read("video-params/hw-pixelformat")).lowercased()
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

        let preset = CinemaDisplayIdentity.preset(for: output.displayID)
        let settings = preset ?? CinemaPreset.global(from: defaults)
        let wideGamut = output.supportsP3 && !settings.mode.forcesSDR
        let canEDR = hdrActive && settings.allowsEDR(potential: output.potentialEDRHeadroom, current: output.edrHeadroom)
        let effectiveHeadroom = canEDR ? max(output.edrHeadroom, min(output.potentialEDRHeadroom, 2.0)) : 1.0
        let useHLGEDR = canEDR && isHLGStream
        let usePQEDR = canEDR && !isHLGStream

        let minLuma = Double(surface.read("video-params/min-luma")) ?? 0.005
        let sigPeak = Double(surface.read("video-params/sig-peak")) ?? 0
        let rawMaxLuma = Double(surface.read("video-params/max-luma")) ?? (sigPeak > 1 ? sigPeak * 203.0 : 1000.0)
        let maxLuma = max(100.0, min(10000.0, rawMaxLuma))

        let sdrTone = resolvedSDRTargetPeak(for: output)
        let targetPrim = (usePQEDR || useHLGEDR) ? "bt.2020" : (wideGamut ? "display-p3" : "bt.709")
        let targetTRC = useHLGEDR ? "hlg" : (usePQEDR ? "pq" : "srgb")
        let targetPeakStr: String = {
            if usePQEDR { return "10000" }     // Pass-through PQ 1:1 to macOS CAEDRMetadata System Tone Mapper (zero double tone-mapping)
            if useHLGEDR { return "1000" }     // Pass-through HLG 1:1 to macOS HLG OOTF
            if hdrActive { return String(sdrTone.peak) } // HDR -> SDR tone-mapping (e.g. Epson 710Ui projector)
            return "auto"                      // Reference SDR 203-nit white (never 400!)
        }()
        let toneMapMode = (usePQEDR || useHLGEDR) ? "clip" : activeToneMapper
        let contrastVal = targetContrastValue(for: output, isHDR: hdrActive && !canEDR)
        let maxBoostVal = (hdrActive && !canEDR) ? sdrTone.maxBoost : "1.0"
        let computePeakVal = (hdrActive && !canEDR && !gpuNextActive) ? "yes" : "no"
        let colorSig = "\(canEDR)|\(usePQEDR)|\(useHLGEDR)|\(targetPrim)|\(targetTRC)|\(targetPeakStr)|\(toneMapMode)|\(contrastVal)|\(maxBoostVal)|\(computePeakVal)|\(wideGamut)"

        if forceMasteringUpdate || hdrActive != isHDR || usePQEDR != activePQEDR || useHLGEDR != activeHLGEDR || colorSig != lastAppliedColorSignature {
            isHDR = hdrActive
            activePQEDR = usePQEDR
            activeHLGEDR = useHLGEDR
            activeEDRMultiplier = effectiveHeadroom
            surface.configureHDR(
                withEDR: canEDR,
                pq: usePQEDR,
                wideGamut: wideGamut,
                displayInfo: dynamicHDRProfile?.displayInfo,
                contentInfo: dynamicHDRProfile?.contentInfo,
                minLuma: dynamicHDRProfile?.minLuma ?? minLuma,
                maxLuma: dynamicHDRProfile?.maxLuma ?? maxLuma,
                isHLG: useHLGEDR
            )

            if colorSig != lastAppliedColorSignature {
                lastAppliedColorSignature = colorSig
                surface.send(["set", "icc-profile-auto", "no"])
                surface.send(["set", "video-output-levels", "full"])
                surface.send(["set", "target-prim", targetPrim])
                surface.send(["set", "target-trc", targetTRC])
                surface.send(["set", "target-contrast", contrastVal])
                surface.send(["set", "target-peak", targetPeakStr])
                surface.send(["set", "tone-mapping", toneMapMode])
                surface.send(["set", "tone-mapping-max-boost", maxBoostVal])
                surface.send(["set", "hdr-compute-peak", computePeakVal])
                surface.send(["set", "blend-subtitles", hdrActive ? "video" : "no"])
                if mpvSupportsSubHDRPeak {
                    surface.send(["set", "sub-hdr-peak", (usePQEDR || useHLGEDR) ? "203" : "auto"])
                }
                surface.send(["set", "sub-color", usePQEDR ? "#FFB8B8B8" : (useHLGEDR ? "#FFC8C8C8" : (hdrActive ? "#FFDCDCDC" : "#FFF5F5F5"))])
            }

            if dynamicHDRTimeline.isEmpty {
                if usePQEDR || useHLGEDR {
                    let fall = dynamicHDRProfile?.maxFALL ?? 100.0
                    hdrSubtitleDimScale = fall < 60.0 ? 0.86 : 0.91
                } else {
                    hdrSubtitleDimScale = hdrActive ? 0.94 : 1.0
                }
            }

            let toeLift: Double = {
                guard !usePQEDR && !useHLGEDR, hdrActive,
                      (settings.usesProjectorToneMapping(detectedProjector: output.displayClass == .projector) || output.displayClass == .sdrExternal) else { return 0.0 }
                let roomMode = effectiveRoomBrightness(for: output)
                if roomMode == "bright" { return settings.usesProjectorToneMapping(detectedProjector: output.displayClass == .projector) ? 0.028 : 0.022 }
                return 0.0
            }()
            surface.setShadowToeLift(toeLift)
            if showSpecs { refreshSpecs() }
        }
        if libplaceboVersion.isEmpty {
            let lp = surface.read("libplacebo-version")
            if !lp.isEmpty { libplaceboVersion = lp }
        }
        // Only use the manual IPTPQc2 fallback shader on non-libplacebo builds; libplacebo decodes DV natively.
        let needsLegacyDV5Shader = libplaceboVersion.isEmpty && matrix == "dolbyvision" && (dynamicHDRProfile?.dvProfile == 5)
        if needsLegacyDV5Shader && !dv5ShaderActive {
            if Self.dvProfile5ShaderPath() != nil {
                dv5ShaderActive = true
                dvProfile5Corrected = true
                surface.setAmbientReady(false)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(240))
                    guard let self, !self.finished, self.ready else { return }
                    self.surface.setAmbientReady(true)
                }
                if showSpecs { refreshSpecs() }
            }
        }
        applyVideoShaderChain()
        updateNativeAppleHDREngine()
    }

    private func applyVideoShaderChain() {
        let output = DisplaySync.resolveOutput(for: surface.window?.screen ?? NSApp.mainWindow?.screen)
        let width = Int32(surface.read("video-params/w")) ?? 0
        let height = Int32(surface.read("video-params/h")) ?? 0
        let vMbps = (Double(surface.read("video-bitrate")) ?? 0) / 1_000_000.0
        let cleanEnoughForUpscale: Bool = {
            if vMbps <= 0.1 { return true }
            if width > 0 && width <= 1280 { return vMbps >= 2.2 }
            if width > 0 && width <= 1920 { return vMbps >= 3.5 }
            return true
        }()
        let wantUpscale = !lowBatteryCinemaMode && cinemaSettings.upscale && cleanEnoughForUpscale
        var paths = [String]()
        if !gpuNextActive, dv5ShaderActive, let shader = Self.dvProfile5ShaderPath() {
            paths.append(shader)
        }
        if !lowBatteryCinemaMode {
            // Skip CfL chroma regression on DV Profile 5 (IPTPQc2 Ct/Cp channels are not standard YCbCr).
            if !isMonochromeFilm && !dv5ShaderActive, let shader = CinemaShaderCatalog.cflChromaShaderPath() { paths.append(shader) }
            if let shader = CinemaShaderCatalog.ssimDownscalerShaderPath() { paths.append(shader) }
            if wantUpscale, let shader = CinemaShaderCatalog.cinemaUpscalerShaderPath() { paths.append(shader) }
        }

        if paths != lastShaderPaths {
            // Single atomic assignment guarantees libmpv never renders a gap frame without the DV5 shader (no purple flash).
            surface.send(["set", "glsl-shaders", paths.joined(separator: ":")])
            lastShaderPaths = paths
        }

        let lut = CinemaShaderCatalog.lutPath(for: output.displayID)
        if lut != activeLUTPath {
            activeLUTPath = lut
            surface.send(["set", "lut", lut ?? ""])
        }

        let upscale = wantUpscale && width > 0 && height > 0 && Int(width) < output.pixelWidth
        if upscale != metalFXActive {
            metalFXActive = upscale
            surface.setMetalFX(enabled: upscale, sourceWidth: width, sourceHeight: height)
        }

        if lowBatteryCinemaMode {
            activeShaderSummary = "Battery Saver"
        } else if upscale {
            activeShaderSummary = "MetalFX + CfL"
        } else if width > 0 && Int(width) > output.pixelWidth {
            activeShaderSummary = "SSim + CfL"
        } else {
            activeShaderSummary = "CfL 4:4:4"
        }
    }

    /// Engages Apple's native VideoToolbox Dolby Vision / HDR10+ pipeline off the main thread
    /// so starting playback never hitches the UI.
    private func updateNativeAppleHDREngine() {
        let profile = dynamicHDRProfile
        let dynamic = profile?.hasHDR10Plus == true || profile?.hasDV_RPU == true
        let hasPictureOverride = videoRotation != 0 || aspectOverride != "auto" || activeLUTPath != nil
            || abs(picBrightness) >= 0.5 || abs(picContrast) >= 0.5 || abs(picSaturation) >= 0.5 || abs(picGamma) >= 0.5
        let isDVP7 = (profile?.badgeLabel?.contains("P7") ?? false)
        let extLower = film.url.pathExtension.lowercased()
        let isDirectMP4 = ["mp4", "m4v", "mov"].contains(extLower)
        // Direct MP4/M4V/MOV uses zero-overhead AVAssetReader; MKV DV/HDR10+ uses libmpv + libplacebo PQ EDR
        // directly on CAMetalLayer to avoid FFmpeg fragmented-pipe stutter on mid-movie display switches.
        let shouldUse = cinemaSettings.nativeHDR
            && dynamic
            && isDirectMP4
            && !isDVP7
            && !gpuNextActive
            && !hasPictureOverride
            && (activePQEDR || activeHLGEDR)
            && film.url.isFileURL
            && !film.isBluRayDisc
            && !inPiP
            && !inAirPlayVideo
            && !inChromecast
            && !inDLNA
            && abs(speed - 1.0) < 0.01
            && !nativeHDRFailed
            && !currentTrackUsesMpvSubRenderer

        if !shouldUse {
            nativeHDRToken &+= 1
            nativeHDRTask?.cancel()
            nativeHDRTask = nil
            if nativeAppleHDRActive {
                nativeAppleHDRActive = false
                let engine = nativeHDR
                Task.detached(priority: .utility) { engine.stop() }
                if showSpecs { refreshSpecs() }
            }
            return
        }

        guard !nativeAppleHDRActive, nativeHDRTask == nil, started, !finished else { return }
        nativeHDRToken &+= 1
        let token = nativeHDRToken
        let engine = nativeHDR
        let path = primaryMediaPath
        let isDV = profile?.hasDV_RPU == true
        let dvProf = profile?.dvProfile
        let dispInfo = profile?.displayInfo
        let contInfo = profile?.contentInfo
        let startSec = time
        let startPaused = paused
        let fill = fillFrame

        nativeHDRTask = Task.detached(priority: .userInitiated) { [weak self] in
            let ok = engine.start(
                mediaPath: path,
                isDolbyVision: isDV,
                dvProfile: dvProf,
                displayInfo: dispInfo,
                contentInfo: contInfo,
                startSeconds: startSec,
                paused: startPaused
            ) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.nativeHDRFailed = true
                    self.nativeAppleHDRActive = false
                    Task.detached(priority: .utility) { engine.stop() }
                    if self.showSpecs { self.refreshSpecs() }
                }
            }
            await MainActor.run {
                guard let self else {
                    if ok { engine.stop() }
                    return
                }
                self.nativeHDRTask = nil
                guard !Task.isCancelled, !self.finished, self.nativeHDRToken == token else {
                    if ok { Task.detached(priority: .utility) { engine.stop() } }
                    return
                }
                if ok {
                    self.nativeAppleHDRActive = true
                    engine.setFillFrame(fill)
                    engine.syncToMasterClock(self.time, paused: self.paused)
                } else {
                    self.nativeHDRFailed = true
                }
                if self.showSpecs { self.refreshSpecs() }
            }
        }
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
                reason: "Mavlo cinema playback"
            )
        } else if !active, let token = sleepActivity {
            ProcessInfo.processInfo.endActivity(token)
            sleepActivity = nil
        }
    }

    func updateWindowAspectHug() {
        guard let win = mainWindow else { return }
        let fullScreen = win.styleMask.contains(.fullScreen)
        if started && !finished && !fullScreen && !inPiP && !ambientEnabled && !fillFrame && videoAspect > 0.4 {
            let content = win.contentLayoutRect.size
            let sourceAspect = surface.videoCanvasAspect()
            let ar = CGFloat(sourceAspect > 0.2 ? sourceAspect : videoAspect)
            if content.width > 100 && content.height > 100 {
                let currentAR = content.width / content.height
                if abs(currentAR - ar) > 0.04 {
                    let targetArea = content.width * content.height
                    let vis = (win.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
                    var newW = sqrt(targetArea * ar)
                    var newH = newW / ar
                    let maxW = vis.width * 0.96
                    let maxH = vis.height * 0.94
                    if newW > maxW { newW = maxW; newH = newW / ar }
                    if newH > maxH { newH = maxH; newW = newH * ar }
                    let newFrame = win.frameRect(forContentRect: NSRect(x: 0, y: 0, width: max(800, round(newW)), height: max(420, round(newH))))
                    let centeredOrigin = NSPoint(
                        x: min(vis.maxX - newFrame.width, max(vis.minX, win.frame.midX - newFrame.width / 2)),
                        y: min(vis.maxY - newFrame.height, max(vis.minY, win.frame.midY - newFrame.height / 2))
                    )
                    win.setFrame(NSRect(origin: centeredOrigin, size: newFrame.size), display: true, animate: true)
                }
            }
            win.contentAspectRatio = NSSize(width: ar * 1000.0, height: 1000.0)
        } else {
            win.resizeIncrements = NSSize(width: 1, height: 1)
        }
    }

    func updateAmbient(brightness: Double, spread: Double) {
        surface.setAmbientEnabled(!fillFrame && ambientEnabled, brightness: brightness, spread: spread)
        updateWindowAspectHug()
    }

    func toggleAmbient(brightness: Double, spread: Double) {
        ambientEnabled.toggle()
        surface.setAmbientEnabled(!fillFrame && ambientEnabled, brightness: brightness, spread: spread)
        updateWindowAspectHug()
    }

    func toggleSubtitleVisibility() {
        subsVisible.toggle()
        if !subsVisible { subtitleText = "" }
        syncNativeSubVisibility()
        updateSpeakerTracking()
        updateNativeAppleHDREngine()
        if inAirPlayVideo {
            rearmActiveCastTracks(reason: subsVisible ? "AirPlay subtitles on" : "AirPlay subtitles off")
        }
    }

    private func rearmActiveCastTracks(reason: String, audioChanged: Bool = false) {
        showSyncStatus(reason)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard let self, !self.finished else { return }
            if self.inAirPlayVideo {
                let at = self.airPlay.currentTime
                self.prepareAirPlay(forceRestart: true, resumeAt: at)
                self.airPlay.activate(at: at, volume: Float(self.volume / 100.0), muted: self.muted, rate: Float(self.speed))
            } else if audioChanged, self.inChromecast, let dev = self.activeChromecastDevice {
                self.startChromecast(to: dev, resumeAt: self.chromecast.currentTime)
            } else if audioChanged, self.inDLNA, let dev = self.activeDLNADevice {
                self.startDLNA(to: dev, resumeAt: self.dlna.currentTime, forceAudioRemux: true)
            }
        }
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
        let showInMpv = hasActiveSub && currentTrackUsesMpvSubRenderer
        surface.send(["set", "sub-visibility", showInMpv ? "yes" : "no"])
        if showInMpv && !subtitleText.isEmpty {
            subtitleText = ""
        }
        syncPiPSubtitle()
    }

    private func attemptServerReconnect() -> Bool {
        guard supportsServerTranscode, !finished, !inAirPlayVideo, !inChromecast, !inDLNA else { return false }
        if reconnectTask != nil { return true }
        guard let delay = reconnectPolicy.nextDelay() else {
            reconnectingStream = false
            return false
        }
        if reconnectPosition == nil { reconnectPosition = time }
        reconnectStableSince = nil
        reconnectingStream = true
        if !ready { preparingMessage = "Reconnecting to media server…" }
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !finished, !Task.isCancelled else { return }
            reconnectTask = nil
            var position = reconnectPosition ?? 0
            if !started && position <= 0 && offset > 0 && offset < 95 {
                position = max(duration, film.remoteDuration ?? 0) * offset / 100
            }
            surface.send(ServerReconnect.loadArguments(path: playbackTargetPath, position: position, paused: paused))
        }
        return true
    }

    private func tick() {
        refreshServerDecisionIfNeeded()
        var tracksChanged = false
        while true {
            let event = surface.poll()
            if event.isEmpty { break }
            switch event {
            case "file-loaded":
                inspectMpvTier3Capabilities()
                loadedAt = Date()
                resetServerDecision()
                nextServerDecisionCheck = Date().addingTimeInterval(2)
                chapters = (Int(surface.read("chapters")) ?? 0) > 0
                refreshChapters()
                refreshEditions()
                loadBluRaySidecarSubtitles()
                if let id = film.offlineDownloadID {
                    for (track, file) in OfflineDownloads.shared.subtitleFiles(id) {
                        surface.send(["sub-add", file.path, "auto", track.title, track.language])
                    }
                }
                if let subtitle { loadExternalSubtitle(subtitle, notify: false) }
                refreshTracks()
                applyPreferredAudio()
                applySavedSubtitleAndAudioDelay()
                applySmartForcedSubtitles()
                loadDisplayPictureAdjustments()
                applyMpvSubtitleStyle()
                syncNativeSubVisibility()
                maybeAutoFetchMissingSubtitles()
                updateSourceVideoAspect()
                readSceneCrop()
                readVideoAspect()
                checkDolbyVisionProfile5(forceMasteringUpdate: true)
                updateSpatialAudioState()
                startDynamicHDRAnalysis()
                updateSpeakerTracking()
            case "tracks-changed", "track-switched":
                tracksChanged = true
            case "video-reconfig":
                checkHardwareDecodeFastPath()
                updateSourceVideoAspect()
                readSceneCrop()
                readVideoAspect()
                checkDolbyVisionProfile5()
                if showSpecs { refreshSpecs() }
            case "playback-restart":
                if reconnectingStream {
                    reconnectTask?.cancel()
                    reconnectTask = nil
                    reconnectPosition = nil
                    reconnectingStream = false
                    preparingMessage = nil
                    reconnectStableSince = Date()
                }
                if !started {
                    started = true
                    readTime()
                    updateSleepAssertion(active: true)
                    report("start", percent)
                    startLoudnessAnalysis()
                }
                if !ready {
                    ready = true
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(220))
                        guard let self, !self.finished else { return }
                        self.surface.setAmbientReady(true)
                    }
                }
                checkHardwareDecodeFastPath()
                applyAudioFilterChain()
                updateSourceVideoAspect()
                readSceneCrop()
                readVideoAspect()
                checkDolbyVisionProfile5()
                updateSpatialAudioState()
                updateAudiophileDAC()
                updateResamplerMode()
                updateSpeakerTracking()
                maybeAutoSync()
                if showSpecs { refreshSpecs() }
            case "eof":
                let expectedDuration = max(duration, film.remoteDuration ?? 0)
                if ServerReconnect.isPrematureEnd(position: reconnectPosition ?? time, duration: expectedDuration),
                   supportsServerTranscode {
                    if !attemptServerReconnect() { close(error: true) }
                    return
                }
                if sleepAtEndOfTitle {
                    sleepAtEndOfTitle = false
                    sleepTimerLabel = ""
                    close(completed: false)
                } else {
                    close(completed: true)
                }
                return
            case "error":
                if !attemptServerReconnect() { close(error: true) }
                return
            default: break
            }
        }
        if tracksChanged, loadedAt != nil {
            refreshTracks()
            syncNativeSubVisibility()
            updateNativeAppleHDREngine()
            updateSpeakerTracking()
            updateSpatialAudioState(forceRestart: false)
            updateAudiophileDAC()
            updateResamplerMode()
            maybeAutoSync()
            if showSpecs { refreshSpecs() }
        }
        if reconnectingStream { return }
        if let stable = reconnectStableSince, Date().timeIntervalSince(stable) >= 10 {
            reconnectPolicy.reset()
            reconnectStableSince = nil
        }
        checkBlackScreenWatchdog()
        guard started else { return }
        if inAirPlayVideo || inChromecast || inDLNA {
            evaluatePlaybackCompletion()
            if Date().timeIntervalSince(savedAt) >= 3 {
                savedAt = Date()
                nowPlaying.update(time: time, duration: duration, paused: paused)
                DockLiquidIcon.update(percent: percent)
                report("progress", percent)
            }
            return
        }
        readTime()
        readSceneCrop()
        readVideoAspect()
        if !debandChecked { checkAutoDeband() }
        if !bwdifApplied { checkAutoBWDIF() }
        if !refreshSynced { checkRefreshRate() }
        if !isAudioSyncTest && !segmentsLoaded && duration > 30 { loadSkipSegments() }
        startCreditsDetectionIfNeeded()
        if !intermissionChecked && duration >= 8400 { checkIntermissionIfNeeded() }
        if !stingerNotified, stingerLabel != nil, duration >= 3600 {
            let hasCreditsSeg = segments.contains { $0.kind == .credits }
            if !hasCreditsSeg && (duration - time) <= min(420.0, duration * 0.08) && time > duration * 0.85 {
                triggerStingerBannerIfAvailable()
            }
        }
        if !monoRepairChecked && duration > 30 { checkBrokenStereoChannelIfNeeded() }
        if !monochromeChecked, let loadedAt, Date().timeIntervalSince(loadedAt) >= 6.0 {
            let chroma = surface.currentFrameAverageChroma()
            if chroma >= 0.0 {
                monochromeChecked = true
                if chroma < 0.015 {
                    isMonochromeFilm = true
                    applyVideoShaderChain()
                }
                surface.setFrameAnalysisEnabled(isHDR && dynamicHDRTimeline.isEmpty)
            }
        } else if monochromeChecked {
            surface.setFrameAnalysisEnabled(isHDR && dynamicHDRTimeline.isEmpty)
        }
        if Date().timeIntervalSince(lastBatteryCheckAt) >= 30.0 {
            lastBatteryCheckAt = Date()
            let low = BatteryPowerMonitor.isLowBattery()
            if low != lowBatteryCinemaMode {
                lowBatteryCinemaMode = low
                applyVideoShaderChain()
                if low { showSyncStatus("Battery Saver · Light GPU pipeline") }
                if showSpecs { refreshSpecs() }
            }
        }
        if !prewarmStarted && duration > 15 && film.url.isFileURL {
            prewarmStarted = true
            let f = film
            let dur = duration
            let inset = cropInset
            let h = cropHeight
            let hdrFlag = isHDR
            prewarmTask = Task(priority: .utility) {
                await ThumbnailPreviewer.shared.prewarm(for: f, duration: dur, cropInset: inset, cropHeight: h, isHDR: hdrFlag)
            }
        }
        let isPaused = surface.read("pause") == "yes"
        if isPaused != paused {
            paused = isPaused
            let justSentCommand = Date().timeIntervalSince(lastPauseCommandAt) < 0.35
            if !justSentCommand, nativeAppleHDRActive { nativeHDR.setPaused(paused, at: time) }
            if paused { returnToPrimaryAudio() }
            else { updateSpatialAudioState() }
            updateSleepAssertion(active: !paused)
            updateSpeakerTracking()
            nowPlaying.update(time: time, duration: duration, paused: paused)
            pipController.update(paused: paused, aspect: videoAspect, time: time, duration: duration, speed: speed)
            watchParty.broadcastLocalAction(time: time, paused: paused, speed: speed)
            sharePlay.broadcastLocalAction(time: time, paused: paused, speed: speed)
            report(paused ? "pause" : "start", percent)
        }
        updatePausedCropScan()
        checkSpatialHandoff()
        if spatialAudioActive {
            // Sample at the point of comparison, after any slow UI or metadata work.
            let liveTime = Double(surface.read("time-pos")) ?? time
            let expectedAudio = max(0, liveTime - audioDelay - spatialDisplayDelay)
            if pendingSeek == nil {
                spatialAudio.syncToVideoTime(expectedAudio, paused: paused)
            }
        }
        if nativeAppleHDRActive { nativeHDR.syncToMasterClock(time, paused: paused) }
        updateDynamicHDRForCurrentTime()
        if isHDR && dynamicHDRTimeline.isEmpty {
            let liveLuma = surface.currentFrameAverageLuma()
            if liveLuma >= 0.0 {
                let targetScale = 0.78 + 0.22 * min(1.0, max(0.0, liveLuma * 1.45))
                let smoothed = hdrSubtitleDimScale * 0.80 + targetScale * 0.20
                if abs(smoothed - hdrSubtitleDimScale) > 0.01 {
                    hdrSubtitleDimScale = smoothed
                }
            }
        }
        if isHDR && Date().timeIntervalSince(lastEDRCheckAt) >= 2.0 {
            lastEDRCheckAt = Date()
            let winScreen = mainWindow?.screen ?? NSScreen.main
            let out = DisplaySync.resolveOutput(for: winScreen)
            let canEDRNow = (CinemaDisplayIdentity.preset(for: out.displayID) ?? CinemaPreset.global(from: defaults)).allowsEDR(potential: out.potentialEDRHeadroom, current: out.edrHeadroom)
            let currentlyEDR = activePQEDR || activeHLGEDR
            // Only re-configure if display EDR capability actually toggled (e.g., dragged between XDR MacBook and SDR projector).
            if canEDRNow != currentlyEDR {
                checkDolbyVisionProfile5()
            }
        }
        evaluatePlaybackCompletion()
        let rawDrops = Int(surface.read("frame-drop-count")) ?? 0
        if rawDrops > lastRawDroppedFrames {
            if Date().timeIntervalSince(lastSeekAt) < 0.9 {
                droppedFramesBaseline += (rawDrops - lastRawDroppedFrames)
            }
            lastRawDroppedFrames = rawDrops
        }
        if inPiP || pipTransitioning {
            pipController.update(paused: paused, aspect: videoAspect, time: time, duration: duration, speed: speed)
        }
        if Date().timeIntervalSince(savedAt) >= 3 {
            savedAt = Date()
            nowPlaying.update(time: time, duration: duration, paused: paused)
            DockLiquidIcon.update(percent: percent)
            writeLiveStatusSnapshot()
            report("progress", percent)
        }
        let format = surface.read("audio-out-params/format")
        if !format.isEmpty && bitstream != format.contains("spdif") {
            bitstream = format.contains("spdif")
            configureHDMIChannelLayout()
            if showSpecs { refreshSpecs() }
        }

        if subsVisible && !currentTrackUsesMpvSubRenderer && captions != "no" && !captions.isEmpty {
            let text = surface.read("sub-text").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawAss = text.isEmpty ? "" : surface.read("sub-text/ass")
            if text != rawSubtitleText || rawAss != rawSubtitleAss {
                rawSubtitleText = text
                rawSubtitleAss = rawAss
                refreshSDHSubtitleCleaning()
            }
        } else {
            let cleared = !subtitleText.isEmpty || !rawSubtitleText.isEmpty
            if cleared {
                rawSubtitleText = ""; rawSubtitleAss = ""
                subtitleText = ""; subtitleRawAss = ""
            }
            if subtitleCueStyle != EmbeddedSubCueStyle() { subtitleCueStyle = EmbeddedSubCueStyle() }
            if cleared { syncPiPSubtitle() }
        }

        if secondaryCaptions != "no" && !secondaryCaptions.isEmpty {
            let secText = DownloadedSubtitleText.repairPunctuation(
                surface.read("secondary-sub-text").trimmingCharacters(in: .whitespacesAndNewlines)
            )
            if secText != secondarySubtitleText {
                secondarySubtitleText = secText
                secondarySubtitleRawAss = secText.isEmpty ? "" : DownloadedSubtitleText.repairPunctuation(surface.read("secondary-sub-text/ass"))
            }
        } else if !secondarySubtitleText.isEmpty {
            secondarySubtitleText = ""
            secondarySubtitleRawAss = ""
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

    private func checkAutoBWDIF() {
        guard !defaults.bool(forKey: "enableIVTC") else {
            bwdifApplied = true
            return
        }
        guard surface.read("video-frame-info/interlaced") == "yes" else { return }
        bwdifApplied = true
        let fps = Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0

        if film.url.isFileURL && fps >= 29.5 && fps <= 30.2 && duration > 25 {
            let path = primaryMediaPath
            let probeAt = max(5.0, min(duration * 0.20, duration - 12.0))
            telecineProbeTask?.cancel()
            telecineProbeTask = Task(priority: .utility) { [weak self] in
                let isTelecine = await Task.detached(priority: .utility) { () -> Bool in
                    let task = Process()
                    task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
                    task.qualityOfService = .utility
                    task.arguments = [
                        "-nostdin", "-v", "info", "-an", "-sn", "-dn",
                        "-ss", String(format: "%.1f", probeAt),
                        "-i", path, "-frames:v", "120",
                        "-vf", "idet", "-f", "null", "-"
                    ]
                    let errPipe = Pipe()
                    task.standardOutput = FileHandle.nullDevice
                    task.standardError = errPipe
                    do { try task.run() } catch { return false }
                    let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    task.waitUntilExit()
                    var tff = 0, bff = 0, prog = 0
                    for line in errText.split(whereSeparator: \.isNewline) where line.contains("Multi frame detection:") {
                        if let m = line.firstMatch(of: /TFF:\s*(\d+)\s+BFF:\s*(\d+)\s+Progressive:\s*(\d+)/) {
                            tff = Int(m.1) ?? 0
                            bff = Int(m.2) ?? 0
                            prog = Int(m.3) ?? 0
                        }
                    }
                    let total = tff + bff + prog
                    guard total >= 40 else { return false }
                    let interlacedFrac = Double(tff + bff) / Double(total)
                    return interlacedFrac >= 0.22 && interlacedFrac <= 0.72
                }.value
                await MainActor.run {
                    guard let self, !Task.isCancelled, !self.finished else { return }
                    self.surface.send(["set", "deinterlace", "no"])
                    if isTelecine {
                        self.surface.send(["vf", "add", "lavfi=[fieldmatch,decimate]"])
                        let win = self.mainWindow
                        let exact = self.displaySync.match(fps: 23.976, on: win?.screen, fullScreen: win?.styleMask.contains(.fullScreen) ?? false)
                        self.applySmartCadencePacing(exactRefreshMatched: exact)
                        self.showSyncStatus("Auto IVTC · 24p Film Restored")
                    } else {
                        self.surface.send(["vf", "add", "lavfi=[bwdif=mode=send_field:parity=auto:deint=interlaced]"])
                    }
                    if self.showSpecs { self.refreshSpecs() }
                }
            }
            return
        }

        surface.send(["set", "deinterlace", "no"])
        surface.send(["vf", "add", "lavfi=[bwdif=mode=send_field:parity=auto:deint=interlaced]"])
        if showSpecs { refreshSpecs() }
    }

    private func checkAutoDeband() {
        let rawPix = surface.read("video-params/pixelformat").lowercased()
        guard !rawPix.isEmpty else { return }
        let hwPix = surface.read("video-params/hw-pixelformat").lowercased()
        let fmt = rawPix + " " + hwPix
        let rawBitrate = Double(surface.read("video-bitrate")) ?? 0
        if rawBitrate <= 0, let loadedAt, Date().timeIntervalSince(loadedAt) < 1.8 { return }
        debandChecked = true
        let highBitDepth = isHDR || fmt.contains("10") || fmt.contains("12") || fmt.contains("16") || fmt.contains("p010")
        let isAnimation = (match?.genreNames ?? []).contains { $0.caseInsensitiveCompare("Animation") == .orderedSame }
        let vBitrateMbps = rawBitrate / 1_000_000.0
        applyVideoShaderChain()
        if !isAnimation && (highBitDepth || vBitrateMbps >= 18.0) {
            surface.send(["set", "deband", "no"])
            return
        }
        if !highBitDepth {
            let mediumBitrate = !isAnimation && vBitrateMbps >= 8.0
            surface.send(["set", "deband", "yes"])
            surface.send(["set", "deband-iterations", isAnimation ? "3" : (mediumBitrate ? "1" : "2")])
            surface.send(["set", "deband-threshold", isAnimation ? "42" : (mediumBitrate ? "24" : "32")])
            surface.send(["set", "deband-range", isAnimation ? "20" : (mediumBitrate ? "14" : "16")])
            surface.send(["set", "deband-grain", isAnimation ? "6" : (mediumBitrate ? "18" : "14")])
        }
    }

    private func checkRefreshRate() {
        guard cinemaSettings.matchFrameRate else {
            refreshSynced = true
            applySmartCadencePacing(exactRefreshMatched: true)
            return
        }
        let fps = Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0
        guard fps >= 20 else { return }
        refreshSynced = true
        let win = surface.window ?? NSApp.mainWindow
        let fullScreen = win?.styleMask.contains(.fullScreen) ?? false
        surface.setPreferredVideoFPS(fps)
        let exactMultiple = displaySync.match(fps: fps, on: win?.screen, fullScreen: fullScreen)
        syncStaticDisplayFPSOverride(videoFPS: fps, screen: win?.screen)
        applySmartCadencePacing(exactRefreshMatched: exactMultiple)
    }

    /// When a display/projector cannot lock to a 24p multiple (e.g. 60 Hz 1920×1200 Epson 710Ui),
    /// automatically engages judder-free `oversample` frame pacing (zero soap-opera blur) when not bitstreaming.
    private func syncStaticDisplayFPSOverride(videoFPS: Double, screen: NSScreen?) {
        let out = DisplaySync.resolveOutput(for: screen)
        let maxHz = Double(screen?.maximumFramesPerSecond ?? 60)
        var targetHz = 0.0
        if maxHz >= 90.0 {
            if abs(videoFPS - 25.0) < 0.6 || abs(videoFPS - 50.0) < 0.6 {
                targetHz = maxHz >= 100.0 ? 100.0 : 50.0
            } else {
                targetHz = min(maxHz, 120.0)
            }
            if gpuNextActive { return }
        } else if let mode = CGDisplayCopyDisplayMode(out.displayID) {
            let hz = mode.refreshRate
            if hz >= 23.0 && hz <= 245.0 { targetHz = hz }
        }
        if targetHz >= 23.0 && abs(targetHz - lastReportedDisplayFPS) >= 0.05 {
            lastReportedDisplayFPS = targetHz
            surface.send(["set", "display-fps-override", String(format: "%.3f", targetHz)])
        }
    }

    // A high-refresh display can present a film frame several times. Let the
    // compositor hold it instead of rendering every repeat through GL + Metal.
    private var useSourceCadence: Bool {
        ((surface.window?.screen ?? mainWindow?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60) >= 90
            && !cinemaSettings.motionSmoothing
    }

    private func applyCadence(sync: String, interpolation: Bool) {
        if lastAppliedCadence?.sync != sync { surface.send(["set", "video-sync", sync]) }
        if lastAppliedCadence?.interpolation != interpolation {
            surface.send(["set", "interpolation", interpolation ? "yes" : "no"])
        }
        lastAppliedCadence = (sync, interpolation)
    }

    private func applySmartCadencePacing(exactRefreshMatched: Bool) {
        let wirelessAudio = resolvedAudioDevice?.isBluetooth == true || resolvedAudioDevice?.transport == "AirPlay"
        if wirelessAudio || useSourceCadence || (gpuNextActive && (mainWindow?.screen?.maximumFramesPerSecond ?? 60) >= 90) {
            autoCadencePacingActive = false
            applyCadence(sync: "audio", interpolation: false)
            return
        }
        let userSmoothing = cinemaSettings.smoothingEnabled(bitstream: bitstream)
        let needOversample = cinemaSettings.matchFrameRate && !exactRefreshMatched && !userSmoothing && !bitstream
        autoCadencePacingActive = needOversample
        let interpolate = userSmoothing || needOversample
        applyCadence(sync: interpolate || !bitstream ? "display-resample" : "audio", interpolation: interpolate)
        if interpolate { surface.send(["set", "tscale", "oversample"]) }
    }

    func updateDisplayEffects() {
        guard started, !finished else { return }
        let win = surface.window ?? NSApp.mainWindow
        let blackout = cinemaSettings.blackoutOtherScreens
        screenBlackout.update(enabled: blackout, activeWindow: win)
        if cinemaSettings.matchFrameRate {
            let fps = Double(surface.read("container-fps")) ?? Double(surface.read("estimated-vf-fps")) ?? 0
            if fps >= 20 {
                let fullScreen = win?.styleMask.contains(.fullScreen) ?? false
                surface.setPreferredVideoFPS(fps)
                let exact = displaySync.match(fps: fps, on: win?.screen, fullScreen: fullScreen)
                syncStaticDisplayFPSOverride(videoFPS: fps, screen: win?.screen)
                applySmartCadencePacing(exactRefreshMatched: exact)
            }
        } else {
            displaySync.restore()
            applySmartCadencePacing(exactRefreshMatched: true)
        }
        loadDisplayPictureAdjustments()
        updateWindowAspectHug()
        checkDolbyVisionProfile5(forceMasteringUpdate: true)
        applyVideoShaderChain()
        updateNativeAppleHDREngine()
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
        // Legacy estimates could be single-window false positives. Don't replay
        // those during analysis. Keep manual timing and verified corrections.
        let legacySync = defaults.stringArray(forKey: "subsynced." + film.key) ?? []
        let recheck = legacySync.contains(trackID) && !isTrackSyncCached(trackID)
            && !defaults.bool(forKey: "disableAutoSyncSubs") && defaults.string(forKey: "sub." + film.key) == nil
        let map = storedSubDelayMap()
        let saved: Double
        if let perTrack = map[trackID] {
            saved = perTrack
        } else {
            let legacy = defaults.double(forKey: "subdelay." + film.key)
            let legacySub = defaults.string(forKey: "sub." + film.key)
            saved = (legacySub == nil || legacySub == trackID) ? legacy : 0
        }
        subDelay = !recheck && abs(saved) >= 0.01 ? saved : 0
        surface.send(["set", "sub-delay", String(format: "%.2f", subDelay)])
        let speedMap = defaults.dictionary(forKey: "subspeedmap." + film.key) as? [String: Double] ?? [:]
        let savedSpeed = recheck ? 1.0 : (speedMap[trackID] ?? 1.0)
        subSpeed = abs(savedSpeed - 1.0) >= 0.0005 ? savedSpeed : 1.0
        surface.send(["set", "sub-speed", String(format: "%.6f", subSpeed)])
        if isTrackSyncCached(trackID) {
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

        let preferred = PreferredLanguage.orderedPreferences(for: defaults.string(forKey: "audioLanguage") ?? "eng,en")
        guard !preferred.isEmpty else { return }
        let original = match?.original_language
        func qualityScore(_ track: Track) -> Int {
            let t = (track.title + " " + track.rawTitle).lowercased()
            let c = track.codec.lowercased()
            var score = 0
            if t.contains("commentary") { score -= 500 }
            if t.contains("descriptive") || t.contains("audio description") || t.contains("· ad") { score -= 400 }
            if c == "truehd" { score += t.contains("atmos") ? 120 : 100 }
            else if c == "dts" && (t.contains("dts:x") || t.contains("dtsx")) { score += 115 }
            else if c == "dts" && (t.contains("hd") || t.contains("ma")) { score += 105 }
            else if c == "flac" || c == "alac" || c.hasPrefix("pcm_") { score += 95 }
            else if c == "eac3" { score += t.contains("atmos") ? 90 : 75 }
            else if c == "dts" { score += 70 }
            else if c == "ac3" { score += 60 }
            else if c == "opus" { score += 50 }
            else if c == "aac" { score += 40 }
            if t.contains("7.1") { score += 24 }
            else if t.contains("5.1") { score += 16 }
            else if t.contains("2.0") { score += 4 }
            return score
        }
        let ranked = audioTracks.compactMap { track -> (track: Track, rank: Int)? in
            guard let rank = PreferredLanguage.audioRank(language: track.lang, title: track.rawTitle,
                preferred: preferred, originalLanguage: original) else { return nil }
            return (track, rank)
        }
        let chosen = ranked.min { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return qualityScore(lhs.track) > qualityScore(rhs.track)
        }?.track
        if let chosen, chosen.id != audio {
            surface.send(["set", "aid", chosen.id])
            audio = chosen.id
        }
    }

    private func applySavedSubtitleAndAudioDelay() {
        let devBase = resolvedAudioDevice.map { defaults.double(forKey: "deviceAudioDelay." + $0.uid) } ?? 0
        let movieOff: Double
        if defaults.object(forKey: "movieAudioOffset." + film.key) != nil {
            movieOff = defaults.double(forKey: "movieAudioOffset." + film.key)
        } else if defaults.object(forKey: "audiodelay." + film.key) != nil {
            movieOff = defaults.double(forKey: "audiodelay." + film.key) - devBase
        } else {
            movieOff = 0
        }
        let savedAudioDelay = ((devBase + movieOff) * 1000).rounded() / 1000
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
                $0.kind == "sub" && $0.lang.lowercased() == savedShowSub && ($0.isForced == wantsForcedOnlySubtitles)
            }) {
                subsVisible = true
                surface.send(["set", "sid", matched.id])
                captions = matched.id
            }
        } else if subtitle == nil && !subsVisible && wantsForcedOnlySubtitles {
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

    private func updateSourceVideoAspect() {
        let aspect = surface.videoCanvasAspect()
        if aspect > 0.2, abs(aspect - sourceVideoAspect) > 0.001 {
            sourceVideoAspect = aspect
            updateWindowAspectHug()
        }
    }

    private func readVideoAspect() {
        if sceneCropEnabled {
            let keepBars = defaults.bool(forKey: "keepBlackBars")
            if keepBars != sceneCropSuspended {
                sceneCropSuspended = keepBars
                if !keepBars && !sceneCropFilterInstalled && !sceneCropMapComplete {
                    surface.send(["vf", "add", LiveLetterbox.filter])
                    sceneCropFilterInstalled = true
                }
                surface.send(["set", "mavlo-auto-crop", keepBars ? "no" : "yes"])
                if keepBars { cropInsets = .zero }
            }
        }
        if let ar = Double(surface.read("video-out-params/aspect")), ar > 0.2 {
            if abs(ar - videoAspect) > 0.005 {
                videoAspect = ar
                pipController.update(paused: paused, aspect: ar)
                if !sceneCropEnabled || sceneCropSuspended { updateWindowAspectHug() }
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

    // MARK: - Letterbox Cropping, Track Selection & Subtitle Sync

    // A second VideoToolbox decoder must not race playback for the same film.
    // Uncached frames use the inline detector until an idle scan covers them.
    private func updatePausedCropScan() {
        guard paused, sceneCropEnabled, !sceneCropSuspended, !sceneCropMapComplete,
              film.url.isFileURL, !finished else {
            pausedCropScan?.cancel()
            pausedCropScan = nil
            return
        }
        guard pausedCropScan == nil else { return }
        let source = film.url
        let path = MovieSceneCropScanner.cachePath(in: cache, key: film.key)
        let position = time
        pausedCropScan = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            var scanned = 0
            while !Task.isCancelled, self?.paused == true, self?.finished == false {
                guard let map = await MovieSceneCropScanner.shared.scan(
                    source: source, at: path, position: position, segmentBudget: 1
                ), !Task.isCancelled, self?.paused == true, self?.finished == false else { return }
                if scanned % 8 == 0 || map.isComplete {
                    self?.surface.send(["set", "mavlo-crop-map", map.mpvValue])
                }
                scanned += 1
                if map.isComplete {
                    self?.sceneCropMapComplete = true
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func readSceneCrop() {
        guard sceneCropEnabled, !sceneCropSuspended,
              let width = Int(surface.read("video-out-params/w")),
              let height = Int(surface.read("video-out-params/h")) else { return }
        if film.url.isFileURL, fadeProbe == nil, !paused,
           let pts = Double(surface.read("mavlo-fade-pts")), pts.isFinite, pts >= 0,
           lastFadeProbe.map({ pts < $0 - 0.25 || pts >= $0 + 12 }) ?? true {
            let source = film.url
            lastFadeProbe = pts
            fadeProbe = Task { [weak self] in
                let hint = await Task.detached(priority: .utility) {
                    MovieFadePreview.hint(source: source, at: pts, width: width, height: height)
                }.value
                guard let self else { return }
                self.fadeProbe = nil
                guard !Task.isCancelled, !self.finished, !self.sceneCropSuspended,
                      let hint, let current = Double(self.surface.read("mavlo-fade-pts")),
                      current >= pts, current - pts < 1.5 else { return }
                self.surface.send(["set", "mavlo-fade-hint", hint])
            }
        }
        let visibleWidth = Int(surface.read("video-out-params/crop-w")) ?? width
        let visibleHeight = Int(surface.read("video-out-params/crop-h")) ?? height
        let insets = VideoInsets(horizontal: max(0, (width - visibleWidth) / 2),
                                 vertical: max(0, (height - visibleHeight) / 2))
        guard insets != cropInsets || width != cropWidth || height != cropHeight else { return }
        cropWidth = width
        cropHeight = height
        cropInsets = insets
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
            if !isAudioSyncTest && total > 0 && defaults.double(forKey: "duration." + film.key) <= 0 {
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
            let reportedLanguage = surface.read(key + "lang")
            let externalPath = kind == "sub" ? surface.read(key + "external-filename") : ""
            let lang = kind == "sub"
                ? (SubtitleTrackMetadata.languageTag(reportedLanguage)
                    ?? SubtitleTrackMetadata.languageFromFilename(externalPath) ?? "")
                : reportedLanguage
            let rawTitle = surface.read(key + "title")
            let codec = surface.read(key + "codec")
            let channels = Int(surface.read(key + "demux-channel-count")) ?? 0
            let forced = (surface.read(key + "forced") == "yes")
                || (kind == "sub" && OnlineSubtitleClient.isForcedMetadata(rawTitle))
            let isImage = surface.read(key + "image") == "yes"
            let label = kind == "audio"
                ? TrackFormatter.audioLabel(lang: lang, title: rawTitle, codec: codec, channels: channels, fallbackID: id)
                : TrackFormatter.subtitleLabel(lang: lang, title: rawTitle, forced: forced, fallbackID: id, external: !externalPath.isEmpty)
            list.append(Track(
                id: id,
                title: label,
                kind: kind,
                lang: lang,
                rawTitle: rawTitle,
                codec: codec,
                isImage: isImage,
                isForced: forced
            ))
        }
        tracks = list
        audio = surface.read("aid")
        captions = surface.read("sid")
        if let pending = pendingVerifiedSubtitle {
            for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
                let key = "track-list/\(i)/"
                if surface.read(key + "external-filename") == pending.path,
                   surface.read(key + "type") == "sub", surface.read(key + "id") == captions {
                    pendingVerifiedSubtitle = nil
                    syncedTrack = captions
                    applySyncResult(pending.result, to: captions, automatic: true)
                    break
                }
            }
        }
        updateAssPlayRes()
        if let delay = Double(surface.read("sub-delay")) { subDelay = delay }
    }

    func choose(_ property: String, _ id: String) {
        if property == "sid" {
            syncTask?.cancel()
            syncing = false
            automaticSubtitlePath = nil
            autoSubTask?.cancel()
            externalSubtitleTask?.cancel()
        }
        if property == "aid" {
            syncTask?.cancel()
            syncing = false
            syncedTrack = nil
            softAudioTransition { [weak self] in self?.surface.send(["set", property, id]) }
        } else {
            surface.send(["set", property, id])
        }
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
            complexASSTrackActive = false
            surface.send(["set", "sub-ass-override", "scale"])
            subsVisible = (id != "no" && !id.isEmpty)
            if !subsVisible { subtitleText = "" }
            syncedTrack = nil
            // Restore any previously saved delay for this specific subtitle track instead of wiping it.
            applyStoredSubDelay(for: id)
            syncNativeSubVisibility()
            updateSpeakerTracking()
            updateNativeAppleHDREngine()
            if inAirPlayVideo {
                rearmActiveCastTracks(reason: "Updating AirPlay subtitles…")
            }
        }
    }

    func adjustVolume(by delta: Double, showFeedbackAtLimit: Bool = false) {
        guard !bitstream else { return }
        let next = min(100, max(0, (volume + delta).rounded()))
        if abs(next - volume) >= 1 {
            setVolume(next)
        } else {
            let pushingPastLimit = (volume == 100 && delta > 0) || (volume == 0 && delta < 0)
            guard showFeedbackAtLimit && pushingPastLimit else { return }
        }
        showSyncStatus("Volume \(Int(next))%")
    }

    func nudgeSeek(by delta: Double) {
        let base = pendingSeek?.target ?? time
        seek(to: base + delta)
        let sign = delta >= 0 ? "+" : ""
        showSyncStatus("\(sign)\(Int(delta))s")
    }

    func adjustSubDelay(by delta: Double) {
        syncTask?.cancel()
        syncing = false
        subDelay = ((subDelay + delta) * 100).rounded() / 100
        saveSubDelay(subDelay, for: captions)
        // Lock manual timing adjustments so background auto-sync never overwrites them later.
        if !captions.isEmpty && captions != "no" {
            syncedTrack = captions
            markTrackSyncCached(captions)
        }
        surface.send(["set", "sub-delay", String(format: "%.2f", subDelay)])
    }

    private func checkBrokenStereoChannelIfNeeded() {
        guard !monoRepairChecked, film.url.isFileURL, !bitstream else { return }
        var sourceChannels = 0
        var audioFFIdx: Int?
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let p = "track-list/\(i)/"
            if surface.read(p + "type") == "audio", surface.read(p + "selected") == "yes" {
                sourceChannels = Int(surface.read(p + "demux-channel-count")) ?? 0
                audioFFIdx = Int(surface.read(p + "ff-index"))
                break
            }
        }
        guard sourceChannels > 0 else { return }
        monoRepairChecked = true
        guard sourceChannels == 2 else { return }
        let path = primaryMediaPath
        let sampleAt = max(5.0, min(duration * 0.18, duration - 12.0))
        monoRepairTask?.cancel()
        monoRepairTask = Task(priority: .utility) { [weak self] in
            guard let live = await MonoChannelRepairProbe.detectLiveOnlyChannel(mediaPath: path, audioFFIndex: audioFFIdx, at: sampleAt) else { return }
            await MainActor.run {
                guard let self, !Task.isCancelled, !self.finished else { return }
                self.monoRepairChannel = live
                self.applyAudioFilterChain()
                self.showSyncStatus("Repaired single-channel audio")
            }
        }
    }

    /// Two-tap "Hear It -> Sync It": snaps the current or nearest subtitle line directly to the current playback time.
    func snapSubtitleToNow() {
        guard !captions.isEmpty, captions != "no" else { return }
        if let subStart = Double(surface.read("sub-start")), subStart.isFinite {
            let delta = time - subStart
            if abs(delta) >= 0.05 && abs(delta) <= 45.0 {
                adjustSubDelay(by: delta)
                showSyncStatus(String(format: "Snapped subtitle (%+.1f s)", subDelay))
                return
            }
        }
        let src = activeSubtitleSource()
        let path = primaryMediaPath
        let nowSec = time
        let currentDelay = subDelay
        Task { [weak self] in
            let cues = await SubtitleCueIO.loadCues(mediaPath: path, subPath: src.path, subFFIndex: src.ffIndex)
            await MainActor.run {
                guard let self, !self.finished, !cues.isEmpty else { return }
                let nearest = cues.min(by: { abs(($0.start + currentDelay) - nowSec) < abs(($1.start + currentDelay) - nowSec) })
                guard let nearest else { return }
                let delta = nowSec - (nearest.start + currentDelay)
                if abs(delta) <= 45.0 {
                    self.adjustSubDelay(by: delta)
                    self.showSyncStatus(String(format: "Snapped subtitle (%+.1f s)", self.subDelay))
                } else {
                    self.showSyncStatus("No nearby subtitle line to snap")
                }
            }
        }
    }

    func resetSubDelay() {
        subDelay = 0
        saveSubDelay(0, for: captions)
        var speedMap = defaults.dictionary(forKey: "subspeedmap." + film.key) as? [String: Double] ?? [:]
        speedMap.removeValue(forKey: captions)
        if speedMap.isEmpty { defaults.removeObject(forKey: "subspeedmap." + film.key) }
        else { defaults.set(speedMap, forKey: "subspeedmap." + film.key) }
        subSpeed = 1.0
        surface.send(["set", "sub-delay", "0"])
        surface.send(["set", "sub-speed", "1"])
    }

    func showSyncStatus(_ text: String) {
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
        let cached = defaults.stringArray(forKey: "subsynced.v2." + film.key) ?? []
        return cached.contains(trackID)
    }

    private func markTrackSyncCached(_ trackID: String) {
        var cached = defaults.stringArray(forKey: "subsynced.v2." + film.key) ?? []
        if !cached.contains(trackID) {
            cached.append(trackID)
            defaults.set(cached, forKey: "subsynced.v2." + film.key)
        }
    }

    private func maybeAutoSync() {
        guard started, duration >= 125, film.url.isFileURL,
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
        guard surface.read("sid") == trackID else { return }
        let selectedAudio = surface.read("aid")
        let canReplace = automatic && !triedSubtitleFallback && subtitle == nil &&
            !wantsForcedOnlySubtitles && defaults.string(forKey: "sub." + film.key) == nil &&
            subPath != nil && subPath == automaticSubtitlePath &&
            (defaults.object(forKey: "autoFetchMissingSubs") as? Bool ?? true) &&
            tracks.contains { $0.kind == "sub" && $0.id == trackID && !$0.isForced }
        syncedTrack = trackID
        syncTask?.cancel()
        // Automatic background synchronization is silent; manual requests show feedback.
        if !automatic {
            syncing = true
            syncStatus = "Syncing subtitles to dialogue…"
        }
        let mediaPath = primaryMediaPath
        let total = duration

        syncTask = Task(priority: .utility) { [weak self] in
            let result = await SubtitleSync.shared.estimateSync(
                mediaPath: mediaPath, audioFFIndex: audioFFIndex,
                subtitlePath: subPath, subtitleFFIndex: subFFIndex, duration: total
            )
            guard let self, !Task.isCancelled, !finished, captions == trackID else { return }
            syncing = false
            guard surface.read("sid") == trackID, surface.read("aid") == selectedAudio,
                  !automatic || (subsVisible && !defaults.bool(forKey: "disableAutoSyncSubs")) else { return }
            if let result {
                applySyncResult(result, to: trackID, automatic: automatic)
            } else if canReplace, subsVisible, total >= 900 {
                triedSubtitleFallback = true
                await tryBetterSubtitle(current: trackID, path: subPath, audioIndex: audioFFIndex)
            } else if !automatic {
                showSyncStatus("Could not lock onto dialogue")
            }
        }
    }

    private func applySyncResult(_ result: SubtitleSyncResult, to trackID: String, automatic: Bool) {
        let rounded = (result.delay * 10).rounded() / 10
        subDelay = rounded
        saveSubDelay(rounded, for: trackID)
        surface.send(["set", "sub-delay", String(format: "%.1f", rounded)])
        subSpeed = result.speed
        surface.send(["set", "sub-speed", String(format: "%.6f", subSpeed)])
        var speeds = defaults.dictionary(forKey: "subspeedmap." + film.key) as? [String: Double] ?? [:]
        speeds[trackID] = result.speed
        defaults.set(speeds, forKey: "subspeedmap." + film.key)
        markTrackSyncCached(trackID)
        if !automatic {
            showSyncStatus(String(format: "Subtitles synced (%+.1f s · %.4g× FPS)", rounded, result.speed))
        }
    }

    private func tryBetterSubtitle(current: String, path: String?, audioIndex: Int?) async {
        let prefs = preferredLanguages(forKey: "language")
        guard !prefs.isEmpty, let id = match?.id else { return }
        let movie = film.episode == nil
        let imdb = await RatingLookup.ratings(id: id, movie: movie).imdbID
        guard let imdb, !Task.isCancelled, !finished,
              let results = await OnlineSubtitleClient.searchAvailable(imdbID: imdb, season: film.season,
                  episode: film.episode, preferredLangs: prefs) else { return }
        let choices = results.filter { !$0.isForced && SubtitleTrackMetadata.matches($0.lang, preferences: prefs) }
        var attempts = 0
        for candidate in choices.prefix(4) {
            guard !Task.isCancelled, !finished, subsVisible, captions == current, attempts < 2 else { return }
            guard let picked = await OnlineSubtitleClient.downloadMatching([candidate], filmKey: film.key,
                forcedOnly: false, mediaDuration: duration, isMovie: movie), picked.url.path != path else { continue }
            attempts += 1
            guard let result = await SubtitleSync.shared.estimateSync(mediaPath: primaryMediaPath,
                audioFFIndex: audioIndex, subtitlePath: picked.url.path, subtitleFFIndex: nil, duration: duration) else { continue }
            guard !Task.isCancelled, !finished, subsVisible, captions == current, surface.read("sid") == current else { return }
            pendingVerifiedSubtitle = (picked.url.path, result)
            surface.send(["sub-add", picked.url.path, "select", candidate.displayLang, candidate.lang])
            return
        }
    }

    private var pendingVerifiedSubtitle: (path: String, result: SubtitleSyncResult)?

    func loadExternalAudio(_ url: URL) {
        surface.send(["audio-add", url.path, "select"])
        showSyncStatus("Loaded audio: " + url.lastPathComponent)
        guard film.url.isFileURL, duration > 45 else { return }
        audioSyncTask?.cancel()
        let baseMedia = primaryMediaPath
        let extPath = url.path
        let total = duration
        audioSyncTask = Task(priority: .utility) { [weak self] in
            let lag = await AudioTrackSync.shared.estimateDelay(
                mediaPath: baseMedia,
                externalAudioPath: extPath,
                duration: total
            )
            await MainActor.run {
                guard let self, !Task.isCancelled, !self.finished, let lag else { return }
                if abs(lag) >= 0.08 {
                    let rounded = (lag * 20.0).rounded() / 20.0
                    self.setAudioDelay(rounded)
                    self.showSyncStatus(String(format: "External audio synced (%+.2f s)", rounded))
                } else {
                    self.showSyncStatus("External audio is in sync")
                }
            }
        }
    }

    func addAudioTrack() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["mka", "ac3", "eac3", "dts", "flac", "aac", "m4a", "mp3", "opus", "wav", "ogg"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url {
            loadExternalAudio(url)
        }
    }

    func setAspectOverride(_ value: String) {
        defer { updateNativeAppleHDREngine() }
        aspectOverride = value
        surface.send(["set", "video-aspect-override", value == "auto" ? "-1" : value])
        showSyncStatus(value == "auto" ? "Aspect Ratio: Auto" : "Aspect Ratio: \(value)")
    }

    func rotateVideo90() {
        defer { updateNativeAppleHDREngine() }
        videoRotation = (videoRotation + 90) % 360
        surface.send(["set", "video-rotate", String(videoRotation)])
        showSyncStatus(videoRotation == 0 ? "Rotation: 0°" : "Rotation: \(videoRotation)°")
    }

    private var activeDisplayKey: String {
        let winScreen = mainWindow?.screen ?? NSScreen.main
        return String(DisplaySync.resolveOutput(for: winScreen).displayID)
    }

    func loadDisplayPictureAdjustments() {
        let d = activeDisplayKey
        picBrightness = defaults.double(forKey: "picBright." + d)
        picContrast = defaults.double(forKey: "picContrast." + d)
        picSaturation = defaults.double(forKey: "picSat." + d)
        picGamma = defaults.double(forKey: "picGamma." + d)
        surface.send(["set", "brightness", String(Int(picBrightness.rounded()))])
        surface.send(["set", "contrast", String(Int(picContrast.rounded()))])
        surface.send(["set", "saturation", String(Int(picSaturation.rounded()))])
        surface.send(["set", "gamma", String(Int(picGamma.rounded()))])
    }

    func applyPictureAdjustments() {
        defer { updateNativeAppleHDREngine() }
        let d = activeDisplayKey
        defaults.set(picBrightness, forKey: "picBright." + d)
        defaults.set(picContrast, forKey: "picContrast." + d)
        defaults.set(picSaturation, forKey: "picSat." + d)
        defaults.set(picGamma, forKey: "picGamma." + d)
        surface.send(["set", "brightness", String(Int(picBrightness.rounded()))])
        surface.send(["set", "contrast", String(Int(picContrast.rounded()))])
        surface.send(["set", "saturation", String(Int(picSaturation.rounded()))])
        surface.send(["set", "gamma", String(Int(picGamma.rounded()))])
    }

    func resetPictureAdjustments() {
        defer { updateNativeAppleHDREngine() }
        let d = activeDisplayKey
        for prefix in ["picBright.", "picContrast.", "picSat.", "picGamma."] {
            defaults.removeObject(forKey: prefix + d)
        }
        aspectOverride = "auto"
        videoRotation = 0
        picBrightness = 0
        picContrast = 0
        picSaturation = 0
        picGamma = 0
        surface.send(["set", "video-aspect-override", "-1"])
        surface.send(["set", "video-rotate", "0"])
        surface.send(["set", "brightness", "0"])
        surface.send(["set", "contrast", "0"])
        surface.send(["set", "saturation", "0"])
        surface.send(["set", "gamma", "0"])
        showSyncStatus("Picture adjustments reset for this display")
    }

    private func refreshEditions() {
        let count = Int(surface.read("edition-list/count")) ?? 0
        guard count > 1 else { editions = []; return }
        var list = [(id: Int, title: String)]()
        for i in 0..<count {
            let t = surface.read("edition-list/\(i)/title").trimmingCharacters(in: .whitespacesAndNewlines)
            list.append((i, t.isEmpty ? "Edition \(i + 1)" : t))
        }
        editions = list
        currentEdition = Int(surface.read("current-edition")) ?? 0
    }

    func chooseEdition(_ id: Int) {
        currentEdition = id
        surface.send(["set", "edition", String(id)])
        showSyncStatus(editions.first(where: { $0.id == id })?.title ?? "Switched edition")
    }

    func activeSubtitleSource() -> (path: String?, ffIndex: Int?, audioFFIndex: Int?, audioChannels: Int) {
        var subPath: String?
        var subIdx: Int?
        var audioIdx: Int?
        var audioCh = 2
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let k = "track-list/\(i)/"
            let kind = surface.read(k + "type")
            let sel = surface.read(k + "selected") == "yes"
            if kind == "audio" && sel {
                audioIdx = Int(surface.read(k + "ff-index"))
                audioCh = Int(surface.read(k + "demux-channel-count")) ?? 2
            } else if kind == "sub" && sel && surface.read(k + "image") != "yes" {
                let ext = surface.read(k + "external-filename")
                if !ext.isEmpty { subPath = ext }
                else { subIdx = Int(surface.read(k + "ff-index")) }
            }
        }
        return (subPath, subIdx, audioIdx, audioCh)
    }

    func generateAISubtitles() {
        guard !aiGeneratingSubs, film.url.isFileURL else { return }
        aiSubTask?.cancel()
        aiGeneratingSubs = true
        let src = activeSubtitleSource()
        let path = primaryMediaPath
        let key = film.key
        let langTag = preferredLanguages(forKey: "language").first ?? "en"
        let localeMap: [String: String] = [
            "eng": "en-US", "en": "en-US", "spa": "es-ES", "es": "es-ES",
            "fre": "fr-FR", "fra": "fr-FR", "fr": "fr-FR", "ger": "de-DE", "deu": "de-DE", "de": "de-DE",
            "ita": "it-IT", "it": "it-IT", "por": "pt-BR", "pt": "pt-BR",
            "jpn": "ja-JP", "ja": "ja-JP", "kor": "ko-KR", "ko": "ko-KR",
            "chi": "zh-CN", "zho": "zh-CN", "zh": "zh-CN"
        ]
        let localeID = localeMap[langTag] ?? Locale.current.identifier
        let reportStatus: @MainActor @Sendable (String) -> Void = { [weak self] msg in
            self?.showSyncStatus(msg)
        }
        aiSubTask = Task(priority: .userInitiated) { [weak self] in
            let url = await OnDeviceSubtitleGenerator.shared.generate(
                mediaPath: path,
                filmKey: key,
                audioFFIndex: src.audioFFIndex,
                sourceChannels: src.audioChannels,
                localeIdentifier: localeID,
                onStatus: { msg in Task { @MainActor in reportStatus(msg) } }
            )
            await MainActor.run {
                guard let self, !self.finished else { return }
                self.aiGeneratingSubs = false
                if let url {
                    self.loadExternalSubtitle(url)
                }
            }
        }
    }

    func performOfflineTranslation(session: TranslationSession, targetCode: String, asDual: Bool) async {
        guard !aiTranslatingSubs else { return }
        autoSubTask?.cancel()
        aiTranslatingSubs = true
        defer { aiTranslatingSubs = false }
        let src = activeSubtitleSource()
        showSyncStatus("Preparing subtitles for offline translation…")
        let cues = await SubtitleCueIO.loadCues(mediaPath: primaryMediaPath, subPath: src.path, subFFIndex: src.ffIndex)
        guard !cues.isEmpty else {
            showSyncStatus("No text subtitle track to translate")
            return
        }

        let safeTarget = targetCode.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let destURL = cache.appendingPathComponent("trans-\(film.key)-\(safeTarget).srt")
        if !FileManager.default.fileExists(atPath: destURL.path) {
            var translated = [SubtitleCueItem]()
            translated.reserveCapacity(cues.count)
            let total = cues.count
            for (idx, cue) in cues.enumerated() {
                if Task.isCancelled || finished { return }
                if idx % 40 == 0 {
                    showSyncStatus("Translating offline (\(Int(Double(idx) / Double(max(1, total)) * 100))%)…")
                }
                do {
                    let resp = try await session.translate(cue.text)
                    translated.append(SubtitleCueItem(start: cue.start, end: cue.end, text: resp.targetText))
                } catch {
                    translated.append(cue)
                }
            }
            do {
                try SubtitleCueIO.writeSRT(translated, to: destURL)
            } catch {
                showSyncStatus("Could not save translated subtitles")
                return
            }
        }

        if asDual {
            let originalSid = captions
            surface.send(["sub-add", destURL.path, "select"])
            try? await Task.sleep(for: .milliseconds(200))
            if !originalSid.isEmpty && originalSid != "no" {
                chooseSecondarySubtitle(originalSid)
            }
            showSyncStatus("Dual translated subtitles ready")
        } else {
            loadExternalSubtitle(destURL)
            showSyncStatus("Loaded offline translation")
        }
    }

    func generateCatchMeUp() {
        guard !aiRecapBusy else { return }
        aiRecapTask?.cancel()
        aiRecapBusy = true
        let src = activeSubtitleSource()
        let title = match?.title ?? match?.name ?? film.title
        let path = primaryMediaPath
        let nowSec = time
        showSyncStatus("Building spoiler-free recap…")
        aiRecapTask = Task(priority: .userInitiated) { [weak self] in
            let summary = await OnDeviceCinemaAI.shared.catchMeUp(
                title: title,
                mediaPath: path,
                subPath: src.path,
                subFFIndex: src.ffIndex,
                upToSeconds: nowSec
            )
            await MainActor.run {
                guard let self, !self.finished else { return }
                self.aiRecapBusy = false
                self.aiRecapText = summary
                self.showRecapSheet = true
            }
        }
    }

    func nameGenericChaptersWithAI() {
        guard !aiChaptersBusy, !chapterMarks.isEmpty else { return }
        aiChaptersTask?.cancel()
        aiChaptersBusy = true
        let src = activeSubtitleSource()
        let currentChapters = chapterMarks
        let path = primaryMediaPath
        showSyncStatus("Naming chapters on-device…")
        aiChaptersTask = Task(priority: .userInitiated) { [weak self] in
            let renamed = await OnDeviceCinemaAI.shared.nameGenericChapters(
                chapters: currentChapters,
                mediaPath: path,
                subPath: src.path,
                subFFIndex: src.ffIndex
            )
            await MainActor.run {
                guard let self, !self.finished else { return }
                self.aiChaptersBusy = false
                if let renamed {
                    self.chapterMarks = renamed
                    self.showSyncStatus("Chapters named with Apple Intelligence")
                } else {
                    self.showSyncStatus("Could not name chapters (need text subs & Apple Intelligence)")
                }
            }
        }
    }

    private var wantsForcedOnlySubtitles: Bool {
        guard defaults.bool(forKey: "smartForcedSubs") else { return false }
        let prefs = preferredLanguages(forKey: "language")
        guard !prefs.isEmpty else { return false }
        let activeAudioLang = tracks.first(where: { $0.kind == "audio" && $0.id == audio })?.lang.lowercased() ?? ""
        let audioBase = activeAudioLang.split(separator: "-").first.map(String.init) ?? activeAudioLang
        return !activeAudioLang.isEmpty && (prefs.contains(activeAudioLang) || prefs.contains(audioBase))
    }

    private func applySmartForcedSubtitles() {
        guard subtitle == nil,
              defaults.string(forKey: "sub." + film.key) == nil else { return }
        let prefs = preferredLanguages(forKey: "language")
        let subTracks = tracks.filter { $0.kind == "sub" }
        let startHidden = defaults.bool(forKey: "hideSubs")

        func matchesPref(_ t: Track) -> Bool {
            guard !prefs.isEmpty else { return true }
            let l = t.lang.lowercased()
            let b = l.split(separator: "-").first.map(String.init) ?? l
            return prefs.contains(l) || prefs.contains(b)
        }

        if wantsForcedOnlySubtitles {
            // Forced-only requested: exclude full tracks, pick forced track if available (otherwise leave off for forced-only auto-fetch).
            if !startHidden, let forced = subTracks.first(where: { $0.isForced && matchesPref($0) }) {
                subsVisible = true
                captions = forced.id
                surface.send(["set", "sid", forced.id])
            } else {
                subsVisible = false
                captions = "no"
                surface.send(["set", "sid", "no"])
            }
        } else {
            // Full subtitles requested (toggle OFF, or toggle ON with foreign audio): strictly exclude forced tracks.
            let currentTrack = subTracks.first(where: { $0.id == captions })
            if startHidden {
                if currentTrack?.isForced == true {
                    subsVisible = false
                    captions = "no"
                    surface.send(["set", "sid", "no"])
                }
            } else if let cur = currentTrack, !cur.isForced, matchesPref(cur) {
                subsVisible = true
            } else if let full = subTracks.first(where: { !$0.isForced && matchesPref($0) }) {
                subsVisible = true
                captions = full.id
                surface.send(["set", "sid", full.id])
            } else if currentTrack?.isForced == true || !prefs.isEmpty {
                // No preferred full track in the file — deselect any forced track so auto-fetch can pull a full subtitle.
                subsVisible = false
                captions = "no"
                surface.send(["set", "sid", "no"])
            }
        }
        syncNativeSubVisibility()
    }

    func addSubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt", "ass", "ssa", "vtt", "sub", "idx", "sup"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url {
            loadExternalSubtitle(url)
        }
    }

    private var taggedCreditsStarts: [Double] {
        segments.filter { $0.kind == .credits }.map(\.start) +
            chapterMarks.filter { TraktPlaybackPolicy.chapterStartsCredits($0.title) }.map(\.time)
    }

    private var playbackCreditsStarts: [Double] {
        let candidates = taggedCreditsStarts + (visuallyDetectedCreditsStart.map { [$0] } ?? [])
        return candidates.filter { TraktPlaybackPolicy.validCreditsStart($0, duration: duration) }
    }

    private func startCreditsDetectionIfNeeded() {
        guard !creditsDetectionStarted, !isAudioSyncTest, started,
              film.url.isFileURL, !film.isBluRayDisc, !film.isDVDDisc,
              duration >= 120, time >= duration * 0.68 else { return }
        let url = URL(fileURLWithPath: primaryMediaPath)
        guard let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
              properties.isRegularFile == true, let modified = properties.contentModificationDate,
              let fileSize = properties.fileSize else { return }

        creditsDetectionStarted = true
        let length = duration
        let cacheKey = "visualCredits.v2.\(film.key).\(fileSize).\(modified.timeIntervalSince1970)"
        if let cached = defaults.object(forKey: cacheKey) as? Double,
           TraktPlaybackPolicy.validCreditsStart(cached, duration: length) {
            visuallyDetectedCreditsStart = cached
            return
        }
        let executable = bundledToolPath("ffmpeg")
        creditsDetectionTask = Task(priority: .utility) { [weak self] in
            let work = Task.detached(priority: .utility) {
                CreditsDetection.start(in: url, duration: length, ffmpeg: executable)
            }
            let detected = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, !self.finished, let detected,
                  TraktPlaybackPolicy.validCreditsStart(detected, duration: self.duration) else { return }
            defaults.set(detected, forKey: cacheKey)
            self.visuallyDetectedCreditsStart = detected
            self.evaluatePlaybackCompletion()
        }
    }

    var canMarkWatched: Bool {
        started && !finished && !isAudioSyncTest && film.episode == nil && !creditsCompletedSent &&
        activeSegment?.kind != .credits &&
        TraktPlaybackPolicy.offerManualCompletion(time: time, duration: duration, starts: playbackCreditsStarts)
    }

    func markWatched() {
        guard canMarkWatched else { return }
        creditsCompletedSent = true
        report("credits", 100)
        showSyncStatus("Marked as watched")
    }

    private func skipMovieCreditsIfNeeded(sinceSeek: Double) {
        guard film.episode == nil, creditsCompletedSent, !paused, !finished, sinceSeek >= 2,
              defaults.bool(forKey: "autoSkipMovieCredits") else { return }
        let chapters = chapterMarks.map { (time: $0.time, title: $0.title) }
        let localStarts = chapters.filter {
            TraktPlaybackPolicy.chapterStartsCredits($0.title) &&
            !PlaybackEndEstimate.chapterHasBonusScene($0.title) &&
            TraktPlaybackPolicy.validCreditsStart($0.time, duration: duration)
        }.map(\.time)
        // Prefer this cut's chapters over remote timing. Visual detection alone
        // can mistake a closing title card for the end of the movie.
        let starts = localStarts.isEmpty ? segments.filter { $0.kind == .credits }.map(\.start) : localStarts
        guard let start = starts.filter({ $0 <= time }).max(), time - start < 8,
              !skippedMovieCredits.contains(start),
              !chapters.contains(where: { $0.time > start && $0.time <= time }),
              let target = PlaybackEndEstimate.movieSkipTarget(start: start, duration: duration,
                  chapters: chapters, mid: match?.has_mid_credits, post: match?.has_post_credits),
              target > time + 1.5 else { return }
        if target == duration {
            guard !chapters.contains(where: { $0.time > start && $0.time < duration }),
                  !segments.contains(where: { $0.kind == .credits && $0.start <= start && $0.end > start && $0.end < duration - 1.5 })
            else { return }
        }
        skippedMovieCredits.insert(start)
        seek(to: target)
    }

    private func evaluatePlaybackCompletion() {
        guard !isAudioSyncTest else { return }
        let starts = playbackCreditsStarts
        let sinceSeek = Date().timeIntervalSince(lastSeekAt)
        if !paused {
            nearEndCompletionObserved = TraktPlaybackPolicy.nearEndFallback(
                time: time, duration: duration, playing: true, secondsSinceSeek: sinceSeek, starts: starts
            )
        }
        if let boundary = replayBoundary, !paused, sinceSeek >= 2 {
            replayBoundary = nil
            if creditsCompletedSent, TraktPlaybackPolicy.resumesAfterCredits(
                time: time, duration: duration, boundary: boundary
            ) {
                creditsCompletedSent = false
                creditsAutoplayScheduled = false
                report("replay", percent)
            }
        }
        if !creditsCompletedSent, TraktPlaybackPolicy.completedAtCredits(
            time: time, duration: duration, playing: !paused,
            secondsSinceSeek: sinceSeek, starts: starts
        ) {
            creditsCompletedSent = true
            report("credits", 100)
            triggerStingerBannerIfAvailable()
        }
        skipMovieCreditsIfNeeded(sinceSeek: sinceSeek)
        // Visual evidence may mark the title watched early. Preserve the existing
        // tagged boundary for episode autoplay so a montage cannot cut playback short.
        if creditsCompletedSent, !creditsAutoplayScheduled, episodeAutoplayEnabled,
           defaults.bool(forKey: "autoSkipCredits"), stingerLabel == nil, let next = nextEpisode,
           TraktPlaybackPolicy.completedAtCredits(time: time, duration: duration, playing: !paused,
                                                 secondsSinceSeek: sinceSeek, starts: taggedCreditsStarts) {
            creditsAutoplayScheduled = true
            showSyncStatus("Credits rolling · Starting next…")
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(2500))
                guard let self, self.episodeAutoplayEnabled, !self.paused, defaults.bool(forKey: "autoSkipCredits"),
                      self.taggedCreditsStarts.contains(where: { $0 <= self.time && TraktPlaybackPolicy.validCreditsStart($0, duration: self.duration) })
                else { return }
                self.playNextEpisode(next)
            }
        }
    }

    func close(completed: Bool = false, error: Bool = false) {
        guard !finished else { return }
        if error {
            writeLiveStatusSnapshot()
            DiagnosticExport.captureFailure(cache: cache)
        }
        finished = true
        fadeProbe?.cancel()
        pausedCropScan?.cancel()
        resetServerDecision()
        reconnectTask?.cancel()
        reconnectTask = nil
        routeMonitor.stop()
        routeChangeTask?.cancel()
        dynamicHDRTask?.cancel()
        nativeHDRToken &+= 1
        nativeHDRTask?.cancel()
        nativeHDRTask = nil
        airPlay.stop()
        inAirPlayVideo = false
        airPlayModeLabel = ""
        spatialStartToken &+= 1
        spatialStarting = false
        spatialCandidate = nil
        spatialAudio.stop()
        spatialAudioMode = .none
        dacStatus = ""
        speakerTask?.cancel()
        surface.setSpeakerTrackingEnabled(false)
        Task {
            await AudioSpeechEnvelope.shared.reset()
            await NativeMFCCExtractor.shared.reset()
        }
        loudnessTask?.cancel()
        audioFilterDebounceTask?.cancel()
        sofaDownloadTask?.cancel()
        airPlaySubTask?.cancel()
        aiSubTask?.cancel()
        aiRecapTask?.cancel()
        aiChaptersTask?.cancel()
        audioSyncTask?.cancel()
        audioTransitionTask?.cancel()
        telecineProbeTask?.cancel()
        intermissionTask?.cancel()
        stingerDismissTask?.cancel()
        monoRepairTask?.cancel()
        gameController.detach()
        movieStreamGuestTask?.cancel()
        movieStreamGuestTask = nil
        movieStreamHost.stop()
        stopOriginalMovieShare?()
        watchParty.stopDiscovery()
        watchParty.leave()
        sharePlay.leave()
        sharePlay.stopListening()
        couchRemote.stop()
        chromecast.stopDiscovery()
        chromecast.stop(stopReceiver: true)
        activeChromecastDevice = nil
        inChromecast = false
        dlna.stopDiscovery()
        dlna.stop(stopReceiver: true)
        activeDLNADevice = nil
        inDLNA = false
        for tok in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(tok)
        }
        workspaceObservers.removeAll()
        screenChangeTask?.cancel()
        screenChangeTask = nil
        if let scObs = screenChangeObserver {
            NotificationCenter.default.removeObserver(scObs)
            screenChangeObserver = nil
        }
        hdmiChannelLayout.restore()
        nativeAppleHDRActive = false
        nativeHDR.stop()
        pipController.exit(immediate: true)
        if pinnedOnTop {
            pinnedOnTop = false
            (surface.window ?? NSApp.mainWindow)?.level = .normal
        }
        sleepTimerTask?.cancel()
        whatDidTheySayTask?.cancel()
        segmentTask?.cancel()
        creditsDetectionTask?.cancel()
        onlineSubTask?.cancel()
        autoSubTask?.cancel()
        externalSubtitleTask?.cancel()
        prewarmTask?.cancel()
        shazamTask?.cancel()
        syncTask?.cancel()
        statusTask?.cancel()
        mainWindow?.resizeIncrements = NSSize(width: 1, height: 1)
        DockLiquidIcon.clear()
        updateSleepAssertion(active: false)
        nowPlaying.detach()
        screenBlackout.clear()
        displaySync.restore()
        let completedNearEnd = !error && started && nearEndCompletionObserved &&
            TraktPlaybackPolicy.nearEndFallback(time: time, duration: duration, playing: true,
                secondsSinceSeek: Date().timeIntervalSince(lastSeekAt), starts: playbackCreditsStarts)
        let position = (completed || creditsCompletedSent || completedNearEnd) ? 100 : min(99, percent)
        try? FileManager.default.removeItem(at: cache.appendingPathComponent("live_status.json"))
        surface.shutdown()
        if error { report("error", position) }
        else if started { report(completed ? "end" : "stop", position) }
        else { report("cancel", position) }
    }
}

/// Liquid-amber playback timeline scrubber with Apple's native Liquid Glass capsule thumb,
/// chapter ticks, A-B loop range highlight, and hover preview reporting.
private struct LiquidScrubber: View {
    @Environment(\.mavloAccent) private var accent
    let value: Double
    let duration: Double
    let chapters: [ChapterMark]
    var loopA: Double? = nil
    var loopB: Double? = nil
    @Binding var drag: Double?
    @Binding var hoverPreview: (time: Double, fraction: CGFloat)?
    let onCommit: (Double) -> Void

    @Environment(\.nativePlaybackHUD) private var nativeHUD
    @State private var hovering = false
    @FocusState private var keyboardFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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

    private var accessibleRange: ClosedRange<Double> { 0...max(1, duration.isFinite ? duration : 1) }

    private func adjust(_ direction: Int) {
        guard duration.isFinite, duration > 0 else { return }
        onCommit(AccessibilityValues.adjusted(shown, in: accessibleRange, step: 10, direction: direction))
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let pill = Capsule()
            let dragging = drag != nil
            let active = hovering || dragging || keyboardFocused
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
                            .fill((nativeHUD ? Color.white : .cyan).opacity(0.45))
                            .frame(width: max(3, (endFrac - startFrac) * w))
                            .offset(x: startFrac * w)
                    }
                    if fillW > 0 {
                        LiquidFill()
                            .frame(width: fillW)
                            .shadow(color: accent.color.opacity(nativeHUD ? 0 : 0.55), radius: 5, x: 1)
                    }
                    chapterTicks(width: w, trackH: trackH)
                }
                .frame(height: trackH)
                .clipShape(pill)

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
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
        }
        .frame(height: 22)
        .focusable(duration > 0)
        .focusEffectDisabled()
        .focused($keyboardFocused)
        .onKeyPress(.leftArrow) { adjust(-1); return .handled }
        .onKeyPress(.rightArrow) { adjust(1); return .handled }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { shown.isFinite ? min(accessibleRange.upperBound, max(0, shown)) : 0 },
                                  set: { onCommit($0) }), in: accessibleRange, step: 1) {
                Text("Playback position")
            }
            .accessibilityValue("\(AccessibilityValues.time(shown)) of \(AccessibilityValues.time(duration))")
            .disabled(duration <= 0 || !duration.isFinite)
        }
    }
}

/// Floating scrubbing preview card rendered above the glass HUD pill so it is never clipped or hidden underneath.
private struct ScrubPreviewCard: View {
    let film: Film
    let time: Double
    let cropInset: Int
    let cropHeight: Int
    let isHDR: Bool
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
                        MavloLoader(size: 24)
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
        .task(id: "\(film.key)-\(bucket)-\(isHDR)") {
            guard isLocal else { return }
            try? await Task.sleep(for: .milliseconds(65))
            guard !Task.isCancelled else { return }
            if let data = await ThumbnailPreviewer.shared.thumbnail(
                for: film, at: Double(bucket), cropInset: 0, cropHeight: 0, isHDR: isHDR
            ), !Task.isCancelled {
                image = NSImage(data: data)
            }
        }
    }
}

/// Liquid-filled action pill for Skip Intro / Recap / Credits and Next Episode countdowns.
private struct LiquidActionPill: View {
    @Environment(\.mavloAccent) private var accent
    let label: String
    let systemImage: String
    let progress: Double
    let action: () -> Void
    var onDismiss: (() -> Void)? = nil

    @Environment(\.nativePlaybackHUD) private var nativeHUD

    private var title: some View {
        Label(label, systemImage: systemImage)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
    }

    var body: some View {
        let clamped = CGFloat(min(1, max(0, progress)))
        HStack(spacing: 6) {
            Button(action: action) {
                title
                    .foregroundStyle(.white)
                    .shadow(color: nativeHUD ? .clear : .black.opacity(0.45), radius: 2, y: 1)
                    .background {
                        GeometryReader { geo in
                            let fillWidth = clamped > 0.005 ? max(12, geo.size.width * clamped) : 0
                            ZStack(alignment: .leading) {
                                if !nativeHUD { accent.color.opacity(0.18) }
                                LiquidFill(leadingGlow: clamped < 0.98, behindWhiteText: true)
                                    .frame(width: fillWidth)
                                    .shadow(color: accent.color.opacity(nativeHUD || fillWidth == 0 ? 0 : 0.55), radius: 6, x: 2)
                            }
                            .animation(.linear(duration: 0.15), value: clamped)
                        }
                        .clipShape(Capsule())
                    }
                    .overlay {
                        if nativeHUD {
                            title
                                .foregroundStyle(.black)
                                .mask {
                                    GeometryReader { geo in
                                        Rectangle().frame(width: clamped > 0.005 ? max(12, geo.size.width * clamped) : 0)
                                    }
                                    .animation(.linear(duration: 0.15), value: clamped)
                                }
                                .accessibilityHidden(true)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Capsule())
                    .glassEffect(.clear.interactive(), in: Capsule())
            }
            .buttonStyle(.plain)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                        .glassEffect(.clear.interactive(), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        }
    }
}

/// Lazy chapter thumbnail cell used in the Chapter Picker popover.
private struct ChapterThumbView: View {
    let film: Film
    let time: Double
    let cropInset: Int
    let cropHeight: Int
    let isHDR: Bool
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "film")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .frame(width: 72, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: Int(time)) {
            guard film.url.isFileURL else { return }
            if let data = await ThumbnailPreviewer.shared.thumbnail(
                for: film, at: time, cropInset: cropInset, cropHeight: cropHeight, isHDR: isHDR
            ), !Task.isCancelled {
                image = NSImage(data: data)
            }
        }
    }
}

/// Interactive VisionKit Live Text overlay active only while paused; passes clicks through on non-text areas
/// so single-click HUD toggle and double-click fullscreen continue working seamlessly.
private struct PausedLiveTextOverlay: NSViewRepresentable {
    let mediaPath: String
    let time: Double
    let cropInsets: VideoInsets

    @MainActor
    final class HostView: NSView {
        let imageView = NSImageView()
        let overlay = ImageAnalysisOverlayView()
        var analyzeTask: Task<Void, Never>?
        var lastKey = ""

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            imageView.imageScaling = .scaleAxesIndependently
            imageView.alphaValue = 0.001
            overlay.trackingImageView = imageView
            overlay.isSupplementaryInterfaceHidden = true
            addSubview(imageView)
            addSubview(overlay)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                analyzeTask?.cancel()
                analyzeTask = nil
            }
        }

        override func layout() {
            super.layout()
            imageView.frame = bounds
            overlay.frame = bounds
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard bounds.contains(local), overlay.analysis != nil else { return nil }
            if overlay.hasActiveTextSelection || overlay.analysisHasText(at: local) || overlay.hasInteractiveItem(at: local) {
                return overlay.hitTest(local)
            }
            return nil
        }

        func update(mediaPath: String, time: Double, cropInsets: VideoInsets) {
            guard ImageAnalyzer.isSupported else { return }
            let bucket = Int((time * 5.0).rounded())
            let key = "\(mediaPath)|\(bucket)|\(cropInsets)"
            guard key != lastKey else { return }
            lastKey = key
            analyzeTask?.cancel()
            overlay.analysis = nil
            imageView.image = nil

            analyzeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                let img: (ns: NSImage, cg: CGImage)? = await Task.detached(priority: .utility) { () -> (NSImage, CGImage)? in
                    var vf = cropInsets.ffmpegFilters
                    vf.append("scale=1280:-2:flags=bilinear")
                    let task = Process()
                    task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
                    task.qualityOfService = .utility
                    task.arguments = [
                        "-nostdin", "-v", "error", "-an", "-sn", "-dn",
                        "-ss", String(format: "%.2f", max(0, time)),
                        "-i", mediaPath, "-frames:v", "1",
                        "-vf", vf.joined(separator: ","),
                        "-f", "image2pipe", "-vcodec", "png", "-"
                    ]
                    let pipe = Pipe()
                    task.standardOutput = pipe
                    task.standardError = FileHandle.nullDevice
                    do { try task.run() } catch { return nil }
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    task.waitUntilExit()
                    guard task.terminationStatus == 0,
                          let nsImg = NSImage(data: data),
                          let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
                    return (nsImg, cgImg)
                }.value

                guard !Task.isCancelled, let img else { return }
                let analyzer = ImageAnalyzer()
                let config = ImageAnalyzer.Configuration([.text])
                guard let analysis = try? await analyzer.analyze(img.cg, orientation: .up, configuration: config),
                      !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.lastKey == key else { return }
                    self.imageView.image = img.ns
                    self.overlay.analysis = analysis
                    self.overlay.preferredInteractionTypes = [.textSelection]
                    self.overlay.isSupplementaryInterfaceHidden = true
                }
            }
        }
    }

    func makeNSView(context: Context) -> HostView {
        let host = HostView(frame: .zero)
        host.update(mediaPath: mediaPath, time: time, cropInsets: cropInsets)
        return host
    }

    func updateNSView(_ host: HostView, context: Context) {
        host.update(mediaPath: mediaPath, time: time, cropInsets: cropInsets)
    }
}

private struct PausedSubtitleLookupOverlay: NSViewRepresentable {
    let text: String
    let fontSize: CGFloat
    let alignment: NSTextAlignment

    final class LookupView: NSView {
        var text = ""
        var fontSize: CGFloat = 28
        var alignment: NSTextAlignment = .center

        override func mouseDown(with event: NSEvent) {
            let local = convert(event.locationInWindow, from: nil)
            guard let word = wordAt(point: local), !word.isEmpty else {
                super.mouseDown(with: event)
                return
            }
            showDefinition(for: NSAttributedString(string: word), at: local)
        }

        private func wordAt(point: NSPoint) -> String? {
            guard !text.isEmpty, bounds.width > 10, bounds.height > 10 else { return nil }
            let para = NSMutableParagraphStyle()
            para.alignment = alignment
            let attr = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                    .paragraphStyle: para
                ]
            )
            let storage = NSTextStorage(attributedString: attr)
            let layout = NSLayoutManager()
            let container = NSTextContainer(size: NSSize(width: bounds.width, height: bounds.height + 24))
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
            let flipped = NSPoint(x: point.x, y: bounds.height - point.y)
            var frac: CGFloat = 0
            let idx = layout.characterIndex(for: flipped, in: container, fractionOfDistanceBetweenInsertionPoints: &frac)
            guard idx < (text as NSString).length else { return nil }
            let ns = text as NSString
            let separators = CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "'’-"))
            var start = idx
            while start > 0, let sc = UnicodeScalar(ns.character(at: start - 1)), !separators.contains(sc) { start -= 1 }
            var end = idx
            while end < ns.length, let sc = UnicodeScalar(ns.character(at: end)), !separators.contains(sc) { end += 1 }
            guard end > start else { return nil }
            return ns.substring(with: NSRange(location: start, length: end - start)).trimmingCharacters(in: CharacterSet(charactersIn: "'’-"))
        }
    }

    func makeNSView(context: Context) -> LookupView {
        let v = LookupView()
        v.text = text; v.fontSize = fontSize; v.alignment = alignment
        return v
    }

    func updateNSView(_ v: LookupView, context: Context) {
        v.text = text; v.fontSize = fontSize; v.alignment = alignment
    }
}

private struct CouchRemoteSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.mavloAccent) private var accent
    @ObservedObject var remote: CouchRemoteServer
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Label("iPhone Couch Remote", systemImage: "iphone.radiowaves.left.and.right")
                    .font(.title3.bold())
                    .foregroundStyle(accent.foreground(in: colorScheme))
                Spacer()
                Button("Done", action: onDismiss).keyboardShortcut(.cancelAction)
            }
            Text("Scan with your iPhone Camera on the same Wi-Fi to open Mavlo's local web remote—no app needed.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Label(remote.sessionStatus, systemImage: remote.connectedClients > 0 ? "checkmark.circle.fill" : "wifi")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(remote.sessionStatus)
            if let qr = remote.qrImage {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 196, height: 196)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
            } else if remote.sessionStatus == "Starting remote…" {
                MavloLoader(size: 36).frame(height: 220)
            } else {
                Button("Retry") { remote.start() }.frame(height: 120)
            }
            if !remote.urlString.isEmpty {
                Text(remote.urlString)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("Copy Link", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(remote.urlString, forType: .string)
                }
            }
            HStack {
                Button(role: .destructive) {
                    remote.stop()
                    onDismiss()
                } label: {
                    Text("Stop Remote")
                }
                Spacer()
                Button("Keep Running & Close", action: onDismiss)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 348)
        .preferredColorScheme(.dark)
        .tint(accent.color)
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
    let mouthNorm: CGPoint
    let textAlignment: TextAlignment

    var frameAlignment: Alignment {
        switch textAlignment {
        case .leading: return .leading
        case .trailing: return .trailing
        default: return .center
        }
    }

    var rect: CGRect {
        CGRect(x: center.x - estSize.width * 0.5, y: center.y - estSize.height * 0.5, width: estSize.width, height: estSize.height)
    }
}

private struct PlaybackDiagnosticsCard: View {
    let diagnostics: PlaybackDiagnostics
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label("Playback Info", systemImage: "info.circle")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(diagnostics.report, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("Copy playback info")
                .accessibilityLabel("Copy playback info")
                Button(action: close) {
                    Image(systemName: "xmark")
                }
                .help("Close playback info")
                .accessibilityLabel("Close playback info")
            }
            .buttonStyle(.borderless)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                ForEach(diagnostics.rows, id: \.label) { row in
                    GridRow {
                        Text(row.label).foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(row.detail)
                            .monospacedDigit()
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.callout)
            if let note = diagnostics.footnote {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: 520)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
        .environment(\.colorScheme, .dark)
    }
}

struct Screening: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.mavloAccent) private var accent
    @AppStorage(PlaybackShortcuts.storageKey) private var playbackShortcutData = Data()
    @AppStorage(PlaybackHUDLayout.storageKey) private var playbackHUDData = Data()
    @AppStorage(PlaybackHUDMode.storageKey) private var hudMode = PlaybackHUDMode.compact
    @State private var customizeHUDOpen = false
    private var usesNativeHUD: Bool { hudMode == .native }
    private var usesFloatingControls: Bool { usesNativeHUD && !player.inPiP }
    private var hudTint: Color { usesNativeHUD ? .white : accent.color }
    @State private var volumeOpen = false
    @State private var backHUDPulse = 0
    @State private var forwardHUDPulse = 0
    private var hudLayout: PlaybackHUDLayout { PlaybackHUDLayout(data: playbackHUDData) }
    @AppStorage(HorizontalTrackpadAction.storageKey) private var horizontalTrackpad = HorizontalTrackpadAction.scrub
    @AppStorage(VerticalTrackpadAction.storageKey) private var verticalTrackpad = VerticalTrackpadAction.volume
    @AppStorage(TrackpadPinchAction.storageKey) private var trackpadPinch = TrackpadPinchAction.pictureZoom
    @AppStorage(PlaybackDoubleClickAction.storageKey) private var playbackDoubleClick = PlaybackDoubleClickAction.fullScreen
    @State private var playbackScroll = PlaybackScrollGesture()
    @ObservedObject var player: Playback
    @AppStorage("keepPlaybackControlsVisible") private var keepPlaybackControlsVisible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var accessibilityContrast
    @State private var voiceOver = NSWorkspace.shared.isVoiceOverEnabled
    private var subSize: Int { player.subtitleFontSize }
    private var subPlacementMode: String { player.subPlacementMode }
    private var subBackdrop: Bool { player.subBackdrop }

    @AppStorage("disableAmbient") private var disableAmbient = false
    @AppStorage("ambientBrightness") private var ambientBrightness = 0.75
    @AppStorage("ambientSpread") private var ambientSpread = 0.95
    @AppStorage("autoplayNextEpisode") private var autoplayNextEpisode = false
    @AppStorage("autoPiPOnBackground") private var autoPiPOnBackground = false
    @AppStorage("subColorPreset") private var subColorPreset = "white"
    @AppStorage("subFontDesign") private var subFontDesign = "sans"
    @AppStorage("cleanSDHSubs") private var cleanSDHSubs = false
    @AppStorage("size") private var globalSubSize = 28
    @AppStorage("subAlwaysBottom") private var subAlwaysBottom = false
    @AppStorage("subPlacementMode") private var globalSubPlacementMode = "screen"
    @AppStorage("subPosPercentPicture") private var globalSubPosPicture = 4.0
    @AppStorage("subPosPercentScreen") private var globalSubPosScreen = 5.0
    @AppStorage("subBackdrop") private var globalSubBackdrop = false
    @AppStorage("enableSpatialAudio") private var enableSpatialAudio = true
    @AppStorage("enableDACIntegerMode") private var enableDACIntegerMode = true
    @AppStorage("headphoneSpatialMode") private var headphoneSpatialMode = "off"
    @AppStorage("enableLoudnessNorm") private var enableLoudnessNorm = false
    @AppStorage("lpcmLfeBoost") private var lpcmLfeBoost = 0
    @AppStorage("hdrBrightness") private var hdrBrightness = "auto"
    @AppStorage(CinemaPresetStore.storageKey) private var displayPresets = Data()
    @AppStorage("matchRefreshRate") private var matchRefreshRate = true
    @AppStorage("motionSmoothing") private var motionSmoothing = false
    @AppStorage("enableNativeAppleHDR") private var enableNativeAppleHDR = true
    @AppStorage("enableCinemaUpscaling") private var enableCinemaUpscaling = false
    @AppStorage("blackoutOtherScreens") private var blackoutOtherScreens = true

    @State private var audioOpen = false
    @State private var ambientOpen = false
    @State private var subOpen = false
    @State private var subtitlePresets = SubtitlePresets.load(viewer: defaults.string(forKey: "activeProfileID") ?? "default", from: defaults)
    @State private var subtitlePresetName = ""
    @State private var saveSubtitlePresetOpen = false
    @State private var subtitlePresetError = false

    private var subtitlePresetViewer: String { defaults.string(forKey: "activeProfileID") ?? "default" }

    private func persistSubtitlePresets() {
        SubtitlePresets.save(subtitlePresets, viewer: subtitlePresetViewer, to: defaults)
    }

    private func saveCurrentSubtitlePreset() {
        let style = SubtitleStylePreset(name: subtitlePresetName.trimmingCharacters(in: .whitespacesAndNewlines),
            placement: player.subPlacementMode, size: player.subtitleFontSize,
            screenPosition: player.subPosScreen, picturePosition: player.subPosPicture,
            backdrop: player.subBackdrop, color: subColorPreset, font: subFontDesign)
        if SubtitlePresets.add(style, to: &subtitlePresets) { persistSubtitlePresets() }
        else { subtitlePresetError = true }
    }

    private func applySubtitlePreset(_ style: SubtitleStylePreset) {
        player.subPlacementMode = style.placement
        player.subtitleFontSize = style.size
        player.subPosScreen = style.screenPosition
        player.subPosPicture = style.picturePosition
        player.subBackdrop = style.backdrop
        subColorPreset = style.color
        subFontDesign = style.font
        player.saveSubtitleStyle()
    }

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
    @State private var heldPlaybackKeyCode: UInt16?
    @State private var spaceHoldSpeedActive = false
    @State private var preHoldSpeed = 1.0
    @State private var horizontalScrubActive = false
    @State private var containerSize: CGSize = .zero
    @State private var pinnedPlacement: PinnedSpeakerPlacement?
    @State private var lockedCueAt: Date = .distantPast
    @State private var lockedCueText = ""
    @State private var enteredViaAutoPiP = false
    @State private var fullScreenTransitioning = false
    @State private var playbackWindowIsFullScreen = false
    @State private var autoPiPDismissed = false
    @State private var backgroundSince: TimeInterval?
    @State private var autoPiPTask: Task<Void, Never>?
    @State private var translationConfig: TranslationSession.Configuration?
    @State private var pendingTranslationTarget = "en"
    @State private var pendingTranslationDual = false
    @State private var dialogueSearchOpen = false
    @State private var dialogueQuery = ""
    @State private var dialogueCues: [SubtitleCueItem] = []
    @State private var dialogueLoading = false
    @State private var joinPartyOpen = false
    @State private var joinPartyAddress = ""
    @State private var couchRemoteSheetOpen = false
    @State private var eqSheetOpen = false
    @FocusState private var dialogueFieldFocused: Bool
    @FocusState private var focused: Bool

    private var anyPopoverOpen: Bool { audioOpen || subOpen || ambientOpen || chaptersOpen || volumeOpen }
    private var resolvedSubFontDesign: Font.Design {
        switch subFontDesign {
        case "serif": return .serif
        case "rounded": return .rounded
        default: return .default
        }
    }
    private var persistentControls: Bool {
        keepPlaybackControlsVisible || voiceOver || (NSApp.isFullKeyboardAccessEnabled && !focused)
    }
    private var isHUDShown: Bool { hudVisible || player.paused || drag != nil || persistentControls || customizeHUDOpen }
    private var activeSubPosition: Double { subPlacementMode == "picture" ? player.subPosPicture : player.subPosScreen }

    private var globalSubKey: String {
        "\(globalSubSize)|\(globalSubPlacementMode)|\(globalSubPosPicture)|\(globalSubPosScreen)|\(globalSubBackdrop)"
    }

    private var liveAudioKey: String {
        "\(enableSpatialAudio)|\(enableDACIntegerMode)|\(headphoneSpatialMode)|\(enableLoudnessNorm)|\(lpcmLfeBoost)"
    }

    private var liveDisplayKey: String {
        "\(hdrBrightness)|\(matchRefreshRate)|\(motionSmoothing)|\(enableNativeAppleHDR)|\(enableCinemaUpscaling)|\(blackoutOtherScreens)"
    }

    private func dismissPopovers() {
        volumeOpen = false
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
        guard !persistentControls, !customizeHUDOpen, !player.paused, drag == nil, !controlsHovered, !popoverHovered, !volumeOpen else { return }
        hideTask = Task {
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            if !persistentControls && !customizeHUDOpen && !player.paused && drag == nil && !controlsHovered && !popoverHovered && !volumeOpen {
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
        guard !persistentControls else { return }
        hideTask?.cancel()
        dismissPopovers()
        withAnimation(.smooth(duration: 0.24)) { hudVisible = false }
        if !player.paused { setCursorHidden(true) }
    }

    private static let endsAtFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private func endsAtClock(_ remaining: Double) -> String {
        let wallSec = remaining / max(0.25, player.speed)
        return Self.endsAtFormatter.string(from: Date().addingTimeInterval(wallSec))
    }

    private func clock(_ value: Double) -> String {
        let seconds = max(0, Int(value))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var audioPopoverButton: some View {
        let audioTracks = player.tracks.filter { $0.kind == "audio" }
        let listHeight = min(CGFloat(max(1, audioTracks.count)) * 30, 190)
        return Button {
            volumeOpen = false
            subOpen = false
            ambientOpen = false
            chaptersOpen = false
            audioOpen.toggle()
        } label: {
            Image(systemName: "waveform").playbackTransportTarget()
        }
        .help("Audio").accessibilityLabel("Audio")
        .popover(isPresented: $audioOpen) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Audio").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Load Audio…") {
                        audioOpen = false
                        player.addAudioTrack()
                    }
                    .controlSize(.small)
                }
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
                                            Image(systemName: "checkmark").foregroundStyle(hudTint)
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
                        Text(player.hardwareAudioLatencyMs > 0
                             ? "Audio Sync (HW \(player.hardwareAudioLatencyMs)ms)"
                             : "Audio Sync (Lip-Sync)")
                            .font(.caption).foregroundStyle(.secondary)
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
                        stops: [0.0], accessibilityTitle: "Audio delay", accessibilityUnit: " seconds"
                    )
                    HStack(spacing: 6) {
                        Button("-50ms") { player.adjustAudioDelay(by: -0.05) }
                        Button("Reset") { player.resetAudioDelay() }
                        Button("+50ms") { player.adjustAudioDelay(by: 0.05) }
                    }
                    .controlSize(.small)
                    if player.isAudioSyncTest {
                        Text("Hear the tone before the flash? Increase the delay. Hear it after the flash? Decrease it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !player.currentAudioDeviceName.isEmpty && (player.isAudioSyncTest || abs(player.audioDelay) >= 0.005) {
                        Button("Save default for \(player.currentAudioDeviceName)") {
                            player.saveAudioDelayForCurrentDevice()
                        }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(hudTint)
                        .lineLimit(1)
                    }
                }

                if player.editions.count > 1 {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Edition / Cut").font(.caption).foregroundStyle(.secondary)
                        ForEach(player.editions, id: \.id) { ed in
                            Button {
                                player.chooseEdition(ed.id)
                                audioOpen = false
                            } label: {
                                HStack {
                                    Text(ed.title).lineLimit(1)
                                    Spacer()
                                    if player.currentEdition == ed.id {
                                        Image(systemName: "checkmark").foregroundStyle(hudTint)
                                    }
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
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
                            .tint(active ? hudTint : .secondary)
                            .controlSize(.small)
                        }
                    }
                }

                if player.volumeBoostAvailable {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Volume Boost").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Text(player.volumeBoostDB == 0 ? "Off" : "+\(player.volumeBoostDB.formatted(.number.precision(.fractionLength(1)))) dB")
                                .font(.caption.monospacedDigit())
                        }
                        LiquidSlider(value: Binding(get: { player.volumeBoostDB }, set: { player.setVolumeBoost($0) }),
                                     range: PlaybackVolumeBoost.range, step: 0.5, accessibilityTitle: "Volume boost",
                                     accessibilityUnit: " dB")
                    }
                }

                if !player.bitstream {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Sound Profile").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                audioOpen = false
                                eqSheetOpen = true
                            } label: {
                                let eqActive = player.eqBands.contains { abs($0) >= 0.1 }
                                HStack(spacing: 4) {
                                    Image(systemName: "slider.vertical.3")
                                    Text("EQ")
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(eqActive ? accent.foreground(in: colorScheme) : .secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background((eqActive ? accent.color.opacity(0.16) : Color.white.opacity(0.07)), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("10-Band Manual Graphic Equalizer")
                        }
                        Picker("Sound Profile", selection: Binding(
                            get: { player.audioProfile },
                            set: { player.setAudioProfile($0) }
                        )) {
                            Text("Cinema").tag("normal")
                            Text("Dialogue").tag("dialogue")
                            Text("Night").tag("night")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .disabled(!player.dialogueProcessingAvailable)
                        if player.audioProfile == "dialogue", player.dialogueProcessingAvailable {
                            HStack {
                                Text("Dialogue Boost").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Text("+\(player.dialogueAmount.formatted(.number.precision(.fractionLength(1)))) dB")
                                    .font(.caption.monospacedDigit())
                            }
                            LiquidSlider(value: Binding(get: { player.dialogueAmount }, set: { player.setDialogueAmount($0) }),
                                range: 0...6, step: 0.5, accessibilityTitle: "Dialogue boost", accessibilityUnit: " dB")
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Sleep Timer").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if !player.sleepTimerLabel.isEmpty {
                            Text(player.sleepTimerLabel).font(.caption.monospacedDigit()).foregroundStyle(hudTint)
                        }
                    }
                    HStack(spacing: 5) {
                        Button("Off") { player.setSleepTimer(minutes: nil) }
                            .buttonStyle(.bordered)
                            .tint(player.sleepTimerLabel.isEmpty ? hudTint : .secondary)
                        ForEach([15, 30, 60], id: \.self) { mins in
                            Button("\(mins)m") { player.setSleepTimer(minutes: mins) }
                                .buttonStyle(.bordered)
                                .tint(player.sleepTimerLabel == "\(mins)m" ? hudTint : .secondary)
                        }
                        Button("End") { player.setSleepTimer(minutes: nil, endOfTitle: true) }
                            .buttonStyle(.bordered)
                            .tint(player.sleepAtEndOfTitle ? hudTint : .secondary)
                    }
                    .controlSize(.small)
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 274)
            .tint(hudTint)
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
            volumeOpen = false
            audioOpen = false
            ambientOpen = false
            chaptersOpen = false
            subOpen.toggle()
        } label: {
            hudSymbol(player.subsVisible && player.captions != "no" && !player.captions.isEmpty
                      ? "captions.bubble.fill" : "captions.bubble")
                .playbackTransportTarget()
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
                                    Image(systemName: "checkmark").foregroundStyle(hudTint)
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
                                        Image(systemName: "checkmark").foregroundStyle(hudTint)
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
                    Menu {
                        ForEach(subtitlePresets) { style in
                            Button(style.name) { applySubtitlePreset(style) }
                        }
                        if !subtitlePresets.isEmpty { Divider() }
                        Button("Save Current Style…") {
                            subtitlePresetName = ""
                            subOpen = false
                            saveSubtitlePresetOpen = true
                        }
                        if !subtitlePresets.isEmpty {
                            Menu("Delete Style") {
                                ForEach(subtitlePresets) { style in
                                    Button(style.name, role: .destructive) {
                                        subtitlePresets.removeAll { $0.id == style.id }
                                        persistSubtitlePresets()
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("Saved Subtitle Styles", systemImage: "textformat")
                    }
                    .controlSize(.small)
                    Text("Placement").font(.caption).foregroundStyle(.secondary)
                    Picker("Placement", selection: Binding(
                        get: { player.subPlacementMode },
                        set: { player.subPlacementMode = $0; player.saveSubtitleStyle() }
                    )) {
                        Text("Default").tag("screen")
                        Text("Picture").tag("picture")
                        Text("Speaker").tag("speaker")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    if subPlacementMode != "speaker" {
                        Toggle("Always use bottom placement", isOn: $subAlwaysBottom)
                            .font(.caption)
                    }

                    HStack {
                        Text("Size").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(subSize) pt").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    LiquidSlider(
                        value: Binding(
                            get: { Double(subSize) },
                            set: { player.subtitleFontSize = Int($0.rounded()); player.saveSubtitleStyle() }
                        ),
                        range: Double(SubtitlePresets.minimumSize)...64,
                        step: 1,
                        stops: [28], accessibilityTitle: "Subtitle size", accessibilityUnit: " pt"
                    )

                    HStack {
                        Text(subPlacementMode == "picture" ? "Height in picture" : "Height")
                            .font(.caption).foregroundStyle(.secondary)
                        if subPlacementMode == "speaker" {
                            Text("· Default & Speaker")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Text("\(Int(activeSubPosition.rounded()))%")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    LiquidSlider(
                        value: Binding(
                            get: { activeSubPosition },
                            set: { value in
                                if subPlacementMode == "picture" { player.subPosPicture = value }
                                else { player.subPosScreen = value }
                                player.saveSubtitleStyle()
                            }
                        ),
                        range: 0...100,
                        step: 1,
                        stops: [0, 50, 100]
                    )

                    HStack {
                        Toggle("Backdrop", isOn: Binding(
                            get: { player.subBackdrop },
                            set: { player.subBackdrop = $0; player.saveSubtitleStyle() }
                        ))
                        .font(.caption)
                        Spacer()
                        HStack(spacing: 7) {
                            ForEach([("white", Color.white, "Crisp White"),
                                     ("yellow", Color(red: 0.98, green: 0.86, blue: 0.42), "Cinema Yellow"),
                                     ("ivory", Color(red: 0.94, green: 0.92, blue: 0.87), "Soft Ivory")], id: \.0) { id, swatch, name in
                                Button { subColorPreset = id } label: {
                                    Circle()
                                        .fill(swatch)
                                        .frame(width: 15, height: 15)
                                        .overlay(
                                            Circle().strokeBorder(subColorPreset == id ? accent.color : .white.opacity(0.28),
                                                                  lineWidth: subColorPreset == id ? 2 : 0.8)
                                        )
                                }
                                .buttonStyle(.plain)
                                .help(name)
                            }
                        }
                    }
                    Picker("Font", selection: $subFontDesign) {
                        Text("Sans").tag("sans")
                        Text("Serif").tag("serif")
                        Text("Rounded").tag("rounded")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    if player.hasCustomSubtitleStyle {
                        Button("Reset style to defaults") { player.resetSubtitleStyle() }
                            .buttonStyle(.plain)
                            .font(.caption2)
                            .foregroundStyle(hudTint)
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
                    HStack(spacing: 5) {
                        Button("-0.1s") { player.adjustSubDelay(by: -0.1) }
                        Button("Reset") { player.resetSubDelay() }
                        Button("+0.1s") { player.adjustSubDelay(by: 0.1) }
                        Spacer()
                        Button("Snap") { player.snapSubtitleToNow() }
                            .help("Tap when speech starts to snap the current subtitle line to now")
                            .disabled(!player.subsVisible || player.captions == "no")
                        Button {
                            player.syncSubtitles(automatic: false)
                        } label: {
                            if player.syncing { MavloLoader(size: 13) } else { Text("Auto") }
                        }
                        .help("Auto-sync subtitles to dialogue")
                        .disabled(player.syncing || !player.film.url.isFileURL || !player.subsVisible || player.captions == "no")
                    }
                    .controlSize(.small)
                }

                Divider()

                HStack(spacing: 8) {
                    Button {
                        subOpen = false
                        player.whatDidTheySay()
                    } label: {
                        Label("-10s", systemImage: "gobackward.10")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("What Did They Say? (-10s with temporary subtitles)")

                    Menu {
                        Toggle("Hide SDH [sound cues]", isOn: $cleanSDHSubs)
                        if subTracks.count > 1 {
                            Menu("Dual Subtitle (Top)") {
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
                            }
                        }
                        if abs(player.subDelay) >= 0.05 || abs(player.subSpeed - 1.0) >= 0.0005 {
                            Button {
                                subOpen = false
                                player.saveSyncedSubtitles()
                            } label: {
                                Label("Save Synced .srt", systemImage: "square.and.arrow.down")
                            }
                        }
                        Divider()
                        if player.film.url.isFileURL {
                            Button {
                                subOpen = false
                                player.generateAISubtitles()
                            } label: {
                                Label(player.aiGeneratingSubs ? "Generating…" : "Generate Offline (AI)", systemImage: "sparkles")
                            }
                            .disabled(player.aiGeneratingSubs)
                        }
                        if player.captions != "no" && !player.captions.isEmpty {
                            Menu("Translate Offline") {
                                ForEach([("en", "English"), ("es", "Spanish"), ("fr", "French"), ("de", "German"),
                                         ("ja", "Japanese"), ("ko", "Korean"), ("zh-Hans", "Chinese"), ("hi", "Hindi")], id: \.0) { code, name in
                                    Button("Replace → \(name)") {
                                        subOpen = false
                                        pendingTranslationTarget = code
                                        pendingTranslationDual = false
                                        translationConfig = TranslationSession.Configuration(source: nil, target: Locale.Language(identifier: code))
                                    }
                                    Button("Dual Sub → \(name)") {
                                        subOpen = false
                                        pendingTranslationTarget = code
                                        pendingTranslationDual = true
                                        translationConfig = TranslationSession.Configuration(source: nil, target: Locale.Language(identifier: code))
                                    }
                                }
                            }
                        }
                        Divider()
                        Button {
                            player.searchOnlineSubtitles()
                        } label: {
                            Label(player.searchingOnlineSubs ? "Searching OpenSubtitles…" : "Search OpenSubtitles", systemImage: "globe")
                        }
                        .disabled(player.searchingOnlineSubs)
                    } label: {
                        Label("Tools", systemImage: "ellipsis.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                }

                if !player.onlineSubtitles.isEmpty || !player.onlineSubMessage.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        if !player.onlineSubMessage.isEmpty {
                            Text(player.onlineSubMessage).font(.caption2).foregroundStyle(.secondary)
                        }
                        if !player.onlineSubtitles.isEmpty {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(Array(player.onlineSubtitles.prefix(15).enumerated()), id: \.element.id) { idx, sub in
                                        Button {
                                            player.loadOnlineSubtitle(sub)
                                            subOpen = false
                                        } label: {
                                            HStack {
                                                Text("\(sub.displayLang)\(sub.isForced ? " (Forced)" : "") #\(idx + 1)").lineLimit(1)
                                                Spacer()
                                                Image(systemName: "arrow.down.circle").foregroundStyle(hudTint)
                                            }
                                            .padding(.vertical, 2)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                            .frame(height: min(CGFloat(min(player.onlineSubtitles.count, 15)) * 26, 110))
                        }
                    }
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 282)
            .tint(hudTint)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }

    private var ambientPopoverButton: some View {
        Button {
            volumeOpen = false
            audioOpen = false
            subOpen = false
            chaptersOpen = false
            ambientOpen.toggle()
        } label: {
            hudSymbol(!player.fillFrame && player.ambientEnabled ? "light.max" : "light.min").playbackTransportTarget()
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
                    LiquidSlider(value: $ambientBrightness, range: 0.15...1.50, stops: [0.75], disabled: !player.ambientEnabled, accessibilityTitle: "Ambient brightness") { val in
                        player.updateAmbient(brightness: val, spread: ambientSpread)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Spread")
                        Spacer()
                        Text("\(Int((ambientSpread * 100).rounded()))%").foregroundStyle(.secondary).monospacedDigit()
                    }
                    LiquidSlider(value: $ambientSpread, range: 0.25...1.60, stops: [0.95], disabled: !player.ambientEnabled, accessibilityTitle: "Ambient spread") { val in
                        player.updateAmbient(brightness: ambientBrightness, spread: val)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Picture & Aspect").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Rotate 90°") { player.rotateVideo90() }.controlSize(.small)
                        if player.aspectOverride != "auto" || player.videoRotation != 0
                            || player.picBrightness != 0 || player.picContrast != 0 || player.picSaturation != 0 {
                            Button("Reset") { player.resetPictureAdjustments() }.controlSize(.small)
                        }
                    }
                    Picker("Aspect", selection: Binding(
                        get: { player.aspectOverride },
                        set: { player.setAspectOverride($0) }
                    )) {
                        Text("Auto").tag("auto")
                        Text("16:9").tag("16:9")
                        Text("2.39:1").tag("2.39")
                        Text("4:3").tag("4:3")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    HStack(spacing: 8) {
                        Text("Bright").font(.caption).frame(width: 44, alignment: .leading)
                        LiquidSlider(value: $player.picBrightness, range: -25...25, step: 1, stops: [0], trackHeight: 4, accessibilityTitle: "Picture brightness") { _ in
                            player.applyPictureAdjustments()
                        }
                    }
                    HStack(spacing: 8) {
                        Text("Contrast").font(.caption).frame(width: 44, alignment: .leading)
                        LiquidSlider(value: $player.picContrast, range: -25...25, step: 1, stops: [0], trackHeight: 4, accessibilityTitle: "Picture contrast") { _ in
                            player.applyPictureAdjustments()
                        }
                    }
                    HStack(spacing: 8) {
                        Text("Color").font(.caption).frame(width: 44, alignment: .leading)
                        LiquidSlider(value: $player.picSaturation, range: -30...30, step: 1, stops: [0], trackHeight: 4, accessibilityTitle: "Picture saturation") { _ in
                            player.applyPictureAdjustments()
                        }
                    }
                }
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 268)
            .tint(hudTint)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }

    private var chapterPopoverContent: some View {
        let currentIdx = player.chapterMarks.lastIndex { $0.time <= player.time + 1.5 } ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            if !player.bookmarks.isEmpty {
                HStack {
                    Text("Scene Bookmarks").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Add Here") { player.addBookmark() }.controlSize(.small)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(player.bookmarks) { bm in
                            HStack(spacing: 10) {
                                Button {
                                    player.seek(to: bm.time)
                                    chaptersOpen = false
                                } label: {
                                    HStack(spacing: 10) {
                                        ChapterThumbView(
                                            film: player.film,
                                            time: bm.time,
                                            cropInset: player.cropInset,
                                            cropHeight: player.cropHeight,
                                            isHDR: player.isHDR
                                        )
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(bm.note.isEmpty ? "Bookmark" : bm.note).lineLimit(1)
                                            Text(clock(bm.time)).font(.caption.monospacedDigit()).foregroundStyle(usesNativeHUD ? Color.white : accent.foreground(in: colorScheme))
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Button { player.removeBookmark(bm.id) } label: {
                                    Image(systemName: "trash").font(.caption).foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(.trailing, 4)
                }
                .frame(height: min(CGFloat(player.bookmarks.count) * 52, 130))
                if !player.chapterMarks.isEmpty { Divider() }
            }
            if !player.chapterMarks.isEmpty {
            HStack {
                Text("Chapters").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button {
                    chaptersOpen = false
                    player.generateCatchMeUp()
                } label: {
                    Label("Catch Me Up", systemImage: "sparkles")
                }
                .controlSize(.small)
                .disabled(player.aiRecapBusy)
                Button {
                    player.nameGenericChaptersWithAI()
                } label: {
                    Text(player.aiChaptersBusy ? "Naming…" : "Name AI")
                }
                .controlSize(.small)
                .disabled(player.aiChaptersBusy)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(player.chapterMarks.enumerated()), id: \.element.id) { idx, mark in
                        let label = mark.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        Button {
                            player.seek(to: mark.time)
                            chaptersOpen = false
                        } label: {
                            HStack(spacing: 10) {
                                ChapterThumbView(
                                    film: player.film,
                                    time: mark.time,
                                    cropInset: player.cropInset,
                                    cropHeight: player.cropHeight,
                                    isHDR: player.isHDR
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(label.isEmpty ? "Chapter \(idx + 1)" : label)
                                        .lineLimit(1)
                                    Text(clock(mark.time))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if idx == currentIdx {
                                    Image(systemName: "checkmark").foregroundStyle(hudTint)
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
            .frame(height: min(CGFloat(max(1, player.chapterMarks.count)) * 52, 260))
            }
        }
        .font(.subheadline)
        .padding(14)
        .frame(width: 316)
        .tint(hudTint)
        .onHover { hovering in
            popoverHovered = hovering
            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
        }
    }

    private func chapterName(at seconds: Double) -> String? {
        guard !player.chapterMarks.isEmpty else { return nil }
        let name = player.chapterMarks.last { $0.time <= seconds }?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    private var transportControls: some View {
        GeometryReader { geometry in
            let sideWidth = PlaybackHUDLayout.sideWidth(for: geometry.size.width)
            let inlineVolume = sideWidth >= PlaybackHUDLayout.inlineVolumeMinimumWidth
            let left = hudLayout.fitted(.leading, width: sideWidth, inlineVolume: inlineVolume)
            let right = hudLayout.fitted(.trailing, width: sideWidth, inlineVolume: inlineVolume)
            HStack(spacing: 8) {
                HStack(spacing: PlaybackHUDLayout.transportButtonSpacing) {
                    ForEach(left) { item in transportItem(item, inlineVolume: inlineVolume) }
                }
                .frame(width: sideWidth, alignment: .leading)
                hudSkipButton(.backTen)
                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.paused ? "play.fill" : "pause.fill")
                        .font(.title)
                        .contentTransition(.symbolEffect(.replace))
                        .symbolEffectsRemoved(reduceMotion)
                        .animation(reduceMotion ? nil : .default, value: player.paused)
                        .playbackTransportTarget(width: 34)
                }
                .help("Play or pause").accessibilityLabel(player.paused ? "Play" : "Pause")
                hudSkipButton(.forwardTen)
                HStack(spacing: PlaybackHUDLayout.transportButtonSpacing) {
                    ForEach(right) { item in transportItem(item, inlineVolume: inlineVolume) }
                }
                .frame(width: sideWidth, alignment: .trailing)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: 36)
    }

    private var floatingSideControls: some View {
        GeometryReader { geometry in
            let sideWidth = max(0, (geometry.size.width - 12) / 2 - 16)
            let inlineVolume = sideWidth >= PlaybackHUDLayout.inlineVolumeMinimumWidth
            HStack(spacing: 12) {
                floatingControlPill(.leading, width: sideWidth, inlineVolume: inlineVolume)
                Spacer(minLength: 0)
                floatingControlPill(.trailing, width: sideWidth, inlineVolume: inlineVolume)
            }
        }
        .frame(height: 44)
        .buttonStyle(.plain)
        .font(.system(size: 15, weight: .medium))
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private func floatingControlPill(_ zone: PlaybackHUDZone, width: CGFloat, inlineVolume: Bool) -> some View {
        let items = hudLayout.fitted(zone, width: width, inlineVolume: inlineVolume)
        if !items.isEmpty {
            HStack(spacing: PlaybackHUDLayout.transportButtonSpacing) {
                ForEach(items) { transportItem($0, inlineVolume: inlineVolume) }
            }
            .padding(.horizontal, 8)
            .frame(height: 44)
            .glassEffect(.clear, in: Capsule())
            .onHover(perform: trackHUDHover)
        }
    }

    private var hudVolumeSlider: some View {
        LiquidSlider(
            value: Binding(
                get: { player.muted ? 0 : player.volume },
                set: { value in
                    guard !player.muted || value > 0 else { return }
                    player.setVolume(value)
                    if player.muted { player.toggleMute() }
                }
            ),
            range: 0...100, trackHeight: 5, disabled: player.bitstream,
            accessibilityTitle: "Volume", accessibilityUnit: "%"
        )
        .help(player.bitstream ? "Audio passthrough is active. Adjust volume on the receiver or choose PCM in Audio settings." : "Volume")
    }

    private var hudMuteButton: some View {
        Button { player.toggleMute() } label: {
            hudSymbol(player.bitstream ? "lock.fill" : (player.muted ? "speaker.slash.fill" : "speaker.wave.2.fill"))
                .playbackTransportTarget()
        }
        .help(player.muted ? "Unmute" : "Mute")
        .accessibilityLabel(player.muted ? "Unmute" : "Mute")
        .disabled(player.bitstream)
    }

    private var volumePopover: some View {
        Group {
            if player.bitstream {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Volume is controlled externally", systemImage: "lock.fill")
                        .font(.headline)
                    Text("Audio passthrough is active. Adjust volume on \(player.currentAudioDeviceName.isEmpty ? "your receiver" : player.currentAudioDeviceName), or switch to Standard / Spatial to control it in Mavlo.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Use Standard / Spatial") {
                        volumeOpen = false
                        player.switchToStandardAudio()
                    }
                    .buttonStyle(.borderedProminent)
                    Text("Changes your default sound output and may switch devices.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 246, alignment: .leading)
            } else {
                HStack(spacing: 8) {
                    hudMuteButton
                    hudVolumeSlider
                }
                .frame(width: 210)
            }
        }
        .padding(14)
        .onHover { hovering in
            popoverHovered = hovering
            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
        }
    }

    private func toggleVolumePopover() {
        let willOpen = !volumeOpen
        dismissPopovers()
        volumeOpen = willOpen
    }

    @ViewBuilder
    private func transportItem(_ item: PlaybackHUDItem, inlineVolume: Bool) -> some View {
        switch item {
        case .volume:
            Group {
                if inlineVolume {
                    HStack(spacing: 4) {
                        hudMuteButton
                        hudVolumeSlider.frame(width: 84)
                    }
                    .frame(width: PlaybackHUDLayout.inlineVolumeWidth)
                    .allowsHitTesting(!player.bitstream)
                    .accessibilityHidden(player.bitstream)
                    .overlay {
                        if player.bitstream {
                            Button(action: toggleVolumePopover) {
                                Color.clear.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Volume locked. Show sound output options")
                            .help("Audio passthrough is active. Click for sound output options.")
                        }
                    }
                } else {
                    Button(action: toggleVolumePopover) {
                        hudSymbol(player.bitstream ? "lock.fill" : (player.muted ? "speaker.slash.fill" : item.symbol))
                            .playbackTransportTarget()
                    }
                    .accessibilityLabel(player.bitstream ? "Volume locked. Show sound output options" : item.label)
                    .help(player.bitstream ? "Show sound output options" : item.label)
                }
            }
            .popover(isPresented: $volumeOpen) { volumePopover }

        case .audio: audioPopoverButton
        case .subtitles: subtitlePopoverButton
        case .picture: ambientPopoverButton
        case .previousChapter: hudTransportButton(item) { player.stepChapter(-1) }.disabled(!player.chapters)
        case .nextChapter: hudTransportButton(item) { player.stepChapter(1) }.disabled(!player.chapters)
        case .backTen, .forwardTen: hudSkipButton(item)
        case .fill:
            hudTransportButton(item, symbol: player.fillFrame ? "arrow.down.right.and.arrow.up.left" : item.symbol) {
                player.toggleFillFrame()
            }
        case .pictureInPicture:
            hudTransportButton(item, symbol: player.inPiP ? "pip.exit" : item.symbol) { player.togglePiP() }
        case .fullScreen:
            fullScreenButton
        default: EmptyView()
        }
    }

    private func hudSkipButton(_ item: PlaybackHUDItem, floating: Bool = false) -> some View {
        let backwards = item == .backTen
        return Button {
            if backwards { backHUDPulse &+= 1 }
            else { forwardHUDPulse &+= 1 }
            player.nudgeSeek(by: backwards ? -10 : 10)
        } label: {
            let symbol = Image(systemName: item.symbol)
                .symbolEffect(backwards ? .rotate.counterClockwise.byLayer : .rotate.clockwise.byLayer,
                              value: backwards ? backHUDPulse : forwardHUDPulse)
                .symbolEffectsRemoved(reduceMotion)
            if floating {
                symbol.font(.system(size: 25, weight: .semibold))
                    .frame(width: 62, height: 62)
                    .contentShape(Circle())
                    .glassEffect(.clear.interactive(), in: Circle())
            } else {
                symbol.playbackTransportTarget()
            }
        }
        .help(item.label)
        .accessibilityLabel(item.label)
    }

    private var fullScreenButton: some View {
        let label = playbackWindowIsFullScreen ? "Exit Full Screen" : "Enter Full Screen"
        return Button {
            player.surface.window?.toggleFullScreen(nil)
        } label: {
            Path { path in
                let offset: CGFloat = playbackWindowIsFullScreen ? 2.5 : 7
                let arm: CGFloat = playbackWindowIsFullScreen ? 4.5 : -4.5
                for x: CGFloat in [-1, 1] {
                    for y: CGFloat in [-1, 1] {
                        let corner = CGPoint(x: 8 + x * offset, y: 8 + y * offset)
                        path.move(to: CGPoint(x: corner.x + x * arm, y: corner.y))
                        path.addLine(to: corner)
                        path.addLine(to: CGPoint(x: corner.x, y: corner.y + y * arm))
                    }
                }
            }
            .stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            .frame(width: 16, height: 16)
            .playbackTransportTarget()
        }
        .help(label)
        .accessibilityLabel(label)
        .onAppear {
            playbackWindowIsFullScreen = player.surface.window?.styleMask.contains(.fullScreen) == true
        }
    }

    private func hudSymbol(_ name: String) -> some View {
        Image(systemName: name)
            .contentTransition(.symbolEffect(.replace))
            .symbolEffectsRemoved(reduceMotion)
            .animation(reduceMotion ? nil : .default, value: name)
    }

    private func hudTransportButton(_ item: PlaybackHUDItem, symbol: String? = nil,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            hudSymbol(symbol ?? item.symbol).playbackTransportTarget()
        }
        .help(item.label)
        .accessibilityLabel(item.label)
    }

    @ViewBuilder
    private var controls: some View {
        if usesFloatingControls {
            VStack(spacing: 8) {
                floatingSideControls
                playbackTimeline(includesTransport: false)
            }
        } else {
            playbackTimeline(includesTransport: true)
        }
    }

    private func playbackTimeline(includesTransport: Bool) -> some View {
        // Keep the track and hover preview aligned across hour and AM/PM changes.
        let elapsedWidth: CGFloat = 54
        let endWidth: CGFloat = 94
        let inset: CGFloat = 18
        let gap: CGFloat = 10
        let displayTime = drag ?? player.time
        let remaining = max(0, player.duration - displayTime)
        let creditsEstimate = player.creditsEndEstimate(at: displayTime)
        let endEstimate = creditsEstimate.map { max(0, $0 - displayTime) } ?? remaining
        return VStack(spacing: 12) {
            if includesTransport {
                transportControls
                    .buttonStyle(.plain)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
            }

            HStack(spacing: gap) {
                Group {
                    if player.chapters || !player.bookmarks.isEmpty {
                        Button {
                            volumeOpen = false
                            audioOpen = false
                            subOpen = false
                            ambientOpen = false
                            chaptersOpen.toggle()
                        } label: {
                            Text(clock(displayTime))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.86))
                                .frame(width: elapsedWidth, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(shortcutHelp("Chapters & Bookmarks", for: .chapters))
                    } else {
                        Text(clock(displayTime))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.80))
                            .frame(width: elapsedWidth, alignment: .leading)
                    }
                }
                .popover(isPresented: $chaptersOpen) {
                    chapterPopoverContent
                }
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
                VStack(alignment: .trailing, spacing: 0) {
                    Text("-\(clock(remaining))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.84))
                    if player.duration > 60 {
                        Text("Ends at \(endsAtClock(endEstimate))")
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.50))
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: endWidth, alignment: .trailing)
            }
        }
        .padding(.horizontal, inset)
        .padding(.vertical, includesTransport ? 13 : 8)
        .frame(maxWidth: includesTransport ? 660 : .infinity)
        .background {
            if reduceTransparency || accessibilityContrast == .increased {
                RoundedRectangle(cornerRadius: 22).fill(Color.black.opacity(0.95))
            }
        }
        .glassEffect(.clear, in: RoundedRectangle(cornerRadius: 22))
        .overlay(alignment: .top) {
            if let preview = hoverPreview, player.duration > 0 {
                GeometryReader { geo in
                    let trackLeft = inset + elapsedWidth + gap
                    let trackWidth = max(1, geo.size.width - trackLeft - inset - gap - endWidth)
                    let rawX = trackLeft + trackWidth * preview.fraction
                    let clampedX = min(geo.size.width - 104, max(104, rawX))
                    ScrubPreviewCard(
                        film: player.film,
                        time: preview.time,
                        cropInset: player.cropInset,
                        cropHeight: player.cropHeight,
                        isHDR: player.isHDR,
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
        let sideways = player.videoRotation % 180 == 90
        let aspect = sideways ? 1 / player.videoAspect : player.videoAspect
        return VideoInsets.pictureRect(in: size, aspect: aspect)
    }

    private func computeSubtitleBottom(containerHeight: CGFloat, videoFrame: CGRect, estimatedHeight: CGFloat) -> CGFloat {
        SubtitlePlacement.bottom(screenHeight: containerHeight, picture: videoFrame,
                                 height: estimatedHeight, percent: activeSubPosition,
                                 inPicture: subPlacementMode == "picture", hudVisible: isHUDShown)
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

    private func toVitalFaceRect(_ norm: CGRect, in videoFrame: CGRect) -> CGRect {
        let base = CGRect(
            x: videoFrame.minX + norm.minX * videoFrame.width,
            y: videoFrame.minY + norm.minY * videoFrame.height,
            width: norm.width * videoFrame.width,
            height: norm.height * videoFrame.height
        )
        // Vital keep-out protects eyes, nose, and mouth while ending right at the chin so close-up
        // under-chin captions are never needlessly pushed off-axis or above the forehead.
        let padX = max(5, base.width * 0.05)
        let padTop = max(10, base.height * 0.14)
        return CGRect(
            x: base.minX - padX,
            y: base.minY - padTop,
            width: base.width + padX * 2,
            height: base.height + padTop
        )
    }

    private func resolveSpeakerPosition(container: CGSize,
                                        videoFrame: CGRect,
                                        text: String,
                                        layout: SpeakerLayout,
                                        speaker: ActiveSpeaker,
                                        subtitleBottom: CGFloat,
                                        preferredSlot: Int?,
                                        previousMouthNorm: CGPoint?) -> PinnedSpeakerPlacement? {
        let baseMaxW = min(container.width * 0.34, max(210, videoFrame.width * 0.333))
        let baseEst = estimateSubtitleSize(text: text, maxWidth: baseMaxW)

        let sideMargin: CGFloat = max(28, videoFrame.width * 0.045)
        let topMargin: CGFloat = player.secondarySubtitleText.isEmpty ? 64 : 132
        let bottomMargin: CGFloat = isHUDShown ? 126 : 24

        let speakerVital = toVitalFaceRect(speaker.speakerBox, in: videoFrame)
        let allVitalRects = layout.allFaceBoxes.map { toVitalFaceRect($0, in: videoFrame) }
        let otherFaceRects = allVitalRects.filter { other in
            hypot(other.midX - speakerVital.midX, other.midY - speakerVital.midY) > max(24, speakerVital.width * 0.35)
        }
        let mouthPt = CGPoint(
            x: videoFrame.minX + speaker.mouthPoint.x * videoFrame.width,
            y: videoFrame.minY + speaker.mouthPoint.y * videoFrame.height
        )

        func clampedRect(center raw: CGPoint, est: CGSize) -> (center: CGPoint, rect: CGRect) {
            let minCX = sideMargin + est.width * 0.5
            let maxCX = max(minCX, container.width - sideMargin - est.width * 0.5)
            let minCY = topMargin + est.height * 0.5
            let maxCY = max(minCY, container.height - bottomMargin - est.height * 0.5)
            let c = CGPoint(x: min(maxCX, max(minCX, raw.x)), y: min(maxCY, max(minCY, raw.y)))
            let r = CGRect(x: c.x - est.width * 0.5, y: c.y - est.height * 0.5, width: est.width, height: est.height)
            return (c, r)
        }

        func edgeDistance(from p: CGPoint, to r: CGRect) -> CGFloat {
            let dx = max(r.minX - p.x, 0, p.x - r.maxX)
            let dy = max(r.minY - p.y, 0, p.y - r.maxY)
            return hypot(dx, dy)
        }

        func mouthCost(rect: CGRect, center: CGPoint) -> (cost: CGFloat, edgeDist: CGFloat) {
            let eDist = edgeDistance(from: mouthPt, to: rect)
            let cDist = hypot(center.x - mouthPt.x, center.y - mouthPt.y)
            return (eDist + 0.34 * cDist, eDist)
        }

        func sampleGrid(_ grid: [Float]?, rect: CGRect) -> CGFloat {
            guard let grid, layout.gridCols > 0, layout.gridRows > 0, videoFrame.width > 1, videoFrame.height > 1 else { return 0 }
            let nx0 = max(0.0, min(1.0, (rect.minX - videoFrame.minX) / videoFrame.width))
            let nx1 = max(nx0, min(1.0, (rect.maxX - videoFrame.minX) / videoFrame.width))
            let ny0 = max(0.0, min(1.0, (rect.minY - videoFrame.minY) / videoFrame.height))
            let ny1 = max(ny0, min(1.0, (rect.maxY - videoFrame.minY) / videoFrame.height))
            let c0 = max(0, min(layout.gridCols - 1, Int(floor(nx0 * CGFloat(layout.gridCols)))))
            let c1 = max(c0, min(layout.gridCols - 1, Int(ceil(nx1 * CGFloat(layout.gridCols))) - 1))
            let r0 = max(0, min(layout.gridRows - 1, Int(floor(ny0 * CGFloat(layout.gridRows)))))
            let r1 = max(r0, min(layout.gridRows - 1, Int(ceil(ny1 * CGFloat(layout.gridRows))) - 1))
            var sum: Float = 0
            var cnt = 0
            for r in r0...r1 {
                for c in c0...c1 {
                    sum += grid[r * layout.gridCols + c]
                    cnt += 1
                }
            }
            return cnt > 0 ? CGFloat(sum / Float(cnt)) : 0
        }

        let fallbackMaxW = max(120, container.width * 0.82)
        let fallbackEst = estimateSubtitleSize(text: text, maxWidth: fallbackMaxW)
        let fallbackCenter = CGPoint(
            x: container.width * 0.5,
            y: max(topMargin + fallbackEst.height * 0.5, container.height - subtitleBottom - fallbackEst.height * 0.5)
        )
        let fallbackRect = CGRect(
            x: fallbackCenter.x - fallbackEst.width * 0.5,
            y: fallbackCenter.y - fallbackEst.height * 0.5,
            width: fallbackEst.width,
            height: fallbackEst.height
        )
        let fallbackHitsAnyFace = allVitalRects.contains { $0.intersects(fallbackRect) }
        let fallbackHitsMouth = fallbackRect.insetBy(dx: -8, dy: -8).contains(mouthPt)
        let fallbackMetric = mouthCost(rect: fallbackRect, center: fallbackCenter)

        let leftSpace = max(0, speakerVital.minX - sideMargin - 12)
        let rightSpace = max(0, (container.width - sideMargin) - speakerVital.maxX - 12)
        let openSideRight = rightSpace >= leftSpace

        let gazePrefRight: Bool? = abs(speaker.yaw) >= 0.16 ? (speaker.yaw > 0) : nil

        let rightSideW = min(baseMaxW, max(165, min(videoFrame.width * 0.30, rightSpace)))
        let leftSideW = min(baseMaxW, max(165, min(videoFrame.width * 0.30, leftSpace)))
        let rightSideEst = estimateSubtitleSize(text: text, maxWidth: rightSideW)
        let leftSideEst = estimateSubtitleSize(text: text, maxWidth: leftSideW)

        struct Candidate {
            let slot: Int
            let rawCenter: CGPoint
            let maxW: CGFloat
            let est: CGSize
            let align: TextAlignment
            let sideIsRight: Bool?
            let bias: CGFloat
        }

        let openMaxW = openSideRight ? rightSideW : leftSideW
        let openEst = openSideRight ? rightSideEst : leftSideEst
        let openAlign: TextAlignment = openSideRight ? .leading : .trailing
        let oppMaxW = openSideRight ? leftSideW : rightSideW
        let oppEst = openSideRight ? leftSideEst : rightSideEst
        let oppAlign: TextAlignment = openSideRight ? .trailing : .leading

        let sideGap: CGFloat = 12
        let openSideX = openSideRight
            ? (speakerVital.maxX + sideGap + openEst.width * 0.5)
            : (speakerVital.minX - sideGap - openEst.width * 0.5)
        let oppSideX = openSideRight
            ? (speakerVital.minX - sideGap - oppEst.width * 0.5)
            : (speakerVital.maxX + sideGap + oppEst.width * 0.5)

        let candidates: [Candidate] = [
            Candidate(slot: 0, rawCenter: CGPoint(x: mouthPt.x, y: speakerVital.maxY + baseEst.height * 0.5 + 8), maxW: baseMaxW, est: baseEst, align: .center, sideIsRight: nil, bias: 0),
            Candidate(slot: 1, rawCenter: CGPoint(x: mouthPt.x, y: fallbackCenter.y), maxW: baseMaxW, est: baseEst, align: .center, sideIsRight: nil, bias: 6),
            Candidate(slot: 2, rawCenter: CGPoint(x: openSideX, y: speakerVital.maxY + openEst.height * 0.25), maxW: openMaxW, est: openEst, align: openAlign, sideIsRight: openSideRight, bias: 10),
            Candidate(slot: 3, rawCenter: CGPoint(x: openSideX, y: mouthPt.y + 6), maxW: openMaxW, est: openEst, align: openAlign, sideIsRight: openSideRight, bias: 14),
            Candidate(slot: 4, rawCenter: CGPoint(x: oppSideX, y: speakerVital.maxY + oppEst.height * 0.25), maxW: oppMaxW, est: oppEst, align: oppAlign, sideIsRight: !openSideRight, bias: 16),
            Candidate(slot: 5, rawCenter: CGPoint(x: oppSideX, y: mouthPt.y + 6), maxW: oppMaxW, est: oppEst, align: oppAlign, sideIsRight: !openSideRight, bias: 20),
            Candidate(slot: 6, rawCenter: CGPoint(x: mouthPt.x, y: speakerVital.maxY + baseEst.height * 0.5 + 26), maxW: baseMaxW, est: baseEst, align: .center, sideIsRight: nil, bias: 12)
        ]

        let stableSpeaker = previousMouthNorm.map {
            hypot(speaker.mouthPoint.x - $0.x, speaker.mouthPoint.y - $0.y) < 0.08
        } ?? false

        var bestHit: (cand: Candidate, center: CGPoint, score: CGFloat, rawCost: CGFloat, edgeDist: CGFloat)?

        for cand in candidates {
            let placed = clampedRect(center: cand.rawCenter, est: cand.est)
            if allVitalRects.contains(where: { $0.intersects(placed.rect) }) {
                continue
            }

            let m = mouthCost(rect: placed.rect, center: placed.center)

            var tooCloseToListener = false
            var listenerProximityPenalty: CGFloat = 0
            for other in otherFaceRects {
                let otherMouth = CGPoint(x: other.midX, y: other.minY + other.height * 0.74)
                let distToOther = edgeDistance(from: otherMouth, to: placed.rect)
                if distToOther < m.edgeDist + 20 {
                    tooCloseToListener = true
                    break
                } else if distToOther < 48 {
                    listenerProximityPenalty = max(listenerProximityPenalty, 85)
                }
            }
            if tooCloseToListener { continue }

            let gazeBonus: CGFloat = (gazePrefRight != nil && cand.sideIsRight == gazePrefRight) ? -16.0 : 0.0
            let clutterPenalty = sampleGrid(layout.clutterGrid, rect: placed.rect) * 65.0
            let motionPenalty = sampleGrid(layout.motionGrid, rect: placed.rect) * 110.0
            let continuityBonus: CGFloat = (stableSpeaker && preferredSlot == cand.slot) ? -18.0 : 0.0

            let totalScore = m.cost + cand.bias + listenerProximityPenalty + gazeBonus + clutterPenalty + motionPenalty + continuityBonus
            if bestHit == nil || totalScore < bestHit!.score {
                bestHit = (cand, placed.center, totalScore, m.cost, m.edgeDist)
            }
        }

        guard let win = bestHit else { return nil }

        let maxMouthEdgeLeash = max(140.0, min(videoFrame.height * 0.25, 220.0))
        if !fallbackHitsMouth {
            if !fallbackHitsAnyFace {
                if win.edgeDist > maxMouthEdgeLeash || win.rawCost >= fallbackMetric.cost - 16.0 {
                    return nil
                }
            } else if win.edgeDist > maxMouthEdgeLeash * 1.15 {
                return nil
            }
        }

        return PinnedSpeakerPlacement(
            center: win.center,
            maxWidth: win.cand.maxW,
            estSize: win.cand.est,
            slot: win.cand.slot,
            speakerID: speaker.speakerID,
            speakerCenter: CGPoint(x: speakerVital.midX, y: speakerVital.midY),
            mouthNorm: speaker.mouthPoint,
            textAlignment: win.cand.align
        )
    }

    /// Computes speaker placement ONCE when a new subtitle cue appears (preferring pre-computed
    /// future-frame lookahead over single-frame live layout) and freezes it for the entire cue.
    private func refreshPinnedPlacement(forceRelock: Bool) {
        let text = player.subtitleText
        guard subPlacementMode == "speaker",
              !text.isEmpty,
              containerSize.width > 100, containerSize.height > 100 else {
            lockedCueText = ""
            if pinnedPlacement != nil { pinnedPlacement = nil }
            return
        }

        if !forceRelock && text == lockedCueText {
            return
        }
        lockedCueText = text

        guard !player.subtitleCueStyle.hasCustomPosition,
              !isDualSpeakerCue(text),
              let layout = player.lookaheadLayout(for: text, at: player.time) ?? player.speakerLayout,
              let speaker = layout.activeSpeaker else {
            pinnedPlacement = nil
            return
        }

        let vFrame = videoRect(in: containerSize)
        let fallbackEstH = estimateSubtitleSize(text: text, maxWidth: max(120, containerSize.width * 0.82)).height
        let subBottom = computeSubtitleBottom(containerHeight: containerSize.height, videoFrame: vFrame, estimatedHeight: fallbackEstH)
        let preferredSlot = (pinnedPlacement?.speakerID == speaker.speakerID) ? pinnedPlacement?.slot : nil
        let prevMouth = (pinnedPlacement?.speakerID == speaker.speakerID) ? pinnedPlacement?.mouthNorm : nil
        pinnedPlacement = resolveSpeakerPosition(
            container: containerSize,
            videoFrame: vFrame,
            text: text,
            layout: layout,
            speaker: speaker,
            subtitleBottom: subBottom,
            preferredSlot: preferredSlot,
            previousMouthNorm: prevMouth
        )
    }

    private func shortcutHelp(_ title: String, for action: PlaybackAction) -> String {
        guard let key = PlaybackShortcuts(data: playbackShortcutData).key(for: action) else { return title }
        return "\(title) (\(key.displayName))"
    }

    private func handlePlaybackKey(_ event: NSEvent) -> Bool {
        guard let window = player.mainWindow, event.windowNumber == window.windowNumber,
              window.isKeyWindow, window.sheets.isEmpty else { return false }
        if event.type == .keyUp {
            guard heldPlaybackKeyCode == event.keyCode else { return false }
            endPlayPauseHold(toggleOnTap: true)
            return true
        }
        guard let key = PlaybackKey(event: event) else { return false }

        if key == PlaybackKey("escape") {
            if dialogueSearchOpen { dialogueSearchOpen = false }
            else if joinPartyOpen || window.firstResponder is NSTextView { return false }
            else if player.discMenuActive { player.toggleDiscMenu() }
            else { player.close() }
            return true
        }
        if (NSApp.isFullKeyboardAccessEnabled || voiceOver), !key.command, !key.control, !key.option {
            if key.key == "tab" {
                showHUD()
                return false
            }
            if !focused, !player.discMenuActive, ["space", "return", "left", "right", "up", "down"].contains(key.key) {
                return false
            }
        }
        let bindings = PlaybackShortcuts(data: defaults.data(forKey: PlaybackShortcuts.storageKey) ?? Data())
        let action = bindings.action(for: key)
        if dialogueSearchOpen || dialogueFieldFocused || joinPartyOpen || window.firstResponder is NSTextView {
            guard dialogueSearchOpen, action == .searchDialogue else { return false }
            dialogueSearchOpen = false
            return true
        }
        if player.discMenuActive, !key.command, !key.control, !key.option {
            if ["left", "right", "up", "down", "return"].contains(key.key) {
                player.sendDiscNav(key.key == "return" ? "select" : key.key)
                return true
            }
        }
        guard let action else { return false }
        if action == .playPause {
            if !event.isARepeat && heldPlaybackKeyCode == nil {
                heldPlaybackKeyCode = event.keyCode
                spaceHoldTask = Task {
                    try? await Task.sleep(for: .milliseconds(260))
                    guard !Task.isCancelled, heldPlaybackKeyCode != nil else { return }
                    spaceHoldSpeedActive = true
                    preHoldSpeed = player.speed
                    if player.paused { player.setPausedState(false) }
                    player.setSpeed(2.0)
                }
            }
            return true
        }
        if !event.isARepeat || action.repeatsOnHold { performPlaybackAction(action) }
        return true
    }

    private func endPlayPauseHold(toggleOnTap: Bool) {
        guard heldPlaybackKeyCode != nil else { return }
        heldPlaybackKeyCode = nil
        spaceHoldTask?.cancel()
        spaceHoldTask = nil
        if spaceHoldSpeedActive {
            spaceHoldSpeedActive = false
            player.setSpeed(preHoldSpeed)
        } else if toggleOnTap {
            showHUD()
            player.togglePlayPause()
        }
    }

    private func performPlaybackAction(_ action: PlaybackAction) {
        showHUD()
        switch action {
        case .playPause: player.togglePlayPause()
        case .seekBack: player.nudgeSeek(by: -10)
        case .seekForward: player.nudgeSeek(by: 10)
        case .seekBackFine: player.nudgeSeek(by: -5)
        case .seekForwardFine: player.nudgeSeek(by: 5)
        case .volumeUp: player.adjustVolume(by: 5)
        case .volumeDown: player.adjustVolume(by: -5)
        case .skipSegment: player.skipActiveSegment()
        case .nextEpisode: if let next = player.nextEpisode { player.playNextEpisode(next) }
        case .frameForward: player.surface.send(["frame-step"])
        case .frameBack: player.surface.send(["frame-back-step"])
        case .slowDown: player.setSpeed(player.speed - 0.25)
        case .speedUp: player.setSpeed(player.speed + 0.25)
        case .fullScreen: player.surface.window?.toggleFullScreen(nil)
        case .pictureInPicture: player.togglePiP()
        case .floatOnTop: player.toggleAlwaysOnTop()
        case .fillFrame: player.toggleFillFrame()
        case .ambient: player.toggleAmbient(brightness: ambientBrightness, spread: ambientSpread)
        case .streamInfo: player.toggleSpecs()
        case .cycleAudio: player.cycleAudioTrack()
        case .cycleSubtitles: player.cycleSubtitleTrack()
        case .toggleSubtitles: player.toggleSubtitleVisibility()
        case .subtitleEarlier: player.adjustSubDelay(by: -0.1)
        case .subtitleLater: player.adjustSubDelay(by: 0.1)
        case .replayDialogue: player.whatDidTheySay()
        case .chapters: if player.chapters || !player.bookmarks.isEmpty { chaptersOpen.toggle() }
        case .bookmark: player.addBookmark()
        case .searchDialogue: openDialogueSearch()
        case .repeatScene: player.cycleABLoop()
        case .discMenu: if player.hasDiscMenu { player.toggleDiscMenu() }
        case .screenshot: player.takeScreenshot()
        case .copyText: player.copyOnScreenText()
        case .exportClip: player.exportClip()
        case .identifySong: player.identifySong()
        case .close: player.close()
        }
    }

    private func finishTrackpadScrub(commit: Bool) {
        _ = playbackScroll.finish(commit: commit)
        guard horizontalScrubActive else { return }
        horizontalScrubActive = false
        player.setScrubMuting(false)
        let target = drag
        drag = nil
        hoverPreview = nil
        if commit, let target { player.seek(to: target) }
        scheduleAutoHide()
    }

    private func handlePlaybackScroll(_ event: NSEvent) -> Bool {
        guard let window = player.surface.window, event.windowNumber == window.windowNumber,
              window.isKeyWindow, window.sheets.isEmpty else { return false }
        if event.phase == .ended || event.phase == .cancelled || !event.momentumPhase.isEmpty {
            let wasScrubbing = horizontalScrubActive
            finishTrackpadScrub(commit: event.phase != .cancelled)
            return wasScrubbing
        }
        guard !anyPopoverOpen, !controlsHovered,
              !dialogueSearchOpen, !dialogueFieldFocused, !joinPartyOpen else {
            finishTrackpadScrub(commit: false)
            return false
        }
        if event.phase == .began { finishTrackpadScrub(commit: false) }
        let phase: PlaybackScrollGesture.Phase
        switch event.phase {
        case .began: phase = .began
        case .changed: phase = .changed
        case .mayBegin: return false
        default: phase = .unphased
        }
        let effect = playbackScroll.update(
            x: Double(event.scrollingDeltaX), y: Double(event.scrollingDeltaY),
            precise: event.hasPreciseScrollingDeltas, momentum: false, phase: phase,
            horizontal: horizontalTrackpad, vertical: verticalTrackpad,
            invertedFromDevice: event.isDirectionInvertedFromDevice
        )
        switch effect {
        case .volume(let delta):
            guard !player.bitstream else { return false }
            player.adjustVolume(by: delta, showFeedbackAtLimit: true)
        case .scrub(let delta):
            guard player.duration > 0 else { return false }
            if !horizontalScrubActive {
                horizontalScrubActive = true
                player.setScrubMuting(true)
            }
            showHUD()
            let next = min(player.duration, max(0, (drag ?? player.time) + delta))
            drag = next
            hoverPreview = (next, next / player.duration)
        case .seek(let delta):
            guard player.duration > 0 else { return false }
            showHUD()
            player.nudgeSeek(by: delta)
        case .finishScrub(let commit): finishTrackpadScrub(commit: commit)
        case .consume: break
        case nil: return false
        }
        return true
    }

    private func evaluateAutoPiP() {
        guard autoPiPOnBackground,
              player.ready,
              !player.inAirPlayVideo,
              !player.inChromecast,
              !player.inDLNA,
              !player.pipTransitioning,
              !fullScreenTransitioning,
              let win = player.mainWindow else {
            backgroundSince = nil
            return
        }

        let windowInView = win.isVisible && win.isOnActiveSpace && !win.isMiniaturized
            && win.occlusionState.contains(.visible)
        let shouldEnterPiP = !NSApp.isActive || !windowInView
        let shouldReturnToWindow = NSApp.isActive && win.isKeyWindow && windowInView
        if shouldReturnToWindow { autoPiPDismissed = false }
        if !player.inPiP && !player.paused && shouldEnterPiP && !autoPiPDismissed {
            // Spaces can briefly report an occluded window on either side of fullscreen.
            let now = ProcessInfo.processInfo.systemUptime
            guard let since = backgroundSince else { backgroundSince = now; return }
            guard now - since >= 0.45 else { return }
            backgroundSince = nil
            // A failed start leaves inPiP false, so its change handler cannot
            // suppress retries. Attempt automatic entry once per excursion.
            autoPiPDismissed = true
            enteredViaAutoPiP = true
            player.togglePiP()
        } else {
            backgroundSince = nil
            guard player.inPiP && enteredViaAutoPiP && shouldReturnToWindow else { return }
            enteredViaAutoPiP = false
            player.togglePiP()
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

    private func openDialogueSearch() {
        dialogueSearchOpen = true
        dialogueFieldFocused = true
        guard dialogueCues.isEmpty, !dialogueLoading else { return }
        dialogueLoading = true
        let src = player.activeSubtitleSource()
        let path = player.liveTextMediaPath
        Task {
            let cues = await SubtitleCueIO.loadCues(mediaPath: path, subPath: src.path, subFFIndex: src.ffIndex)
            await MainActor.run {
                dialogueCues = cues
                dialogueLoading = false
            }
        }
    }

    private var filteredDialogueCues: [SubtitleCueItem] {
        let q = dialogueQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        return Array(dialogueCues.filter { $0.text.lowercased().contains(q) }.prefix(30))
    }

    private var dialogueSearchOverlay: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find a scene by dialogue…", text: $dialogueQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .medium))
                    .focused($dialogueFieldFocused)
                    .onSubmit {
                        if let first = filteredDialogueCues.first {
                            player.seek(to: max(0, first.start - 0.5))
                            dialogueSearchOpen = false
                        }
                    }
                if dialogueLoading { MavloLoader(size: 16) }
                if dialogueQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !player.aiRecapBusy {
                    Button {
                        dialogueSearchOpen = false
                        player.generateCatchMeUp()
                    } label: {
                        Label("Catch Me Up", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(usesNativeHUD ? Color.white : accent.foreground(in: colorScheme))
                    }
                    .buttonStyle(.plain)
                    .help("Spoiler-free recap up to your current timestamp")
                }
                Button { dialogueSearchOpen = false } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: Capsule())

            if !dialogueQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let matches = filteredDialogueCues
                VStack(alignment: .leading, spacing: 0) {
                    if matches.isEmpty {
                        Text(dialogueCues.isEmpty ? "No text subtitle track available to search." : "No matching lines found.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(14)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(matches.enumerated()), id: \.offset) { _, cue in
                                    Button {
                                        player.seek(to: max(0, cue.start - 0.5))
                                        dialogueSearchOpen = false
                                    } label: {
                                        HStack(alignment: .top, spacing: 10) {
                                            Text(clock(cue.start))
                                                .font(.caption.monospacedDigit().weight(.semibold))
                                                .foregroundStyle(usesNativeHUD ? Color.white : accent.foreground(in: colorScheme))
                                                .frame(width: 52, alignment: .leading)
                                            Text(cue.text.replacingOccurrences(of: "\n", with: " "))
                                                .font(.subheadline)
                                                .foregroundStyle(.white)
                                                .lineLimit(2)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                        .frame(maxHeight: 260)
                    }
                }
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
            }
            Spacer()
        }
        .frame(maxWidth: 460)
        .padding(.top, 76)
        .onExitCommand { dialogueSearchOpen = false }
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
                .buttonStyle(.glass(.clear))
                .controlSize(.large)
        }
    }

    private var chromecastOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "tv.and.mediabox")
                .font(.system(size: 44))
                .foregroundStyle(usesNativeHUD ? Color.white : accent.foreground(in: colorScheme))
            Text("Casting to \(player.chromecastDeviceName)")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            Button("Return to Mac") { player.exitChromecast() }
                .buttonStyle(.glass(.clear))
                .controlSize(.large)
                .padding(.top, 4)
        }
    }

    private var airPlayOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "airplayvideo")
                .font(.system(size: 44))
                .foregroundStyle(usesNativeHUD ? Color.white : accent.foreground(in: colorScheme))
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
                .buttonStyle(.glass(.clear))
                .controlSize(.large)
                .padding(.top, 4)
        }
    }

    private var loadingOverlay: some View {
        VStack(spacing: 16) {
            MavloLoader(size: 56)
            if let msg = player.preparingMessage, !msg.isEmpty {
                Text(msg)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.78))
            }
        }
        .allowsHitTesting(false)
    }

    private func secondarySubtitleOverlay(topInset: CGFloat, subColor: Color) -> some View {
        let rich = RichSubtitleParser.parse(
            plain: player.secondarySubtitleText,
            rawAss: player.secondarySubtitleRawAss,
            baseSize: max(18, CGFloat(subSize) * 0.84),
            baseColor: subColor.opacity(0.92),
            defaultItalic: false,
            fontDesign: resolvedSubFontDesign
        )
        return VStack {
            Text(rich)
                .multilineTextAlignment(.center)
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
    private func primarySubtitleOverlay(container: CGSize, videoFrame: CGRect, subtitleBottom: CGFloat,
                                        estimatedHeight: CGFloat, subColor: Color) -> some View {
        let cue = player.subtitleCueStyle.placed(mode: subPlacementMode, alwaysBottom: subAlwaysBottom)
        let hAlign: TextAlignment = {
            switch cue.alignment {
            case 1, 4, 7: return .leading
            case 3, 6, 9: return .trailing
            default: return .center
            }
        }()
        let richSub = RichSubtitleParser.parse(
            plain: player.subtitleText,
            rawAss: player.subtitleRawAss,
            baseSize: CGFloat(subSize),
            baseColor: subColor,
            defaultItalic: cue.italic,
            fontDesign: resolvedSubFontDesign
        )
        let nsAlign: NSTextAlignment = hAlign == .leading ? .left : (hAlign == .trailing ? .right : .center)
        let subtitleBody = Text(richSub)
            .multilineTextAlignment(hAlign)
            .shadow(color: .black.opacity(0.95), radius: 2.2, x: 0, y: 1.6)
            .shadow(color: .black.opacity(0.70), radius: 5.5, x: 0, y: 2.2)
            .padding(.horizontal, subBackdrop ? 14 : 6)
            .padding(.vertical, subBackdrop ? 7 : 2)
            .background(subBackdrop ? Color.black.opacity(0.58) : Color.clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                if player.paused {
                    PausedSubtitleLookupOverlay(text: player.subtitleText, fontSize: CGFloat(subSize), alignment: nsAlign)
                        .help("Click any word to Look Up / Translate")
                }
            }

        if let norm = cue.normPosition, videoFrame.width > 40, videoFrame.height > 40 {
            let maxW = min(container.width * 0.72, max(260, videoFrame.width * 0.72))
            let px = min(container.width - 80, max(80, videoFrame.minX + norm.x * videoFrame.width))
            let py = min(container.height - (isHUDShown ? 130 : 36), max(44, videoFrame.minY + norm.y * videoFrame.height))
            subtitleBody
                .frame(maxWidth: maxW)
                .position(x: px, y: py)
                .allowsHitTesting(player.paused)
        } else if let an = cue.alignment, an != 2 {
            let frameAlign: Alignment = {
                switch an {
                case 7: return .topLeading
                case 8: return .top
                case 9: return .topTrailing
                case 4: return .leading
                case 5: return .center
                case 6: return .trailing
                case 1: return .bottomLeading
                case 3: return .bottomTrailing
                default: return .bottom
                }
            }()
            let topPad = subPlacementMode == "speaker"
                ? max(24, videoFrame.minY + (player.secondarySubtitleText.isEmpty ? 20 : 88))
                : SubtitlePlacement.top(screenHeight: container.height, picture: videoFrame, height: estimatedHeight,
                                        percent: activeSubPosition, inPicture: subPlacementMode == "picture",
                                        hudVisible: isHUDShown, secondaryVisible: !player.secondarySubtitleText.isEmpty)
            let sidePad = max(44, videoFrame.minX + 28)
            subtitleBody
                .frame(maxWidth: min(container.width * 0.78, max(280, videoFrame.width * 0.80)), alignment: frameAlign)
                .padding(.top, (an >= 7) ? topPad : 0)
                .padding(.bottom, (an <= 3) ? subtitleBottom : 0)
                .padding(.horizontal, sidePad)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: frameAlign)
                .allowsHitTesting(player.paused)
        } else if subPlacementMode == "speaker", let pinned = pinnedPlacement {
            subtitleBody
                .multilineTextAlignment(pinned.textAlignment)
                .frame(maxWidth: pinned.maxWidth, alignment: pinned.frameAlignment)
                .position(pinned.center)
                .allowsHitTesting(player.paused)
        } else {
            VStack {
                Spacer()
                subtitleBody
                    .padding(.horizontal, 56)
                    .padding(.bottom, subtitleBottom)
            }
            .allowsHitTesting(player.paused)
        }
    }

    @ViewBuilder
    private func skipAndNextOverlay(bottomInset: CGFloat) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                VStack(alignment: .trailing, spacing: 10) {
                    if isHUDShown && player.canMarkWatched {
                        Button(action: player.markWatched) {
                            Label("Mark as watched", systemImage: "checkmark.circle")
                                .font(.callout.weight(.medium))
                                .padding(.horizontal, 6)
                                .frame(minHeight: 30)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.glass(.clear))
                        .buttonBorderShape(.capsule)
                        .opacity(0.72)
                        .transition(.opacity)
                    }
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
                    if autoplayNextEpisode, player.showNextEpisodePill, !nextCountdownDismissed, let next = player.nextEpisode {
                        LiquidActionPill(
                            label: "Next · \(next.episode != nil ? next.label : next.title)",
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
                .padding(.bottom, isHUDShown ? (usesFloatingControls ? 140 : 124) : max(28, bottomInset + 24))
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
                        .foregroundStyle(hudTint)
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
                                .foregroundStyle(hudTint)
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
        } else if !player.stingerBannerText.isEmpty && !player.inPiP {
            VStack {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(usesNativeHUD ? Color.white : accent.foreground(in: colorScheme))
                    Text("Stay tuned · \(player.stingerBannerText)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Button {
                        player.dismissStingerBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: Capsule())
                .padding(.top, 26)
                Spacer()
            }
            .transition(.move(edge: .top).combined(with: .opacity))
        } else if player.showSpecs, let diagnostics = player.playbackDiagnostics, !player.inPiP {
            VStack {
                PlaybackDiagnosticsCard(diagnostics: diagnostics, close: player.toggleSpecs)
                    .padding(.horizontal, 16)
                    .padding(.top, 24)
                Spacer(minLength: 0)
            }
        } else if player.reconnectingStream || !player.syncStatus.isEmpty || player.syncing {
            VStack {
                HStack(spacing: 8) {
                    if player.syncing || player.reconnectingStream { MavloLoader(size: 18) }
                    let status = player.reconnectingStream ? "Reconnecting to media server…"
                        : (player.syncStatus.isEmpty ? "Syncing subtitles…" : player.syncStatus)
                    Text(status)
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

    private func trackHUDHover(_ hovering: Bool) {
        controlsHovered = hovering
        if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
    }

    private func toolbarItemAvailable(_ item: PlaybackHUDItem) -> Bool {
        switch item {
        case .clip, .copyText: return player.film.url.isFileURL
        case .cast:
            return player.inChromecast || player.inDLNA || !player.chromecast.devices.isEmpty || !player.dlna.devices.isEmpty
        case .streamQuality: return player.supportsServerTranscode
        case .discMenu: return player.hasDiscMenu
        default: return true
        }
    }

    @ViewBuilder
    private func toolbarItem(_ item: PlaybackHUDItem) -> some View {
        switch item {
        case .airPlay:
            AirPlayRouteButton(engine: player.airPlay) { player.prepareAirPlay() }
                .frame(width: 36, height: 36)
                .glassEffect(.clear.interactive(), in: Circle())
                .help("AirPlay Video & Audio")
                .onHover(perform: trackHUDHover)
        case .clip, .cast, .watchTogether, .streamQuality:
            GlassIconMenuButton(systemImage: item.symbol, helpText: item.label, entries: { toolMenuEntries(item) },
                                onHoverChange: trackHUDHover, glass: .clear.interactive())
        default:
            Button { performToolbarItem(item) } label: {
                Group {
                    if item == .shazam && player.shazamBusy { MavloLoader(size: 18) }
                    else { hudSymbol(toolbarSymbol(item)) }
                }
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.glass(.clear)).buttonBorderShape(.circle).controlSize(.large).tint(nil)
            .disabled(item == .shazam && player.shazamBusy)
            .help(item.label)
            .accessibilityLabel(item.label)
            .onHover(perform: trackHUDHover)
        }
    }

    private func toolbarSymbol(_ item: PlaybackHUDItem) -> String {
        switch item {
        case .pin: return player.pinnedOnTop ? "pin.fill" : item.symbol
        case .info: return player.showSpecs ? "info.circle.fill" : item.symbol
        case .loop: return player.loopA == nil ? item.symbol : "repeat.1"
        default: return item.symbol
        }
    }

    private func performToolbarItem(_ item: PlaybackHUDItem) {
        switch item {
        case .pin: player.toggleAlwaysOnTop()
        case .dialogue:
            if dialogueSearchOpen { dialogueSearchOpen = false }
            else { openDialogueSearch() }
        case .info: player.toggleSpecs()
        case .screenshot: player.takeScreenshot()
        case .loop: player.cycleABLoop()
        case .bookmark: player.addBookmark()
        case .copyText: player.copyOnScreenText()
        case .shazam: player.identifySong()
        case .remote:
            player.startCouchRemote()
            couchRemoteSheetOpen = true
        case .discMenu: player.toggleDiscMenu()
        default: break
        }
    }

    private func toolMenuEntries(_ item: PlaybackHUDItem) -> [NativeMenuEntry] {
        switch item {
        case .clip:
            let hasRange = player.loopA != nil && player.loopB != nil
            var items: [NativeMenuEntry] = [
                .item(hasRange ? "Export A–B Clip" : "Export Last 15 Seconds", symbol: "scissors") {
                    player.exportClip()
                }
            ]
            if player.subsVisible && player.captions != "no" && !player.captions.isEmpty {
                items.append(.item("Export Clip with Subtitles", symbol: "captions.bubble") {
                    player.exportClipWithSubtitles()
                })
            }
            return items
        case .cast:
            var items = [NativeMenuEntry]()
            if player.inChromecast {
                items.append(.item("Stop Casting (\(player.chromecastDeviceName))", symbol: "tv.slash", destructive: true) {
                    player.exitChromecast()
                })
            } else if !player.chromecast.devices.isEmpty {
                let castEntries = player.chromecast.devices.map { dev in
                    NativeMenuEntry.item(dev.name, symbol: "tv.and.mediabox") { player.startChromecast(to: dev) }
                }
                items.append(.submenu("Cast to Chromecast", symbol: "tv.and.mediabox", entries: castEntries))
            }
            if player.inDLNA {
                items.append(.item("Stop TV Cast (\(player.dlnaDeviceName))", symbol: "tv.slash", destructive: true) {
                    player.exitDLNA()
                })
            } else if !player.dlna.devices.isEmpty {
                let dlnaEntries = player.dlna.devices.map { dev in
                    NativeMenuEntry.item(dev.name, symbol: "tv") { player.startDLNA(to: dev) }
                }
                items.append(.submenu("Cast to Smart TV (DLNA)", symbol: "tv", entries: dlnaEntries))
            }
            return items
        case .streamQuality:
            guard player.supportsServerTranscode else { return [] }
            return RemoteStreamQuality.allCases.map { quality in
                .item(quality.label, symbol: player.streamQuality == quality ? "checkmark" : nil) {
                    player.setStreamQuality(quality)
                }
            }
        case .watchTogether:
            var partyEntries = [NativeMenuEntry]()
            if player.watchParty.isActive {
                if !player.watchParty.hostAddress.isEmpty {
                    partyEntries.append(.item("Copy Address (\(player.watchParty.hostAddress))", symbol: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(player.watchParty.hostAddress, forType: .string)
                    })
                }
                partyEntries.append(.item("Leave Watch Party", symbol: "xmark.circle", destructive: true) {
                    player.watchParty.leave()
                })
            } else {
                partyEntries.append(.item("Host Watch Party", symbol: "antenna.radiowaves.left.and.right") {
                    player.startWatchPartyHost()
                })
                if !player.watchParty.discoveredRooms.isEmpty {
                    partyEntries.append(.separator)
                    for room in player.watchParty.discoveredRooms {
                        partyEntries.append(.item("Join \(room.name)", symbol: "person.2.wave.2") {
                            player.watchParty.join(endpoint: room.endpoint, label: room.name)
                        })
                    }
                }
                partyEntries.append(.separator)
                partyEntries.append(.item("Join by IP:Port…", symbol: "network") {
                    joinPartyAddress = ""
                    joinPartyOpen = true
                })
            }
            if player.sharePlay.isActive {
                partyEntries.insert(.item("End SharePlay (\(player.sharePlay.participantCount))", symbol: "shareplay.slash", destructive: true) {
                    player.sharePlay.leave()
                }, at: 0)
                partyEntries.insert(.separator, at: 1)
            } else {
                partyEntries.insert(.item("Start SharePlay…", symbol: "shareplay") {
                    player.startSharePlay()
                }, at: 0)
                partyEntries.insert(.separator, at: 1)
            }
            if player.canHostMovieStream {
                partyEntries.insert(.item("Share Original via SharePlay…", symbol: "shareplay") {
                    player.startOriginalMovieShare?()
                }, at: 0)
                partyEntries.insert(.item("Share on Local Network…", symbol: "play.rectangle.on.rectangle") {
                    player.movieStreamHostSheetOpen = true
                }, at: 1)
                partyEntries.insert(.separator, at: 2)
            }
            return partyEntries
        default:
            return [.item(item.label, symbol: toolbarSymbol(item)) { performToolbarItem(item) }]
        }
    }

    private func additionalPlaybackActions() -> [NativeMenuEntry] {
        let capture = overflowGroup("Capture & Text", symbol: "camera", items: [.screenshot, .clip, .copyText])
        let scenes = overflowGroup("Scenes", symbol: "bookmark", items: [.loop, .bookmark, .dialogue, .discMenu])
        let devices = overflowGroup("Devices & Watch Together", symbol: "tv", items: [.remote, .cast, .watchTogether, .streamQuality])
        let utility = overflowGroup("Playback Tools", symbol: "slider.horizontal.3", items: [.pin, .info, .shazam])
        let groups = [capture, scenes, devices, utility].compactMap { $0 }
        return groups + (groups.isEmpty ? [] : [.separator]) + [
            .item("Customize Playback Controls…", symbol: "slider.horizontal.3") {
                dismissPopovers()
                customizeHUDOpen = true
                showHUD()
            }
        ]
    }

    private func overflowGroup(_ title: String, symbol: String, items: [PlaybackHUDItem]) -> NativeMenuEntry? {
        let hidden = items.filter { !hudLayout.tools.contains($0) && toolbarItemAvailable($0) }
        let entries = hidden.flatMap { item -> [NativeMenuEntry] in
            let actions = toolMenuEntries(item)
            switch item {
            case .watchTogether, .clip:
                return [.submenu(item.label, symbol: item.symbol, entries: actions)]
            case .streamQuality:
                let current = player.serverDeliveryLabel ?? player.streamQuality.shortLabel
                return [.submenu("\(item.label) · \(current)", symbol: item.symbol, entries: actions)]
            default:
                return actions
            }
        }
        return entries.isEmpty ? nil : .submenu(title, symbol: symbol, entries: entries)
    }

    /// Pure native Apple Liquid Glass HUD wrapped in `GlassEffectContainer` without custom
    /// `.transition(.opacity)` overrides so macOS 26/27's real glass materialize/dissolve plays natively.
    private var hudOverlay: some View {
        GlassEffectContainer(spacing: 0) {
            if isHUDShown {
                ZStack {
                    VStack {
                        HStack(spacing: 10) {
                            Button { player.close() } label: {
                                Label("Close", systemImage: "xmark")
                                    .font(.callout.weight(.medium))
                                    .padding(.horizontal, 4)
                                    .frame(minHeight: 24)
                            }
                            .buttonStyle(.glass(.clear)).buttonBorderShape(.capsule).controlSize(.large).tint(nil)
                            .help("Close")
                            .onHover { hovering in
                                controlsHovered = hovering
                                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
                            }
                            Spacer()
                            ForEach(hudLayout.tools) { item in
                                if toolbarItemAvailable(item) { toolbarItem(item) }
                            }
                            GlassIconMenuButton(systemImage: "ellipsis.circle", helpText: "More Playback Controls",
                                                entries: additionalPlaybackActions,
                                                onHoverChange: trackHUDHover, glass: .clear.interactive())
                        }
                        Spacer()
                        controls
                    }
                    .padding(24).padding(.top, 20)
                    if usesFloatingControls && player.ready {
                        HStack(spacing: 36) {
                            hudSkipButton(.backTen, floating: true)
                            centerPlaybackButton
                            hudSkipButton(.forwardTen, floating: true)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                        .onHover(perform: trackHUDHover)
                    }
                }
            }
        }
        .animation(.smooth(duration: 0.28), value: isHUDShown)
    }

    private var centerPlaybackButton: some View {
        Button { player.togglePlayPause() } label: {
            Image(systemName: player.paused ? "play.fill" : "pause.fill")
                .font(.system(size: 39, weight: .semibold))
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(width: 99, height: 99)
                .contentShape(Circle())
                .glassEffect(.clear.interactive(), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player.paused ? "Play" : "Pause")
        .onHover(perform: trackHUDHover)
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
            let subLuma = baseSubWhite * player.hdrSubtitleDimScale
            let subColor: Color = {
                switch subColorPreset {
                case "yellow": return Color(red: 0.98 * subLuma, green: 0.86 * subLuma, blue: 0.42 * subLuma)
                case "ivory": return Color(red: 0.95 * subLuma, green: 0.93 * subLuma, blue: 0.88 * subLuma)
                default: return Color(white: subLuma)
                }
            }()

            ZStack {
                Color.black.ignoresSafeArea()

                MovieSurface(surface: player.surface, inPiP: player.inPiP)
                    .ignoresSafeArea()
                    .opacity(player.ready && !player.inAirPlayVideo && !player.inChromecast && !player.inDLNA ? 1 : 0)
                    .animation(.easeOut(duration: 0.22), value: player.ready)
                if player.nativeAppleHDRActive && !player.inPiP && !player.inAirPlayVideo && !player.inChromecast && !player.inDLNA {
                    NativeHDRSurface(
                        engine: player.nativeHDR,
                        cropInsets: player.cropInsets,
                        sourceSize: CGSize(width: player.cropWidth, height: player.cropHeight),
                        videoAspect: player.videoAspect,
                        fillFrame: player.fillFrame,
                        ambientEnabled: player.ambientEnabled
                    )
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                }

                if !player.inPiP && !player.inAirPlayVideo && !player.inChromecast && !player.inDLNA {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            switch playbackDoubleClick {
                            case .fullScreen: performPlaybackAction(.fullScreen)
                            case .pictureInPicture: performPlaybackAction(.pictureInPicture)
                            case .playPause: performPlaybackAction(.playPause)
                            case .disabled: break
                            }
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
                                    guard !pinchHandled, trackpadPinch != .disabled,
                                          value.magnification > 1.18 || value.magnification < 0.85 else { return }
                                    pinchHandled = true
                                    switch trackpadPinch {
                                    case .pictureZoom: player.setFillFrame(value.magnification > 1)
                                    case .fullScreen: performPlaybackAction(.fullScreen)
                                    case .disabled: break
                                    }
                                }
                                .onEnded { _ in pinchHandled = false }
                        )
                }

                if player.paused && player.ready && !player.inPiP && !player.inAirPlayVideo && !player.inChromecast && !player.inDLNA && player.film.url.isFileURL && vFrame.width > 60 && vFrame.height > 60 {
                    PausedLiveTextOverlay(
                        mediaPath: player.liveTextMediaPath,
                        time: player.time,
                        cropInsets: player.cropInsets
                    )
                    .frame(width: vFrame.width, height: vFrame.height)
                    .position(x: vFrame.midX, y: vFrame.midY)
                }

                if player.inPiP {
                    Color.black.ignoresSafeArea()
                    pipOverlay
                } else if player.inAirPlayVideo {
                    airPlayOverlay
                } else if player.inChromecast {
                    chromecastOverlay
                } else if player.inDLNA {
                    VStack(spacing: 14) {
                        Image(systemName: "tv")
                            .font(.system(size: 46, weight: .light))
                            .foregroundStyle(usesNativeHUD ? Color.white : accent.foreground(in: colorScheme))
                        Text("Casting to \(player.dlnaDeviceName)")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                        Button("Return to Mac") { player.exitDLNA() }
                            .buttonStyle(.borderedProminent)
                            .tint(usesNativeHUD ? .white : accent.color)
                            .foregroundStyle(.black)
                    }
                } else if !player.ready {
                    loadingOverlay
                }

                if !player.inPiP && !player.inAirPlayVideo && !player.inChromecast && !player.inDLNA && !player.secondarySubtitleText.isEmpty {
                    secondarySubtitleOverlay(topInset: vFrame.minY, subColor: subColor)
                }

                if !player.inPiP && !player.inAirPlayVideo && !player.inChromecast && !player.inDLNA && !player.subtitleText.isEmpty {
                    primarySubtitleOverlay(container: geo.size, videoFrame: vFrame, subtitleBottom: subtitleBottom,
                                           estimatedHeight: estimatedHeight, subColor: subColor)
                }

                if player.ready && !player.inPiP {
                    skipAndNextOverlay(bottomInset: bottomInset)
                }

                topStatusOverlay
                if dialogueSearchOpen {
                    dialogueSearchOverlay.zIndex(5)
                }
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
        .environment(\.nativePlaybackHUD, usesNativeHUD)
        .preferredColorScheme(.dark)
        .dropDestination(for: URL.self) { urls, _ in
            let audioExts: Set<String> = ["mka", "ac3", "eac3", "dts", "flac", "aac", "m4a", "mp3", "opus", "wav", "ogg"]
            let subExts: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "idx", "sup"]
            for u in urls where u.isFileURL {
                let ext = u.pathExtension.lowercased()
                if audioExts.contains(ext) { player.loadExternalAudio(u); return true }
                if subExts.contains(ext) { player.loadExternalSubtitle(u); return true }
            }
            return false
        }
        .translationTask(translationConfig) { session in
            let target = pendingTranslationTarget
            let dual = pendingTranslationDual
            await player.performOfflineTranslation(session: session, targetCode: target, asDual: dual)
            await MainActor.run { translationConfig = nil }
        }
        .alert("Save Subtitle Style", isPresented: $saveSubtitlePresetOpen) {
            TextField("Name", text: $subtitlePresetName)
            Button("Save") { saveCurrentSubtitlePreset() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Could Not Save Subtitle Style", isPresented: $subtitlePresetError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Use a unique name, up to 60 characters. You can save up to 40 styles.")
        }
        .alert("Join Watch Party", isPresented: $joinPartyOpen) {
            TextField("Host IP:Port (e.g. 192.168.1.12:54321)", text: $joinPartyAddress)
            Button("Join") { player.watchParty.join(address: joinPartyAddress) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Open the same video on both Macs and enter the host's local or Tailscale IP:Port.")
        }
        .sheet(isPresented: $player.movieStreamHostSheetOpen) {
            MovieStreamHostView(host: player.movieStreamHost) { address in
                await player.startMovieStream(address: address)
            }
            .tint(hudTint)
        }
        .sheet(isPresented: $customizeHUDOpen, onDismiss: showHUD) {
            PlaybackHUDSettings().tint(hudTint)
        }
        .sheet(isPresented: $eqSheetOpen) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("10-Band Equalizer", systemImage: "slider.vertical.3")
                            .font(.title3.bold())
                            .foregroundStyle(usesNativeHUD ? Color.white : accent.foreground(in: colorScheme))
                        Text(player.currentAudioDeviceName.isEmpty ? "Saved per output device" : "Saved for \(player.currentAudioDeviceName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Menu("Presets") {
                        ForEach(GraphicEQStore.presets, id: \.name) { preset in
                            Button(preset.name) {
                                player.applyEQPreset(preset.bands, name: preset.name)
                            }
                        }
                    }
                    .controlSize(.small)
                    Button("Done") { eqSheetOpen = false }
                        .keyboardShortcut(.cancelAction)
                }

                VStack(spacing: 7) {
                    ForEach(0..<10, id: \.self) { idx in
                        HStack(spacing: 10) {
                            Text(GraphicEQStore.labels[idx])
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 34, alignment: .trailing)
                            LiquidSlider(
                                value: Binding(
                                    get: { player.eqBands[idx] },
                                    set: { player.setEQBand(idx, gain: $0) }
                                ),
                                range: -12...12,
                                step: 0.5,
                                stops: [0],
                                trackHeight: 4, accessibilityTitle: GraphicEQStore.labels[idx] + " equalizer", accessibilityUnit: " dB"
                            )
                            Text(String(format: "%+.1f", player.eqBands[idx]))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(abs(player.eqBands[idx]) >= 0.1 ? accent.foreground(in: colorScheme) : .secondary)
                                .frame(width: 38, alignment: .trailing)
                        }
                    }
                }
            }
            .padding(20)
            .frame(width: 440)
            .preferredColorScheme(.dark)
            .tint(hudTint)
        }
        .sheet(isPresented: $couchRemoteSheetOpen) {
            CouchRemoteSheet(remote: player.couchRemote) {
                couchRemoteSheetOpen = false
            }
        }
        .sheet(isPresented: $player.showRecapSheet) {
            let bulletLines: [String] = player.aiRecapText
                .split(whereSeparator: \.isNewline)
                .map { raw in
                    var line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    line = line.replacingOccurrences(of: #"^(?:[-*•]+|\d+[.)])\s+"#, with: "", options: .regularExpression)
                    return line
                }
                .filter { !$0.isEmpty }
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("Catch Me Up", systemImage: "sparkles")
                        .font(.title3.bold())
                        .foregroundStyle(usesNativeHUD ? Color.white : accent.foreground(in: colorScheme))
                    Text("Spoiler-Free")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.08), in: Capsule())
                    Spacer()
                    Button("Done") { player.showRecapSheet = false }
                        .keyboardShortcut(.cancelAction)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if bulletLines.count <= 1 {
                            let recapText = bulletLines.first ?? player.aiRecapText
                            let recapAttr = (try? AttributedString(markdown: recapText)) ?? AttributedString(recapText)
                            Text(recapAttr)
                                .font(.body)
                                .lineSpacing(4)
                                .foregroundStyle(.white.opacity(0.92))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        } else {
                            ForEach(Array(bulletLines.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .top, spacing: 10) {
                                    Circle()
                                        .fill(accent.color)
                                        .frame(width: 6, height: 6)
                                        .padding(.top, 7)
                                    Text((try? AttributedString(markdown: item)) ?? AttributedString(item))
                                        .font(.body)
                                        .lineSpacing(3.5)
                                        .foregroundStyle(.white.opacity(0.92))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .padding(22)
            .frame(width: 480, height: 290)
            .preferredColorScheme(.dark)
            .tint(hudTint)
            .onAppear { dialogueSearchOpen = false }
        }
        .focusable().focusEffectDisabled().focused($focused)
        .transaction { if reduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)) { _ in
            voiceOver = NSWorkspace.shared.isVoiceOverEnabled
            if persistentControls { showHUD() }
        }
        .onChange(of: keepPlaybackControlsVisible) { _, _ in showHUD() }
        .onContinuousHover { phase in
            if case .active(let point) = phase {
                if let prev = lastCursor {
                    let moved = hypot(point.x - prev.x, point.y - prev.y)
                    if moved > 4 || (!isHUDShown && moved > 0) { showHUD() }
                }
                lastCursor = point
            }
        }
        .onChange(of: player.paused) { _, _ in
            showHUD()
            updateNextCountdown()
        }
        .onChange(of: player.inPiP) { _, active in
            if !active {
                enteredViaAutoPiP = false
                autoPiPDismissed = true
            }
        }
        .onChange(of: player.subtitleText) { _, _ in
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: subAlwaysBottom) { _, _ in player.syncPiPSubtitle() }
        .onChange(of: subPlacementMode) { _, _ in
            player.updateSpeakerTracking()
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: activeSubPosition) { _, _ in
            player.syncPiPSubtitle()
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: subSize) { _, _ in
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: cleanSDHSubs) { _, _ in
            player.refreshSDHSubtitleCleaning()
        }
        .onChange(of: globalSubPosScreen) { _, newVal in
            if abs(player.subPosScreen - newVal) >= 0.5 {
                player.subPosScreen = newVal
                refreshPinnedPlacement(forceRelock: true)
            }
        }
        .onChange(of: globalSubKey) { _, _ in
            player.reloadGlobalSubtitleStyleIfUnset()
        }
        .onChange(of: liveAudioKey) { _, _ in
            player.refreshLiveAudioSettings()
        }
        .onChange(of: liveDisplayKey) { _, _ in
            player.updateDisplayEffects()
        }
        .onChange(of: displayPresets) { _, _ in
            player.updateDisplayEffects()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { note in
            if note.object as? NSWindow === player.mainWindow {
                player.updateDisplayEffects()
            }
        }
        .onChange(of: disableAmbient) { _, off in
            player.ambientEnabled = !off
            player.updateAmbient(brightness: ambientBrightness, spread: ambientSpread)
        }
        .onChange(of: ambientBrightness) { _, val in
            player.updateAmbient(brightness: val, spread: ambientSpread)
        }
        .onChange(of: ambientSpread) { _, val in
            player.updateAmbient(brightness: ambientBrightness, spread: val)
        }
        .onChange(of: autoplayNextEpisode) { _, _ in updateNextCountdown() }
        .onChange(of: player.nextEpisode?.id) { _, _ in updateNextCountdown() }
        .onChange(of: player.showNextEpisodePill) { _, _ in updateNextCountdown() }
        .onChange(of: audioOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onChange(of: subOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onChange(of: volumeOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onChange(of: ambientOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onChange(of: chaptersOpen) { _, open in if !open { popoverHovered = false; scheduleAutoHide() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { note in
            guard let window = note.object as? NSWindow, window === (player.surface.window ?? player.mainWindow) else { return }
            backgroundSince = nil
            fullScreenTransitioning = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { note in
            guard let window = note.object as? NSWindow, window === (player.surface.window ?? player.mainWindow) else { return }
            backgroundSince = nil
            fullScreenTransitioning = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            if let window = note.object as? NSWindow, window === (player.surface.window ?? player.mainWindow) {
                playbackWindowIsFullScreen = true
            }
            else { return }
            backgroundSince = nil
            fullScreenTransitioning = false
            player.updateDisplayEffects()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if let window = note.object as? NSWindow, window === (player.surface.window ?? player.mainWindow) {
                playbackWindowIsFullScreen = false
            }
            else { return }
            backgroundSince = nil
            fullScreenTransitioning = false
            player.updateDisplayEffects()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            evaluateAutoPiP()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            evaluateAutoPiP()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in
            evaluateAutoPiP()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if note.object as? NSWindow === player.mainWindow { evaluateAutoPiP() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if note.object as? NSWindow === player.mainWindow {
                endPlayPauseHold(toggleOnTap: false)
                finishTrackpadScrub(commit: false)
            }
        }
        .task {
            focused = true
            scheduleAutoHide()
            player.watchParty.startDiscovery()
            player.chromecast.startDiscovery()
                player.dlna.startDiscovery()
            if autoPiPTask == nil {
                autoPiPTask = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { break }
                        evaluateAutoPiP()
                    }
                }
            }
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
                    let consumed = MainActor.assumeIsolated { handlePlaybackKey(event) }
                    return consumed ? nil : event
                }
            }
            if scrollMonitor == nil {
                scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                    let consumed = MainActor.assumeIsolated { handlePlaybackScroll(event) }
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
            endPlayPauseHold(toggleOnTap: false)
            finishTrackpadScrub(commit: false)
            if let monitor = scrollMonitor {
                NSEvent.removeMonitor(monitor)
                scrollMonitor = nil
            }
            autoPiPTask?.cancel()
            autoPiPTask = nil
            backgroundSince = nil
            hideTask?.cancel()
            countdownTask?.cancel()
            setCursorHidden(false)
            player.close()
        }
    }
}


private extension View {
    func playbackTransportTarget(width: CGFloat = PlaybackHUDLayout.transportButtonWidth) -> some View {
        frame(width: width, height: 36)
            .contentShape(Rectangle())
    }
}
