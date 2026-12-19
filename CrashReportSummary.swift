import Foundation

enum CrashReportSummary {
    private static let maxBytes = 8 * 1024 * 1024
    private static let bundleIDs: Set<String> = ["com.kelvinmathew.mavlo", "local.Mavlo", "local.Defuse.signed", "local.Defuse"]
    private static let exceptionTypes: Set<String> = [
        "EXC_BAD_ACCESS", "EXC_BAD_INSTRUCTION", "EXC_ARITHMETIC", "EXC_BREAKPOINT",
        "EXC_CRASH", "EXC_GUARD", "EXC_RESOURCE", "EXC_SOFTWARE"
    ]
    private static let namespaces: Set<String> = ["SIGNAL", "DYLD", "CODESIGNING", "WATCHDOG", "RESOURCE", "LIBSYSTEM"]

    enum ReportError: LocalizedError {
        case unsupported
        var errorDescription: String? { "Choose a macOS .ips crash report for Mavlo." }
    }

    static func export(file: URL) throws -> Data {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        guard let data = try input.read(upToCount: maxBytes + 1), data.count <= maxBytes else {
            throw ReportError.unsupported
        }
        return try redact(data)
    }

    static func redact(_ input: Data) throws -> Data {
        guard input.count <= maxBytes, let newline = input.firstIndex(of: 0x0A),
              let header = try? JSONSerialization.jsonObject(with: input[..<newline]) as? [String: Any],
              let bundleID = header["bundleID"] as? String, bundleIDs.contains(bundleID),
              let payload = try? JSONSerialization.jsonObject(with: input[input.index(after: newline)...]) as? [String: Any],
              let bundle = payload["bundleInfo"] as? [String: Any], bundle["CFBundleIdentifier"] as? String == bundleID,
              let exception = payload["exception"] as? [String: Any] else {
            throw ReportError.unsupported
        }

        var summary: [String: Any] = ["schemaVersion": 1, "app": "Mavlo"]
        if let version = bundle["CFBundleShortVersionString"] as? String,
           version.range(of: #"^\d{1,6}(\.\d{1,6}){0,3}$"#, options: .regularExpression) != nil {
            summary["appVersion"] = version
        }
        if let type = exception["type"] as? String, exceptionTypes.contains(type) {
            summary["exception"] = type
        }
        if let termination = payload["termination"] as? [String: Any],
           let namespace = termination["namespace"] as? String, namespaces.contains(namespace) {
            summary["terminationNamespace"] = namespace
            if let code = termination["code"] as? Int, (0...Int(UInt32.max)).contains(code) {
                summary["terminationCode"] = code
            }
        }
        if let index = payload["faultingThread"] as? Int,
           let threads = payload["threads"] as? [[String: Any]], threads.indices.contains(index),
           let images = payload["usedImages"] as? [[String: Any]],
           let frames = threads[index]["frames"] as? [[String: Any]] {
            summary["appFrameOffsets"] = frames.prefix(64).compactMap { frame -> Int? in
                guard let image = frame["imageIndex"] as? Int, images.indices.contains(image),
                      images[image]["name"] as? String == "Mavlo",
                      let offset = frame["imageOffset"] as? Int, (0...Int(UInt32.max)).contains(offset)
                else { return nil }
                return offset
            }
        }
        return try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
    }
}
