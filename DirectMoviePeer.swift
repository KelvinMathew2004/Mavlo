import Darwin
import Foundation
import Security

struct DirectMovieSignal: Codable, Sendable {
    let kind: String
    var type: String?
    var sdp: String?
    var role: String?
    var path: String?
    var key: String?
    var format: String?
    var port: UInt16?
    var state: MovieStreamState?
}

@MainActor
final class DirectMoviePeer {
    static let executable = "mavlo-direct-stream"

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var pending = Data()
    private var stopped = false
    private let onSignal: (DirectMovieSignal) -> Void

    init(start: DirectMovieSignal, onSignal: @escaping (DirectMovieSignal) -> Void) throws {
        self.onSignal = onSignal
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(Self.executable)")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw DirectMovieError.unavailable
        }
        process.executableURL = executable
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { self?.read(data) }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.read(Data()) }
        }
        try process.run()
        send(start)
    }

    static func playerToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DirectMovieError.unavailable
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func send(_ signal: DirectMovieSignal) {
        guard !stopped, process.isRunning, var data = try? JSONEncoder().encode(signal), data.count <= 192 * 1024 else { return }
        data.append(10)
        do { try input.fileHandleForWriting.write(contentsOf: data) }
        catch { read(Data()) }
    }

    private func read(_ data: Data) {
        guard !stopped else { return }
        if data.isEmpty || pending.count + data.count > 384 * 1024 {
            stop()
            onSignal(.init(kind: "failed"))
            return
        }
        pending.append(data)
        while !stopped, let end = pending.firstIndex(of: 10) {
            let line = Data(pending[..<end])
            pending.removeSubrange(...end)
            if let signal = try? JSONDecoder().decode(DirectMovieSignal.self, from: line) { onSignal(signal) }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        output.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }
}

enum DirectMovieError: LocalizedError {
    case unavailable, noDirectPath

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Original Movie SharePlay is unavailable in this build or for this movie."
        case .noDirectPath: return "The Macs couldn’t establish a direct connection. Original Movie SharePlay uses no relay, and some networks block peer-to-peer traffic."
        }
    }
}
