import Accelerate
import AVFoundation
import AVKit
import CloudKit
import CoreAudio
import CoreMedia
import CoreML
import Darwin
import Foundation
import NetFS
import Network
import Security
import SwiftUI

// MARK: - 1. Preferred Language Dropdown Catalog (Human Name -> ISO 639-2 / 639-1 Acronyms)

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
    let displayInfo: Data?       // 24-byte big-endian SMPTE ST 2086 SEI for CAEDRMetadata
    let contentInfo: Data?       // 4-byte big-endian CTA 861.3 MaxCLL/MaxFALL for CAEDRMetadata

    var badgeLabel: String? {
        if let p = dvProfile {
            if hasDV_RPU { return "Dolby Vision P\(p) RPU" }
            return "Dolby Vision P\(p)"
        }
        if hasHDR10Plus { return "HDR10+ Dynamic" }
        return nil
    }
}

/// Inspects HDR10+ (SMPTE ST 2094-40), Dolby Vision Profile 5/7/8 RPU, and full SMPTE ST 2086
/// Mastering Display primaries + MaxCLL/MaxFALL side-data via `ffprobe` to drive Apple's
/// `CAEDRMetadata` Display Engine and Metal dynamic scene adaptation.
actor DynamicHDRAnalyzer {
    static let shared = DynamicHDRAnalyzer()

    private struct ProbeStreamResponse: Decodable {
        struct SideData: Decodable {
            let side_data_type: String?
            let dv_profile: Int?
            let rpu_present_flag: Int?
            let el_present_flag: Int?
            let bl_present_flag: Int?
            let red_x: String?
            let red_y: String?
            let green_x: String?
            let green_y: String?
            let blue_x: String?
            let blue_y: String?
            let white_point_x: String?
            let white_point_y: String?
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

    private static func parseRational(_ raw: String?) -> Double? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "/")
        if parts.count == 2, let n = Double(parts[0]), let d = Double(parts[1]), d > 0 {
            return n / d
        }
        return Double(raw)
    }

    private static func appendUInt16BE(_ value: UInt16, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func encodeST2086DisplayInfo(gx: Double, gy: Double, bx: Double, by: Double,
                                                rx: Double, ry: Double, wx: Double, wy: Double,
                                                maxLuma: Double, minLuma: Double) -> Data {
        func chrom(_ v: Double) -> UInt16 {
            UInt16(max(0, min(50000, (v * 50000.0).rounded())))
        }
        let maxU32 = UInt32(max(10000, min(100_000_000, (maxLuma * 10000.0).rounded())))
        let minU32 = UInt32(max(0, min(100_000, (minLuma * 10000.0).rounded())))
        var out = Data()
        out.reserveCapacity(24)
        appendUInt16BE(chrom(gx), to: &out)
        appendUInt16BE(chrom(gy), to: &out)
        appendUInt16BE(chrom(bx), to: &out)
        appendUInt16BE(chrom(by), to: &out)
        appendUInt16BE(chrom(rx), to: &out)
        appendUInt16BE(chrom(ry), to: &out)
        appendUInt16BE(chrom(wx), to: &out)
        appendUInt16BE(chrom(wy), to: &out)
        appendUInt32BE(maxU32, to: &out)
        appendUInt32BE(minU32, to: &out)
        return out
    }

    private static func encodeContentLightInfo(maxCLL: Double, maxFALL: Double) -> Data {
        var out = Data()
        out.reserveCapacity(4)
        appendUInt16BE(UInt16(max(0, min(10000, maxCLL.rounded()))), to: &out)
        appendUInt16BE(UInt16(max(0, min(10000, maxFALL.rounded()))), to: &out)
        return out
    }

    private static func pqCodeToNits(_ pq: Double) -> Double {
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

    func inspectStaticMetadata(mediaPath: String) async -> DynamicHDRProfile? {
        guard FileManager.default.fileExists(atPath: mediaPath) else { return nil }
        return await Task.detached(priority: .utility) { () -> DynamicHDRProfile? in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffprobe"))
            task.qualityOfService = .utility
            task.arguments = [
                "-v", "error", "-select_streams", "V",
                "-show_streams",
                "-of", "json", mediaPath
            ]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { return nil }
            let streams = (try? JSONDecoder().decode(ProbeStreamResponse.self, from: data))?.streams ?? []
            var sideData = streams.first?.side_data_list ?? []
            // Some Profile 7 MOV/MP4 files carry the Dolby Vision configuration
            // only on a separate enhancement-layer track. Do not use metadata
            // from arbitrary alternate video tracks.
            if !sideData.contains(where: { $0.dv_profile != nil }),
               let enhancement = streams.dropFirst().lazy.compactMap({ stream in
                   stream.side_data_list?.first(where: {
                       $0.dv_profile == 7 && $0.el_present_flag == 1 && $0.bl_present_flag == 0
                   })
               }).first {
                sideData.append(enhancement)
            }

            var dvProfile: Int?
            var hasRPU = false
            var hasHDR10Plus = false
            var minLuma = 0.005
            var maxLuma = 1000.0
            var maxCLL: Double?
            var maxFALL: Double?
            var displayInfo: Data?
            var contentInfo: Data?

            for item in sideData {
                let kind = (item.side_data_type ?? "").lowercased()
                if kind.contains("dovi") || kind.contains("dolby vision") {
                    if let p = item.dv_profile { dvProfile = p }
                    if (item.rpu_present_flag ?? 0) != 0 { hasRPU = true }
                } else if kind.contains("2094-40") || kind.contains("hdr10+") {
                    hasHDR10Plus = true
                } else if kind.contains("mastering display") {
                    if let mn = Self.parseRational(item.min_luminance), mn >= 0 { minLuma = mn }
                    if let mx = Self.parseRational(item.max_luminance), mx >= 100 { maxLuma = mx }
                    if let rx = Self.parseRational(item.red_x), let ry = Self.parseRational(item.red_y),
                       let gx = Self.parseRational(item.green_x), let gy = Self.parseRational(item.green_y),
                       let bx = Self.parseRational(item.blue_x), let by = Self.parseRational(item.blue_y),
                       let wx = Self.parseRational(item.white_point_x), let wy = Self.parseRational(item.white_point_y),
                       rx > 0, gy > 0, by > 0, wx > 0 {
                        displayInfo = Self.encodeST2086DisplayInfo(
                            gx: gx, gy: gy, bx: bx, by: by,
                            rx: rx, ry: ry, wx: wx, wy: wy,
                            maxLuma: maxLuma, minLuma: minLuma
                        )
                    }
                } else if kind.contains("content light level") {
                    if let cll = item.max_content, cll > 0 { maxCLL = cll }
                    if let fall = item.max_average, fall > 0 { maxFALL = fall }
                    if let cll = maxCLL, cll > 0 {
                        contentInfo = Self.encodeContentLightInfo(maxCLL: cll, maxFALL: maxFALL ?? min(cll, 400))
                    }
                }
            }

            if !hasHDR10Plus || !hasRPU || dvProfile == nil || displayInfo == nil {
                let fTask = Process()
                fTask.executableURL = URL(fileURLWithPath: bundledToolPath("ffprobe"))
                fTask.qualityOfService = .utility
                fTask.arguments = [
                    "-v", "error", "-select_streams", "V:0",
                    "-read_intervals", "%+#2",
                    "-show_frames",
                    "-of", "json", mediaPath
                ]
                let fPipe = Pipe()
                fTask.standardOutput = fPipe
                fTask.standardError = FileHandle.nullDevice
                if (try? fTask.run()) != nil {
                    let fData = fPipe.fileHandleForReading.readDataToEndOfFile()
                    fTask.waitUntilExit()
                    if let text = String(data: fData, encoding: .utf8)?.lowercased() {
                        if text.contains("2094-40") || text.contains("hdr10+") || text.contains("dynamic hdr") { hasHDR10Plus = true }
                        if text.contains("dolby vision rpu") || text.contains("dovi") { hasRPU = true }
                    }
                    if let root = try? JSONSerialization.jsonObject(with: fData) as? [String: Any],
                       let frames = root["frames"] as? [[String: Any]] {
                        for frame in frames {
                            for sd in (frame["side_data_list"] as? [[String: Any]] ?? []) {
                                let kind = (sd["side_data_type"] as? String ?? "").lowercased()
                                if kind.contains("dovi") || kind.contains("dolby vision") {
                                    hasRPU = true
                                    // RPU type alone cannot establish a Dolby Vision profile.
                                    if dvProfile == nil, let p = sd["dv_profile"] as? Int { dvProfile = p }
                                } else if kind.contains("2094-40") || kind.contains("hdr10+") || kind.contains("dynamic hdr") {
                                    hasHDR10Plus = true
                                } else if kind.contains("mastering display"), displayInfo == nil {
                                    if let mn = Self.parseRational(sd["min_luminance"] as? String), mn >= 0 { minLuma = mn }
                                    if let mx = Self.parseRational(sd["max_luminance"] as? String), mx >= 100 { maxLuma = mx }
                                    if let rx = Self.parseRational(sd["red_x"] as? String), let ry = Self.parseRational(sd["red_y"] as? String),
                                       let gx = Self.parseRational(sd["green_x"] as? String), let gy = Self.parseRational(sd["green_y"] as? String),
                                       let bx = Self.parseRational(sd["blue_x"] as? String), let by = Self.parseRational(sd["blue_y"] as? String),
                                       let wx = Self.parseRational(sd["white_point_x"] as? String), let wy = Self.parseRational(sd["white_point_y"] as? String),
                                       rx > 0, gy > 0, by > 0, wx > 0 {
                                        displayInfo = Self.encodeST2086DisplayInfo(
                                            gx: gx, gy: gy, bx: bx, by: by,
                                            rx: rx, ry: ry, wx: wx, wy: wy,
                                            maxLuma: maxLuma, minLuma: minLuma
                                        )
                                    }
                                } else if kind.contains("content light level"), contentInfo == nil {
                                    if let cll = sd["max_content"] as? Double, cll > 0 { maxCLL = cll }
                                    else if let cll = sd["max_content"] as? Int, cll > 0 { maxCLL = Double(cll) }
                                    if let fall = sd["max_average"] as? Double, fall > 0 { maxFALL = fall }
                                    else if let fall = sd["max_average"] as? Int, fall > 0 { maxFALL = Double(fall) }
                                    if let cll = maxCLL, cll > 0 {
                                        contentInfo = Self.encodeContentLightInfo(maxCLL: cll, maxFALL: maxFALL ?? min(cll, 400))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            guard hasRPU || hasHDR10Plus || dvProfile != nil || displayInfo != nil || contentInfo != nil else {
                return nil
            }
            return DynamicHDRProfile(
                dvProfile: dvProfile,
                hasDV_RPU: hasRPU,
                hasHDR10Plus: hasHDR10Plus,
                minLuma: minLuma,
                maxLuma: maxLuma,
                maxCLL: maxCLL,
                maxFALL: maxFALL,
                displayInfo: displayInfo,
                contentInfo: contentInfo
            )
        }.value
    }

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
                task.executableURL = URL(fileURLWithPath: bundledToolPath("ffprobe"))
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
                        if let val = Self.parseRational(String(line.split(separator: "=").last ?? "")), val > 0 {
                            let nits = line.hasPrefix("max_pq=") ? Self.pqCodeToNits(val / 4095.0) : (val <= 1.0 ? val * 10000.0 : val)
                            if nits >= 50 && nits <= 10000 { sceneMax = max(sceneMax ?? 0, nits) }
                        }
                    } else if line.hasPrefix("average_maxrgb=") || line.hasPrefix("avg_pq=") {
                        if let val = Self.parseRational(String(line.split(separator: "=").last ?? "")), val > 0 {
                            let nits = line.hasPrefix("avg_pq=") ? Self.pqCodeToNits(val / 4095.0) : (val <= 1.0 ? val * 10000.0 : val)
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
}

// MARK: - 5. Dedicated Audiophile USB / Thunderbolt DAC Integer + Hog Mode Controller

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
        let savedOriginal = originalFormat
        hoggedDevice = 0
        modifiedStream = 0
        originalFormat = nil
        lock.unlock()

        if stream != 0, var orig = savedOriginal {
            var physAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectSetPropertyData(
                stream, &physAddr, 0, nil,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &orig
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

/// Automatically configures CoreAudio's preferred multichannel layout (`kAudioDevicePropertyPreferredChannelLayout`)
/// on external HDMI/DisplayPort devices when playing 5.1 or 7.1 LPCM so macOS Audio MIDI Setup
/// never silently collapses surround PCM to 2.0 stereo. Restores the original layout cleanly on stop.
final class HDMIAutoChannelLayout: @unchecked Sendable {
    private let lock = NSLock()
    private var modifiedDevice: AudioDeviceID = 0
    private var savedLayoutData: Data?

    func apply(deviceID: AudioDeviceID, channels: Int) {
        restore()
        guard deviceID != 0, channels >= 6 else { return }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyPreferredChannelLayout,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return }

        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &addr, &isSettable) == noErr, isSettable.boolValue else { return }

        var existingSize: UInt32 = 0
        var backup: Data?
        if AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &existingSize) == noErr, existingSize > 0 {
            var buf = Data(count: Int(existingSize))
            let ok = buf.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &existingSize, base)
            }
            if ok == noErr { backup = buf }
        }

        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels >= 8
            ? kAudioChannelLayoutTag_MPEG_7_1_C
            : kAudioChannelLayoutTag_MPEG_5_1_A
        let status = AudioObjectSetPropertyData(
            deviceID, &addr, 0, nil,
            UInt32(MemoryLayout<AudioChannelLayout>.size), &layout
        )
        if status == noErr {
            lock.lock()
            modifiedDevice = deviceID
            savedLayoutData = backup
            lock.unlock()
        }
    }

    func restore() {
        lock.lock()
        let dev = modifiedDevice
        let saved = savedLayoutData
        modifiedDevice = 0
        savedLayoutData = nil
        lock.unlock()

        guard dev != 0, let saved, !saved.isEmpty else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyPreferredChannelLayout,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = saved.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(saved.count), base)
        }
    }

    deinit {
        restore()
    }
}

// MARK: - 6. Zero-Click Native AirPods Spatial Audio Pipeline (Supports Single Files & Seamless-Branching Blu-ray)

final class SpatialAudioEngine: @unchecked Sendable {
    enum Mode: String, Sendable {
        case none = ""
        case ddPlusAtmos = "Spatial Audio · DD+ Atmos"
        case discrete71 = "Spatial Audio · 7.1"
        case discrete51 = "Spatial Audio · 5.1"
    }

    private enum SourceMode {
        case none
        case mp4AssetEC3
        case fmp4PipeEC3
        case pcmPipe
    }

    private let queue = DispatchQueue(label: "com.mavlo.spatial.audio", qos: .userInitiated)
    private let producerQueue = DispatchQueue(label: "com.mavlo.spatial.producer", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let producerQueueKey = DispatchSpecificKey<Bool>()
    private let ringCond = NSCondition()
    private var ringBuffer = [CMSampleBuffer]()
    private var ringEOF = false
    private var producerGeneration: UInt64 = 0
    private var renderer: AVSampleBufferAudioRenderer
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var flushObserver: NSObjectProtocol?
    private var rendererNeedsRecovery = false

    private var activeProcess: Process?
    private var activePipe: Pipe?
    private var tempConcatFile: URL?
    private var assetReader: AVAssetReader?
    private var assetOutput: AVAssetReaderTrackOutput?
    private var formatDesc: CMAudioFormatDescription?
    private var channels: Int = 6
    private var sampleRate: Double = 48000.0
    private var nextPTS: CMTime = .zero
    private var running = false
    private var pausedState = false
    private var targetRate: Float = 1.0
    private var currentVolume: Float = 1.0
    private var lastKnownTime: Double = 0.0
    private var lastRestartAt: TimeInterval = 0.0
    private var lastClockSampleTime: Double = -1.0
    private var lastClockSampleWall: TimeInterval = 0.0
    private var unreliableClockBeganAt: TimeInterval?
    private var generation: UInt64 = 0
    private var pendingSeekWork: DispatchWorkItem?
    private(set) var mode: Mode = .none
    private var currentMediaPath: String = ""
    private var currentMediaPaths: [String] = []
    private var currentTrackFFIndex: Int?
    private var currentCodec: String = ""
    private var sourceMode: SourceMode = .none
    private var forcePCM = false
    private var pendingEC3Frames: [(data: Data, durationSamples: Int64)] = []
    private var onFailure: (@Sendable () -> Void)?

    init() {
        queue.setSpecific(key: queueKey, value: true)
        producerQueue.setSpecific(key: producerQueueKey, value: true)
        let initial = AVSampleBufferAudioRenderer()
        initial.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        initial.audioTimePitchAlgorithm = .spectral
        self.renderer = initial
        self.synchronizer.addRenderer(initial)
        installFlushObserverLocked(for: initial)
    }

    private func rampVolumeInLocked() {
        let target = currentVolume
        let myGen = generation
        let targetRenderer = renderer
        guard target > 0.01 else {
            targetRenderer.volume = 0.0
            return
        }
        targetRenderer.volume = 0.0
        let steps: [(ms: Int, frac: Float)] = [(10, 0.35), (20, 0.72), (32, 1.0)]
        for s in steps {
            queue.asyncAfter(deadline: .now() + .milliseconds(s.ms)) { [weak self] in
                guard let self, self.running, !self.pausedState, self.generation == myGen,
                      self.renderer === targetRenderer else { return }
                targetRenderer.volume = self.currentVolume * s.frac
            }
        }
    }

    private func installFlushObserverLocked(for target: AVSampleBufferAudioRenderer) {
        if let flushObserver {
            NotificationCenter.default.removeObserver(flushObserver)
            self.flushObserver = nil
        }
        flushObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: target,
            queue: nil
        ) { [weak self, weak target] _ in
            self?.queue.async { [weak self, weak target] in
                guard let self, let target, self.running, self.renderer === target else { return }
                // Recover once when playback resumes instead of reopening an
                // inactive Bluetooth renderer repeatedly during a pause.
                if self.pausedState {
                    self.rendererNeedsRecovery = true
                } else if self.pendingSeekWork == nil {
                    self.recreateRendererLocked()
                    self.restartLocked(at: self.lastKnownTime, preferPCMOnFailure: false)
                }
            }
        }
    }

    private func recreateRendererLocked() {
        rendererNeedsRecovery = false
        let old = renderer
        old.stopRequestingMediaData()
        old.flush()
        synchronizer.removeRenderer(old, at: .invalid)

        let fresh = AVSampleBufferAudioRenderer()
        fresh.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        fresh.audioTimePitchAlgorithm = .spectral
        fresh.volume = currentVolume
        fresh.isMuted = false
        renderer = fresh
        synchronizer.addRenderer(fresh)
        installFlushObserverLocked(for: fresh)
    }

    func start(mediaPath: String,
               mediaPaths: [String] = [],
               audioFFIndex: Int?,
               sourceChannels: Int,
               codec: String,
               startSeconds: Double,
               paused: Bool,
               volume: Float,
               rate: Float = 1.0,
               onReady: @escaping @Sendable (Mode) -> Void,
               onFailure: @escaping @Sendable () -> Void) {
        guard sourceChannels >= 6 else {
            stop()
            onFailure()
            return
        }

        let targetChannels = sourceChannels >= 8 ? 8 : 6
        let codecLower = codec.lowercased()
        let requestedAt = CACurrentMediaTime()

        queue.async { [weak self] in
            guard let self else { return }
            self.pendingSeekWork?.cancel()
            self.pendingSeekWork = nil
            self.generation &+= 1
            let myGen = self.generation

            self.running = false
            self.mode = .none
            self.sourceMode = .none
            self.forcePCM = false
            self.unreliableClockBeganAt = nil
            self.teardownSourcesLocked()
            self.synchronizer.rate = 0.0
            if self.renderer.status == .failed {
                self.recreateRendererLocked()
            } else {
                self.renderer.stopRequestingMediaData()
                self.renderer.flush()
            }

            self.currentMediaPath = mediaPath
            self.currentMediaPaths = mediaPaths
            self.currentTrackFFIndex = audioFFIndex
            self.currentCodec = codecLower
            self.channels = targetChannels
            self.sampleRate = 48000.0
            self.pausedState = paused
            self.targetRate = max(0.5, min(2.5, rate))
            self.currentVolume = max(0, min(1, volume))
            self.lastKnownTime = max(0, startSeconds)
            self.onFailure = onFailure
            self.renderer.volume = self.currentVolume
            self.renderer.isMuted = false

            let startedMode = self.startAndPrimeLocked(at: max(0, startSeconds), sampledAt: requestedAt, preferPCMOnFailure: false)
            guard self.generation == myGen else { return }
            if startedMode != .none {
                self.running = true
                self.mode = startedMode
                self.lastRestartAt = CACurrentMediaTime()
                onReady(startedMode)
            } else {
                self.running = false
                self.mode = .none
                self.sourceMode = .none
                onFailure()
            }
        }
    }

    func setPaused(_ paused: Bool, at seconds: Double) {
        queue.async {
            guard self.running, self.pausedState != paused else { return }
            self.pausedState = paused
            self.unreliableClockBeganAt = nil
            if self.pendingSeekWork == nil { self.lastKnownTime = max(0, seconds) }
            if paused {
                self.synchronizer.rate = 0.0
                return
            }
            // The scheduled seek will prime the new position at the current rate.
            guard self.pendingSeekWork == nil else { return }
            let failed = self.renderer.status == .failed
            if failed || self.rendererNeedsRecovery {
                self.recreateRendererLocked()
                self.restartLocked(at: max(0, seconds), preferPCMOnFailure: failed)
                return
            }
            let current = self.synchronizer.currentTime().seconds
            let now = CACurrentMediaTime()
            self.lastRestartAt = now
            self.lastClockSampleWall = now
            if !current.isFinite || abs(current - seconds) > 1.10 {
                self.restartLocked(at: max(0, seconds), preferPCMOnFailure: false)
            } else {
                self.rampVolumeInLocked()
                self.synchronizer.rate = self.targetRate
            }
        }
    }

    func setRate(_ rate: Float) {
        queue.async {
            guard self.running else { return }
            self.targetRate = max(0.5, min(2.5, rate))
            if !self.pausedState {
                self.synchronizer.rate = self.targetRate
            }
        }
    }

    func setVolume(_ normalized: Float) {
        queue.async {
            let clamped = max(0, min(1, normalized))
            self.currentVolume = clamped
            self.renderer.volume = clamped
        }
    }

    func currentAudioTime() -> Double? {
        let time = synchronizer.currentTime().seconds
        return time.isFinite ? time : nil
    }

    func syncToVideoTime(_ videoSeconds: Double, paused: Bool) {
        let sampledAt = CACurrentMediaTime()
        queue.async {
            guard self.running, self.pendingSeekWork == nil, !paused, !self.pausedState else { return }
            let nowWall = CACurrentMediaTime()
            guard nowWall - sampledAt < 0.25 else { return }
            let expectedTime = SpatialAudioSync.projectedTime(videoSeconds, sampledAt: sampledAt,
                now: nowWall, rate: self.targetRate, paused: false)
            self.lastKnownTime = expectedTime

            if self.renderer.status == .failed {
                self.recreateRendererLocked()
                self.restartLocked(at: expectedTime, preferPCMOnFailure: true)
                return
            }

            let sinceRestart = nowWall - self.lastRestartAt
            guard sinceRestart >= 1.65 else { return }

            let audioNow = self.synchronizer.currentTime().seconds
            guard audioNow.isFinite else { return }
            if abs(audioNow - self.lastClockSampleTime) > 0.01 {
                self.lastClockSampleTime = audioNow
                self.lastClockSampleWall = nowWall
            } else if sinceRestart >= 1.5 && (nowWall - self.lastClockSampleWall) > 1.4 {
                self.recreateRendererLocked()
                self.restartLocked(at: expectedTime, preferPCMOnFailure: true)
                return
            }

            let drift = audioNow - expectedTime
            self.unreliableClockBeganAt = SpatialAudioSync.unreliableSince(
                drift: drift, now: nowWall, previous: self.unreliableClockBeganAt
            )
            if let began = self.unreliableClockBeganAt, nowWall - began >= 4 {
                let fallback = self.onFailure
                self.stopLocked(waitForProducer: true)
                fallback?()
                return
            }
            // Keep the requested playback rate. Retuning AVSampleBufferAudioRenderer
            // for frame-quantized mpv timestamps stalls Bluetooth output on each change.
            // Sustained errors fall back once instead of restarting the decoder.
        }
    }

    func seek(to seconds: Double) {
        let sampledAt = CACurrentMediaTime()
        invalidateProducer()
        queue.async {
            guard self.running else { return }
            let target = max(0, seconds)
            self.lastKnownTime = target
            self.unreliableClockBeganAt = nil
            self.lastRestartAt = CACurrentMediaTime()
            self.pendingSeekWork?.cancel()
            let myGen = self.generation
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.running, self.generation == myGen else { return }
                self.pendingSeekWork = nil
                self.restartLocked(at: target, sampledAt: sampledAt, preferPCMOnFailure: false)
            }
            self.pendingSeekWork = work
            self.queue.asyncAfter(deadline: .now() + 0.06, execute: work)
        }
    }

    private func invalidateProducer() {
        ringCond.lock()
        producerGeneration &+= 1
        ringBuffer.removeAll()
        ringEOF = false
        ringCond.broadcast()
        ringCond.unlock()
    }

    private func startProducerLocked() -> UInt64 {
        let sMode = sourceMode
        let capacity = (sMode == .pcmPipe) ? 28 : 96
        ringCond.lock()
        producerGeneration &+= 1
        let myProdGen = producerGeneration
        ringBuffer.removeAll()
        ringEOF = false
        ringCond.broadcast()
        ringCond.unlock()

        producerQueue.async { [weak self] in
            guard let self else { return }
            while true {
                self.ringCond.lock()
                while self.producerGeneration == myProdGen && self.ringBuffer.count >= capacity {
                    self.ringCond.wait()
                }
                let alive = (self.producerGeneration == myProdGen)
                self.ringCond.unlock()
                if !alive { return }

                let nextSample: CMSampleBuffer?
                switch sMode {
                case .mp4AssetEC3: nextSample = self.assetOutput?.copyNextSampleBuffer()
                case .fmp4PipeEC3: nextSample = self.readNextMKVEC3SampleBufferLocked()
                case .pcmPipe: nextSample = self.readNextPCMSampleBufferLocked()
                case .none: nextSample = nil
                }

                self.ringCond.lock()
                let stillAlive = (self.producerGeneration == myProdGen)
                if stillAlive {
                    if let sample = nextSample { self.ringBuffer.append(sample) }
                    else { self.ringEOF = true }
                    self.ringCond.broadcast()
                }
                self.ringCond.unlock()
                if !stillAlive || nextSample == nil { return }
            }
        }
        return myProdGen
    }

    func retireForHandoff() {
        invalidateProducer()
        queue.async { self.stopLocked(waitForProducer: true) }
    }

    func stop() {
        invalidateProducer()
        let waitForProducer = DispatchQueue.getSpecific(key: producerQueueKey) != true
        if DispatchQueue.getSpecific(key: queueKey) == true {
            stopLocked(waitForProducer: waitForProducer)
        } else {
            queue.sync { stopLocked(waitForProducer: waitForProducer) }
        }
    }

    private func stopLocked(waitForProducer: Bool) {
        generation &+= 1
        pendingSeekWork?.cancel()
        pendingSeekWork = nil
        running = false
        mode = .none
        sourceMode = .none
        rendererNeedsRecovery = false
        onFailure = nil
        teardownSourcesLocked(waitForProducer: waitForProducer)
        synchronizer.rate = 0.0
        renderer.stopRequestingMediaData()
        renderer.flush()
    }

    private func teardownSourcesLocked(waitForProducer: Bool = true) {
        invalidateProducer()
        if let proc = activeProcess {
            if proc.isRunning { proc.terminate() }
            activeProcess = nil
        }
        try? activePipe?.fileHandleForReading.close()
        assetReader?.cancelReading()
        if waitForProducer { producerQueue.sync {} }
        activePipe = nil
        if let concat = tempConcatFile {
            try? FileManager.default.removeItem(at: concat)
            tempConcatFile = nil
        }
        assetReader = nil
        assetOutput = nil
        formatDesc = nil
        pendingEC3Frames.removeAll()
    }

    /// Builds FFmpeg input arguments supporting both single files and multi-segment seamless-branching Blu-ray discs.
    private func ffmpegInputArgsLocked(startSeconds: Double, drcZero: Bool, isStreamCopy: Bool = false) -> [String]? {
        var args = ["-nostdin", "-v", "error"]
        if drcZero { args.append(contentsOf: ["-drc_scale", "0"]) }
        if currentMediaPaths.count > 1 {
            let manifest = FileManager.default.temporaryDirectory
                .appendingPathComponent("mavlo-bd-\(UUID().uuidString).ffconcat")
            var body = "ffconcat version 1.0\n"
            for p in currentMediaPaths {
                let esc = p.replacingOccurrences(of: "'", with: "'\\''")
                body += "file '\(esc)'\n"
            }
            do {
                try body.write(to: manifest, atomically: true, encoding: .utf8)
                tempConcatFile = manifest
            } catch {
                return nil
            }
            args.append(contentsOf: ["-ss", String(format: "%.3f", max(0, startSeconds)),
                                     "-f", "concat", "-safe", "0", "-i", manifest.path])
        } else if isStreamCopy {
            // Input-only seek preserves intact E-AC-3 JOC Dolby Atmos syncframes without mid-substream slicing.
            let target = max(0.0, startSeconds)
            if target > 0.02 {
                args.append(contentsOf: ["-ss", String(format: "%.3f", target)])
            }
            args.append(contentsOf: ["-i", currentMediaPath])
        } else {
            // Decoded PCM: hybrid fast pre-seek + sample-accurate post-seek prevents start/resume audio repetition.
            let target = max(0.0, startSeconds)
            let preSeek = max(0.0, target - 2.0)
            let fineSeek = target - preSeek
            if preSeek > 0.05 {
                args.append(contentsOf: ["-ss", String(format: "%.3f", preSeek)])
            }
            args.append(contentsOf: ["-i", currentMediaPath])
            if fineSeek > 0.01 {
                args.append(contentsOf: ["-ss", String(format: "%.3f", fineSeek)])
            }
        }
        return args
    }

    private func prebufferSamplesLocked(count: Int) -> [CMSampleBuffer] {
        var samples = [CMSampleBuffer]()
        samples.reserveCapacity(count)
        for _ in 0..<count {
            let next: CMSampleBuffer?
            switch sourceMode {
            case .mp4AssetEC3:
                next = assetOutput?.copyNextSampleBuffer()
            case .fmp4PipeEC3:
                next = readNextMKVEC3SampleBufferLocked()
            case .pcmPipe:
                next = readNextPCMSampleBufferLocked()
            case .none:
                next = nil
            }
            if let next { samples.append(next) } else { break }
        }
        return samples
    }

    private func startAndPrimeLocked(at seconds: Double, sampledAt: TimeInterval, preferPCMOnFailure: Bool) -> Mode {
        let isSingle = currentMediaPaths.count <= 1
        let isMP4Family = isSingle && ["mp4", "m4v", "mov"].contains(URL(fileURLWithPath: currentMediaPath).pathExtension.lowercased())
        let tryEC3 = !preferPCMOnFailure && !forcePCM && abs(targetRate - 1.0) < 0.01 && currentCodec == "eac3"

        var primed: [CMSampleBuffer] = []
        var chosenMode: Mode = .none

        if tryEC3 && isMP4Family && startNativeEC3Passthrough(path: currentMediaPath, startSeconds: seconds) {
            sourceMode = .mp4AssetEC3
            primed = prebufferSamplesLocked(count: 24)
            if !primed.isEmpty {
                chosenMode = .ddPlusAtmos
            } else {
                teardownSourcesLocked()
                sourceMode = .none
            }
        }

        if chosenMode == .none && tryEC3 && !isMP4Family
            && startMKVEC3Passthrough(audioFFIndex: currentTrackFFIndex, startSeconds: seconds) {
            sourceMode = .fmp4PipeEC3
            primed = prebufferSamplesLocked(count: 24)
            if !primed.isEmpty {
                chosenMode = .ddPlusAtmos
            } else {
                teardownSourcesLocked()
                sourceMode = .none
            }
        }

        if chosenMode == .none
            && startDiscretePCMDecoder(audioFFIndex: currentTrackFFIndex, channels: channels, startSeconds: seconds) {
            sourceMode = .pcmPipe
            primed = prebufferSamplesLocked(count: 12)
            if !primed.isEmpty {
                chosenMode = channels >= 8 ? .discrete71 : .discrete51
            } else {
                teardownSourcesLocked()
                sourceMode = .none
            }
        }

        guard chosenMode != .none, !primed.isEmpty else { return .none }

        // Give CoreAudio time to start Bluetooth output against a fixed host deadline.
        let lead = pausedState || running ? 0.0 : 1.4
        let deadline = CMClockGetTime(CMClockGetHostTimeClock()).seconds + lead
        let mediaDeadline = SpatialAudioSync.projectedTime(seconds, sampledAt: sampledAt,
            now: deadline, rate: targetRate, paused: pausedState)
        if !pausedState {
            // Discard samples up to the running video clock. The first retained packet
            // should overlap the anchor, with the remaining packets kept for prebuffering.
            var consumed = 0
            while consumed < 120 {
                let target = mediaDeadline
                if primed.count > 1, CMSampleBufferGetPresentationTimeStamp(primed[1]).seconds <= target {
                    primed.removeFirst()
                } else if primed.count == 1, CMSampleBufferGetPresentationTimeStamp(primed[0]).seconds < target,
                          let next = prebufferSamplesLocked(count: 1).first {
                    primed.append(next)
                } else {
                    break
                }
                consumed += 1
            }
        }

        let bufferedCount = sourceMode == .pcmPipe ? 12 : 24
        if primed.count < bufferedCount {
            primed.append(contentsOf: prebufferSamplesLocked(count: bufferedCount - primed.count))
        }
        let firstPTS = CMSampleBufferGetPresentationTimeStamp(primed[0])
        let anchorTime = (firstPTS.isValid && firstPTS.isNumeric)
            ? firstPTS
            : CMTime(seconds: seconds, preferredTimescale: 48000)

        synchronizer.setRate(0.0, time: anchorTime)
        for sample in primed {
            renderer.enqueue(sample)
        }
        if renderer.status == .failed {
            recreateRendererLocked()
            teardownSourcesLocked()
            sourceMode = .none
            if !preferPCMOnFailure {
                return startAndPrimeLocked(at: seconds, sampledAt: sampledAt, preferPCMOnFailure: true)
            }
            return .none
        }

        lastClockSampleTime = -1.0
        lastClockSampleWall = CACurrentMediaTime()
        beginPumping()
        if !pausedState {
            rampVolumeInLocked()
        }
        if lead == 0 {
            synchronizer.setRate(pausedState ? 0 : targetRate, time: anchorTime)
        } else {
            let startHost = deadline + (anchorTime.seconds - mediaDeadline) / Double(targetRate)
            synchronizer.setRate(targetRate, time: anchorTime,
                atHostTime: CMTime(seconds: startHost, preferredTimescale: 1_000_000_000))
        }
        return chosenMode
    }

    private func restartLocked(at seconds: Double, sampledAt: TimeInterval? = nil, preferPCMOnFailure: Bool) {
        let reference = sampledAt ?? CACurrentMediaTime()
        if preferPCMOnFailure { forcePCM = true }
        lastRestartAt = CACurrentMediaTime()
        synchronizer.rate = 0.0
        if rendererNeedsRecovery || renderer.status == .failed {
            recreateRendererLocked()
        } else {
            renderer.stopRequestingMediaData()
            renderer.flush()
        }
        teardownSourcesLocked()
        sourceMode = .none

        let nextMode = startAndPrimeLocked(at: seconds, sampledAt: reference, preferPCMOnFailure: preferPCMOnFailure)
        if nextMode != .none {
            running = true
            mode = nextMode
            lastRestartAt = CACurrentMediaTime()
        } else {
            let failCB = onFailure
            running = false
            mode = .none
            sourceMode = .none
            failCB?()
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

    private static func readExact(_ count: Int, from handle: FileHandle) -> Data? {
        guard count > 0 else { return Data() }
        var out = Data()
        out.reserveCapacity(count)
        while out.count < count {
            guard let piece = try? handle.read(upToCount: count - out.count) else { return nil }
            if piece.isEmpty { return nil }
            out.append(piece)
        }
        return out
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readNextMP4Box(from handle: FileHandle) -> (type: String, payload: Data)? {
        guard let hdr = readExact(8, from: handle) else { return nil }
        let size32 = readBE32(hdr, at: 0)
        guard let type = String(data: hdr[4..<8], encoding: .ascii) else { return nil }
        let bodySize: Int
        if size32 == 1 {
            guard let ext = readExact(8, from: handle) else { return nil }
            let hi = UInt64(readBE32(ext, at: 0))
            let lo = UInt64(readBE32(ext, at: 4))
            let size64 = (hi << 32) | lo
            guard size64 >= 16, size64 < 64 * 1024 * 1024 else { return nil }
            bodySize = Int(size64 - 16)
        } else if size32 >= 8 {
            bodySize = Int(size32 - 8)
        } else {
            return nil
        }
        guard let payload = readExact(bodySize, from: handle) else { return nil }
        return (type, payload)
    }

    private static func extractEC3Config(from container: Data) -> (cookie: Data, sampleRate: Double)? {
        var cursor = 0
        while cursor + 8 <= container.count {
            let size = Int(readBE32(container, at: cursor))
            guard size >= 8, cursor + size <= container.count else { break }
            let type = String(data: container[(cursor + 4)..<(cursor + 8)], encoding: .ascii) ?? ""
            let body = Data(container[(cursor + 8)..<(cursor + size)])

            if type == "ec-3" && body.count >= 28 {
                let rateFixed = readBE32(body, at: 24)
                let rate = Double(rateFixed >> 16)
                let sub = Data(body[28..<body.count])
                var sCursor = 0
                while sCursor + 8 <= sub.count {
                    let sSize = Int(readBE32(sub, at: sCursor))
                    guard sSize >= 8, sCursor + sSize <= sub.count else { break }
                    let sType = String(data: sub[(sCursor + 4)..<(sCursor + 8)], encoding: .ascii) ?? ""
                    if sType == "dec3" {
                        let cookie = Data(sub[(sCursor + 8)..<(sCursor + sSize)])
                        return (cookie, rate >= 32000 ? rate : 48000.0)
                    }
                    sCursor += sSize
                }
            } else if type == "stsd" && body.count > 8 {
                if let found = extractEC3Config(from: Data(body[8..<body.count])) { return found }
            } else if ["moov", "trak", "mdia", "minf", "stbl"].contains(type) {
                if let found = extractEC3Config(from: body) { return found }
            }
            cursor += size
        }
        return nil
    }

    private static func parseMoofSamples(from moof: Data) -> [(size: Int, duration: Int64)] {
        var defaultDur: Int64 = 1536
        var defaultSize: Int = 0
        var results = [(size: Int, duration: Int64)]()

        func scan(_ buf: Data) {
            var cursor = 0
            while cursor + 8 <= buf.count {
                let size = Int(readBE32(buf, at: cursor))
                guard size >= 8, cursor + size <= buf.count else { break }
                let type = String(data: buf[(cursor + 4)..<(cursor + 8)], encoding: .ascii) ?? ""
                let body = Data(buf[(cursor + 8)..<(cursor + size)])
                if type == "traf" {
                    scan(body)
                } else if type == "tfhd" && body.count >= 8 {
                    let flags = readBE32(body, at: 0) & 0x00FF_FFFF
                    var off = 8
                    if (flags & 0x000001) != 0 { off += 8 }
                    if (flags & 0x000002) != 0 { off += 4 }
                    if (flags & 0x000008) != 0 && off + 4 <= body.count {
                        defaultDur = Int64(readBE32(body, at: off)); off += 4
                    }
                    if (flags & 0x000010) != 0 && off + 4 <= body.count {
                        defaultSize = Int(readBE32(body, at: off)); off += 4
                    }
                } else if type == "trun" && body.count >= 8 {
                    let flags = readBE32(body, at: 0) & 0x00FF_FFFF
                    let count = Int(readBE32(body, at: 4))
                    var off = 8
                    if (flags & 0x000001) != 0 { off += 4 }
                    if (flags & 0x000004) != 0 { off += 4 }
                    for _ in 0..<count {
                        var dur = defaultDur
                        var sz = defaultSize
                        if (flags & 0x000100) != 0 && off + 4 <= body.count {
                            dur = Int64(readBE32(body, at: off)); off += 4
                        }
                        if (flags & 0x000200) != 0 && off + 4 <= body.count {
                            sz = Int(readBE32(body, at: off)); off += 4
                        }
                        if (flags & 0x000400) != 0 { off += 4 }
                        if (flags & 0x000800) != 0 { off += 4 }
                        if sz > 0 { results.append((sz, dur > 0 ? dur : 1536)) }
                    }
                }
                cursor += size
            }
        }
        scan(moof)
        return results
    }

    private func startMKVEC3Passthrough(audioFFIndex: Int?, startSeconds: Double) -> Bool {
        guard var args = ffmpegInputArgsLocked(startSeconds: startSeconds, drcZero: false, isStreamCopy: true) else { return false }
        let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"
        args.append(contentsOf: [
            "-map", map, "-vn", "-sn", "-dn",
            "-c:a", "copy",
            "-f", "mp4",
            "-movflags", "frag_keyframe+empty_moov+default_base_moof",
            "-frag_duration", "250000",
            "-"
        ])
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
        proc.qualityOfService = .userInitiated
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return false }

        let handle = pipe.fileHandleForReading
        var cookie: Data?
        var rate = 48000.0
        for _ in 0..<6 {
            guard let box = Self.readNextMP4Box(from: handle) else { break }
            if box.type == "moov" {
                if let cfg = Self.extractEC3Config(from: box.payload) {
                    cookie = cfg.cookie
                    rate = cfg.sampleRate
                }
                break
            }
        }
        guard let dec3Cookie = cookie, !dec3Cookie.isEmpty else {
            if proc.isRunning { proc.terminate() }
            try? handle.close()
            return false
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatEnhancedAC3,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1536,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        let status = dec3Cookie.withUnsafeBytes { raw -> OSStatus in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: dec3Cookie.count,
                magicCookie: raw.baseAddress,
                extensions: nil,
                formatDescriptionOut: &desc
            )
        }
        guard status == noErr, let desc else {
            if proc.isRunning { proc.terminate() }
            try? handle.close()
            return false
        }

        self.sampleRate = rate
        self.formatDesc = desc
        self.nextPTS = CMTime(seconds: max(0, startSeconds), preferredTimescale: CMTimeScale(Int32(rate)))
        self.activeProcess = proc
        self.activePipe = pipe
        return true
    }

    private func readNextMKVEC3SampleBufferLocked() -> CMSampleBuffer? {
        guard let handle = activePipe?.fileHandleForReading,
              let desc = formatDesc else { return nil }

        if pendingEC3Frames.isEmpty {
            var moofSamples = [(size: Int, duration: Int64)]()
            while pendingEC3Frames.isEmpty {
                guard let box = Self.readNextMP4Box(from: handle) else { return nil }
                if box.type == "moof" {
                    moofSamples = Self.parseMoofSamples(from: box.payload)
                } else if box.type == "mdat" {
                    if moofSamples.isEmpty {
                        if !box.payload.isEmpty {
                            pendingEC3Frames.append((box.payload, 1536))
                        }
                    } else {
                        var offset = 0
                        for entry in moofSamples {
                            guard offset + entry.size <= box.payload.count else { break }
                            let slice = Data(box.payload[offset..<(offset + entry.size)])
                            pendingEC3Frames.append((slice, entry.duration))
                            offset += entry.size
                        }
                    }
                }
            }
        }

        guard !pendingEC3Frames.isEmpty else { return nil }
        let frame = pendingEC3Frames.removeFirst()
        let byteCount = frame.data.count
        guard byteCount > 0 else { return nil }

        var blockBuf: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuf
        ) == kCMBlockBufferNoErr, let blockBuf else { return nil }

        let copyOK = frame.data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuf, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard copyOK == kCMBlockBufferNoErr else { return nil }

        let ts = CMTimeScale(Int32(sampleRate))
        var packetDesc = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(byteCount)
        )
        var sampleBuf: CMSampleBuffer?
        let sStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuf,
            formatDescription: desc,
            sampleCount: 1,
            presentationTimeStamp: nextPTS,
            packetDescriptions: &packetDesc,
            sampleBufferOut: &sampleBuf
        )
        guard sStatus == noErr, let sampleBuf else { return nil }
        let stepSamples: Int64 = abs(frame.durationSamples - 1536) <= 128 ? 1536 : frame.durationSamples
        nextPTS = CMTimeAdd(nextPTS, CMTime(value: CMTimeValue(stepSamples), timescale: ts))
        return sampleBuf
    }

    private func startDiscretePCMDecoder(audioFFIndex: Int?, channels: Int, startSeconds: Double) -> Bool {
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

        guard var args = ffmpegInputArgsLocked(startSeconds: startSeconds, drcZero: true) else { return false }
        let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"
        let layoutArg = channels >= 8 ? "7.1" : "5.1"
        args.append(contentsOf: [
            "-map", map, "-vn", "-sn", "-dn",
            "-af", "aformat=channel_layouts=\(layoutArg)",
            "-ac", String(channels),
            "-ar", String(Int(sampleRate)),
            "-f", "f32le", "-"
        ])

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
        proc.qualityOfService = .userInitiated
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return false }
        self.activeProcess = proc
        self.activePipe = pipe
        return true
    }

    private func beginPumping() {
        let producer = startProducerLocked()
        queue.async { [weak self] in self?.pump(producer: producer) }
    }

    private func pump(producer: UInt64) {
        guard running else { return }
        // Never wait for FFmpeg on the renderer queue. Sync, seek, and Bluetooth
        // route recovery must stay responsive if a decoder is briefly starved.
        ringCond.lock()
        let isCurrent = producerGeneration == producer
        ringCond.unlock()
        guard isCurrent else { return }

        if renderer.status == .failed {
            if pausedState {
                rendererNeedsRecovery = true
            } else {
                recreateRendererLocked()
                restartLocked(at: lastKnownTime, preferPCMOnFailure: true)
            }
            return
        }

        for _ in 0..<24 {
            guard renderer.isReadyForMoreMediaData else { break }
            ringCond.lock()
            guard producerGeneration == producer else {
                ringCond.unlock()
                return
            }
            let sample = ringBuffer.isEmpty ? nil : ringBuffer.removeFirst()
            let eof = ringEOF
            ringCond.broadcast()
            ringCond.unlock()
            if let sample {
                renderer.enqueue(sample)
            } else {
                if eof { return }
                break
            }
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(pausedState ? 40 : 12)) { [weak self] in
            self?.pump(producer: producer)
        }
    }

    private func readNextPCMSampleBufferLocked() -> CMSampleBuffer? {
        guard let handle = activePipe?.fileHandleForReading,
              let desc = formatDesc else { return nil }
        let framesPerChunk = 4096
        let bytesPerFrame = channels * 4
        let targetBytes = framesPerChunk * bytesPerFrame

        var chunk = Data()
        chunk.reserveCapacity(targetBytes)
        while chunk.count < targetBytes {
            guard let piece = try? handle.read(upToCount: targetBytes - chunk.count) else { break }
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
        let sStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuf,
            formatDescription: desc,
            sampleCount: validFrames,
            presentationTimeStamp: nextPTS,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuf
        )
        guard sStatus == noErr, let sampleBuf else { return nil }
        nextPTS = CMTimeAdd(nextPTS, CMTime(value: CMTimeValue(validFrames), timescale: 48000))
        return sampleBuf
    }

    deinit {
        if let flushObserver {
            NotificationCenter.default.removeObserver(flushObserver)
        }
        stop()
    }
}

// MARK: - 7. CloudKit Private Database + Zero-Entitlement iCloud Drive Sync

actor CloudSyncManager {
    static let shared = CloudSyncManager()

    private let hasCloudKitEntitlement: Bool = {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: 2), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let containers = entitlements["com.apple.developer.icloud-container-identifiers"] as? [String],
              !containers.isEmpty else { return false }
        return true
    }()

    private var iCloudDriveFile: URL? {
        let mobileDocs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mobileDocs.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        let dir = mobileDocs.appendingPathComponent("Mavlo", isDirectory: true)
        let legacyDir = mobileDocs.appendingPathComponent("Defuse", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path),
           FileManager.default.fileExists(atPath: legacyDir.path) {
            try? FileManager.default.moveItem(at: legacyDir, to: dir)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("library-sync.json")
    }

    func statusLabel() -> String {
        if hasCloudKitEntitlement { return "iCloud (CloudKit)" }
        if iCloudDriveFile != nil { return "iCloud Drive" }
        return "Local Only"
    }

    private let deviceID: String = {
        let key = "continuityDeviceID"
        if let existing = UserDefaults.standard.string(forKey: key), UUID(uuidString: existing) != nil { return existing }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: key)
        return value
    }()

    private var continuityDirectory: URL? {
        guard let legacy = iCloudDriveFile else { return nil }
        let directory = legacy.deletingLastPathComponent().appendingPathComponent("Continuity", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        } catch { return nil }
    }

    private func cloudRecord(_ ck: CKRecord) -> CloudFilmRecord {
        if let data = ck["continuityData"] as? Data,
           let record = try? JSONDecoder().decode(CloudFilmRecord.self, from: data) { return record }
        return CloudFilmRecord(progress: ck["progress"] as? Double ?? 0,
                               watched: (ck["watched"] as? Int ?? 0) != 0,
                               rating: ck["rating"] as? Int ?? 0,
                               audioDelay: ck["audioDelay"] as? Double ?? 0,
                               subDelay: ck["subDelay"] as? Double ?? 0,
                               updatedAt: ck["updatedAt"] as? TimeInterval ?? 0)
    }

    func push(filmKey: String, record: CloudFilmRecord) async {
        guard record.isValid else { return }
        if let directory = continuityDirectory {
            CloudContinuityFiles(directory: directory).publish(record, key: filmKey, deviceID: deviceID)
        }

        if hasCloudKitEntitlement {
            let db = CKContainer.default().privateCloudDatabase
            let id = CKRecord.ID(recordName: "film-\(filmKey)")
            let ckRecord: CKRecord
            do {
                ckRecord = try await db.record(for: id)
                let prior = cloudRecord(ckRecord)
                guard prior.identity != record.identity,
                      prior.sameState(as: record) || CloudContinuity.heads([prior, record]).allSatisfy({ $0.identity == record.identity }) else { return }
            } catch let error as CKError where error.code == .unknownItem {
                ckRecord = CKRecord(recordType: "DefuseFilmState", recordID: id)
            } catch { return }
            ckRecord["progress"] = record.progress as CKRecordValue
            ckRecord["watched"] = (record.watched ? 1 : 0) as CKRecordValue
            ckRecord["rating"] = record.rating as CKRecordValue
            ckRecord["audioDelay"] = record.audioDelay as CKRecordValue
            ckRecord["subDelay"] = record.subDelay as CKRecordValue
            ckRecord["updatedAt"] = record.updatedAt as CKRecordValue
            if let data = try? JSONEncoder().encode(record) { ckRecord["continuityData"] = data as CKRecordValue }
            // CloudKit's record change tag rejects concurrent writes; the local journal
            // retains the change so the next pull can surface the conflict.
            do { _ = try await db.save(ckRecord) }
            catch let error as CKError where error.code == .invalidArguments || error.code == .serverRejectedRequest {
                // Older production schemas may not yet contain continuityData.
                ckRecord["continuityData"] = nil
                _ = try? await db.save(ckRecord)
            } catch { }
        }
    }

    func pullAll(filmKeys: [String]) async -> [String: [CloudFilmRecord]] {
        let keys = Set(filmKeys)
        var merged: [String: [CloudFilmRecord]] = [:]
        func include(_ values: [String: CloudFilmRecord]) {
            for (key, record) in values where keys.contains(key) && record.isValid {
                merged[key, default: []].append(record)
            }
        }
        if let file = iCloudDriveFile { include(CloudContinuityFiles.read(file)) }
        if let directory = continuityDirectory {
            for (key, records) in CloudContinuityFiles(directory: directory).records(keys: keys) {
                merged[key, default: []].append(contentsOf: records)
            }
        }
        if hasCloudKitEntitlement, !keys.isEmpty {
            let db = CKContainer.default().privateCloudDatabase
            let ids = keys.map { CKRecord.ID(recordName: "film-\($0)") }
            for offset in stride(from: 0, to: ids.count, by: 200) {
                let batch = Array(ids[offset..<min(offset + 200, ids.count)])
                if let results = try? await db.records(for: batch) {
                    for (id, result) in results {
                        if case .success(let ck) = result {
                            include([String(id.recordName.dropFirst(5)): cloudRecord(ck)])
                        }
                    }
                }
            }
        }
        return merged
    }

}

// MARK: - 8. Native AirPlay 2 Video & Surround/Atmos Streaming Engine (Local HTTP + Zero-Reencode fMP4 HLS)

private final class OnceResumeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func tryClaim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

final class LocalMediaHTTPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.mavlo.airplay.http", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var rootDirectory: URL?
    private var directFileURL: URL?
    private var directFilePathName: String = ""
    private(set) var port: UInt16 = 0

    func start(directory: URL?, directFile: URL?, directName: String = "") async -> URL? {
        stop()
        lock.lock()
        rootDirectory = directory
        directFileURL = directFile
        directFilePathName = directName
        lock.unlock()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwListener = try? NWListener(using: params, on: .any) else { return nil }

        let boundPort: UInt16? = await withCheckedContinuation { cont in
            let once = OnceResumeFlag()
            nwListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.tryClaim() { cont.resume(returning: nwListener.port?.rawValue) }
                case .failed, .cancelled:
                    if once.tryClaim() { cont.resume(returning: nil) }
                default:
                    break
                }
            }
            nwListener.newConnectionHandler = { [weak self] conn in
                self?.handle(connection: conn)
            }
            nwListener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2.0) {
                if once.tryClaim() { cont.resume(returning: nil) }
            }
        }

        guard let boundPort, boundPort > 0 else {
            nwListener.cancel()
            return nil
        }

        lock.lock()
        listener = nwListener
        port = boundPort
        lock.unlock()

        let host = Self.localLANIPv4() ?? "127.0.0.1"
        return URL(string: "http://\(host):\(boundPort)/")
    }

    func stop() {
        lock.lock()
        let active = listener
        listener = nil
        port = 0
        rootDirectory = nil
        directFileURL = nil
        directFilePathName = ""
        lock.unlock()
        active?.cancel()
    }

    deinit {
        stop()
    }

    private static func localLANIPv4() -> String? {
        var addrList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrList) == 0, let first = addrList else { return nil }
        defer { freeifaddrs(addrList) }

        var preferred: String?
        var fallback: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first

        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let sa = ptr.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }

            var hostBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let ok = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sinPtr in
                var addr = sinPtr.pointee.sin_addr
                return inet_ntop(AF_INET, &addr, &hostBuf, socklen_t(INET_ADDRSTRLEN)) != nil
            }
            guard ok else { continue }
            let ip = String(cString: hostBuf)
            guard !ip.hasPrefix("169.254.") else { continue }

            let iface = String(cString: ptr.pointee.ifa_name)
            if iface == "en0" || iface == "en1" {
                preferred = ip
                break
            } else if fallback == nil {
                fallback = ip
            }
        }
        return preferred ?? fallback
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, accumulated: Data())
    }

    private func receiveRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data { buffer.append(data) }

            let headerDelimiter = Data([13, 10, 13, 10])
            if buffer.range(of: headerDelimiter) != nil || isComplete || buffer.count >= 16384 {
                self.serve(requestData: buffer, on: connection)
            } else {
                self.receiveRequest(on: connection, accumulated: buffer)
            }
        }
    }

    private func resolveFile(for rawPath: String) -> URL? {
        let cleanPath = rawPath
            .split(separator: "?", maxSplits: 1).first
            .map(String.init)?
            .removingPercentEncoding ?? ""
        let trimmed = cleanPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty, !trimmed.contains("..") else { return nil }

        lock.lock()
        let direct = directFileURL
        let directName = directFilePathName
        let root = rootDirectory
        lock.unlock()

        if let direct, !directName.isEmpty, trimmed == directName {
            return direct
        }
        guard let root else { return nil }
        let candidate = root.appendingPathComponent(trimmed).standardizedFileURL
        guard candidate.path.hasPrefix(root.standardizedFileURL.path),
              FileManager.default.fileExists(atPath: candidate.path) else { return nil }
        return candidate
    }

    private func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "m4s", "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "ts": return "video/mp2t"
        case "vtt": return "text/vtt; charset=utf-8"
        default: return "application/octet-stream"
        }
    }

    private func serve(requestData: Data, on connection: NWConnection) {
        guard let text = String(data: requestData, encoding: .utf8) else {
            sendSimpleStatus("400 Bad Request", on: connection)
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimpleStatus("400 Bad Request", on: connection)
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimpleStatus("400 Bad Request", on: connection)
            return
        }
        let method = String(parts[0]).uppercased()
        guard method == "GET" || method == "HEAD" else {
            sendSimpleStatus("405 Method Not Allowed", on: connection)
            return
        }
        guard let fileURL = resolveFile(for: String(parts[1])),
              let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let totalSize = (attrs[.size] as? NSNumber)?.int64Value, totalSize >= 0 else {
            sendSimpleStatus("404 Not Found", on: connection)
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        var start: Int64 = 0
        var end: Int64 = max(0, totalSize - 1)
        var isPartial = false

        if let rangeHeader, rangeHeader.lowercased().hasPrefix("bytes="), totalSize > 0 {
            let spec = rangeHeader.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if bounds.count == 2 {
                if bounds[0].isEmpty, let suffix = Int64(bounds[1]), suffix > 0 {
                    start = max(0, totalSize - suffix)
                    end = totalSize - 1
                    isPartial = true
                } else if let s = Int64(bounds[0]), s >= 0, s < totalSize {
                    start = s
                    if !bounds[1].isEmpty, let e = Int64(bounds[1]) {
                        end = min(totalSize - 1, max(start, e))
                    } else {
                        end = totalSize - 1
                    }
                    isPartial = true
                }
            }
        }

        let length = totalSize > 0 ? (end - start + 1) : 0
        let status = isPartial ? "206 Partial Content" : "200 OK"
        var headers = "HTTP/1.1 \(status)\r\n"
        headers += "Content-Type: \(mimeType(for: fileURL))\r\n"
        headers += "Accept-Ranges: bytes\r\n"
        headers += "Content-Length: \(length)\r\n"
        if isPartial {
            headers += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
        }
        headers += "Cache-Control: no-cache\r\n"
        headers += "Connection: close\r\n\r\n"

        guard let headerData = headers.data(using: .utf8) else {
            connection.cancel()
            return
        }

        if method == "HEAD" || length == 0 {
            connection.send(content: headerData, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            sendSimpleStatus("500 Internal Server Error", on: connection)
            return
        }
        do {
            try handle.seek(toOffset: UInt64(start))
        } catch {
            try? handle.close()
            sendSimpleStatus("500 Internal Server Error", on: connection)
            return
        }

        connection.send(content: headerData, completion: .contentProcessed { [weak self] err in
            if err != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            self?.streamChunk(handle: handle, remaining: length, on: connection)
        })
    }

    private func streamChunk(handle: FileHandle, remaining: Int64, on connection: NWConnection) {
        guard remaining > 0 else {
            try? handle.close()
            connection.cancel()
            return
        }
        let chunkSize = Int(min(Int64(262_144), remaining))
        let chunk = (try? handle.read(upToCount: chunkSize)) ?? Data()
        guard !chunk.isEmpty else {
            try? handle.close()
            connection.cancel()
            return
        }
        let nextRemaining = remaining - Int64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] err in
            if err != nil || nextRemaining <= 0 {
                try? handle.close()
                connection.cancel()
                return
            }
            self?.streamChunk(handle: handle, remaining: nextRemaining, on: connection)
        })
    }

    private func sendSimpleStatus(_ status: String, on connection: NWConnection) {
        let msg = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: msg.data(using: .utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

@MainActor
final class AirPlayVideoEngine {
    let player: AVPlayer
    private let httpServer = LocalMediaHTTPServer()
    private var remuxProcess: Process?
    private var tempDirectory: URL?
    private var prepareTask: Task<Void, Never>?
    private var kvoExternal: NSKeyValueObservation?
    private var kvoRate: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var preparedSignature = ""
    private var hlsStartOffset: Double = 0
    private var lastPreparedParams: (url: URL, vCodec: String, aCodec: String, aIdx: Int?, aCh: Int, subPath: String?, subIdx: Int?, isDV: Bool, dur: Double)?

    private(set) var isExternalPlaybackActive = false
    private(set) var qualityLabel = ""
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPaused: Bool = true

    var onExternalPlaybackChanged: ((Bool) -> Void)?
    var onTimeUpdate: ((Double, Double, Bool) -> Void)?
    var onPlaybackEnded: (() -> Void)?

    init() {
        let p = AVPlayer()
        p.allowsExternalPlayback = true
        p.preventsDisplaySleepDuringVideoPlayback = true
        p.automaticallyWaitsToMinimizeStalling = true
        p.actionAtItemEnd = .pause
        p.volume = 0
        self.player = p

        kvoExternal = p.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] player, _ in
            let active = player.isExternalPlaybackActive
            Task { @MainActor [weak self] in
                guard let self, self.isExternalPlaybackActive != active else { return }
                self.isExternalPlaybackActive = active
                if !active {
                    self.player.pause()
                    self.player.volume = 0
                }
                self.onExternalPlaybackChanged?(active)
            }
        }

        kvoRate = p.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let pausedNow = player.timeControlStatus == .paused
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPaused = pausedNow
                if self.isExternalPlaybackActive {
                    self.onTimeUpdate?(self.currentTime, self.duration, pausedNow)
                }
            }
        }

        timeObserver = p.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] cmTime in
            let sec = cmTime.seconds
            Task { @MainActor [weak self] in
                guard let self, self.isExternalPlaybackActive, sec.isFinite else { return }
                self.currentTime = max(0, sec)
                if let itemDur = self.player.currentItem?.duration.seconds, itemDur.isFinite, itemDur > 0 {
                    self.duration = itemDur
                }
                self.onTimeUpdate?(self.currentTime, self.duration, self.player.timeControlStatus == .paused)
            }
        }
    }

    func prepare(mediaURL: URL,
                 videoCodec: String,
                 audioCodec: String,
                 audioFFIndex: Int?,
                 audioChannels: Int,
                 subtitlePath: String?,
                 subtitleFFIndex: Int?,
                 isDolbyVision: Bool = false,
                 startSeconds: Double,
                 totalDuration: Double,
                 forceRestart: Bool = false) {
        let sig = "\(mediaURL.absoluteString)|\(videoCodec)|\(audioCodec)|\(audioFFIndex ?? -1)|\(subtitlePath ?? "")|\(subtitleFFIndex ?? -1)|\(isDolbyVision)"
        if !forceRestart && sig == preparedSignature && player.currentItem != nil {
            return
        }
        preparedSignature = sig
        lastPreparedParams = (mediaURL, videoCodec, audioCodec, audioFFIndex, audioChannels, subtitlePath, subtitleFFIndex, isDolbyVision, totalDuration)
        duration = totalDuration
        hlsStartOffset = 0
        prepareTask?.cancel()

        prepareTask = Task { [weak self] in
            guard let self else { return }
            self.cleanupRemux()

            if !mediaURL.isFileURL {
                self.qualityLabel = "AirPlay 2 · Direct Stream"
                self.loadPlayerItem(url: mediaURL, startSeconds: startSeconds)
                return
            }

            let path = mediaURL.path
            let ext = mediaURL.pathExtension.lowercased()
            let vCodec = videoCodec.lowercased()
            let aCodec = audioCodec.lowercased()
            let isMP4Family = ["mp4", "m4v", "mov"].contains(ext)
            let isAppleVideo = ["hevc", "h265", "h264", "avc"].contains(vCodec) || vCodec.isEmpty
            let isAppleAudio = ["eac3", "ac3", "aac", "alac", "mp3", ""].contains(aCodec)
            let hasExternalSub = subtitlePath != nil

            if isMP4Family && isAppleVideo && isAppleAudio && !hasExternalSub {
                let fileName = "direct.\(ext)"
                guard let baseURL = await self.httpServer.start(directory: nil, directFile: mediaURL, directName: fileName),
                      !Task.isCancelled else { return }
                let streamURL = baseURL.appendingPathComponent(fileName)
                let audioTag = aCodec == "eac3" ? "DD+ Atmos" : (aCodec == "ac3" ? "Dolby 5.1" : "Original Audio")
                self.qualityLabel = "AirPlay 2 · Direct Bit-Exact · \(audioTag)"
                self.loadPlayerItem(url: streamURL, startSeconds: startSeconds)
                return
            }

            let dir = cache.appendingPathComponent("airplay-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.tempDirectory = dir

            guard let baseURL = await self.httpServer.start(directory: dir, directFile: nil),
                  !Task.isCancelled else { return }

            let hasVTT = await Self.extractWebVTTIfPossible(
                mediaPath: path,
                subtitlePath: subtitlePath,
                subtitleFFIndex: subtitleFFIndex,
                duration: max(totalDuration, 36000),
                outputDir: dir
            )
            guard !Task.isCancelled else { return }

            let videoCopyHEVC = (vCodec == "hevc" || vCodec == "h265")
            let videoCopyH264 = (vCodec == "h264" || vCodec == "avc")
            let audioCopy = ["eac3", "ac3", "aac"].contains(aCodec)

            let seekStart = max(0, startSeconds)
            self.hlsStartOffset = seekStart > 1.0 ? seekStart : 0

            var args = ["-nostdin", "-v", "error", "-y"]
            if !audioCopy {
                args.append(contentsOf: ["-drc_scale", "0"])
            }
            if self.hlsStartOffset > 0 {
                args.append(contentsOf: ["-ss", String(format: "%.2f", self.hlsStartOffset)])
            }
            args.append(contentsOf: ["-i", path, "-map", "0:v:0"])
            if let aIdx = audioFFIndex {
                args.append(contentsOf: ["-map", "0:\(aIdx)"])
            } else {
                args.append(contentsOf: ["-map", "0:a:0?"])
            }
            args.append(contentsOf: ["-sn", "-dn"])

            if videoCopyHEVC {
                args.append(contentsOf: ["-c:v", "copy", "-tag:v", isDolbyVision ? "dvh1" : "hvc1"])
            } else if videoCopyH264 {
                args.append(contentsOf: ["-c:v", "copy", "-tag:v", "avc1"])
            } else {
                args.append(contentsOf: ["-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-tag:v", "hvc1", "-b:v", "22M"])
            }

            if audioCopy {
                args.append(contentsOf: ["-c:a", "copy"])
            } else {
                let outCh = max(2, min(6, audioChannels > 0 ? audioChannels : 6))
                args.append(contentsOf: ["-c:a", "eac3", "-b:a", outCh >= 6 ? "768k" : "384k", "-ac", String(outCh)])
            }

            args.append(contentsOf: [
                "-f", "hls",
                "-hls_time", "4",
                "-hls_list_size", "0",
                "-hls_playlist_type", "event",
                "-hls_segment_type", "fmp4",
                "-hls_flags", "independent_segments+temp_file",
                "-hls_fmp4_init_filename", "init.mp4",
                "-hls_segment_filename", dir.appendingPathComponent("seg_%05d.m4s").path,
                dir.appendingPathComponent("stream.m3u8").path
            ])

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            proc.qualityOfService = .userInitiated
            proc.arguments = args
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do { try proc.run() } catch { return }
            self.remuxProcess = proc

            let videoTag = videoCopyHEVC ? (isDolbyVision ? "Dolby Vision Remux" : "HEVC Remux") : (videoCopyH264 ? "Remux Bit-Exact" : "HEVC 10-bit")
            let audioTag = audioCopy ? (aCodec == "eac3" ? "DD+ Atmos" : "Original Audio") : "E-AC-3 5.1 768k"
            self.qualityLabel = "AirPlay 2 · \(videoTag) · \(audioTag)"

            let streamM3U8 = dir.appendingPathComponent("stream.m3u8")
            for _ in 0..<45 {
                if Task.isCancelled { return }
                if let text = try? String(contentsOf: streamM3U8, encoding: .utf8),
                   text.contains(".m4s") {
                    break
                }
                try? await Task.sleep(for: .milliseconds(140))
            }
            guard !Task.isCancelled else { return }

            let finalURL: URL
            if hasVTT {
                let codecStr = videoCopyHEVC ? (isDolbyVision ? "dvh1.08.06,ec-3" : "hvc1.2.4.L153.B0,ec-3") : "avc1.640028,ec-3"
                let master = """
                #EXTM3U
                #EXT-X-VERSION:7
                #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Subtitles",DEFAULT=YES,AUTOSELECT=YES,FORCED=NO,URI="sub.m3u8"
                #EXT-X-STREAM-INF:BANDWIDTH=25000000,CODECS="\(codecStr)",SUBTITLES="subs"
                stream.m3u8
                """
                let masterFile = dir.appendingPathComponent("master.m3u8")
                try? master.write(to: masterFile, atomically: true, encoding: .utf8)
                finalURL = baseURL.appendingPathComponent("master.m3u8")
            } else {
                finalURL = baseURL.appendingPathComponent("stream.m3u8")
            }

            self.loadPlayerItem(url: finalURL, startSeconds: self.hlsStartOffset > 0 ? 0 : startSeconds)
        }
    }

    private static func extractWebVTTIfPossible(mediaPath: String,
                                                subtitlePath: String?,
                                                subtitleFFIndex: Int?,
                                                duration: Double,
                                                outputDir: URL) async -> Bool {
        guard subtitlePath != nil || subtitleFFIndex != nil else { return false }
        return await Task.detached(priority: .userInitiated) {
            let vttFile = outputDir.appendingPathComponent("sub.vtt")
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            task.qualityOfService = .userInitiated
            if let subtitlePath {
                task.arguments = ["-nostdin", "-v", "error", "-y", "-i", subtitlePath, "-c:s", "webvtt", vttFile.path]
            } else if let idx = subtitleFFIndex {
                task.arguments = ["-nostdin", "-v", "error", "-y", "-i", mediaPath, "-map", "0:\(idx)", "-c:s", "webvtt", vttFile.path]
            } else {
                return false
            }
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            do { try task.run(); task.waitUntilExit() } catch { return false }
            guard task.terminationStatus == 0,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: vttFile.path),
                  let size = (attrs[.size] as? NSNumber)?.intValue, size > 16 else { return false }

            let dur = max(60, Int(duration.rounded(.up)))
            let subPlaylist = """
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:\(dur)
            #EXT-X-MEDIA-SEQUENCE:0
            #EXT-X-PLAYLIST-TYPE:VOD
            #EXTINF:\(dur).0,
            sub.vtt
            #EXT-X-ENDLIST
            """
            try? subPlaylist.write(to: outputDir.appendingPathComponent("sub.m3u8"), atomically: true, encoding: .utf8)
            return true
        }.value
    }

    private func loadPlayerItem(url: URL, startSeconds: Double) {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 12
        player.replaceCurrentItem(with: item)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isExternalPlaybackActive else { return }
                self.onPlaybackEnded?()
            }
        }
        if startSeconds > 0.5 {
            let cm = CMTime(seconds: startSeconds, preferredTimescale: 600)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if isExternalPlaybackActive {
            player.volume = 1.0
            player.play()
        } else {
            player.volume = 0.0
            player.pause()
        }
    }

    func activate(at seconds: Double, volume: Float, muted: Bool, rate: Float) {
        currentTime = max(0, seconds)
        player.volume = muted ? 0.0 : max(0, min(1, volume))
        player.isMuted = muted
        let cm = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isExternalPlaybackActive else { return }
                self.player.rate = max(0.5, min(2.0, rate))
            }
        }
    }

    func togglePlayPause(rate: Float = 1.0) {
        if player.timeControlStatus == .paused {
            player.rate = max(0.5, min(2.0, rate))
        } else {
            player.pause()
        }
    }

    func setPaused(_ paused: Bool, rate: Float = 1.0) {
        if paused { player.pause() }
        else { player.rate = max(0.5, min(2.0, rate)) }
    }

    func seek(to seconds: Double) {
        currentTime = max(0, seconds)
        if remuxProcess != nil, let p = lastPreparedParams {
            let rel = currentTime - hlsStartOffset
            let loadedEnd = player.currentItem?.seekableTimeRanges.last?.timeRangeValue.end.seconds ?? 0
            if rel < 0 || (loadedEnd > 0 && rel > loadedEnd - 2.0) {
                prepare(
                    mediaURL: p.url,
                    videoCodec: p.vCodec,
                    audioCodec: p.aCodec,
                    audioFFIndex: p.aIdx,
                    audioChannels: p.aCh,
                    subtitlePath: p.subPath,
                    subtitleFFIndex: p.subIdx,
                    isDolbyVision: p.isDV,
                    startSeconds: currentTime,
                    totalDuration: p.dur,
                    forceRestart: true
                )
                return
            }
            let cm = CMTime(seconds: max(0, rel), preferredTimescale: 600)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
            return
        }
        let cm = CMTime(seconds: currentTime, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setVolume(_ normalized: Float, muted: Bool) {
        player.isMuted = muted
        player.volume = muted ? 0.0 : max(0, min(1, normalized))
    }

    func setRate(_ rate: Float) {
        if player.timeControlStatus != .paused {
            player.rate = max(0.5, min(2.0, rate))
        }
    }

    func returnToMac() -> Double {
        let resumeAt = player.currentTime().seconds.isFinite ? max(0, player.currentTime().seconds) : currentTime
        player.pause()
        player.allowsExternalPlayback = false
        player.replaceCurrentItem(with: nil)
        preparedSignature = ""
        isExternalPlaybackActive = false
        player.allowsExternalPlayback = true
        return resumeAt
    }

    private func cleanupRemux() {
        if let proc = remuxProcess {
            if proc.isRunning { proc.terminate() }
            remuxProcess = nil
        }
        if let dir = tempDirectory {
            try? FileManager.default.removeItem(at: dir)
            tempDirectory = nil
        }
    }

    func stop() {
        prepareTask?.cancel()
        prepareTask = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        kvoExternal?.invalidate()
        kvoExternal = nil
        kvoRate?.invalidate()
        kvoRate = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        httpServer.stop()
        cleanupRemux()
        isExternalPlaybackActive = false
        preparedSignature = ""
        qualityLabel = ""
    }
}

struct AirPlayRouteButton: NSViewRepresentable {
    @Environment(\.mavloAccent) private var accent
    let engine: AirPlayVideoEngine
    let onWillPresent: () -> Void

    @MainActor
    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var onWillPresent: () -> Void
        init(onWillPresent: @escaping () -> Void) {
            self.onWillPresent = onWillPresent
        }

        nonisolated func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            Task { @MainActor [weak self] in
                self?.onWillPresent()
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onWillPresent: onWillPresent)
    }

    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.player = engine.player
        picker.delegate = context.coordinator
        picker.isRoutePickerButtonBordered = false
        picker.setRoutePickerButtonColor(.white, for: .normal)
        picker.setRoutePickerButtonColor(NSColor(accent.color), for: .active)
        return picker
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        context.coordinator.onWillPresent = onWillPresent
        nsView.setRoutePickerButtonColor(NSColor(accent.color), for: .active)
        if nsView.player !== engine.player {
            nsView.player = engine.player
        }
    }
}

// MARK: - 9. Reference Cinema GLSL Shaders & Per-Display 3D `.cube` LUT Calibration

enum CinemaShaderCatalog {
    private static var shaderDir: URL {
        let dir = cache.appendingPathComponent("shaders", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func cflChromaShaderPath() -> String? {
        let file = shaderDir.appendingPathComponent("cfl_chroma_v1.glsl")
        let source = """
        //!HOOK CHROMA
        //!BIND HOOKED
        //!BIND LUMA
        //!WIDTH LUMA.w
        //!HEIGHT LUMA.h
        //!OFFSET ALIGN
        //!DESC Mavlo CfL Chroma-from-Luma 4:2:0 to 4:4:4 Reconstruction

        vec4 hook() {
            vec2 chromaBase = HOOKED_texOff(0).rg;
            float lumaCenter = LUMA_tex(HOOKED_pos).r;

            vec2 c00 = HOOKED_texOff(vec2(-0.5, -0.5)).rg;
            vec2 c10 = HOOKED_texOff(vec2( 0.5, -0.5)).rg;
            vec2 c01 = HOOKED_texOff(vec2(-0.5,  0.5)).rg;
            vec2 c11 = HOOKED_texOff(vec2( 0.5,  0.5)).rg;

            float l00 = LUMA_tex(HOOKED_pos + vec2(-0.5, -0.5) * HOOKED_pt).r;
            float l10 = LUMA_tex(HOOKED_pos + vec2( 0.5, -0.5) * HOOKED_pt).r;
            float l01 = LUMA_tex(HOOKED_pos + vec2(-0.5,  0.5) * HOOKED_pt).r;
            float l11 = LUMA_tex(HOOKED_pos + vec2( 0.5,  0.5) * HOOKED_pt).r;

            float lMean = 0.25 * (l00 + l10 + l01 + l11);
            vec2 cMean = 0.25 * (c00 + c10 + c01 + c11);

            float dl00 = l00 - lMean;
            float dl10 = l10 - lMean;
            float dl01 = l01 - lMean;
            float dl11 = l11 - lMean;

            float varL = dl00 * dl00 + dl10 * dl10 + dl01 * dl01 + dl11 * dl11 + 1e-4;
            vec2 covLC = dl00 * (c00 - cMean) + dl10 * (c10 - cMean)
                       + dl01 * (c01 - cMean) + dl11 * (c11 - cMean);
            vec2 alpha = clamp(covLC / varL, vec2(-1.2), vec2(1.2));

            vec2 cMin = min(min(c00, c10), min(c01, c11));
            vec2 cMax = max(max(c00, c10), max(c01, c11));
            vec2 predicted = clamp(cMean + alpha * (lumaCenter - lMean), cMin, cMax);

            vec2 outChroma = mix(chromaBase, predicted, 0.55);
            return vec4(outChroma, 0.0, 1.0);
        }
        """
        do {
            try source.write(to: file, atomically: true, encoding: .utf8)
            return file.path
        } catch {
            return nil
        }
    }

    static func ssimDownscalerShaderPath() -> String? {
        let file = shaderDir.appendingPathComponent("ssim_downscaler_v1.glsl")
        let source = """
        //!HOOK POSTKERNEL
        //!BIND HOOKED
        //!WHEN OUTPUT.w LUMA.w < OUTPUT.h LUMA.h < *
        //!DESC Mavlo Perceptual SSim-Guided Downscaler (4K -> 1080p/1200p/1440p)

        float lumaOf(vec3 rgb) {
            return dot(rgb, vec3(0.2126, 0.7152, 0.0722));
        }

        vec4 hook() {
            vec4 c = HOOKED_texOff(0);
            vec3 n  = HOOKED_texOff(vec2( 0.0, -1.0)).rgb;
            vec3 s  = HOOKED_texOff(vec2( 0.0,  1.0)).rgb;
            vec3 w  = HOOKED_texOff(vec2(-1.0,  0.0)).rgb;
            vec3 e  = HOOKED_texOff(vec2( 1.0,  0.0)).rgb;
            vec3 mean = 0.25 * (n + s + w + e);

            float lc = lumaOf(c.rgb);
            float lm = lumaOf(mean);
            float lMin = min(lc, min(min(lumaOf(n), lumaOf(s)), min(lumaOf(w), lumaOf(e))));
            float lMax = max(lc, max(max(lumaOf(n), lumaOf(s)), max(lumaOf(w), lumaOf(e))));

            float detail = lc - lm;
            float boosted = clamp(lc + detail * 0.22, lMin, lMax);
            float scale = (lc > 1e-4) ? (boosted / lc) : 1.0;
            vec3 rgb = max(c.rgb * clamp(scale, 0.85, 1.18), vec3(0.0));
            return vec4(rgb, c.a);
        }
        """
        do {
            try source.write(to: file, atomically: true, encoding: .utf8)
            return file.path
        } catch {
            return nil
        }
    }

    static func cinemaUpscalerShaderPath() -> String? {
        let file = shaderDir.appendingPathComponent("cinema_upscaler_v1.glsl")
        let source = """
        //!HOOK POSTKERNEL
        //!BIND HOOKED
        //!WHEN OUTPUT.w LUMA.w > OUTPUT.h LUMA.h > *
        //!DESC Mavlo Adaptive Contrast-Aware Cinema Upscaler

        float lumaOf(vec3 rgb) {
            return dot(rgb, vec3(0.2126, 0.7152, 0.0722));
        }

        vec4 hook() {
            vec4 c = HOOKED_texOff(0);
            vec3 a = HOOKED_texOff(vec2( 0.0, -1.0)).rgb;
            vec3 b = HOOKED_texOff(vec2( 0.0,  1.0)).rgb;
            vec3 d = HOOKED_texOff(vec2(-1.0,  0.0)).rgb;
            vec3 e = HOOKED_texOff(vec2( 1.0,  0.0)).rgb;

            vec3 mn = min(c.rgb, min(min(a, b), min(d, e)));
            vec3 mx = max(c.rgb, max(max(a, b), max(d, e)));
            vec3 amp = clamp(min(mn, 1.0 - mx) / max(mx, vec3(1e-4)), vec3(0.0), vec3(1.0));
            vec3 w = -sqrt(amp) * 0.14;
            vec3 sharp = (c.rgb + (a + b + d + e) * w) / max(vec3(1.0) + 4.0 * w, vec3(0.25));
            return vec4(clamp(sharp, mn, mx), c.a);
        }
        """
        do {
            try source.write(to: file, atomically: true, encoding: .utf8)
            return file.path
        } catch {
            return nil
        }
    }

    static func lutPath(for displayID: CGDirectDisplayID) -> String? {
        let key = "lut.\(displayID)"
        guard let path = defaults.string(forKey: key), !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    static func saveLUTPath(_ path: String?, for displayID: CGDirectDisplayID) {
        let key = "lut.\(displayID)"
        if let path, !path.isEmpty {
            defaults.set(path, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private static var builtInSOFAFile: URL {
        let dir = cache.appendingPathComponent("hrtf", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("mit_kemar_normal_pinna.sofa")
    }

    static func sofaPath() -> String? {
        guard let path = defaults.string(forKey: "customSofaHRTF"), !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    static func effectiveSOFAPath() -> String? {
        if let custom = sofaPath() { return custom }
        let builtIn = builtInSOFAFile
        if FileManager.default.fileExists(atPath: builtIn.path) { return builtIn.path }
        return nil
    }

    static func ensureBuiltInSOFA() async -> String? {
        if let existing = effectiveSOFAPath() { return existing }
        let dest = builtInSOFAFile
        let mirrors = [
            "https://sofacoustics.org/data/database/mit/mit_kemar_normal_pinna.sofa",
            "https://raw.githubusercontent.com/hoene/libmysofa/main/share/default.sofa"
        ]
        for raw in mirrors {
            guard let url = URL(string: raw) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 15)
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               data.count > 65_536 {
                do {
                    try data.write(to: dest, options: .atomic)
                    return dest.path
                } catch {}
            }
        }
        return nil
    }

    static func saveSOFAPath(_ path: String?) {
        if let path, !path.isEmpty {
            defaults.set(path, forKey: "customSofaHRTF")
        } else {
            defaults.removeObject(forKey: "customSofaHRTF")
        }
    }
}

// MARK: - 10. Background EBU R128 Static Loudness Normalization (Zero Pumping)

actor LoudnessAnalyzer {
    static let shared = LoudnessAnalyzer()
    private var inFlight = Set<String>()

    nonisolated func cachedLUFS(for filmKey: String) -> Double? {
        let key = "dlufs." + filmKey
        guard defaults.object(forKey: key) != nil else { return nil }
        let val = defaults.double(forKey: key)
        return (val > -60 && val < 0) ? val : nil
    }

    func measure(mediaPath: String, filmKey: String, audioFFIndex: Int?, sourceChannels: Int = 2, duration: Double) async -> Double? {
        if let hit = cachedLUFS(for: filmKey) { return hit }
        guard duration > 30, FileManager.default.fileExists(atPath: mediaPath),
              !inFlight.contains(filmKey) else { return nil }
        inFlight.insert(filmKey)
        defer { inFlight.remove(filmKey) }

        let result = await Task.detached(priority: .background) { () -> Double? in
            let sampleStart = max(10.0, duration * 0.25)
            let sampleDur = min(180.0, max(30.0, duration * 0.30))
            let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"
            // Speech-band dialogue-gated loudness (isolating Center FC on 5.1/7.1) for true Dialnorm consistency.
            let af = sourceChannels >= 6
                ? "pan=mono|c0=0.72*FC+0.14*FL+0.14*FR,highpass=f=250,lowpass=f=3400,ebur128=framelog=quiet"
                : "highpass=f=250,lowpass=f=3400,ebur128=framelog=quiet"
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            task.qualityOfService = .background
            task.arguments = [
                "-nostdin", "-v", "info",
                "-drc_scale", "0",
                "-ss", String(format: "%.1f", sampleStart),
                "-t", String(format: "%.1f", sampleDur),
                "-i", mediaPath,
                "-map", map, "-vn", "-sn", "-dn",
                "-af", af,
                "-f", "null", "-"
            ]
            let errPipe = Pipe()
            task.standardOutput = FileHandle.nullDevice
            task.standardError = errPipe
            do { try task.run() } catch { return nil }
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard let text = String(data: errData, encoding: .utf8) else { return nil }
            for line in text.split(whereSeparator: \.isNewline).reversed() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("I:") && trimmed.contains("LUFS") {
                    let tokens = trimmed.split(whereSeparator: \.isWhitespace)
                    if tokens.count >= 2, let lufs = Double(tokens[1]), lufs > -60, lufs < 0 {
                        return lufs
                    }
                }
            }
            return nil
        }.value

        if let result {
            defaults.set(result, forKey: "dlufs." + filmKey)
        }
        return result
    }

    static func gainDB(forIntegratedLUFS lufs: Double, targetLUFS: Double = -24.0) -> Double {
        let delta = targetLUFS - lufs
        return max(-6.0, min(6.0, (delta * 10.0).rounded() / 10.0))
    }
}

// MARK: - 11. Wired Headphone / IEM AutoEQ Parametric EQ Parser

enum AutoEQStore {
    struct Profile: Codable, Sendable {
        let name: String
        let filterString: String
        let bandCount: Int
    }

    static func parseEqualizerAPO(_ text: String, name: String) -> Profile? {
        var filters = [String]()
        var bands = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.lowercased().hasPrefix("preamp:") {
                let parts = line.dropFirst(7).trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace)
                if let valStr = parts.first, let db = Double(valStr), abs(db) >= 0.1 {
                    let clamped = max(-18.0, min(6.0, db))
                    filters.append(String(format: "volume=%.2fdB", clamped))
                }
            } else if line.lowercased().hasPrefix("filter") {
                let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
                guard tokens.contains(where: { $0.uppercased() == "ON" }) else { continue }
                var fc: Double?
                var gain: Double?
                var q: Double?
                var kind = "PK"
                for i in 0..<tokens.count {
                    let t = tokens[i].uppercased()
                    if t == "PK" || t == "LSC" || t == "HSC" { kind = t }
                    else if t == "FC", i + 1 < tokens.count { fc = Double(tokens[i + 1]) }
                    else if t == "GAIN", i + 1 < tokens.count { gain = Double(tokens[i + 1]) }
                    else if t == "Q", i + 1 < tokens.count { q = Double(tokens[i + 1]) }
                }
                if let fc, fc >= 15, fc <= 20000, let gain, abs(gain) >= 0.05 {
                    let safeGain = max(-18.0, min(18.0, gain))
                    let safeQ = max(0.2, min(15.0, q ?? 1.41))
                    switch kind {
                    case "LSC":
                        filters.append(String(format: "lowshelf=f=%.1f:t=q:w=%.3f:g=%.2f", fc, safeQ, safeGain))
                    case "HSC":
                        filters.append(String(format: "highshelf=f=%.1f:t=q:w=%.3f:g=%.2f", fc, safeQ, safeGain))
                    default:
                        filters.append(String(format: "equalizer=f=%.1f:t=q:w=%.3f:g=%.2f", fc, safeQ, safeGain))
                    }
                    bands += 1
                }
            }
        }
        guard bands > 0 else { return nil }
        return Profile(name: name, filterString: filters.joined(separator: ","), bandCount: bands)
    }

    static func profile(forDeviceUID uid: String) -> Profile? {
        guard !uid.isEmpty,
              let data = defaults.data(forKey: "autoeq." + uid),
              let decoded = try? JSONDecoder().decode(Profile.self, from: data) else { return nil }
        return decoded
    }

    static func save(_ profile: Profile?, forDeviceUID uid: String) {
        guard !uid.isEmpty else { return }
        if let profile, let data = try? JSONEncoder().encode(profile) {
            defaults.set(data, forKey: "autoeq." + uid)
        } else {
            defaults.removeObject(forKey: "autoeq." + uid)
        }
    }
}

// MARK: - 12. Tier 3 Native Apple VideoToolbox Dolby Vision (P5 / P8.1 / P8.4) & HDR10+ Engine

final class NativeAppleHDREngine: @unchecked Sendable {
    private enum SourceMode {
        case none
        case mp4Asset
        case fmp4Pipe
    }

    private struct VideoSampleEntry {
        let data: Data
        let duration: Int64
        let dts: Int64
        let pts: Int64
        let isSync: Bool
    }

    let displayLayer: AVSampleBufferDisplayLayer
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "com.mavlo.native.hdr.video", qos: .userInitiated)

    private var activeProcess: Process?
    private var activePipe: Pipe?
    private var assetReader: AVAssetReader?
    private var assetOutput: AVAssetReaderTrackOutput?
    private var formatDesc: CMVideoFormatDescription?
    private var timescale: Int32 = 24000
    private var startOffsetTicks: Int64 = 0
    private var baseDecodeTimeAnchor: Int64?
    private var running = false
    private var pausedState = false
    private var sourceMode: SourceMode = .none
    private var currentPath = ""
    private var currentIsDV = false
    private var currentDVProfile: Int?
    private var currentDisplayInfo: Data?
    private var currentContentInfo: Data?
    private var pendingSamples = [VideoSampleEntry]()
    private var lastRestartAt: TimeInterval = 0
    private var onFallback: (@Sendable () -> Void)?
    private(set) var activeLabel = ""

    init() {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor.black
        layer.preventsDisplaySleepDuringVideoPlayback = true
        self.displayLayer = layer
        self.synchronizer.addRenderer(layer.sampleBufferRenderer)
    }

    func setFillFrame(_ fill: Bool) {
        DispatchQueue.main.async {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.displayLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
            CATransaction.commit()
        }
    }

    func start(mediaPath: String,
               isDolbyVision: Bool,
               dvProfile: Int? = nil,
               displayInfo: Data?,
               contentInfo: Data?,
               startSeconds: Double,
               paused: Bool,
               onFallback: @escaping @Sendable () -> Void) -> Bool {
        stop()
        var startedOK = false
        let ext = URL(fileURLWithPath: mediaPath).pathExtension.lowercased()
        let isMP4Family = ["mp4", "m4v", "mov"].contains(ext)

        queue.sync {
            self.currentPath = mediaPath
            self.currentIsDV = isDolbyVision
            self.currentDVProfile = dvProfile
            self.currentDisplayInfo = displayInfo
            self.currentContentInfo = contentInfo
            self.pausedState = paused
            self.onFallback = onFallback
            self.pendingSamples.removeAll()
            self.baseDecodeTimeAnchor = nil

            if isMP4Family && self.startDirectMP4ReaderLocked(path: mediaPath, startSeconds: startSeconds) {
                self.sourceMode = .mp4Asset
                self.running = true
                self.lastRestartAt = CACurrentMediaTime()
                self.activeLabel = isDolbyVision ? "Apple VideoToolbox · Native Dolby Vision" : "Apple VideoToolbox · Native HDR10+"
                self.synchronizer.setRate(paused ? 0.0 : 1.0, time: CMTime(seconds: max(0, startSeconds), preferredTimescale: self.timescale))
                self.beginPumpingLocked()
                startedOK = true
                return
            }

            if self.startMKVFragmentedPipeLocked(path: mediaPath, isDV: isDolbyVision, startSeconds: startSeconds) {
                self.sourceMode = .fmp4Pipe
                self.running = true
                self.lastRestartAt = CACurrentMediaTime()
                self.activeLabel = isDolbyVision ? "Apple VideoToolbox · Native Dolby Vision" : "Apple VideoToolbox · Native HDR10+"
                self.synchronizer.setRate(paused ? 0.0 : 1.0, time: CMTime(seconds: max(0, startSeconds), preferredTimescale: self.timescale))
                self.beginPumpingLocked()
                startedOK = true
            }
        }
        return startedOK
    }

    func setPaused(_ paused: Bool, at seconds: Double) {
        queue.async {
            guard self.running else { return }
            self.pausedState = paused
            if paused {
                self.synchronizer.rate = 0.0
            } else {
                let current = self.synchronizer.currentTime().seconds
                if !current.isFinite || abs(current - seconds) > 0.65 {
                    self.restartLocked(at: max(0, seconds))
                } else {
                    self.synchronizer.rate = 1.0
                }
            }
        }
    }

    func syncToMasterClock(_ seconds: Double, paused: Bool) {
        queue.async {
            guard self.running else { return }
            self.pausedState = paused
            if self.displayLayer.sampleBufferRenderer.status == .failed {
                let cb = self.onFallback
                self.stopLocked()
                cb?()
                return
            }
            if paused {
                if self.synchronizer.rate != 0 { self.synchronizer.rate = 0 }
                return
            }
            let now = self.synchronizer.currentTime().seconds
            guard now.isFinite else { return }
            let sinceRestart = CACurrentMediaTime() - self.lastRestartAt
            let drift = now - seconds
            let absDrift = abs(drift)
            if absDrift > 1.25 && sinceRestart >= 3.5 {
                self.restartLocked(at: max(0, seconds))
            } else if absDrift > 0.028 {
                let nudge: Float = drift > 0 ? 0.996 : 1.004
                if abs(self.synchronizer.rate - nudge) > 0.0005 {
                    self.synchronizer.rate = nudge
                }
            } else if abs(self.synchronizer.rate - 1.0) > 0.0005 {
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
            self.stopLocked()
        }
    }

    private func stopLocked() {
        running = false
        sourceMode = .none
        activeLabel = ""
        onFallback = nil
        teardownSourcesLocked()
        synchronizer.rate = 0.0
        displayLayer.sampleBufferRenderer.stopRequestingMediaData()
        displayLayer.sampleBufferRenderer.flush()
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
        pendingSamples.removeAll()
        baseDecodeTimeAnchor = nil
    }

    private func restartLocked(at seconds: Double) {
        lastRestartAt = CACurrentMediaTime()
        displayLayer.sampleBufferRenderer.stopRequestingMediaData()
        displayLayer.sampleBufferRenderer.flush()
        let prevMode = sourceMode
        teardownSourcesLocked()
        let ok: Bool
        switch prevMode {
        case .mp4Asset:
            ok = startDirectMP4ReaderLocked(path: currentPath, startSeconds: seconds)
        case .fmp4Pipe:
            ok = startMKVFragmentedPipeLocked(path: currentPath, isDV: currentIsDV, startSeconds: seconds)
        case .none:
            ok = false
        }
        if ok {
            synchronizer.setRate(pausedState ? 0.0 : 1.0, time: CMTime(seconds: max(0, seconds), preferredTimescale: timescale))
            beginPumpingLocked()
        } else {
            let cb = onFallback
            stopLocked()
            cb?()
        }
    }

    private func startDirectMP4ReaderLocked(path: String, startSeconds: Double) -> Bool {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let track = asset.tracks(withMediaType: .video).first else { return false }
        let descs = track.formatDescriptions as? [CMFormatDescription] ?? []
        let supportedSubtypes: Set<FourCharCode> = [
            kCMVideoCodecType_HEVC, // 'hvc1'
            0x68657631,             // 'hev1'
            0x64766831,             // 'dvh1' (Dolby Vision HEVC)
            0x64766865              // 'dvhe' (Dolby Vision HEVC)
        ]
        guard descs.contains(where: { supportedSubtypes.contains(CMFormatDescriptionGetMediaSubType($0)) }) else {
            return false
        }
        do {
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: max(0, startSeconds), preferredTimescale: 60000),
                duration: .positiveInfinity
            )
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return false }
            reader.add(output)
            guard reader.startReading() else { return false }
            self.timescale = 60000
            self.assetReader = reader
            self.assetOutput = output
            return true
        } catch {
            return false
        }
    }

    private static func readExact(_ count: Int, from handle: FileHandle) -> Data? {
        guard count > 0 else { return Data() }
        var out = Data()
        out.reserveCapacity(count)
        while out.count < count {
            let piece = handle.readData(ofLength: count - out.count)
            if piece.isEmpty { return nil }
            out.append(piece)
        }
        return out
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readBE16(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func readNextBox(from handle: FileHandle) -> (type: String, payload: Data)? {
        guard let hdr = readExact(8, from: handle) else { return nil }
        let size32 = readBE32(hdr, at: 0)
        guard let type = String(data: hdr[4..<8], encoding: .ascii) else { return nil }
        let bodySize: Int
        if size32 == 1 {
            guard let ext = readExact(8, from: handle) else { return nil }
            let size64 = (UInt64(readBE32(ext, at: 0)) << 32) | UInt64(readBE32(ext, at: 4))
            guard size64 >= 16, size64 < 256 * 1024 * 1024 else { return nil }
            bodySize = Int(size64 - 16)
        } else if size32 >= 8 {
            bodySize = Int(size32 - 8)
        } else {
            return nil
        }
        guard let payload = readExact(bodySize, from: handle) else { return nil }
        return (type, payload)
    }

    private struct ParsedVideoConfig {
        var width: Int = 0
        var height: Int = 0
        var timescale: Int32 = 24000
        var atoms = [String: Data]()
    }

    private static func parseMoovVideoConfig(from container: Data, into cfg: inout ParsedVideoConfig) {
        var cursor = 0
        while cursor + 8 <= container.count {
            let size = Int(readBE32(container, at: cursor))
            guard size >= 8, cursor + size <= container.count else { break }
            let type = String(data: container[(cursor + 4)..<(cursor + 8)], encoding: .ascii) ?? ""
            let body = Data(container[(cursor + 8)..<(cursor + size)])

            if type == "mdhd" && body.count >= 24 {
                let version = body[0]
                let ts = version == 1
                    ? Int32(bitPattern: readBE32(body, at: 20))
                    : Int32(bitPattern: readBE32(body, at: 12))
                if ts > 0 { cfg.timescale = ts }
            } else if ["dvh1", "dvhe", "hvc1", "hev1"].contains(type), body.count >= 78 {
                cfg.width = Int(readBE16(body, at: 24))
                cfg.height = Int(readBE16(body, at: 26))
                let sub = Data(body[78..<body.count])
                var sCur = 0
                while sCur + 8 <= sub.count {
                    let sSize = Int(readBE32(sub, at: sCur))
                    guard sSize >= 8, sCur + sSize <= sub.count else { break }
                    let sType = String(data: sub[(sCur + 4)..<(sCur + 8)], encoding: .ascii) ?? ""
                    if ["hvcC", "dvcC", "dvvC", "dvhe", "dvhE"].contains(sType) {
                        cfg.atoms[sType] = Data(sub[(sCur + 8)..<(sCur + sSize)])
                    }
                    sCur += sSize
                }
            } else if type == "stsd" && body.count > 8 {
                parseMoovVideoConfig(from: Data(body[8..<body.count]), into: &cfg)
            } else if ["moov", "trak", "mdia", "minf", "stbl"].contains(type) {
                parseMoovVideoConfig(from: body, into: &cfg)
            }
            cursor += size
        }
    }

    private struct ParsedMoofVideo {
        var baseDecodeTime: Int64 = 0
        var samples: [(size: Int, duration: Int64, ctsOffset: Int64, isSync: Bool)] = []
    }

    private static func parseMoofVideo(from moof: Data) -> ParsedMoofVideo {
        var out = ParsedMoofVideo()
        var defaultDur: Int64 = 1001
        var defaultSize: Int = 0
        var defaultFlags: UInt32 = 0

        func scan(_ buf: Data) {
            var cursor = 0
            while cursor + 8 <= buf.count {
                let size = Int(readBE32(buf, at: cursor))
                guard size >= 8, cursor + size <= buf.count else { break }
                let type = String(data: buf[(cursor + 4)..<(cursor + 8)], encoding: .ascii) ?? ""
                let body = Data(buf[(cursor + 8)..<(cursor + size)])
                if type == "traf" {
                    scan(body)
                } else if type == "tfdt" && body.count >= 8 {
                    let version = body[0]
                    if version == 1 && body.count >= 12 {
                        let hi = UInt64(readBE32(body, at: 4))
                        let lo = UInt64(readBE32(body, at: 8))
                        out.baseDecodeTime = Int64(bitPattern: (hi << 32) | lo)
                    } else {
                        out.baseDecodeTime = Int64(readBE32(body, at: 4))
                    }
                } else if type == "tfhd" && body.count >= 8 {
                    let flags = readBE32(body, at: 0) & 0x00FF_FFFF
                    var off = 8
                    if (flags & 0x000001) != 0 { off += 8 }
                    if (flags & 0x000002) != 0 { off += 4 }
                    if (flags & 0x000008) != 0 && off + 4 <= body.count {
                        defaultDur = Int64(readBE32(body, at: off)); off += 4
                    }
                    if (flags & 0x000010) != 0 && off + 4 <= body.count {
                        defaultSize = Int(readBE32(body, at: off)); off += 4
                    }
                    if (flags & 0x000020) != 0 && off + 4 <= body.count {
                        defaultFlags = readBE32(body, at: off); off += 4
                    }
                } else if type == "trun" && body.count >= 8 {
                    let version = body[0]
                    let flags = readBE32(body, at: 0) & 0x00FF_FFFF
                    let count = Int(readBE32(body, at: 4))
                    var off = 8
                    if (flags & 0x000001) != 0 { off += 4 }
                    var firstFlags: UInt32?
                    if (flags & 0x000004) != 0 && off + 4 <= body.count {
                        firstFlags = readBE32(body, at: off); off += 4
                    }
                    for i in 0..<count {
                        var dur = defaultDur
                        var sz = defaultSize
                        var sFlags = (i == 0 ? (firstFlags ?? defaultFlags) : defaultFlags)
                        var cts: Int64 = 0
                        if (flags & 0x000100) != 0 && off + 4 <= body.count {
                            dur = Int64(readBE32(body, at: off)); off += 4
                        }
                        if (flags & 0x000200) != 0 && off + 4 <= body.count {
                            sz = Int(readBE32(body, at: off)); off += 4
                        }
                        if (flags & 0x000400) != 0 && off + 4 <= body.count {
                            sFlags = readBE32(body, at: off); off += 4
                        }
                        if (flags & 0x000800) != 0 && off + 4 <= body.count {
                            let rawCTS = readBE32(body, at: off); off += 4
                            cts = version == 1 ? Int64(Int32(bitPattern: rawCTS)) : Int64(rawCTS)
                        }
                        let isNonSync = (sFlags & 0x0001_0000) != 0
                        if sz > 0 {
                            out.samples.append((sz, dur > 0 ? dur : 1001, cts, !isNonSync))
                        }
                    }
                }
                cursor += size
            }
        }
        scan(moof)
        return out
    }

    private func startMKVFragmentedPipeLocked(path: String, isDV: Bool, startSeconds: Double) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
        proc.qualityOfService = .userInitiated
        proc.arguments = [
            "-nostdin", "-v", "error",
            "-ss", String(format: "%.3f", max(0, startSeconds)),
            "-i", path,
            "-map", "0:v:0", "-an", "-sn", "-dn",
            "-c:v", "copy",
            "-tag:v", isDV ? "dvh1" : "hvc1",
            "-strict", "unofficial",
            "-f", "mp4",
            "-movflags", "frag_keyframe+empty_moov+default_base_moof",
            "-"
        ]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return false }

        let handle = pipe.fileHandleForReading
        var cfg = ParsedVideoConfig()
        for _ in 0..<6 {
            guard let box = Self.readNextBox(from: handle) else { break }
            if box.type == "moov" {
                Self.parseMoovVideoConfig(from: box.payload, into: &cfg)
                break
            }
        }
        guard cfg.width > 0, cfg.height > 0, cfg.atoms["hvcC"] != nil else {
            if proc.isRunning { proc.terminate() }
            try? handle.close()
            return false
        }
        if isDV && cfg.atoms["dvcC"] == nil && cfg.atoms["dvvC"] == nil {
            if proc.isRunning { proc.terminate() }
            try? handle.close()
            return false
        }

        let hasDVConfig = cfg.atoms["dvcC"] != nil || cfg.atoms["dvvC"] != nil
        let useDVCodecType = isDV && hasDVConfig
        // Dolby Vision requires kCMVideoCodecType_DolbyVisionHEVC ('dvh1' = 0x64766831) so VideoToolbox
        // runs the native DV RPU pipeline instead of ignoring dvcC or decoding DV5 IPTPQc2 as purple YCbCr.
        let codecFourCC: CMVideoCodecType = useDVCodecType ? CMVideoCodecType(0x64766831) : kCMVideoCodecType_HEVC

        var extensions: [String: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: cfg.atoms,
            kCMFormatDescriptionExtension_FullRangeVideo as String: false,
            kCMFormatDescriptionExtension_ColorPrimaries as String: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction as String: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
            kCMFormatDescriptionExtension_YCbCrMatrix as String: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        ]
        if let disp = currentDisplayInfo, disp.count == 24 {
            extensions[kCMFormatDescriptionExtension_MasteringDisplayColorVolume as String] = disp
        }
        if let cont = currentContentInfo, cont.count == 4 {
            extensions[kCMFormatDescriptionExtension_ContentLightLevelInfo as String] = cont
        }

        var desc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecFourCC,
            width: Int32(cfg.width),
            height: Int32(cfg.height),
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let desc else {
            if proc.isRunning { proc.terminate() }
            try? handle.close()
            return false
        }

        self.timescale = cfg.timescale
        self.startOffsetTicks = Int64((max(0, startSeconds) * Double(cfg.timescale)).rounded())
        self.baseDecodeTimeAnchor = nil
        self.formatDesc = desc
        self.activeProcess = proc
        self.activePipe = pipe
        return true
    }

    private func readNextPipeSampleBufferLocked() -> CMSampleBuffer? {
        guard let handle = activePipe?.fileHandleForReading,
              let desc = formatDesc else { return nil }

        if pendingSamples.isEmpty {
            var moofParsed: ParsedMoofVideo?
            while pendingSamples.isEmpty {
                guard let box = Self.readNextBox(from: handle) else { return nil }
                if box.type == "moof" {
                    moofParsed = Self.parseMoofVideo(from: box.payload)
                } else if box.type == "mdat", let moof = moofParsed {
                    if baseDecodeTimeAnchor == nil {
                        baseDecodeTimeAnchor = moof.baseDecodeTime
                    }
                    let anchor = baseDecodeTimeAnchor ?? 0
                    var dtsCursor = startOffsetTicks + (moof.baseDecodeTime - anchor)
                    var byteCursor = 0
                    for s in moof.samples {
                        guard byteCursor + s.size <= box.payload.count else { break }
                        let slice = Data(box.payload[byteCursor..<(byteCursor + s.size)])
                        pendingSamples.append(VideoSampleEntry(
                            data: slice,
                            duration: s.duration,
                            dts: dtsCursor,
                            pts: dtsCursor + s.ctsOffset,
                            isSync: s.isSync
                        ))
                        dtsCursor += s.duration
                        byteCursor += s.size
                    }
                }
            }
        }

        guard !pendingSamples.isEmpty else { return nil }
        let entry = pendingSamples.removeFirst()
        let byteCount = entry.data.count
        guard byteCount > 0 else { return nil }

        var blockBuf: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuf
        ) == kCMBlockBufferNoErr, let blockBuf else { return nil }

        let copyOK = entry.data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuf, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard copyOK == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: entry.duration, timescale: timescale),
            presentationTimeStamp: CMTime(value: entry.pts, timescale: timescale),
            decodeTimeStamp: CMTime(value: entry.dts, timescale: timescale)
        )
        var sampleSize = byteCount
        var sampleBuf: CMSampleBuffer?
        let sStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuf,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuf
        )
        guard sStatus == noErr, let sampleBuf else { return nil }
        if !entry.isSync,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuf, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_NotSync] = kCFBooleanTrue
        }
        return sampleBuf
    }

    private func beginPumpingLocked() {
        let videoRenderer = displayLayer.sampleBufferRenderer
        videoRenderer.requestMediaDataWhenReady(on: queue) { [weak self] in
            guard let self, self.running else { return }
            while videoRenderer.isReadyForMoreMediaData && self.running {
                if videoRenderer.status == .failed {
                    let cb = self.onFallback
                    self.stopLocked()
                    cb?()
                    return
                }
                switch self.sourceMode {
                case .mp4Asset:
                    if let out = self.assetOutput, let sample = out.copyNextSampleBuffer() {
                        videoRenderer.enqueue(sample)
                    } else {
                        videoRenderer.stopRequestingMediaData()
                        return
                    }
                case .fmp4Pipe:
                    if let sample = self.readNextPipeSampleBufferLocked() {
                        videoRenderer.enqueue(sample)
                    } else {
                        videoRenderer.stopRequestingMediaData()
                        return
                    }
                case .none:
                    videoRenderer.stopRequestingMediaData()
                    return
                }
            }
        }
    }

    deinit {
        stop()
    }
}

struct NativeHDRSurface: NSViewRepresentable {
    let engine: NativeAppleHDREngine
    var cropInset: Int = 0
    var cropHeight: Int = 0
    var videoAspect: Double = 16.0 / 9.0
    var fillFrame: Bool = false
    var ambientEnabled: Bool = false

    final class LayerHostView: NSView {
        let displayLayer: AVSampleBufferDisplayLayer
        private let clipLayer = CALayer()
        var cropInset = 0
        var cropHeight = 0
        var videoAspect = 16.0 / 9.0
        var fillFrame = false
        var ambientEnabled = false

        init(displayLayer: AVSampleBufferDisplayLayer) {
            self.displayLayer = displayLayer
            super.init(frame: .zero)
            wantsLayer = true
            let root = CALayer()
            root.backgroundColor = CGColor.clear
            layer = root
            // Use hardware masksToBounds on clipLayer instead of CALayer.mask so WindowServer
            // never flattens AVSampleBufferDisplayLayer into an 8-bit SDR offscreen buffer.
            clipLayer.backgroundColor = CGColor.clear
            clipLayer.masksToBounds = true
            clipLayer.addSublayer(displayLayer)
            root.addSublayer(clipLayer)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            let w = bounds.width
            let h = bounds.height
            guard w > 1, h > 1 else { return }

            let hasCrop = cropInset > 0 && cropHeight > cropInset * 2
            let hFrac: CGFloat = hasCrop ? CGFloat(cropHeight - 2 * cropInset) / CGFloat(cropHeight) : 1.0
            let activeAspect = max(0.3, CGFloat(videoAspect))
            let winAspect = w / h

            let tw: CGFloat
            let th: CGFloat
            if fillFrame {
                if activeAspect > winAspect { th = h; tw = h * activeAspect }
                else { tw = w; th = w / activeAspect }
            } else {
                if activeAspect > winAspect { tw = w; th = w / activeAspect }
                else { th = h; tw = h * activeAspect }
            }
            let targetRect = CGRect(x: (w - tw) / 2, y: (h - th) / 2, width: tw, height: th)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = ambientEnabled ? CGColor.clear : CGColor.black
            if hasCrop {
                let fullH = th / max(0.2, hFrac)
                clipLayer.frame = targetRect
                displayLayer.videoGravity = .resizeAspect
                displayLayer.frame = CGRect(x: 0, y: (th - fullH) / 2, width: tw, height: fullH)
            } else if ambientEnabled && !fillFrame {
                clipLayer.frame = targetRect
                displayLayer.videoGravity = .resizeAspect
                displayLayer.frame = CGRect(origin: .zero, size: targetRect.size)
            } else {
                clipLayer.frame = bounds
                displayLayer.videoGravity = fillFrame ? .resizeAspectFill : .resizeAspect
                displayLayer.frame = bounds
            }
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> LayerHostView {
        let host = LayerHostView(displayLayer: engine.displayLayer)
        host.cropInset = cropInset
        host.cropHeight = cropHeight
        host.videoAspect = videoAspect
        host.fillFrame = fillFrame
        host.ambientEnabled = ambientEnabled
        return host
    }

    func updateNSView(_ nsView: LayerHostView, context: Context) {
        nsView.cropInset = cropInset
        nsView.cropHeight = cropHeight
        nsView.videoAspect = videoAspect
        nsView.fillFrame = fillFrame
        nsView.ambientEnabled = ambientEnabled
        nsView.needsLayout = true
    }
}

// MARK: - 13. Trakt Watch Progress, Watched History & Ratings Sync on Launch

actor TraktHistorySync {
    static let shared = TraktHistorySync()

    struct Entry: Sendable {
        var progress: Double?
        var watched: Bool
        var rating: Int?
        var updatedAt: TimeInterval
        var watchedAt: TimeInterval? = nil
        var ratedAt: TimeInterval? = nil
    }

    struct Snapshot: Sendable {
        var startedAt = Date().timeIntervalSinceReferenceDate
        var moviesComplete = false
        var episodesComplete = false
        var moviesActivity: TimeInterval = 0
        var episodesActivity: TimeInterval = 0
        var byMovieTMDB: [Int: Entry] = [:]
        var byMovieTitle: [String: Entry] = [:]
        var byEpisodeKey: [String: Entry] = [:]
        var byEpisodeTitleKey: [String: Entry] = [:]
        var showRatings: [Int: Int] = [:]

        var isEmpty: Bool {
            byMovieTMDB.isEmpty && byMovieTitle.isEmpty && byEpisodeKey.isEmpty && byEpisodeTitleKey.isEmpty && showRatings.isEmpty
        }

        static func normalizeTitle(_ raw: String) -> String {
            raw.lowercased()
                .replacingOccurrences(of: "[^a-z0-9]+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private struct LastActivities: Decodable {
        struct Category: Decodable { let watched_at: String? }
        let movies: Category?
        let episodes: Category?
    }

    private struct TraktIDs: Decodable { let tmdb: Int? }
    private struct TraktMovie: Decodable { let title: String?; let year: Int?; let ids: TraktIDs? }
    private struct TraktShow: Decodable { let title: String?; let year: Int?; let ids: TraktIDs? }
    private struct TraktEpisode: Decodable { let season: Int?; let number: Int? }
    private struct PlaybackItem: Decodable {
        let progress: Double?
        let paused_at: String?
        let type: String?
        let movie: TraktMovie?
        let show: TraktShow?
        let episode: TraktEpisode?
    }
    private struct WatchedMovieItem: Decodable {
        let last_watched_at: String?
        let movie: TraktMovie?
    }
    private struct MovieViewing: Decodable {
        let watched_at: String?
        let movie: TraktMovie?
    }
    private struct EpisodeViewing: Decodable {
        let watched_at: String?
        let show: TraktShow?
        let episode: TraktEpisode?
    }
    private struct WatchedShowItem: Decodable {
        struct Season: Decodable {
            struct Ep: Decodable { let number: Int?; let last_watched_at: String? }
            let number: Int?
            let episodes: [Ep]?
        }
        let last_watched_at: String?
        let show: TraktShow?
        let seasons: [Season]?
    }
    private struct RatingItem: Decodable {
        let rating: Int?
        let rated_at: String?
        let movie: TraktMovie?
        let show: TraktShow?
        let episode: TraktEpisode?
    }

    private static func extractAccessToken(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["access_token", "accessToken", "token"] {
                if let tok = obj[key] as? String, !tok.isEmpty { return tok }
            }
        }
        return trimmed
    }

    private static func parseDate(_ raw: String?) -> TimeInterval {
        guard let raw, !raw.isEmpty else { return 0 }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: raw) { return d.timeIntervalSinceReferenceDate }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: raw) { return d.timeIntervalSinceReferenceDate }
        return 0
    }

    private func page(path: String, clientID: String, token: String) async -> (Data, HTTPURLResponse)? {
        guard let url = URL(string: "https://api.trakt.tv" + path) else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("Mavlo/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("2", forHTTPHeaderField: "trakt-api-version")
        req.setValue(clientID, forHTTPHeaderField: "trakt-api-key")
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return (data, http)
    }

    private func getJSON<T: Decodable>(_ type: T.Type, path: String, clientID: String, token: String) async -> T? {
        guard let (data, _) = await page(path: path, clientID: clientID, token: token) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    // Incomplete history must never be interpreted as an unwatched episode.
    private func watched<T: Decodable>(_ type: T.Type, path: String, clientID: String, token: String) async -> [T]? {
        var records = [T]()
        var count = 1
        var number = 1
        while number <= count {
            let endpoint = number == 1 ? path : path + "?page=\(number)"
            guard !Task.isCancelled, let (data, response) = await page(path: endpoint, clientID: clientID, token: token),
                  let items = try? JSONDecoder().decode([T].self, from: data) else { return nil }
            let pages = response.value(forHTTPHeaderField: "X-Pagination-Page-Count").flatMap(Int.init) ?? 1
            guard pages <= 1000, number == 1 || (pages == count &&
                response.value(forHTTPHeaderField: "X-Pagination-Page").flatMap(Int.init) == number) else { return nil }
            count = pages
            records.append(contentsOf: items)
            number += 1
        }
        return records
    }

    private static func merge(_ incoming: Entry, into existing: Entry?) -> Entry {
        guard var cur = existing else { return incoming }
        if let p = incoming.progress, (cur.progress == nil || incoming.updatedAt >= cur.updatedAt) {
            cur.progress = p
        }
        if incoming.watched {
            cur.watched = true
            cur.watchedAt = max(cur.watchedAt ?? 0, incoming.watchedAt ?? incoming.updatedAt)
        }
        if let r = incoming.rating, (cur.rating == nil || (incoming.ratedAt ?? 0) >= (cur.ratedAt ?? 0)) {
            cur.rating = r
            cur.ratedAt = incoming.ratedAt
        }
        cur.updatedAt = max(cur.updatedAt, incoming.updatedAt)
        return cur
    }

    func fetch(clientID: String, rawOAuth: String) async -> Snapshot? {
        let cleanClient = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanClient.isEmpty, let token = Self.extractAccessToken(from: rawOAuth) else { return nil }

        let startedAt = Date().timeIntervalSinceReferenceDate
        async let activityReq = getJSON(LastActivities.self, path: "/sync/last_activities", clientID: cleanClient, token: token)
        async let playbackReq = getJSON([PlaybackItem].self, path: "/sync/playback", clientID: cleanClient, token: token)
        async let watchedMoviesReq = watched(WatchedMovieItem.self, path: "/sync/watched/movies", clientID: cleanClient, token: token)
        async let watchedShowsReq = watched(WatchedShowItem.self, path: "/sync/watched/shows", clientID: cleanClient, token: token)
        async let showRatingsReq = watched(RatingItem.self, path: "/sync/ratings/shows", clientID: cleanClient, token: token)
        async let movieRatingsReq = getJSON([RatingItem].self, path: "/sync/ratings/movies", clientID: cleanClient, token: token)
        async let epRatingsReq = getJSON([RatingItem].self, path: "/sync/ratings/episodes", clientID: cleanClient, token: token)

        async let recentMovieReq = getJSON([MovieViewing].self, path: "/sync/history/movies?limit=100",
                                            clientID: cleanClient, token: token)

        let playback = await playbackReq ?? []
        let movieHistory = await watchedMoviesReq
        let episodeHistory = await watchedShowsReq
        let watchedMovies = movieHistory ?? []
        let watchedShows = episodeHistory ?? []
        // Recent scrobbles can appear in history before the per-show summary updates.
        // This bounded list contributes positive matches only, never removals.
        let recent = await getJSON([EpisodeViewing].self, path: "/sync/history/episodes?limit=100",
                                   clientID: cleanClient, token: token) ?? []
        let activity = await activityReq
        let movieRatings = await movieRatingsReq ?? []
        let epRatings = await epRatingsReq ?? []

        var snap = Snapshot()
        snap.startedAt = startedAt
        snap.moviesComplete = movieHistory != nil
        snap.episodesComplete = episodeHistory != nil
        snap.moviesActivity = Self.parseDate(activity?.movies?.watched_at)
        snap.episodesActivity = Self.parseDate(activity?.episodes?.watched_at)

        func recordMovie(_ movie: TraktMovie?, entry: Entry) {
            guard let movie else { return }
            if let tmdb = movie.ids?.tmdb {
                snap.byMovieTMDB[tmdb] = Self.merge(entry, into: snap.byMovieTMDB[tmdb])
            }
            if let title = movie.title, !title.isEmpty {
                let norm = Snapshot.normalizeTitle(title)
                if let yr = movie.year {
                    let key = "\(norm)|\(yr)"
                    snap.byMovieTitle[key] = Self.merge(entry, into: snap.byMovieTitle[key])
                }
                snap.byMovieTitle[norm] = Self.merge(entry, into: snap.byMovieTitle[norm])
            }
        }

        func recordEpisode(show: TraktShow?, season: Int?, episode: Int?, entry: Entry) {
            guard let show, let season, let episode else { return }
            if let tmdb = show.ids?.tmdb {
                let key = "\(tmdb):S\(season)E\(episode)"
                snap.byEpisodeKey[key] = Self.merge(entry, into: snap.byEpisodeKey[key])
            }
            if let title = show.title, !title.isEmpty {
                let norm = Snapshot.normalizeTitle(title)
                let key = "\(norm):S\(season)E\(episode)"
                snap.byEpisodeTitleKey[key] = Self.merge(entry, into: snap.byEpisodeTitleKey[key])
            }
        }

        for item in watchedMovies {
            let ts = Self.parseDate(item.last_watched_at)
            recordMovie(item.movie, entry: Entry(progress: nil, watched: true, rating: nil, updatedAt: ts, watchedAt: ts))
        }

        for viewing in await recentMovieReq ?? [] {
            let stamp = Self.parseDate(viewing.watched_at)
            guard stamp > 0 else { continue }
            recordMovie(viewing.movie, entry: Entry(progress: nil, watched: true, rating: nil,
                                                    updatedAt: stamp, watchedAt: stamp))
        }

        for item in watchedShows {
            let showTS = Self.parseDate(item.last_watched_at)
            for s in item.seasons ?? [] {
                guard let sNum = s.number else { continue }
                for ep in s.episodes ?? [] {
                    guard let eNum = ep.number else { continue }
                    let epTS = Self.parseDate(ep.last_watched_at)
                    recordEpisode(show: item.show, season: sNum, episode: eNum,
                                  entry: Entry(progress: nil, watched: true, rating: nil, updatedAt: epTS > 0 ? epTS : showTS, watchedAt: epTS > 0 ? epTS : showTS))
                }
            }
        }

        for viewing in recent {
            let stamp = Self.parseDate(viewing.watched_at)
            guard stamp > 0, let ep = viewing.episode else { continue }
            recordEpisode(show: viewing.show, season: ep.season, episode: ep.number,
                          entry: Entry(progress: nil, watched: true, rating: nil, updatedAt: stamp, watchedAt: stamp))
        }

        for item in playback {
            guard let p = item.progress, p > 0.5 else { continue }
            let ts = Self.parseDate(item.paused_at)
            let entry = Entry(progress: min(99.0, p), watched: false, rating: nil, updatedAt: ts)
            if item.type == "movie" || item.movie != nil {
                recordMovie(item.movie, entry: entry)
            } else if let ep = item.episode {
                recordEpisode(show: item.show, season: ep.season, episode: ep.number, entry: entry)
            }
        }

        for item in await showRatingsReq ?? [] {
            if let id = item.show?.ids?.tmdb, let rating = item.rating, (1...10).contains(rating) {
                snap.showRatings[id] = rating
            }
        }

        for item in movieRatings {
            guard let r = item.rating, r > 0 else { continue }
            let ts = Self.parseDate(item.rated_at)
            recordMovie(item.movie, entry: Entry(progress: nil, watched: false, rating: r, updatedAt: ts, ratedAt: ts))
        }

        for item in epRatings {
            guard let r = item.rating, r > 0, let ep = item.episode else { continue }
            let ts = Self.parseDate(item.rated_at)
            recordEpisode(show: item.show, season: ep.season, episode: ep.number,
                          entry: Entry(progress: nil, watched: false, rating: r, updatedAt: ts, ratedAt: ts))
        }

        return snap.isEmpty && !snap.moviesComplete && !snap.episodesComplete ? nil : snap
    }
}

// MARK: - 14. Apple Neural Engine CoreML Active Speaker Detection (LR-ASD) + Native 13-dim MFCC

/// Cached 100 Hz 13-dimensional MFCC feature window (exact `python_speech_features.mfcc` math
/// using Apple `Accelerate` vDSP) for feeding `LR-ASD` CoreML neural networks at 10 ms hop.
struct MFCCWindow: Sendable {
    let start: Double
    let frameRate: Double     // 100.0 Hz (10 ms hop)
    let numFrames: Int
    let cepstra: [Float]      // Flattened [numFrames * 13]

    /// Extracts a contiguous `[count * 13]` slice centered/ending at `endTime` (zero-padded cleanly at edges).
    func slice(endingAt endTime: Double, frameCount: Int) -> [Float] {
        var out = [Float](repeating: 0, count: frameCount * 13)
        let endIdx = Int(((endTime - start) * frameRate).rounded())
        let startIdx = endIdx - frameCount
        for i in 0..<frameCount {
            let src = startIdx + i
            if src >= 0 && src < numFrames {
                let sOff = src * 13
                let dOff = i * 13
                for c in 0..<13 { out[dOff + c] = cepstra[sOff + c] }
            }
        }
        return out
    }
}

/// Computes `python_speech_features`-compatible 13-dim MFCCs (16 kHz, 25 ms window, 10 ms hop,
/// 26 Mel filters, 512-pt FFT, 0.97 pre-emphasis, ceplifter=22, appendEnergy=True) using `Accelerate`.
actor NativeMFCCExtractor {
    static let shared = NativeMFCCExtractor()

    private let sampleRate: Double = 16000.0
    private let winSamples = 400     // 25 ms
    private let hopSamples = 160     // 10 ms -> 100 Hz
    private let nFFT = 512
    private let nBins = 257          // nFFT / 2 + 1
    private let nFilt = 26
    private let nCep = 13
    private let windowSec = 180.0    // 3-minute rolling window (~930 KB MFCC cache)

    private var cacheMap = [String: MFCCWindow]()
    private var inFlight = Set<String>()

    private let melFilterbank: [[Float]]
    private let dctMatrix: [[Float]]
    private let lifter: [Float]

    init() {
        // Precompute 26-band HTK Mel filterbank (0..8000 Hz)
        func hzToMel(_ hz: Double) -> Double { 2595.0 * log10(1.0 + hz / 700.0) }
        func melToHz(_ mel: Double) -> Double { 700.0 * (pow(10.0, mel / 2595.0) - 1.0) }

        let lowMel = hzToMel(0.0)
        let highMel = hzToMel(8000.0)
        var bins = [Int]()
        for i in 0..<(26 + 2) {
            let mel = lowMel + (highMel - lowMel) * Double(i) / Double(26 + 1)
            let hz = melToHz(mel)
            bins.append(Int(floor(Double(512 + 1) * hz / 16000.0)))
        }
        var fb = [[Float]](repeating: [Float](repeating: 0, count: 257), count: 26)
        for m in 0..<26 {
            let left = bins[m], center = bins[m + 1], right = bins[m + 2]
            if center > left {
                for k in max(0, left)..<min(257, center) {
                    fb[m][k] = Float(Double(k - left) / Double(center - left))
                }
            }
            if right > center {
                for k in max(0, center)..<min(257, right) {
                    fb[m][k] = Float(Double(right - k) / Double(right - center))
                }
            }
        }
        self.melFilterbank = fb

        // Precompute Ortho DCT-II matrix [13 x 26]
        var dct = [[Float]](repeating: [Float](repeating: 0, count: 26), count: 13)
        let scale0 = sqrt(1.0 / 26.0)
        let scaleK = sqrt(2.0 / 26.0)
        for k in 0..<13 {
            let s = (k == 0) ? scale0 : scaleK
            for n in 0..<26 {
                dct[k][n] = Float(s * cos(Double.pi * Double(k) * (Double(n) + 0.5) / 26.0))
            }
        }
        self.dctMatrix = dct

        // Precompute sinusoidal cepstral lifter (L = 22)
        var lift = [Float](repeating: 1.0, count: 13)
        for i in 0..<13 {
            lift[i] = Float(1.0 + 11.0 * sin(Double.pi * Double(i) / 22.0))
        }
        self.lifter = lift
    }

    func reset() {
        cacheMap.removeAll()
        inFlight.removeAll()
    }

    func window(mediaPath: String, audioFFIndex: Int?, sourceChannels: Int, around time: Double) async -> MFCCWindow? {
        guard FileManager.default.fileExists(atPath: mediaPath), time >= 0 else { return nil }
        let bucket = max(0, Int(floor(time / windowSec)))
        let key = "\(mediaPath)|\(audioFFIndex ?? -1)|\(bucket)"
        if let hit = cacheMap[key] { return hit }
        guard !inFlight.contains(key) else { return nil }
        inFlight.insert(key)
        defer { inFlight.remove(key) }

        let start = max(0.0, Double(bucket) * windowSec - 2.0)
        let length = windowSec + 4.0
        let fb = melFilterbank
        let dct = dctMatrix
        let lift = lifter

        let extracted: MFCCWindow? = await Task.detached(priority: .utility) { () -> MFCCWindow? in
            let map = audioFFIndex.map { "0:\($0)" } ?? "0:a:0"
            // Emphasize Center dialogue channel on 5.1/7.1 mixes so LR-ASD locks onto speech over score/SFX.
            let af = sourceChannels >= 6
                ? "pan=mono|c0=0.72*FC+0.14*FL+0.14*FR"
                : "anull"
            let task = Process()
            task.executableURL = URL(fileURLWithPath: bundledToolPath("ffmpeg"))
            task.qualityOfService = .utility
            task.arguments = [
                "-nostdin", "-v", "error", "-drc_scale", "0",
                "-ss", String(format: "%.2f", start),
                "-t", String(format: "%.2f", length),
                "-i", mediaPath,
                "-map", map, "-vn", "-sn", "-dn",
                "-af", af,
                "-ac", "1", "-ar", "16000", "-f", "s16le", "-"
            ]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0, data.count >= 16000 * 2 else { return nil }

            let sampleCount = data.count / MemoryLayout<Int16>.size
            guard sampleCount >= 400 else { return nil }

            // Match python_speech_features int16 scale & 0.97 pre-emphasis directly
            var signal = [Float](repeating: 0, count: sampleCount)
            data.withUnsafeBytes { raw in
                let ints = raw.bindMemory(to: Int16.self)
                if sampleCount > 0 { signal[0] = Float(ints[0]) }
                for i in 1..<sampleCount {
                    signal[i] = Float(ints[i]) - 0.97 * Float(ints[i - 1])
                }
            }

            let numFrames = max(0, 1 + (sampleCount - 400) / 160)
            guard numFrames > 10 else { return nil }
            guard let fftSetup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2)) else { return nil }
            defer { vDSP_destroy_fftsetup(fftSetup) }

            var cepstra = [Float](repeating: 0, count: numFrames * 13)
            var frameBuf = [Float](repeating: 0, count: 512)
            var realBuf = [Float](repeating: 0, count: 256)
            var imagBuf = [Float](repeating: 0, count: 256)
            var powerSpec = [Float](repeating: 0, count: 257)
            var melLog = [Float](repeating: 0, count: 26)
            let eps: Float = 1e-12

            for f in 0..<numFrames {
                let offset = f * 160
                for i in 0..<400 { frameBuf[i] = signal[offset + i] }
                for i in 400..<512 { frameBuf[i] = 0 }

                realBuf.withUnsafeMutableBufferPointer { rPtr in
                    imagBuf.withUnsafeMutableBufferPointer { iPtr in
                        var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                        frameBuf.withUnsafeBufferPointer { fPtr in
                            fPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: 256) { cPtr in
                                vDSP_ctoz(cPtr, 2, &split, 1, 256)
                            }
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, 9, FFTDirection(kFFTDirection_Forward))
                        // vDSP_fft_zrip scales output by 2x -> divide magnitude^2 by 4 * nFFT
                        let norm: Float = 1.0 / (4.0 * 512.0)
                        powerSpec[0] = (rPtr[0] * rPtr[0]) * norm
                        powerSpec[256] = (iPtr[0] * iPtr[0]) * norm
                        for k in 1..<256 {
                            let re = rPtr[k], im = iPtr[k]
                            powerSpec[k] = (re * re + im * im) * norm
                        }
                    }
                }

                var frameEnergy: Float = 0
                vDSP_sve(powerSpec, 1, &frameEnergy, 257)
                let logEnergy = logf(max(eps, frameEnergy))

                for m in 0..<26 {
                    var e: Float = 0
                    fb[m].withUnsafeBufferPointer { fbPtr in
                        vDSP_dotpr(powerSpec, 1, fbPtr.baseAddress!, 1, &e, 257)
                    }
                    melLog[m] = logf(max(eps, e))
                }

                let dst = f * 13
                cepstra[dst] = logEnergy
                for k in 1..<13 {
                    var sum: Float = 0
                    dct[k].withUnsafeBufferPointer { dPtr in
                        vDSP_dotpr(melLog, 1, dPtr.baseAddress!, 1, &sum, 26)
                    }
                    cepstra[dst + k] = sum * lift[k]
                }
            }

            return MFCCWindow(start: start, frameRate: 100.0, numFrames: numFrames, cepstra: cepstra)
        }.value

        if let extracted {
            if cacheMap.count > 6 { cacheMap.removeAll() }
            cacheMap[key] = extracted
        }
        return extracted
    }
}

/// Runs MIT-licensed `LR-ASD` (IJCV 2025, 94.45% mAP on AVA movies, 96.4% F1 on Columbia)
/// directly on Apple Silicon's Neural Engine via CoreML (`LRASD.mlpackage` / `LRASD.mlmodelc`).
/// Automatically discovers and compiles the model from `Mavlo.app/Contents/Resources/` or
/// `~/Library/Caches/Mavlo/Models/`, and degrades gracefully when not yet installed.
actor CoreMLActiveSpeakerEngine {
    static let shared = CoreMLActiveSpeakerEngine()

    private var model: MLModel?
    private var audioInputName = "audio"
    private var visualInputName = "visual"
    private var outputName = "scores"
    private var checkedLoad = false
    private(set) var modelName = ""

    static var modelsDirectory: URL {
        let dir = cache.appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Discovers, compiles (if `.mlpackage`), and loads the CoreML LR-ASD model onto the Apple Neural Engine.
    func loadIfAvailable() -> Bool {
        if model != nil { return true }
        if checkedLoad { return false }
        checkedLoad = true

        let fm = FileManager.default
        let searchRoots = [
            Bundle.main.resourceURL,
            Self.modelsDirectory
        ].compactMap { $0 }

        let candidates = ["LRASD.mlmodelc", "LightASD.mlmodelc", "LRASD.mlpackage", "LightASD.mlpackage"]
        var foundURL: URL?
        for root in searchRoots {
            for name in candidates {
                let candidate = root.appendingPathComponent(name)
                if fm.fileExists(atPath: candidate.path) {
                    foundURL = candidate
                    break
                }
            }
            if foundURL != nil { break }
        }
        guard let foundURL else { return false }

        do {
            let compiledURL: URL
            if foundURL.pathExtension == "mlmodelc" {
                compiledURL = foundURL
            } else {
                let targetCompiled = Self.modelsDirectory.appendingPathComponent(
                    foundURL.deletingPathExtension().lastPathComponent + ".mlmodelc"
                )
                if fm.fileExists(atPath: targetCompiled.path) {
                    compiledURL = targetCompiled
                } else {
                    let tempCompiled = try MLModel.compileModel(at: foundURL)
                    try? fm.removeItem(at: targetCompiled)
                    try fm.copyItem(at: tempCompiled, to: targetCompiled)
                    compiledURL = targetCompiled
                }
            }

            let config = MLModelConfiguration()
            config.computeUnits = .all
            let loaded = try MLModel(contentsOf: compiledURL, configuration: config)
            let desc = loaded.modelDescription
            if let aKey = desc.inputDescriptionsByName.keys.first(where: { $0.lowercased().contains("audio") }) {
                audioInputName = aKey
            }
            if let vKey = desc.inputDescriptionsByName.keys.first(where: { $0.lowercased().contains("visual") || $0.lowercased().contains("video") || $0.lowercased().contains("face") }) {
                visualInputName = vKey
            }
            if let oKey = desc.outputDescriptionsByName.keys.first {
                outputName = oKey
            }
            model = loaded
            modelName = foundURL.deletingPathExtension().lastPathComponent
            return true
        } catch {
            NSLog("Mavlo CoreML LR-ASD load error: %@", error.localizedDescription)
            return false
        }
    }

    func reload() -> Bool {
        model = nil
        checkedLoad = false
        return loadIfAvailable()
    }

    func statusLabel() -> String {
        if loadIfAvailable() {
            return "CoreML \(modelName) (Neural Engine)"
        }
        return "Vision + Audio-Visual Sync"
    }

    /// Evaluates a single tracked face's 25-frame `112×112` grayscale sequence paired with 100 frames
    /// of 13-dim MFCC audio on Apple Neural Engine, returning speaking probability `[0.0...1.0]`.
    func predict(faceFrames25: [[Float]], mfcc100x13: [Float]) -> Double? {
        guard loadIfAvailable(), let model,
              faceFrames25.count == 25,
              mfcc100x13.count == 100 * 13 else { return nil }

        do {
            let audioArr = try MLMultiArray(shape: [1, 100, 13], dataType: .float32)
            let aDst = audioArr.dataPointer.bindMemory(to: Float.self, capacity: 1300)
            mfcc100x13.withUnsafeBufferPointer { src in
                aDst.update(from: src.baseAddress!, count: 1300)
            }

            let visArr = try MLMultiArray(shape: [1, 25, 112, 112], dataType: .float32)
            let vDst = visArr.dataPointer.bindMemory(to: Float.self, capacity: 25 * 112 * 112)
            let planeSize = 112 * 112
            for t in 0..<25 {
                let frame = faceFrames25[t]
                guard frame.count == planeSize else { return nil }
                frame.withUnsafeBufferPointer { src in
                    (vDst + t * planeSize).update(from: src.baseAddress!, count: planeSize)
                }
            }

            let provider = try MLDictionaryFeatureProvider(dictionary: [
                audioInputName: MLFeatureValue(multiArray: audioArr),
                visualInputName: MLFeatureValue(multiArray: visArr)
            ])
            let output = try model.prediction(from: provider)
            guard let scores = output.featureValue(for: outputName)?.multiArrayValue,
                  scores.count > 0 else { return nil }

            // Average the most recent 5 frames (200 ms) for low-latency, rock-steady probability.
            let count = scores.count
            let tail = min(5, count)
            var sum = 0.0
            for i in (count - tail)..<count {
                let raw = scores[i].doubleValue
                // Support both probability [0..1] outputs and raw logit outputs cleanly.
                let prob = (raw >= 0.0 && raw <= 1.0) ? raw : (1.0 / (1.0 + exp(-raw)))
                sum += prob
            }
            return min(1.0, max(0.0, sum / Double(tail)))
        } catch {
            return nil
        }
    }
}