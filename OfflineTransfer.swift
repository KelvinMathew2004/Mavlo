import CryptoKit
import Foundation

/// Owns one HTTP transfer and its durable partial file. Delegate callbacks run on a
/// serial queue, so cancellation, writes and the final length check are ordered.
final class OfflineTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Result: Sendable {
        case complete(Int64)
        case failed(String)
        case restart
        case cancelled
    }

    private struct Checkpoint: Codable {
        let resource: String
        let validator: String
        let total: Int64?
    }

    private let partial: URL
    private let checkpointURL: URL
    private let resource: String
    private let budget: OfflineStorageBudget
    private let progress: @Sendable (Double?) -> Void
    private let completion: @Sendable (Result) -> Void
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var file: FileHandle?
    private var result: Result?
    private var offset: Int64 = 0
    private var received: Int64 = 0
    private var total: Int64?
    private var checkpoint: Checkpoint?
    private var lastUpdate = Date.distantPast

    init(request: URLRequest, configuration: URLSessionConfiguration, partial: URL, checkpoint: URL,
         budget: OfflineStorageBudget, progress: @escaping @Sendable (Double?) -> Void, completion: @escaping @Sendable (Result) -> Void) {
        self.partial = partial
        self.checkpointURL = checkpoint
        self.budget = budget
        var components = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        // Reauthorization can change the query token, while the media resource stays the same.
        components?.user = nil
        components?.password = nil
        components?.query = nil
        components?.fragment = nil
        let resourceKey = (components?.string ?? "") + (request.value(forHTTPHeaderField: "Dropbox-API-Arg") ?? "")
        self.resource = SHA256.hash(data: Data(resourceKey.utf8)).map { String(format: "%02x", $0) }.joined()
        self.progress = progress
        self.completion = completion
        super.init()

        var request = request
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let data = try? Data(contentsOf: checkpoint),
           let saved = try? JSONDecoder().decode(Checkpoint.self, from: data), saved.resource == resource,
           !saved.validator.isEmpty,
           let count = try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           count > 0, saved.total.map({ Int64(count) < $0 }) ?? true {
            self.checkpoint = saved
            offset = Int64(count)
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            request.setValue(saved.validator, forHTTPHeaderField: "If-Range")
        } else {
            try? FileManager.default.removeItem(at: partial)
            budget.reconcile(partial)
            try? FileManager.default.removeItem(at: checkpoint)
        }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        task = session?.dataTask(with: request)
    }

    func start() { task?.resume() }
    func cancel() { task?.cancel() }

    private static func validator(_ response: HTTPURLResponse) -> String? {
        if let tag = response.value(forHTTPHeaderField: "ETag"), tag.hasPrefix("\""), tag.hasSuffix("\"") {
            return tag
        }
        return response.value(forHTTPHeaderField: "Last-Modified")
    }

    private static func range(_ response: HTTPURLResponse) -> (start: Int64, end: Int64, total: Int64)? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range"),
              let match = value.firstMatch(of: /^bytes (\d+)-(\d+)\/(\d+)$/),
              let start = Int64(match.1), let end = Int64(match.2), let total = Int64(match.3),
              start <= end, end < total else { return nil }
        return (start, end, total)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let original = task.originalRequest,
              let authorization = original.value(forHTTPHeaderField: "Authorization") else {
            completionHandler(request)
            return
        }
        func port(_ url: URL) -> Int { url.port ?? (url.scheme == "https" ? 443 : 80) }
        guard let origin = original.url, let destination = request.url,
              origin.scheme == destination.scheme, origin.host?.lowercased() == destination.host?.lowercased(),
              port(origin) == port(destination), destination.user == nil, destination.password == nil else {
            completionHandler(nil)
            return
        }
        var redirected = request
        redirected.setValue(authorization, forHTTPHeaderField: "Authorization")
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        func reject(_ failure: Result) {
            result = failure
            completionHandler(.cancel)
        }
        guard let http = response as? HTTPURLResponse else {
            reject(.failed("The server did not return an HTTP media response.")); return
        }
        if http.statusCode == 416, offset > 0 {
            reject(.restart); return
        }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            reject(.failed("Server returned HTTP \(http.statusCode).")); return
        }
        if let mime = response.mimeType?.lowercased(),
           mime.hasPrefix("text/") || mime.contains("json") || mime.contains("xml") || mime.contains("mpegurl") {
            reject(.failed("The server returned a page or playlist instead of a media file.")); return
        }
        if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" {
            reject(.failed("The server compressed the media response.")); return
        }

        let validator = Self.validator(http)
        if http.statusCode == 206 {
            guard offset > 0, let range = Self.range(http), range.start == offset,
                  range.end == range.total - 1,
                  checkpoint?.total.map({ $0 == range.total }) ?? true,
                  validator.map({ $0 == checkpoint?.validator }) ?? true else {
                reject(offset > 0 ? .restart : .failed("The server returned an invalid byte range.")); return
            }
            total = range.total
            received = offset
        } else {
            offset = 0
            received = 0
            total = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        }

        if let total, !budget.fits(partial, bytes: total) {
            reject(.failed("Download exceeds the storage limit.")); return
        }

        do {
            if offset == 0 {
                try? FileManager.default.removeItem(at: partial)
                guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            if offset == 0 { budget.reconcile(partial) }
            file = try FileHandle(forWritingTo: partial)
            if offset > 0 { try file?.seek(toOffset: UInt64(offset)) }
            if let safeValidator = validator ?? (offset > 0 ? checkpoint?.validator : nil) {
                let saved = Checkpoint(resource: resource, validator: safeValidator, total: total)
                try JSONEncoder().encode(saved).write(to: checkpointURL, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: checkpointURL)
            }
            publishProgress()
            completionHandler(.allow)
        } catch {
            reject(.failed("Couldn’t save the download. Check available disk space."))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard result == nil, let file else { return }
        do {
            let next = received + Int64(data.count)
            guard total.map({ next <= $0 }) ?? true else {
                result = .failed("The server sent more data than expected.")
                dataTask.cancel()
                return
            }
            guard budget.fits(partial, bytes: next, reserve: true) else {
                result = .failed("Download reached the storage limit.")
                dataTask.cancel()
                return
            }
            try file.write(contentsOf: data)
            received = next
            if Date().timeIntervalSince(lastUpdate) >= 0.25 { publishProgress() }
        } catch {
            result = .failed("Couldn’t save the download. Check available disk space.")
            dataTask.cancel()
        }
    }

    private func publishProgress() {
        lastUpdate = Date()
        progress(total.map { min(1, Double(received) / Double($0)) })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let file {
            do {
                try file.synchronize()
                try file.close()
            } catch {
                result = .failed("Couldn’t save the download. Check available disk space.")
            }
        }
        file = nil
        budget.reconcile(partial)
        let outcome: Result
        if let result { outcome = result }
        else if (error as? URLError)?.code == .cancelled { outcome = .cancelled }
        else if error != nil { outcome = .failed("Download interrupted. Retry when the server is reachable.") }
        else if received > 0, total.map({ received == $0 }) ?? true { outcome = .complete(received) }
        else { outcome = .failed("The media response was incomplete.") }
        completion(outcome)
        session.finishTasksAndInvalidate()
    }
}
