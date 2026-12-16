import AVFoundation
import AVKit
import CloudKit
import CoreAudio
import CoreMedia
import Foundation
import NetFS
import Security
import SwiftUI

// MARK: - 1. Preferred Language Dropdown Catalog (Human Name -> ISO 639-2 / 639-1 Acronyms)

/// Maps clean human-readable language names in Settings to the exact ISO 639-2/639-1 codes
/// understood by libmpv (`alang` / `slang`), OpenSubtitles, and embedded MKV/MP4 tracks.
struct PreferredLanguage: Identifiable, Hashable, Sendable {
    let name: String
    let codes: String
    var id: String { codes }

    static let all: [PreferredLanguage] = [
        PreferredLanguage(name: "English", codes: "eng,en"),
        PreferredLanguage(name: "Spanish", codes: "spa,es,es-419"),
        PreferredLanguage(name: "French", codes: "fre,fra,fr"),
        PreferredLanguage(name: "German", codes: "ger,deu,de"),
        PreferredLanguage(name: "Italian", codes: "ita,it"),
        PreferredLanguage(name: "Portuguese", codes: "por,pt,pt-br"),
        PreferredLanguage(name: "Japanese", codes: "jpn,ja"),
        PreferredLanguage(name: "Korean", codes: "kor,ko"),
        PreferredLanguage(name: "Chinese", codes: "chi,zho,zh"),
        PreferredLanguage(name: "Hindi", codes: "hin,hi"),
        PreferredLanguage(name: "Malayalam", codes: "mal,ml"),
        PreferredLanguage(name: "Tamil", codes: "tam,ta"),
        PreferredLanguage(name: "Telugu", codes: "tel,te"),
        PreferredLanguage(name: "Arabic", codes: "ara,ar"),
        PreferredLanguage(name: "Russian", codes: "rus,ru"),
        PreferredLanguage(name: "Dutch", codes: "dut,nld,nl"),
        PreferredLanguage(name: "Swedish", codes: "swe,sv"),
        PreferredLanguage(name: "Norwegian", codes: "nor,nob,no"),
        PreferredLanguage(name: "Danish", codes: "dan,da"),
        PreferredLanguage(name: "Finnish", codes: "fin,fi"),
        PreferredLanguage(name: "Polish", codes: "pol,pl"),
        PreferredLanguage(name: "Turkish", codes: "tur,tr"),
        PreferredLanguage(name: "Thai", codes: "tha,th"),
        PreferredLanguage(name: "Vietnamese", codes: "vie,vi"),
        PreferredLanguage(name: "Indonesian", codes: "ind,id"),
        PreferredLanguage(name: "Original / Auto", codes: "auto")
    ]

    /// Maps any stored setting string (including legacy manual text like "en" or "es") onto a valid picker tag.
    static func normalizedTag(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "auto" { return "auto" }
        if all.contains(where: { $0.codes == trimmed }) { return trimmed }
        let tokens = trimmed
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " })
            .map(String.init)
        for item in all where item.codes != "auto" {
            let itemTokens = Set(item.codes.split(separator: ",").map(String.init))
            if tokens.contains(where: { itemTokens.contains($0) }) || tokens.contains(item.name.lowercased()) {
                return item.codes
            }
        }
        return "eng,en"
    }

    static func displayName(for raw: String) -> String {
        let tag = normalizedTag(for: raw)
        return all.first(where: { $0.codes == tag })?.name ?? "English"
    }
}

// MARK: - 2. Blu-ray BDMV Folder & Binary .mpls Playlist / Chapter Parser

struct BluRayTitle: Identifiable, Hashable, Codable, Sendable {
    let id: String             // e.g. "00800"
    let playlistNumber: Int
    let name: String           // e.g. "Main Feature · 2h 18m"
    let duration: Double
    let streamPaths: [String]  // Ordered resolved .m2ts paths in BDMV/STREAM
    let chapters: [Double]     // Chapter start times in seconds
    let isMainFeature: Bool
}

/// Pure Swift parser for Blu-ray Disc `BDMV/PLAYLIST/*.mpls` binary playlists.
/// Collapses an entire BDMV folder into a single clean library title while preserving
/// Main Feature, Director's Cut / Alternate Editions, Bonus Titles, and exact 45 kHz chapters.
enum BluRayParser {
    private static func readUInt16BE(_ data: Data, at offset: Int) -> Int? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        return (Int(data[offset]) << 8) | Int(data[offset + 1])
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        return (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    /// Returns true if `dir` is a Blu-ray disc root containing `BDMV/PLAYLIST` and `BDMV/STREAM`.
    static func bdmvDirectory(in root: URL) -> URL? {
        let fm = FileManager.default
        let direct = root.appendingPathComponent("BDMV", isDirectory: true)
        let candidate = root.lastPathComponent.uppercased() == "BDMV" ? root : direct
        let playlistDir = candidate.appendingPathComponent("PLAYLIST", isDirectory: true)
        let streamDir = candidate.appendingPathComponent("STREAM", isDirectory: true)
        var isP: ObjCBool = false
        var isS: ObjCBool = false
        if fm.fileExists(atPath: playlistDir.path, isDirectory: &isP), isP.boolValue,
           fm.fileExists(atPath: streamDir.path, isDirectory: &isS), isS.boolValue {
            return candidate
        }
        return nil
    }

    /// Parses all valid `.mpls` playlists inside a BDMV folder and ranks the Main Feature first.
    static func parseDisc(at root: URL) -> [BluRayTitle] {
        guard let bdmv = bdmvDirectory(in: root) else { return [] }
        let playlistDir = bdmv.appendingPathComponent("PLAYLIST", isDirectory: true)
        let streamDir = bdmv.appendingPathComponent("STREAM", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: playlistDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var rawTitles = [(num: Int, id: String, duration: Double, streams: [String], chapters: [Double])]()
        var seenSignatures = Set<String>()

        for file in files where file.pathExtension.lowercased() == "mpls" {
            guard let data = try? Data(contentsOf: file), data.count >= 58 else { continue }
            guard let magic = String(data: data[0..<4], encoding: .ascii), magic == "MPLS" else { continue }
            guard let playListStart = readUInt32BE(data, at: 8).map(Int.init),
                  let marksStart = readUInt32BE(data, at: 12).map(Int.init),
                  playListStart > 0, playListStart + 10 <= data.count else { continue }

            guard let itemCount = readUInt16BE(data, at: playListStart + 6), itemCount > 0 else { continue }
            var cursor = playListStart + 10
            var streams = [String]()
            var itemInTimes = [UInt32]()
            var itemOffsets = [Double]()
            var totalDuration = 0.0

            for _ in 0..<itemCount {
                guard let itemLen = readUInt16BE(data, at: cursor),
                      cursor + 2 + itemLen <= data.count,
                      itemLen >= 22 else { break }
                let itemBase = cursor + 2
                let clipName = String(data: data[itemBase..<(itemBase + 5)], encoding: .ascii) ?? ""
                let inTime = readUInt32BE(data, at: itemBase + 14) ?? 0
                let outTime = readUInt32BE(data, at: itemBase + 18) ?? 0
                let clipDur = outTime > inTime ? Double(outTime - inTime) / 45000.0 : 0.0

                let m2ts = streamDir.appendingPathComponent("\(clipName).m2ts")
                if FileManager.default.fileExists(atPath: m2ts.path) {
                    streams.append(m2ts.path)
                }
                itemInTimes.append(inTime)
                itemOffsets.append(totalDuration)
                totalDuration += clipDur
                cursor += 2 + itemLen
            }

            guard !streams.isEmpty, totalDuration >= 30.0 else { continue }
            let signature = streams.joined(separator: "|")
            guard seenSignatures.insert(signature).inserted else { continue }

            // Parse PlayListMarks (exact chapter entry marks at 45 kHz).
            var chapters = [Double]()
            if marksStart > 0, marksStart + 6 <= data.count,
               let markCount = readUInt16BE(data, at: marksStart + 4) {
                var mCursor = marksStart + 6
                for _ in 0..<markCount {
                    guard mCursor + 14 <= data.count else { break }
                    let markType = data[mCursor + 1]
                    let refItem = readUInt16BE(data, at: mCursor + 2) ?? 0
                    let markTS = readUInt32BE(data, at: mCursor + 4) ?? 0
                    if markType == 1, refItem < itemInTimes.count {
                        let rel = markTS >= itemInTimes[refItem]
                            ? Double(markTS - itemInTimes[refItem]) / 45000.0
                            : 0.0
                        let absTime = itemOffsets[refItem] + rel
                        if chapters.isEmpty || absTime > (chapters.last ?? 0) + 1.0 {
                            chapters.append(absTime)
                        }
                    }
                    mCursor += 14
                }
            }

            let id = file.deletingPathExtension().lastPathComponent
            let num = Int(id) ?? 0
            rawTitles.append((num, id, totalDuration, streams, chapters))
        }

        // Sort longest duration first; the longest title (> 25 min) is the Main Feature.
        let sorted = rawTitles.sorted { a, b in
            if abs(a.duration - b.duration) > 5.0 { return a.duration > b.duration }
            return a.num < b.num
        }

        func formatDur(_ sec: Double) -> String {
            let mins = max(1, Int((sec / 60.0).rounded()))
            let h = mins / 60
            let m = mins % 60
            return h > 0 ? "\(h)h \(m)m" : "\(m)m"
        }

        return sorted.enumerated().map { idx, item in
            let isMain = (idx == 0)
            let label: String
            if isMain {
                label = "Main Feature · \(formatDur(item.duration))"
            } else if let firstDur = sorted.first?.duration, item.duration >= firstDur * 0.85 {
                label = "Alternate Cut #\(idx + 1) · \(formatDur(item.duration))"
            } else {
                label = "Title #\(item.id) · \(formatDur(item.duration))"
            }
            return BluRayTitle(
                id: item.id,
                playlistNumber: item.num,
                name: label,
                duration: item.duration,
                streamPaths: item.streams,
                chapters: item.chapters,
                isMainFeature: isMain
            )
        }
    }
}

// MARK: - 3. Native macOS SMB Share Mounter (NetFS)

/// Mounts `smb://server/share` network shares natively through macOS NetFS into `/Volumes/...`
/// so movies, TV shows, and Blu-ray BDMV folders on a NAS stream directly with zero extra setup.
enum SMBMountHelper {
    static func mount(rawURL: String, credentials: String) async -> URL? {
        var normalized = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.lowercased().hasPrefix("smb://") {
            normalized = "smb://" + normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        guard let url = URL(string: normalized) else { return nil }

        let creds = credentials.trimmingCharacters(in: .whitespacesAndNewlines)
        var user: String?
        var pass: String?
        if !creds.isEmpty {
            let parts = creds.split(separator: ":", maxSplits: 1).map(String.init)
            user = parts.first
            pass = parts.count > 1 ? parts[1] : ""
        }

        return await Task.detached(priority: .utility) { () -> URL? in
            var mountPoints: Unmanaged<CFArray>?
            let openOpts = NSMutableDictionary()
            let mountOpts = NSMutableDictionary()
            mountOpts[kNetFSSoftMountKey as String] = true
            mountOpts[kNetFSAllowSubMountsKey as String] = true
            if user == nil {
                openOpts[kNetFSUseGuestKey as String] = true
            }

            let status = NetFSMountURLSync(
                url as CFURL,
                nil,
                user as CFString?,
                pass as CFString?,
                openOpts as CFMutableDictionary,
                mountOpts as CFMutableDictionary,
                &mountPoints
            )
            guard status == 0,
                  let paths = mountPoints?.takeRetainedValue() as? [String],
                  let first = paths.first else {
                return nil
            }
            return URL(fileURLWithPath: first, isDirectory: true)
        }.value
    }
}

// MARK: - 4. Dynamic HDR10+ (SMPTE ST 2094-40) & Dolby Vision Profile 5/7/8 RPU Analyzer

struct DynamicHDRScenePoint: Sendable {
    let time: Double
    let maxNits: Double
    let avgNits: Double
}

struct DynamicHDRProfile: Sendable {
    let dvProfile: Int?          // 5, 7, 8, etc.
    let hasDV_RPU: Bool
    let hasHDR10Plus: Bool
    let minLuma: Double
    let maxLuma: Double
    let maxCLL: Double?
    let maxFALL: Double?

    var badgeLabel: String? {
        if let p = dvProfile {
            if hasDV_RPU { return "Dolby Vision P\(p) RPU" }
            return "Dolby Vision P\(p)"
        }
        if hasHDR10Plus { return "HDR10+ Dynamic" }
        return nil
    }
}

/// Inspects HDR10+ (SMPTE ST 2094-40), Dolby Vision Profile 5/7/8 RPU, and Mastering Display / MaxCLL
/// side-data via `ffprobe` and builds a lightweight scene luminance timeline to drive live
/// `CAEDRMetadata` and Metal dynamic luminance adaptation.
actor DynamicHDRAnalyzer {
    static let shared = DynamicHDRAnalyzer()

    private struct ProbeStreamResponse: Decodable {
        struct SideData: Decodable {
            let side_data_type: String?
            let dv_profile: Int?
            let rpu_present_flag: Int?
            let min_luminance: String?
            let max_luminance: String?
            let max_content: Double?
            let max_average: Double?
        }
        struct Stream: Decodable {
            let side_data_list: [SideData]?
        }
        let streams: [Stream]?
    }

    private func parseRational(_ raw: String?) -> Double? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "/")
        if parts.count == 2, let n = Double(parts[0]), let d = Double(parts[1]), d > 0 {
            return n / d
        }
        return Double(raw)
    }

    func inspectStaticMetadata(mediaPath: String) async -> DynamicHDRProfile? {
        guard FileManager.default.fileExists(atPath: mediaPath) else { return nil }
        return await Task.detached(priority: .utility) { () -> DynamicHDRProfile? in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
            task.qualityOfService = .utility
            task.arguments = [
                "-v", "error", "-select_streams", "v:0",
                "-show_entries", "stream=side_data_list",
                "-of", "json", mediaPath
            ]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0,
                  let decoded = try? JSONDecoder().decode(ProbeStreamResponse.self, from: data),
                  let sideData = decoded.streams?.first?.side_data_list else { return nil }

            var dvProfile: Int?
            var hasRPU = false
            var hasHDR10Plus = false
            var minLuma = 0.005
            var maxLuma = 1000.0
            var maxCLL: Double?
            var maxFALL: Double?

            for item in sideData {
                let kind = (item.side_data_type ?? "").lowercased()
                if kind.contains("dovi") || kind.contains("dolby vision") {
                    if let p = item.dv_profile { dvProfile = p }
                    if (item.rpu_present_flag ?? 0) != 0 { hasRPU = true }
                } else if kind.contains("2094-40") || kind.contains("hdr10+") {
                    hasHDR10Plus = true
                } else if kind.contains("mastering display") {
                    if let mn = self.parseRational(item.min_luminance), mn >= 0 { minLuma = mn }
                    if let mx = self.parseRational(item.max_luminance), mx >= 100 { maxLuma = mx }
                } else if kind.contains("content light level") {
                    if let cll = item.max_content, cll > 0 { maxCLL = cll }
                    if let fall = item.max_average, fall > 0 { maxFALL = fall }
                }
            }

            // Probe first keyframe to catch stream-level HDR10+ / DV RPU carried only in frame side-data.
            if !hasHDR10Plus && !hasRPU {
                let fTask = Process()
                fTask.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
                fTask.qualityOfService = .utility
                fTask.arguments = [
                    "-v", "error", "-select_streams", "v:0",
                    "-read_intervals", "%+#2",
                    "-show_entries", "frame=side_data_list",
                    "-of", "default=noprint_wrappers=1", mediaPath
                ]
                let fPipe = Pipe()
                fTask.standardOutput = fPipe
                fTask.standardError = FileHandle.nullDevice
                if (try? fTask.run()) != nil {
                    let fData = fPipe.fileHandleForReading.readDataToEndOfFile()
                    fTask.waitUntilExit()
                    if let text = String(data: fData, encoding: .utf8)?.lowercased() {
                        if text.contains("2094-40") || text.contains("dynamic hdr") { hasHDR10Plus = true }
                        if text.contains("dolby vision rpu") { hasRPU = true }
                    }
                }
            }

            return DynamicHDRProfile(
                dvProfile: dvProfile,
                hasDV_RPU: hasRPU,
                hasHDR10Plus: hasHDR10Plus,
                minLuma: minLuma,
                maxLuma: maxLuma,
                maxCLL: maxCLL,
                maxFALL: maxFALL
            )
        }.value
    }

    /// Samples dynamic luminance peaks across the movie when HDR10+ or DV RPU is present
    /// so `Playback` can update `CAEDRMetadata` and Metal scene gain per scene.
    func extractSceneTimeline(mediaPath: String, duration: Double, baseMaxLuma: Double) async -> [DynamicHDRScenePoint] {
        guard FileManager.default.fileExists(atPath: mediaPath), duration > 30 else { return [] }
        return await Task.detached(priority: .background) { () -> [DynamicHDRScenePoint] in
            let sampleCount = min(48, max(12, Int(duration / 120.0)))
            var points = [DynamicHDRScenePoint]()
            points.reserveCapacity(sampleCount)

            for idx in 0..<sampleCount {
                if Task.isCancelled { break }
                let t = duration * (Double(idx) + 0.5) / Double(sampleCount)
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
                task.qualityOfService = .background
                task.arguments = [
                    "-v", "error", "-select_streams", "v:0",
                    "-read_intervals", String(format: "%.1f%%+#1", t),
                    "-show_entries", "frame=best_effort_timestamp_time:frame_side_data",
                    "-of", "default=noprint_wrappers=1", mediaPath
                ]
                let pipe = Pipe()
                task.standardOutput = pipe
                task.standardError = FileHandle.nullDevice
                do { try task.run() } catch { continue }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                guard task.terminationStatus == 0,
                      let text = String(data: data, encoding: .utf8) else { continue }

                var sceneMax: Double?
                var sceneAvg: Double?
                for rawLine in text.split(whereSeparator: \.isNewline) {
                    let line = rawLine.trimmingCharacters(in: .whitespaces).lowercased()
                    if line.hasPrefix("maxscl=") || line.hasPrefix("max_pq=") {
                        if let val = self.parseRational(String(line.split(separator: "=").last ?? "")), val > 0 {
                            // PQ 12-bit code (0..4095) or direct nit value.
                            let nits = line.hasPrefix("max_pq=") ? self.pqCodeToNits(val / 4095.0) : (val <= 1.0 ? val * 10000.0 : val)
                            if nits >= 50 && nits <= 10000 { sceneMax = max(sceneMax ?? 0, nits) }
                        }
                    } else if line.hasPrefix("average_maxrgb=") || line.hasPrefix("avg_pq=") {
                        if let val = self.parseRational(String(line.split(separator: "=").last ?? "")), val > 0 {
                            let nits = line.hasPrefix("avg_pq=") ? self.pqCodeToNits(val / 4095.0) : (val <= 1.0 ? val * 10000.0 : val)
                            if nits >= 5 && nits <= 4000 { sceneAvg = nits }
                        }
                    }
                }
                if let mx = sceneMax {
                    points.append(DynamicHDRScenePoint(time: t, maxNits: mx, avgNits: sceneAvg ?? min(mx * 0.25, 250)))
                }
            }
            if points.isEmpty {
                return [DynamicHDRScenePoint(time: 0, maxNits: baseMaxLuma, avgNits: min(baseMaxLuma * 0.2, 200))]
            }
            return points.sorted { $0.time < $1.time }
        }.value
    }

    private func pqCodeToNits(_ pq: Double) -> Double {
        let v = max(0.0, min(1.0, pq))
        let m1 = 0.1593017578125
        let m2 = 78.84375
        let c1 = 0.8359375
        let c2 = 18.8515625
        let c3 = 18.6875
        let p = pow(v, 1.0 / m2)
        let lin = pow(max(p - c1, 0.0) / max(c2 - c3 * p, 1e-6), 1.0 / m1)
        return lin * 10000.0
    }
}

// MARK: - 5. Dedicated Audiophile USB / Thunderbolt DAC Integer + Hog Mode Controller

/// Acquires CoreAudio Hog Mode and switches external USB/Thunderbolt DACs to a native
/// non-mixable Integer physical format matching the movie's source sample rate, bypassing
/// macOS's floating-point CoreAudio mixer completely. Restores cleanly on stop or unplug.
final class AudiophileDACController: @unchecked Sendable {
    struct EngagementResult: Sendable {
        let engaged: Bool
        let integerMode: Bool
        let bitDepth: Int
        let sampleRate: Double
        var summary: String {
            guard engaged else { return "" }
            let rate = String(format: "%.1f kHz", sampleRate / 1000.0).replacingOccurrences(of: ".0 ", with: " ")
            return integerMode ? "Integer Hog · \(bitDepth)-bit / \(rate)" : "Hog · \(bitDepth)-bit / \(rate)"
        }
    }

    private let lock = NSLock()
    private var hoggedDevice: AudioDeviceID = 0
    private var modifiedStream: AudioStreamID = 0
    private var originalFormat: AudioStreamBasicDescription?

    func engage(deviceID: AudioDeviceID, preferredSampleRate: Double) -> EngagementResult {
        release()
        guard deviceID != 0 else { return EngagementResult(engaged: false, integerMode: false, bitDepth: 0, sampleRate: 0) }

        let targetRate = preferredSampleRate >= 44100 ? preferredSampleRate : 48000.0

        // 1. Inspect output streams for a native non-mixable Integer format at the source sample rate.
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &streamsSize) == noErr,
              streamsSize > 0 else {
            return EngagementResult(engaged: false, integerMode: false, bitDepth: 0, sampleRate: 0)
        }
        let count = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        var streams = [AudioStreamID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(deviceID, &streamsAddr, 0, nil, &streamsSize, &streams) == noErr,
              let primaryStream = streams.first else {
            return EngagementResult(engaged: false, integerMode: false, bitDepth: 0, sampleRate: 0)
        }

        var availAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var availSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(primaryStream, &availAddr, 0, nil, &availSize) == noErr,
              availSize > 0 else {
            return EngagementResult(engaged: false, integerMode: false, bitDepth: 0, sampleRate: 0)
        }
        let fmtCount = Int(availSize) / MemoryLayout<AudioStreamRangedDescription>.size
        var formats = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: fmtCount)
        guard AudioObjectGetPropertyData(primaryStream, &availAddr, 0, nil, &availSize, &formats) == noErr else {
            return EngagementResult(engaged: false, integerMode: false, bitDepth: 0, sampleRate: 0)
        }

        let integerFormats = formats.filter { desc in
            let f = desc.mFormat
            guard f.mFormatID == kAudioFormatLinearPCM else { return false }
            let isNonMixable = (f.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0
            let isSignedInt = (f.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
            let isFloat = (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            return isNonMixable && isSignedInt && !isFloat
        }

        let bestMatch = integerFormats
            .filter { abs($0.mFormat.mSampleRate - targetRate) < 1.0 || ($0.mSampleRateRange.mMinimum <= targetRate && $0.mSampleRateRange.mMaximum >= targetRate) }
            .max(by: { $0.mFormat.mBitsPerChannel < $1.mFormat.mBitsPerChannel })

        guard var chosenASBD = bestMatch?.mFormat else {
            return EngagementResult(engaged: false, integerMode: false, bitDepth: 0, sampleRate: 0)
        }
        chosenASBD.mSampleRate = targetRate

        // 2. Acquire CoreAudio Hog Mode so macOS mixer cannot interfere.
        var hogAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var myPID: pid_t = getpid()
        let hogStatus = AudioObjectSetPropertyData(
            deviceID, &hogAddr, 0, nil,
            UInt32(MemoryLayout<pid_t>.size), &myPID
        )
        guard hogStatus == noErr else {
            return EngagementResult(engaged: false, integerMode: false, bitDepth: 0, sampleRate: 0)
        }

        // Save current physical format so we restore it cleanly on release().
        var physAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var savedFmt = AudioStreamBasicDescription()
        var savedSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let hadSaved = AudioObjectGetPropertyData(primaryStream, &physAddr, 0, nil, &savedSize, &savedFmt) == noErr

        let setStatus = AudioObjectSetPropertyData(
            primaryStream, &physAddr, 0, nil,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &chosenASBD
        )

        lock.lock()
        hoggedDevice = deviceID
        if setStatus == noErr {
            modifiedStream = primaryStream
            originalFormat = hadSaved ? savedFmt : nil
        }
        lock.unlock()

        if setStatus != noErr {
            release()
            return EngagementResult(engaged: false, integerMode: false, bitDepth: 0, sampleRate: 0)
        }

        return EngagementResult(
            engaged: true,
            integerMode: true,
            bitDepth: Int(chosenASBD.mBitsPerChannel),
            sampleRate: targetRate
        )
    }

    func release() {
        lock.lock()
        let dev = hoggedDevice
        let stream = modifiedStream
        var orig = originalFormat
        hoggedDevice = 0
        modifiedStream = 0
        originalFormat = nil
        lock.unlock()

        if stream != 0, orig != nil {
            var physAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectSetPropertyData(
                stream, &physAddr, 0, nil,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &orig!
            )
        }
        if dev != 0 {
            var hogAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyHogMode,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var releasePID: pid_t = -1
            AudioObjectSetPropertyData(
                dev, &hogAddr, 0, nil,
                UInt32(MemoryLayout<pid_t>.size), &releasePID
            )
        }
    }

    deinit {
        release()
    }
}

// MARK: - 6. Zero-Click Native AirPods Spatial Audio Pipeline (AVSampleBufferAudioRenderer)

/// Dedicated Apple `AVSampleBufferAudioRenderer` + `AVSampleBufferRenderSynchronizer` pipeline
/// delivering true multichannel 5.1/7.1 Spatial Audio with Head Tracking—and native `ec-3`
/// Dolby Digital+ Atmos object passthrough on MP4/M4V/MOV—for AirPods & Beats, completely
/// bypassing mpv's `ao=avfoundation` macOS 27.2.1 clicking & pause-CPU bug.
final class SpatialAudioEngine: @unchecked Sendable {
    enum Mode: String, Sendable {
        case none = ""
        case ddPlusAtmos = "Spatial Audio · DD+ Atmos"
        case discrete71 = "Spatial Audio · 7.1"
        case discrete51 = "Spatial Audio · 5.1"
    }

    private let queue = DispatchQueue(label: "com.defuse.spatial.audio", qos: .userInitiated)
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()

    private var activeProcess: Process?
    private var activePipe: Pipe?
    private var assetReader: AVAssetReader?
    private var assetOutput: AVAssetReaderTrackOutput?
    private var formatDesc: CMAudioFormatDescription?
    private var channels: Int = 6
    private var sampleRate: Double = 48000.0
    private var nextPTS: CMTime = .zero
    private var running = false
    private var pausedState = false
    private(set) var mode: Mode = .none
    private var currentMediaPath: String = ""
    private var currentTrackFFIndex: Int?
    private var currentIsAtmosEC3 = false

    init() {
        renderer.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        synchronizer.addRenderer(renderer)
    }

    func start(mediaPath: String,
               audioFFIndex: Int?,
               sourceChannels: Int,
               codec: String,
               startSeconds: Double,
               paused: Bool,
               volume: Float) -> Mode {
        stop()
        guard sourceChannels >= 6 else { return .none }

        let targetChannels = sourceChannels >= 8 ? 8 : 6
        let codecLower = codec.lowercased()
        let isMP4Family = ["mp4", "m4v", "mov"].contains(URL(fileURLWithPath: mediaPath).pathExtension.lowercased())

        var chosenMode: Mode = .none
        queue.sync {
            self.currentMediaPath = mediaPath
            self.currentTrackFFIndex = audioFFIndex
            self.channels = targetChannels
            self.sampleRate = 48000.0
            self.pausedState = paused
            self.renderer.volume = max(0, min(1, volume))
            self.renderer.isMuted = false

            // Path A: Native Apple Dolby Digital+ Atmos (ec-3) compressed object passthrough on MP4/M4V/MOV.
            if isMP4Family && codecLower == "eac3",
               self.startNativeEC3Passthrough(path: mediaPath, startSeconds: startSeconds) {
                self.currentIsAtmosEC3 = true
                self.running = true
                self.mode = .ddPlusAtmos
                chosenMode = .ddPlusAtmos
                self.synchronizer.setRate(paused ? 0.0 : 1.0, time: CMTime(seconds: startSeconds, preferredTimescale: 48000))
                self.beginPumping()
                return
            }

            // Path B: Discrete 5.1 / 7.1 48kHz 32-bit float LPCM with explicit AudioChannelLayout
            // into AVSampleBufferAudioRenderer for true 3D Spatial Audio & Head Tracking.
            if self.startDiscretePCMDecoder(path: mediaPath, audioFFIndex: audioFFIndex, channels: targetChannels, startSeconds: startSeconds) {
                self.currentIsAtmosEC3 = false
                self.running = true
                self.mode = targetChannels >= 8 ? .discrete71 : .discrete51
                chosenMode = self.mode
                self.synchronizer.setRate(paused ? 0.0 : 1.0, time: CMTime(seconds: startSeconds, preferredTimescale: 48000))
                self.beginPumping()
            }
        }
        return chosenMode
    }

    func setPaused(_ paused: Bool, at seconds: Double) {
        queue.async {
            guard self.running else { return }
            self.pausedState = paused
            if paused {
                // Setting synchronizer rate to 0 pauses cleanly with 0% CPU and zero audio clicks.
                self.synchronizer.rate = 0.0
            } else {
                let current = self.synchronizer.currentTime().seconds
                if abs(current - seconds) > 0.12 {
                    self.restartLocked(at: seconds)
                } else {
                    self.synchronizer.rate = 1.0
                }
            }
        }
    }

    func setVolume(_ normalized: Float) {
        queue.async {
            self.renderer.volume = max(0, min(1, normalized))
        }
    }

    func syncToVideoTime(_ videoSeconds: Double, paused: Bool) {
        queue.async {
            guard self.running else { return }
            self.pausedState = paused
            if paused {
                if self.synchronizer.rate != 0 { self.synchronizer.rate = 0 }
                return
            }
            let audioNow = self.synchronizer.currentTime().seconds
            guard audioNow.isFinite else { return }
            let drift = audioNow - videoSeconds
            // Hard resync on user seek or > 140 ms drift; gentle rate nudge would cause pitch artifacts.
            if abs(drift) > 0.14 {
                self.restartLocked(at: max(0, videoSeconds))
            } else if self.synchronizer.rate == 0 {
                self.synchronizer.rate = 1.0
            }
        }
    }

    func seek(to seconds: Double) {
        queue.async {
            guard self.running else { return }
            self.restartLocked(at: max(0, seconds))
        }
    }

    func stop() {
        queue.sync {
            self.running = false
            self.mode = .none
            self.teardownSourcesLocked()
            self.synchronizer.rate = 0.0
            self.renderer.stopRequestingMediaData()
            self.renderer.flush()
        }
    }

    private func teardownSourcesLocked() {
        if let proc = activeProcess {
            if proc.isRunning { proc.terminate() }
            activeProcess = nil
        }
        try? activePipe?.fileHandleForReading.close()
        activePipe = nil
        assetReader?.cancelReading()
        assetReader = nil
        assetOutput = nil
        formatDesc = nil
    }

    private func restartLocked(at seconds: Double) {
        self.renderer.stopRequestingMediaData()
        self.renderer.flush()
        self.teardownSourcesLocked()
        let ok: Bool
        if currentIsAtmosEC3 {
            ok = startNativeEC3Passthrough(path: currentMediaPath, startSeconds: seconds)
        } else {
            ok = startDiscretePCMDecoder(path: currentMediaPath, audioFFIndex: currentTrackFFIndex, channels: channels, startSeconds: seconds)
        }
        if ok {
            synchronizer.setRate(pausedState ? 0.0 : 1.0, time: CMTime(seconds: seconds, preferredTimescale: 48000))
            beginPumping()
        } else {
            running = false
            mode = .none
        }
    }

    private func startNativeEC3Passthrough(path: String, startSeconds: Double) -> Bool {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let tracks = asset.tracks(withMediaType: .audio)
        guard let ec3Track = tracks.first(where: { track in
            let descs = track.formatDescriptions as? [CMFormatDescription] ?? []
            return descs.contains { CMFormatDescriptionGetMediaSubType($0) == kAudioFormatEnhancedAC3 }
        }) else { return false }

        do {
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: max(0, startSeconds), preferredTimescale: 48000),
                duration: .positiveInfinity
            )
            // outputSettings: nil preserves raw compressed Dolby Digital+ Atmos JOC objects for Apple's decoder.
            let output = AVAssetReaderTrackOutput(track: ec3Track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return false }
            reader.add(output)
            guard reader.startReading() else { return false }
            self.assetReader = reader
            self.assetOutput = output
            return true
        } catch {
            return false
        }
    }

    private func startDiscretePCMDecoder(path: String, audioFFIndex: Int?, channels: Int, startSeconds: Double) -> Bool {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels * 4),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels * 4),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels >= 8
            ? kAudioChannelLayoutTag_MPEG_7_1_C
            : kAudioChannelLayoutTag_MPEG_5_1_A

        var desc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &layout,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let desc else { return false }
        self.formatDesc = desc
        self.nextPTS = CMTime(seconds: max(0, startSeconds), preferredTimescale: 48000)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        proc.qualityOfService = .userInitiated
        let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"
        let layoutArg = channels >= 8 ? "7.1" : "5.1"
        proc.arguments = [
            "-nostdin", "-v", "error",
            "-ss", String(format: "%.3f", max(0, startSeconds)),
            "-i", path,
            "-map", map, "-vn", "-sn", "-dn",
            "-af", "aformat=channel_layouts=\(layoutArg)",
            "-ac", String(channels),
            "-ar", String(Int(sampleRate)),
            "-f", "f32le", "-"
        ]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return false
        }
        self.activeProcess = proc
        self.activePipe = pipe
        return true
    }

    private func beginPumping() {
        renderer.requestMediaDataWhenReady(on: queue) { [weak self] in
            guard let self, self.running else { return }
            while self.renderer.isReadyForMoreMediaData && self.running {
                if let output = self.assetOutput {
                    if let sample = output.copyNextSampleBuffer() {
                        self.renderer.enqueue(sample)
                    } else {
                        self.renderer.stopRequestingMediaData()
                        break
                    }
                } else if let sample = self.readNextPCMSampleBufferLocked() {
                    self.renderer.enqueue(sample)
                } else {
                    self.renderer.stopRequestingMediaData()
                    break
                }
            }
        }
    }

    private func readNextPCMSampleBufferLocked() -> CMSampleBuffer? {
        guard let handle = activePipe?.fileHandleForReading,
              let desc = formatDesc else { return nil }
        let framesPerChunk = 1024
        let bytesPerFrame = channels * 4
        let targetBytes = framesPerChunk * bytesPerFrame

        var chunk = Data()
        chunk.reserveCapacity(targetBytes)
        while chunk.count < targetBytes {
            let piece = handle.readData(ofLength: targetBytes - chunk.count)
            if piece.isEmpty { break }
            chunk.append(piece)
        }
        let validFrames = chunk.count / bytesPerFrame
        guard validFrames > 0 else { return nil }
        let validBytes = validFrames * bytesPerFrame

        var blockBuf: CMBlockBuffer?
        let bStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: validBytes,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: validBytes,
            flags: 0,
            blockBufferOut: &blockBuf
        )
        guard bStatus == kCMBlockBufferNoErr, let blockBuf else { return nil }
        let copyStatus = chunk.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuf, offsetIntoDestination: 0, dataLength: validBytes)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuf: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: CMTimeValue(validFrames), timescale: 48000),
            presentationTimeStamp: nextPTS,
            decodeTimeStamp: .invalid
        )
        let sStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuf,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: desc,
            sampleCount: validFrames,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuf
        )
        guard sStatus == noErr, let sampleBuf else { return nil }
        nextPTS = CMTimeAdd(nextPTS, CMTime(value: CMTimeValue(validFrames), timescale: 48000))
        return sampleBuf
    }

    deinit {
        stop()
    }
}

// MARK: - 7. CloudKit Private Database + Zero-Entitlement iCloud Drive Sync

struct CloudFilmRecord: Codable, Sendable {
    var progress: Double
    var watched: Bool
    var rating: Int
    var audioDelay: Double
    var subDelay: Double
    var updatedAt: TimeInterval
}

/// Syncs watch progress, watched status, star ratings, and A/V delays across your Macs.
/// - On Xcode-signed builds with CloudKit entitlements: syncs via `CKContainer.default().privateCloudDatabase`.
/// - On local `build.sh` ad-hoc builds: automatically uses macOS iCloud Drive (`Mobile Documents/com~apple~CloudDocs/Defuse`)
///   so it syncs across all your Macs with zero entitlement crashes.
actor CloudSyncManager {
    static let shared = CloudSyncManager()

    private let hasCloudKitEntitlement: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let val = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil)
        if let arr = val as? [String], !arr.isEmpty { return true }
        return false
    }()

    private var iCloudDriveFile: URL? {
        let mobileDocs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mobileDocs.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        let dir = mobileDocs.appendingPathComponent("Defuse", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("library-sync.json")
    }

    func statusLabel() -> String {
        if hasCloudKitEntitlement { return "iCloud (CloudKit)" }
        if iCloudDriveFile != nil { return "iCloud Drive" }
        return "Local Only"
    }

    func push(filmKey: String, record: CloudFilmRecord) async {
        // 1. Update iCloud Drive JSON store if available.
        if let file = iCloudDriveFile {
            var store = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: CloudFilmRecord].self, from: $0) } ?? [:]
            if (store[filmKey]?.updatedAt ?? 0) <= record.updatedAt {
                store[filmKey] = record
                if let encoded = try? JSONEncoder().encode(store) {
                    try? encoded.write(to: file, options: .atomic)
                }
            }
        }

        // 2. Push to CloudKit Private Database when properly entitled.
        if hasCloudKitEntitlement {
            let db = CKContainer.default().privateCloudDatabase
            let recID = CKRecord.ID(recordName: "film-\(filmKey)")
            let ckRecord = (try? await db.record(for: recID)) ?? CKRecord(recordType: "DefuseFilmState", recordID: recID)
            ckRecord["progress"] = record.progress as CKRecordValue
            ckRecord["watched"] = (record.watched ? 1 : 0) as CKRecordValue
            ckRecord["rating"] = record.rating as CKRecordValue
            ckRecord["audioDelay"] = record.audioDelay as CKRecordValue
            ckRecord["subDelay"] = record.subDelay as CKRecordValue
            ckRecord["updatedAt"] = record.updatedAt as CKRecordValue
            _ = try? await db.save(ckRecord)
        }
    }

    func pullAll(filmKeys: [String]) async -> [String: CloudFilmRecord] {
        var merged = [String: CloudFilmRecord]()

        if let file = iCloudDriveFile,
           let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode([String: CloudFilmRecord].self, from: data) {
            for key in filmKeys {
                if let rec = decoded[key] { merged[key] = rec }
            }
        }

        if hasCloudKitEntitlement, !filmKeys.isEmpty {
            let db = CKContainer.default().privateCloudDatabase
            let ids = filmKeys.prefix(200).map { CKRecord.ID(recordName: "film-\($0)") }
            if let results = try? await db.records(for: ids) {
                for (recID, result) in results {
                    if case .success(let ck) = result {
                        let key = String(recID.recordName.dropFirst(5))
                        let rec = CloudFilmRecord(
                            progress: ck["progress"] as? Double ?? 0,
                            watched: (ck["watched"] as? Int ?? 0) != 0,
                            rating: ck["rating"] as? Int ?? 0,
                            audioDelay: ck["audioDelay"] as? Double ?? 0,
                            subDelay: ck["subDelay"] as? Double ?? 0,
                            updatedAt: ck["updatedAt"] as? TimeInterval ?? 0
                        )
                        if (merged[key]?.updatedAt ?? 0) < rec.updatedAt {
                            merged[key] = rec
                        }
                    }
                }
            }
        }
        return merged
    }
}

// MARK: - 8. Native macOS AirPlay Output Picker (AVRoutePickerView)

struct AirPlayRouteButton: NSViewRepresentable {
    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.isRoutePickerButtonBordered = false
        picker.prioritizesVideoDevices = true
        picker.setRoutePickerButtonColor(.white, for: .normal)
        picker.setRoutePickerButtonColor(.systemOrange, for: .active)
        return picker
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {}
}