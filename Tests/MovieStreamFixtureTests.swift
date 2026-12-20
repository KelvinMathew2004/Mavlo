import Foundation

private struct FixtureError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@main
struct MovieStreamFixtureTests {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else { throw FixtureError("Pass a fixture movie and the libmpv probe executable.") }
        let movie = URL(fileURLWithPath: arguments[1])
        let bytes = try Data(contentsOf: movie)
        guard let address = MovieStreamServer.addresses.first(where: { !MovieStreamInvite.isOverlay($0.id) }) else {
            throw FixtureError("Connect the test Mac to a private IPv4 network.")
        }

        let initial = MovieStreamState(title: "Fixture Movie", time: 3.0, paused: true, speed: 1)
        let network = try MovieStreamServer(file: movie, address: address.id, initialState: initial)
        let invite = try await network.start()
        defer { network.stop() }
        try expect(MovieStreamInvite(url: URL(string: invite.link)!) == invite, "invite round trip")
        try expect(MovieStreamInvite(host: "8.8.8.8", port: 80, token: invite.token, format: "mkv") == nil, "reject public address")
        try expect(MovieStreamInvite(host: "100.100.100.100", port: 80, token: invite.token, format: "mkv") != nil, "allow private VPN address")
        try expect(MovieStreamInvite(url: URL(string: invite.link + "&port=80")!) == nil, "reject duplicate fields")
        try expect(MovieStreamInvite(url: URL(string: invite.link + "#extra")!) == nil, "reject invite fragments")

        let guest = MovieStreamGuest(invite: invite)
        let joined = try await guest.connect()
        try expect(joined.state == initial, "guest reads host state after joining")
        let next = MovieStreamState(title: initial.title, time: 4.25, paused: false, speed: 1.25)
        network.publish(next)
        let updated = try await guest.connect()
        try expect(updated.state == next, "host play, seek, and speed changes reach guest")
        try expect(next.position(estimatedLatency: 0.2) == 4.5, "compensate for network travel time")
        try expect(initial.position(estimatedLatency: 0.2) == 3, "paused position stays fixed")

        var request = URLRequest(url: invite.mediaURL)
        request.httpMethod = "HEAD"
        var (data, response) = try await fetch(request)
        try expect(response.statusCode == 200 && data.isEmpty && response.expectedContentLength == bytes.count, "HEAD size and no body")
        request.httpMethod = "GET"
        request.setValue("bytes=40-499999", forHTTPHeaderField: "Range")
        (data, response) = try await fetch(request)
        let end = min(499999, bytes.count - 1)
        try expect(response.statusCode == 206 && response.value(forHTTPHeaderField: "Content-Range") == "bytes 40-\(end)/\(bytes.count)"
                   && data == bytes.subdata(in: 40..<(end + 1)), "byte range after seek")
        request.setValue("bytes=-80", forHTTPHeaderField: "Range")
        (data, response) = try await fetch(request)
        try expect(response.statusCode == 206 && data == bytes.suffix(80), "suffix range")
        request.setValue("bytes=\(bytes.count)-", forHTTPHeaderField: "Range")
        (_, response) = try await fetch(request)
        try expect(response.statusCode == 416 && response.value(forHTTPHeaderField: "Content-Range") == "bytes */\(bytes.count)", "out-of-range seek")

        request = URLRequest(url: invite.mediaURL)
        (data, response) = try await fetch(request)
        try expect(response.statusCode == 200 && data == bytes, "original media is identical")
        request.url = invite.mediaURL.deletingLastPathComponent().appendingPathComponent("different.mkv")
        (_, response) = try await fetch(request)
        try expect(response.statusCode == 404, "only the chosen movie is served")
        let wrong = MovieStreamInvite(host: invite.host, port: invite.port, token: String(repeating: "0", count: 64), format: invite.format)!
        (_, response) = try await fetch(URLRequest(url: wrong.mediaURL))
        try expect(response.statusCode == 404, "a different invite cannot read the movie")
        (_, response) = try await fetch(URLRequest(url: wrong.stateURL))
        try expect(response.statusCode == 404, "a different invite cannot read playback state")

        let player = Process()
        player.executableURL = URL(fileURLWithPath: arguments[2])
        player.arguments = [invite.mediaURL.absoluteString]
        try player.run()
        player.waitUntilExit()
        try expect(player.terminationStatus == 0, "embedded libmpv decodes and seeks the streamed original")

        network.stop()
        try await Task.sleep(for: .milliseconds(200))
        do {
            _ = try await guest.connect()
            throw FixtureError("A stopped share still accepted the invite")
        } catch is FixtureError {
            throw FixtureError("A stopped share still accepted the invite")
        } catch {}
        print("PASS: movie invites, host state, original bytes, seek ranges, scope, and revocation")
    }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw FixtureError(message) }
    }

    static func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.timeoutInterval = 5
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw FixtureError("Expected HTTP response") }
        return (data, http)
    }
}
