import CryptoKit
import Foundation

enum SignedReleaseVerifier {
    enum Failure: LocalizedError {
        case invalidBytes, signature, mount, invalidApplication, notarization
        var errorDescription: String? {
            switch self {
            case .invalidBytes: return "The download did not match GitHub’s declared size and SHA-256 digest."
            case .signature: return "The disk image or application did not pass Mavlo’s developer signature check."
            case .mount: return "The verified disk image could not be opened for inspection."
            case .invalidApplication: return "The disk image does not contain the expected Mavlo version."
            case .notarization: return "macOS could not verify the update’s Gatekeeper assessment."
            }
        }
    }

    static func checksum(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verifyBytes(_ file: URL, release: SignedRelease) throws {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard Int64(size) == release.size, try checksum(file) == release.sha256 else { throw Failure.invalidBytes }
    }

    @discardableResult
    private static func run(_ path: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); process.waitUntilExit() }
        catch { return false }
        return process.terminationStatus == 0
    }

    static func verifySignature(_ file: URL, requirement: String, deep: Bool = false) -> Bool {
        if deep, !run("/usr/bin/codesign", ["--verify", "--deep", "--strict", file.path]) { return false }
        // A leading "=" tells codesign to parse literal requirement text.
        return run("/usr/bin/codesign", ["--verify", "--strict", "-R", "=" + requirement, file.path])
    }

    private static func acceptedByGatekeeper(_ app: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/spctl")
        process.arguments = ["--assess", "--type", "execute", "--ignore-cache", "--verbose=4", app.path]
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        return process.terminationStatus == 0 && output.contains("source=Notarized Developer ID")
    }

    /// Check the disk image before mounting it read-only, then validate the app and its version.
    /// This function is called off the UI thread.
    static func verify(_ image: URL, release: SignedRelease) throws {
        try verifyBytes(image, release: release)
        guard verifySignature(image, requirement: SignedRelease.developerRequirement) else { throw Failure.signature }

        let mount = image.deletingLastPathComponent().appendingPathComponent("Inspection-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        var mounted = false
        defer {
            if mounted {
                if run("/usr/bin/hdiutil", ["detach", mount.path]) {
                    try? FileManager.default.removeItem(at: mount)
                }
            } else {
                try? FileManager.default.removeItem(at: mount)
            }
        }
        guard run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path]) else {
            throw Failure.mount
        }
        mounted = true

        let app = mount.appendingPathComponent("Mavlo.app", isDirectory: true)
        let attributes = try app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink != true,
              let bundle = Bundle(url: app), bundle.bundleIdentifier == SignedRelease.bundleID,
              let raw = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              ReleaseVersion(raw) == ReleaseVersion(release.version) else { throw Failure.invalidApplication }

        guard verifySignature(app, requirement: SignedRelease.applicationRequirement, deep: true) else { throw Failure.signature }
        guard acceptedByGatekeeper(app) else {
            throw Failure.notarization
        }
    }
}
