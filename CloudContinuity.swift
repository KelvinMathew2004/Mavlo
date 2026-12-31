import Foundation
import CryptoKit

struct CloudFilmRecord: Codable, Equatable, Sendable {
    var progress: Double
    var watched: Bool
    var rating: Int
    var audioDelay: Double
    var subDelay: Double
    var updatedAt: TimeInterval
    var revision: String? = nil
    var ancestry: [String]? = nil
    var watchedAt: TimeInterval? = nil

    var identity: String {
        if let revision { return revision }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return "legacy-" + SHA256.hash(data: (try? encoder.encode(self)) ?? Data())
            .map { String(format: "%02x", $0) }.joined()
    }

    var isValid: Bool {
        progress.isFinite && (0...100).contains(progress) && (0...10).contains(rating)
            && audioDelay.isFinite && subDelay.isFinite && updatedAt.isFinite
            && (watchedAt.map { $0.isFinite && $0 >= 0 } ?? true)
    }

    func sameState(as other: Self) -> Bool {
        abs(progress - other.progress) < 0.01 && watched == other.watched && rating == other.rating
            && abs(audioDelay - other.audioDelay) < 0.001 && abs(subDelay - other.subDelay) < 0.001
            && (watchedAt == nil || other.watchedAt == nil || watchedAt == other.watchedAt)
    }

    func succeeding(_ previous: [Self], at date: Date = .now) -> Self {
        var copy = self
        var seen = Set<String>()
        copy.ancestry = Array(previous.flatMap { [$0.identity] + ($0.ancestry ?? []) }
            .filter { seen.insert($0).inserted }.prefix(256))
        copy.revision = UUID().uuidString
        copy.updatedAt = date.timeIntervalSinceReferenceDate
        return copy
    }
}

enum CloudContinuity {
    static func key(fileKey: String, mediaID: String?, independent: Bool, edition: String?) -> String {
        guard let mediaID else { return fileKey }
        if independent {
            guard let edition, !edition.isEmpty else { return fileKey }
            return mediaID + ".edition." + SHA256.hash(data: Data(edition.lowercased().utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        return mediaID
    }

    static func heads(_ values: [CloudFilmRecord]) -> [CloudFilmRecord] {
        var seen = Set<String>()
        let valid = values.filter { $0.isValid && seen.insert($0.identity).inserted }
        let modern = valid.filter { $0.revision != nil }
        let unique = valid.filter { record in
            record.revision != nil || !modern.contains { $0.sameState(as: record) && $0.updatedAt == record.updatedAt }
        }
        let ancestors = Set(unique.flatMap { $0.ancestry ?? [] })
        return unique.filter { !ancestors.contains($0.identity) }
            .sorted {
                if $0.updatedAt == $1.updatedAt { return $0.identity < $1.identity }
                return $0.updatedAt > $1.updatedAt
            }
    }

    static func selection(_ values: [CloudFilmRecord]) -> CloudFilmRecord? {
        let candidates = heads(values)
        guard let first = candidates.first else { return nil }
        if candidates.count == 1 { return first }
        // Legacy records predate revision ancestry. Preserve the existing timestamp
        // rule when every candidate is from an older build.
        if candidates.allSatisfy({ $0.revision == nil }) { return first }
        if candidates.allSatisfy({ first.sameState(as: $0) }) {
            return first.succeeding(candidates)
        }
        return nil
    }
}

struct CloudContinuityConflict: Identifiable {
    let id: String
    let title: String
    let localIdentity: String?
    let candidates: [CloudFilmRecord]
}

struct CloudContinuityFiles {
    let directory: URL

    static func read(_ file: URL) -> [String: CloudFilmRecord] {
        var records: [String: CloudFilmRecord] = [:]
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &error) { url in
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([String: CloudFilmRecord].self, from: data) {
                records = decoded
            }
        }
        return records
    }

    func records(keys: Set<String>) -> [String: [CloudFilmRecord]] {
        var result: [String: [CloudFilmRecord]] = [:]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return result }
        for file in files where file.pathExtension == "json" {
            for (key, record) in Self.read(file) where keys.contains(key) && record.isValid {
                result[key, default: []].append(record)
            }
        }
        return result
    }

    func publish(_ record: CloudFilmRecord, key: String, deviceID: String) {
        guard record.isValid, UUID(uuidString: deviceID) != nil,
              (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return }
        let file = directory.appendingPathComponent(deviceID + ".json")
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &error) { url in
            var store: [String: CloudFilmRecord] = [:]
            if FileManager.default.fileExists(atPath: url.path) {
                guard let data = try? Data(contentsOf: url),
                      let decoded = try? JSONDecoder().decode([String: CloudFilmRecord].self, from: data) else { return }
                store = decoded
            }
            if let prior = store[key],
               prior.identity == record.identity || (prior.ancestry ?? []).contains(record.identity)
                || (!(record.ancestry ?? []).contains(prior.identity) && prior.updatedAt > record.updatedAt) { return }
            store[key] = record
            if let data = try? JSONEncoder().encode(store) { try? data.write(to: url, options: .atomic) }
        }
    }
}
