import Foundation

struct ReleaseVersion: Comparable, Equatable {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ raw: String) {
        let value = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]) else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    var string: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

struct SignedRelease: Equatable {
    let version: String
    let url: URL
    let filename: String
    let size: Int64
    let sha256: String

    static let latestURL = URL(string: "https://api.github.com/repos/KelvinMathew2004/Mavlo/releases/latest")!
    static let releasesURL = URL(string: "https://github.com/KelvinMathew2004/Mavlo/releases")!
    static let teamID = "879HFN9R93"
    static let bundleID = "com.kelvinmathew.mavlo"
    static let maximumBytes: Int64 = 2 * 1024 * 1024 * 1024

    static var developerRequirement: String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
    }

    static var applicationRequirement: String {
        "identifier \"\(bundleID)\" and " + developerRequirement
    }

    private struct APIRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int64
            let browser_download_url: URL
            let digest: String?
        }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    enum ManifestError: LocalizedError {
        case unsupportedVersion, missingAsset
        var errorDescription: String? {
            switch self {
            case .unsupportedVersion: return "This build uses a version that cannot be compared with stable releases."
            case .missingAsset: return "The release has no supported Apple Silicon disk image with a SHA-256 digest."
            }
        }
    }

    static func latest(from data: Data, installedVersion: String) throws -> Self? {
        guard let installed = ReleaseVersion(installedVersion) else { throw ManifestError.unsupportedVersion }
        let release = try JSONDecoder().decode(APIRelease.self, from: data)
        guard !release.draft, !release.prerelease, let version = ReleaseVersion(release.tag_name),
              version > installed else { return nil }
        let expectedNames = ["Mavlo-\(version.string)-AppleSilicon.dmg", "Mavlo-v\(version.string)-AppleSilicon.dmg"]
        for asset in release.assets {
            guard expectedNames.contains(asset.name),
                  (1...Self.maximumBytes).contains(asset.size),
                  validAssetURL(asset.browser_download_url, tag: release.tag_name, name: asset.name),
                  let digest = asset.digest, digest.hasPrefix("sha256:") else { continue }
            let checksum = String(digest.dropFirst(7)).lowercased()
            guard checksum.count == 64, checksum.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { continue }
            return Self(version: version.string, url: asset.browser_download_url,
                        filename: asset.name, size: asset.size, sha256: checksum)
        }
        throw ManifestError.missingAsset
    }

    private static func validAssetURL(_ url: URL, tag: String, name: String) -> Bool {
        guard url.scheme == "https", url.host?.lowercased() == "github.com",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil else { return false }
        return ["Mavlo", "Defuse"].contains { repo in
            url.path == "/KelvinMathew2004/\(repo)/releases/download/\(tag)/\(name)"
        }
    }

    static func validDownloadResponse(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil else { return false }
        return ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com", "github-releases.githubusercontent.com"]
            .contains(url.host?.lowercased() ?? "")
    }
}
