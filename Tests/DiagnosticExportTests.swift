import Foundation
@main
struct DiagnosticExportTests {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "title": "Secret Movie", "mediaPath": "/Users/private/Movie.mkv", "serverDelivery": "https://token@test/stream",
            "time": 500, "duration": 1200, "paused": false,
            "display": ["name": "Private Projector", "width": 1920, "height": 1080, "refreshRate": 23.976],
            "video": ["codec": "hevc", "engine": "libmpv-gpu-next", "audioDelay": "secret", "dvProfile": 8,
                      "shaders": ["secret.glsl"], "colorGamma": "pq", "droppedFrames": 3],
            "audio": ["deviceName": "Personal AVR", "deviceUID": "secret_uid", "sourceCodec": "eac3",
                      "mpvOutFormat": "spdif-eac3", "mpvOutSampleRate": 192000, "mpvAF": "file=/Users/private/eq"]
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: folder.appendingPathComponent("live_status.json"))
        try Data("failed to decode https://user:password@host/secret?token=abc\nconnection reset /Users/private/Movie.mkv".utf8)
            .write(to: folder.appendingPathComponent("playback.log"))
        DiagnosticExport.captureFailure(cache: folder)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("live_status.json"))
        let data = try DiagnosticExport.report(cache: folder, version: "1.0.0")
        let text = String(decoding: data, as: UTF8.self)
        for forbidden in ["Secret Movie", "private", "password", "token=abc", "Personal AVR", "secret_uid", "secret.glsl", "mediaPath", "token@test"] {
            precondition(!text.contains(forbidden), "Diagnostic leak: \(forbidden)")
        }
        precondition(text.contains("libmpv-gpu-next") && text.contains("192000") && text.contains("eac3"))
        precondition(text.contains("decoder") && text.contains("network") && text.contains("lastFailure"))
        let empty = try DiagnosticExport.report(cache: folder.appendingPathComponent("missing"), version: "bad token")
        precondition(!String(decoding: empty, as: UTF8.self).contains("bad token"))
        print("Redacted diagnostic export checks passed")
    }
}
