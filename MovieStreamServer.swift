import Darwin
import Foundation
import Network
import os
import Security

final class MovieStreamServer: @unchecked Sendable {
    struct Address: Identifiable, Equatable {
        let id: String
        var label: String {
            MovieStreamInvite.isOverlay(id) ? "Private VPN · \(id)" : "Local network · \(id)"
        }
    }

    enum StartError: LocalizedError {
        case file, connection, key

        var errorDescription: String? {
            switch self {
            case .file: return "This movie file could not be opened for streaming."
            case .connection: return "Mavlo could not listen on the selected network."
            case .key: return "Mavlo could not create an invitation."
            }
        }
    }

    private let queue = DispatchQueue(label: "com.mavlo.moviestream", qos: .utility)
    private let listener: NWListener
    private let file: FileHandle
    private let size: Int64
    private let address: String
    private let token: String
    private let format: String
    private let state: OSAllocatedUnfairLock<MovieStreamState>
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var readingHeaders: Set<ObjectIdentifier> = []
    private var onReady: CheckedContinuation<MovieStreamInvite, Error>?
    private var started = false
    private var stopped = false

    static var addresses: [Address] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return [] }
        defer { freeifaddrs(interfaces) }
        var addresses = Set<String>()
        var cursor = interfaces
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let item = current.pointee
            guard item.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = item.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            guard MovieStreamInvite.supportsAddress(ip) else { continue }
            if MovieStreamInvite.isOverlay(ip), !String(cString: item.ifa_name).hasPrefix("utun") { continue }
            addresses.insert(ip)
        }
        return addresses.sorted {
            let left = MovieStreamInvite.isOverlay($0), right = MovieStreamInvite.isOverlay($1)
            return left == right ? $0 < $1 : !left
        }.map(Address.init(id:))
    }

    init(file url: URL, address: String, initialState: MovieStreamState) throws {
        let format = url.pathExtension.lowercased()
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw StartError.key }
        let token = random.map { String(format: "%02x", $0) }.joined()
        guard MovieStreamInvite(host: address, port: 1, token: token, format: format) != nil else { throw StartError.connection }
        guard url.isFileURL, initialState.isValid else { throw StartError.file }
        let fd = Darwin.open(url.resolvingSymlinksInPath().path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw StartError.file }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { throw StartError.file }
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: .any)
        self.listener = try NWListener(using: options)
        self.address = address
        self.file = file
        self.size = info.st_size
        self.token = token
        self.format = format
        self.state = OSAllocatedUnfairLock(initialState: initialState)
    }

    deinit { listener.cancel() }

    func start() async throws -> MovieStreamInvite {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !self.started, !self.stopped else {
                        continuation.resume(throwing: StartError.connection)
                        return
                    }
                    self.started = true
                    self.onReady = continuation
                    self.listener.newConnectionHandler = { [weak self] connection in
                        guard let self else { connection.cancel(); return }
                        self.accept(connection)
                    }
                    self.listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            guard !self.stopped, let port = self.listener.port?.rawValue,
                                  let invite = MovieStreamInvite(host: self.address, port: port, token: self.token, format: self.format) else {
                                self.stopOnQueue()
                                return
                            }
                            self.onReady?.resume(returning: invite)
                            self.onReady = nil
                        case .failed, .cancelled: self.stopOnQueue()
                        default: break
                        }
                    }
                    self.listener.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                        if let self, self.onReady != nil { self.stopOnQueue() }
                    }
                }
            }
        } onCancel: { stop() }
    }

    func publish(_ sample: MovieStreamState) {
        guard sample.isValid else { return }
        state.withLock { $0 = sample }
    }

    func stop() {
        queue.async { self.stopOnQueue() }
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        onReady?.resume(throwing: StartError.connection)
        onReady = nil
        listener.cancel()
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        readingHeaders.removeAll()
        try? file.close()
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, connections.count < 16 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        readingHeaders.insert(id)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.connections.removeValue(forKey: id)
                self?.readingHeaders.remove(id)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            if self?.readingHeaders.contains(id) == true { connection?.cancel() }
        }
        readRequest(on: connection, buffer: Data())
    }

    private func readRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, finished, error in
            guard let self, !self.stopped, error == nil else { connection.cancel(); return }
            var bytes = buffer
            if let data { bytes.append(data) }
            if bytes.range(of: Data("\r\n\r\n".utf8)) != nil || finished || bytes.count >= CouchRemoteRequest.maximumHeaderBytes {
                self.readingHeaders.remove(ObjectIdentifier(connection))
                self.serve(CouchRemoteRequest(bytes), on: connection)
            } else {
                self.readRequest(on: connection, buffer: bytes)
            }
        }
    }

    private func serve(_ request: CouchRemoteRequest?, on connection: NWConnection) {
        guard let request else { respond("400 Bad Request", on: connection); return }
        guard request.query.isEmpty else { respond("404 Not Found", on: connection); return }
        let method = request.method
        guard method == "GET" || method == "HEAD" else {
            respond("405 Method Not Allowed", fields: ["Allow: GET, HEAD"], on: connection)
            return
        }
        if request.path == "/\(token)/state" {
            let body = try? JSONEncoder().encode(state.withLock { $0 })
            respond("200 OK", fields: ["Content-Type: application/json"], body: body ?? Data(),
                    headersOnly: method == "HEAD", on: connection)
            return
        }
        guard request.path == "/\(token)/movie.\(format)" else {
            respond("404 Not Found", on: connection)
            return
        }
        guard let range = MovieStreamRange(header: request.range, size: size) else {
            respond("416 Range Not Satisfiable", fields: ["Content-Range: bytes */\(size)"], on: connection)
            return
        }
        let partial = request.range != nil
        var fields = ["Content-Type: application/octet-stream", "Accept-Ranges: bytes"]
        if partial { fields.append("Content-Range: bytes \(range.start)-\(range.end)/\(size)") }
        let headers = responseHeaders(partial ? "206 Partial Content" : "200 OK", fields: fields, size: range.count)
        connection.send(content: headers, completion: .contentProcessed { [weak self] error in
            guard error == nil, method != "HEAD", let self else { connection.cancel(); return }
            self.stream(on: connection, offset: range.start, remaining: range.count)
        })
    }

    private func stream(on connection: NWConnection, offset: Int64, remaining: Int64) {
        guard !stopped, remaining > 0 else { connection.cancel(); return }
        var chunk = Data(count: Int(min(256 * 1024, remaining)))
        let readCount = chunk.withUnsafeMutableBytes { buffer in
            pread(file.fileDescriptor, buffer.baseAddress, buffer.count, offset)
        }
        guard readCount > 0 else { connection.cancel(); return }
        chunk.count = readCount
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard error == nil, let self else { connection.cancel(); return }
            self.stream(on: connection, offset: offset + Int64(readCount), remaining: remaining - Int64(readCount))
        })
    }

    private func responseHeaders(_ status: String, fields: [String], size: Int64) -> Data {
        let lines = ["HTTP/1.1 \(status)", "Content-Length: \(size)", "Cache-Control: no-store", "Connection: close"] + fields
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    private func respond(_ status: String, fields: [String] = [], body: Data = Data(),
                         headersOnly: Bool = false, on connection: NWConnection) {
        var response = responseHeaders(status, fields: fields, size: Int64(body.count))
        if !headersOnly { response.append(body) }
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}
