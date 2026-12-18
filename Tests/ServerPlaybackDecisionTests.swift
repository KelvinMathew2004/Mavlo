import Foundation

@main
struct ServerPlaybackDecisionTests {
    static func main() {
        func data(_ text: String) -> Data { Data(text.utf8) }
        let direct = data(#"[{"DeviceId":"client-a","NowPlayingItem":{"Id":"one"},"PlayState":{"PlayMethod":"DirectPlay"}}]"#)
        precondition(ServerPlaybackDecision.jellyfin(direct, deviceID: "client-a", itemID: "one") == .directPlay)
        precondition(ServerPlaybackDecision.jellyfin(direct, deviceID: "other-client", itemID: "one") == nil)
        let remux = data(#"[{"DeviceId":"client-a","NowPlayingItem":{"Id":"one"},"PlayState":{"PlayMethod":"Transcode"},"TranscodingInfo":{"IsVideoDirect":true,"IsAudioDirect":true}}]"#)
        precondition(ServerPlaybackDecision.jellyfin(remux, deviceID: "client-a", itemID: "one") == .directStream)
        let directStream = data(#"[{"DeviceId":"client-a","NowPlayingItem":{"Id":"one"},"PlayState":{"PlayMethod":"DirectStream"}}]"#)
        precondition(ServerPlaybackDecision.jellyfin(directStream, deviceID: "client-a", itemID: "one") == .directStream)
        let reportedCopy = data(#"[{"DeviceId":"client-a","NowPlayingItem":{"Id":"one"},"PlayState":{"PlayMethod":"DirectPlay"},"TranscodingInfo":{"IsVideoDirect":true,"IsAudioDirect":false}}]"#)
        precondition(ServerPlaybackDecision.jellyfin(reportedCopy, deviceID: "client-a", itemID: "one") == .transcode)
        let transcode = data(#"{"MediaContainer":{"Metadata":[{"ratingKey":"one","Player":{"machineIdentifier":"client-a"},"TranscodeSession":{"videoDecision":"copy","audioDecision":"transcode"}}]}}"#)
        precondition(ServerPlaybackDecision.plex(transcode, deviceID: "client-a", itemID: "one") == .transcode)
        let plexDirect = data(#"{"MediaContainer":{"Metadata":[{"ratingKey":123,"Player":{"machineIdentifier":"client-a"},"Media":[{"Part":[{"decision":"directplay"}]}]}]}}"#)
        precondition(ServerPlaybackDecision.plex(plexDirect, deviceID: "client-a", itemID: "123") == .directPlay)
        let plexRemux = data(#"{"MediaContainer":{"Metadata":[{"ratingKey":"one","Player":{"machineIdentifier":"client-a"},"TranscodeSession":{"videoDecision":"copy","audioDecision":"copy"}}]}}"#)
        precondition(ServerPlaybackDecision.plex(plexRemux, deviceID: "client-a", itemID: "one") == .directStream)
        precondition(ServerPlaybackDecision.plex(plexRemux, deviceID: "client-a", itemID: "other") == nil)
        precondition(ServerPlaybackDecision.plex(Data(), deviceID: "client-a", itemID: "one") == nil)
        print("Server playback decision checks passed")
    }
}
