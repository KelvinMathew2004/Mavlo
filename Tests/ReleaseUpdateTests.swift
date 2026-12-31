import Foundation

@main struct ReleaseUpdateTests {
    static func main() throws {
        precondition(ReleaseVersion("v1.10.0")! > ReleaseVersion("1.9.9")!)
        precondition(ReleaseVersion("1.0.0-beta") == nil)
        let hash = String(repeating: "a", count: 64)
        let assetName = "Mavlo-1.10.0-AppleSilicon.dmg"
        func manifest(url: String = "https://github.com/KelvinMathew2004/Mavlo/releases/download/v1.10.0/Mavlo-1.10.0-AppleSilicon.dmg",
                      digest: String = "sha256:" + String(repeating: "a", count: 64), draft: Bool = false,
                      prerelease: Bool = false) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "tag_name": "v1.10.0", "draft": draft, "prerelease": prerelease,
                "assets": [["name": assetName, "size": 12345, "browser_download_url": url, "digest": digest]]
            ])
        }
        let valid = try manifest()
        let newer = try SignedRelease.latest(from: valid, installedVersion: "1.9.9")
        precondition(newer?.version == "1.10.0" && newer?.sha256 == hash)
        let same = try SignedRelease.latest(from: valid, installedVersion: "1.10.0")
        precondition(same == nil)
        let pre = try SignedRelease.latest(from: manifest(prerelease: true), installedVersion: "1.0.0")
        precondition(pre == nil)
        let draft = try SignedRelease.latest(from: manifest(draft: true), installedVersion: "1.0.0")
        precondition(draft == nil)
        for url in [
            "https://evil.test/KelvinMathew2004/Mavlo/releases/download/v1.10.0/" + assetName,
            "https://github.com/another/Mavlo/releases/download/v1.10.0/" + assetName,
            "http://github.com/KelvinMathew2004/Mavlo/releases/download/v1.10.0/" + assetName
        ] {
            do {
                _ = try SignedRelease.latest(from: manifest(url: url), installedVersion: "1.0.0")
                preconditionFailure("Untrusted URL accepted")
            } catch SignedRelease.ManifestError.missingAsset {}
        }
        do {
            _ = try SignedRelease.latest(from: manifest(digest: "sha256:bad"), installedVersion: "1.0.0")
            preconditionFailure("Bad digest accepted")
        } catch SignedRelease.ManifestError.missingAsset {}

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("bytes.dmg")
        try Data("abc".utf8).write(to: file)
        let expected = SignedRelease(version: "1.10.0", url: newer!.url, filename: assetName, size: 3,
                                     sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        try SignedReleaseVerifier.verifyBytes(file, release: expected)
        let appleTool = URL(fileURLWithPath: "/usr/bin/true")
        precondition(SignedReleaseVerifier.verifySignature(appleTool, requirement: "anchor apple"))
        precondition(!SignedReleaseVerifier.verifySignature(file, requirement: SignedRelease.developerRequirement))
        try Data("abd".utf8).write(to: file)
        do {
            try SignedReleaseVerifier.verifyBytes(file, release: expected)
            preconditionFailure("Tampering was accepted")
        } catch SignedReleaseVerifier.Failure.invalidBytes {}
        if CommandLine.arguments.count > 1 {
            let adHoc = URL(fileURLWithPath: CommandLine.arguments[1])
            precondition(!SignedReleaseVerifier.verifySignature(adHoc, requirement: SignedRelease.applicationRequirement, deep: true))
        }
        print("Release update checks passed")
    }
}
