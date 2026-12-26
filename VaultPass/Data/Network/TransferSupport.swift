import Foundation
import Synchronization
import os.log

// URLSession helpers for VaultPassAPIClientImpl transfers: multipart bodies, progress, redirect
// policy and size-bounded bodies. Moved out of VaultPassAPIClient.swift unchanged.

/// Assembles a single-part multipart/form-data body on disk, off the caller's actor.
nonisolated enum MultipartBodyWriter {
    @concurrent static func write(prefix: Data, fileURL: URL, suffix: Data, to destination: URL) async throws {
        try TransferScratch.createPrivateFile(at: destination)
        let output = try FileHandle(forWritingTo: destination)
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: fileURL) } catch {
            try output.close()
            throw error
        }
        do {
            try output.write(contentsOf: prefix)
            while let chunk = try input.read(upToCount: EncryptedFileStream.defaultChunkSize), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
            try output.write(contentsOf: suffix)
            try input.close()
            try output.close()
        } catch {
            try? input.close()    // The write error below is what matters.
            try? output.close()
            throw error
        }
    }
}

/// Forwards URLSession transfer progress for one task to a callback.
///
/// Uploads report through `didSendBodyData`. Downloads observe the task's `Progress`, which
/// URLSession hands over in `didCreateTask` for the async convenience APIs (macOS 13+). When
/// the server sends no Content-Length the fraction stays 0 and callers show an indeterminate bar.
/// Callbacks arrive on URLSession's delegate queue, never the main actor.
nonisolated final class TransferProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let handler: (@Sendable (Double) -> Void)?
    private let lock = NSLock()
    private var observation: NSKeyValueObservation?

    init(handler: (@Sendable (Double) -> Void)?) {
        self.handler = handler
    }

    deinit { observation?.invalidate() }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        guard let handler else { return }
        let observation = task.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
            handler(min(max(progress.fractionCompleted, 0), 1))
        }
        lock.lock()
        self.observation?.invalidate()
        self.observation = observation
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let handler, totalBytesExpectedToSend > 0 else { return }
        handler(min(Double(totalBytesSent) / Double(totalBytesExpectedToSend), 1))
    }

    /// - Security goal: a 307/308 must not carry the bearer token and the body to another host or
    ///   to plain HTTP. A refused redirect is not followed; the caller gets the 3xx as an error.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(SameHostRedirectGuard.allows(from: task.originalRequest?.url, to: request.url) ? request : nil)
    }
}

/// Allows redirects only to HTTPS on the original host and port (see `load`).
nonisolated final class SameHostRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    private let state = Mutex(false)
    var blocked: Bool { state.withLock { $0 } }

    static func allows(from original: URL?, to target: URL?) -> Bool {
        guard let original, let target, target.scheme?.lowercased() == "https",
              let host = target.host?.lowercased(), host == original.host?.lowercased(),
              (target.port ?? 443) == (original.port ?? 443), target.user == nil, target.password == nil else { return false }
        return true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // The async form of this method crashes the Swift 6.4 compiler.
        guard Self.allows(from: task.originalRequest?.url, to: request.url) else {
            state.withLock { $0 = true }
            task.cancel()
            return completionHandler(nil)
        }
        completionHandler(request)
    }
}

/// Receives a response body in the chunks URLSession delivers, enforcing a byte limit
/// and a redirect policy, into memory or straight into a file.
///
/// - Security goal: a hostile server (or download host) cannot exhaust memory or disk with
///   an endless body, and a redirect cannot carry a request to plain HTTP, or (for API
///   calls, which carry the bearer token) to another host.
/// - Intentionally NOT done: the body is not inspected; callers decode or decrypt it.
nonisolated final class BoundedTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Redirects { case sameHost, httpsOnly }

    private let limit: Int
    private let redirects: Redirects
    private let sink: FileHandle?
    private let progress: (@Sendable (Double) -> Void)?
    private let lock = NSLock()
    // Guarded by `lock`.
    private var body = Data()
    private var received = 0
    private var expected: Int64 = -1
    private var response: URLResponse?
    private var failure: (any Error)?
    private var continuation: CheckedContinuation<(Data, URLResponse), any Error>?

    init(limit: Int, redirects: Redirects, sink: FileHandle? = nil,
         progress: (@Sendable (Double) -> Void)? = nil) {
        self.limit = limit
        self.redirects = redirects
        self.sink = sink
        self.progress = progress
    }

    func run(_ request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        let task = session.dataTask(with: request)
        task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { self.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func fail(_ error: any Error, _ task: URLSessionTask) {
        lock.withLock { if failure == nil { failure = error } }
        task.cancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.withLock {
            self.response = response
            expected = response.expectedContentLength
        }
        if response.expectedContentLength > Int64(limit) {
            fail(APIError.responseTooLarge, dataTask)
            return completionHandler(.cancel)
        }
        // An error page must not end up in the blob file.
        if sink != nil, let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            fail(APIError.httpError(statusCode: http.statusCode, body: ""), dataTask)
            return completionHandler(.cancel)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (total, expected, over) = lock.withLock { () -> (Int, Int64, Bool) in
            received += data.count
            return (received, self.expected, received > limit)
        }
        if over {
            fail(APIError.responseTooLarge, dataTask)
            return
        }
        if let sink {
            do { try sink.write(contentsOf: data) }
            catch { fail(error, dataTask); return }
        } else {
            lock.withLock { body.append(data) }
        }
        if let progress, expected > 0 { progress(min(Double(total) / Double(expected), 1)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let allowed: Bool
        switch redirects {
        case .sameHost: allowed = SameHostRedirectGuard.allows(from: task.originalRequest?.url, to: request.url)
        case .httpsOnly: allowed = request.url?.scheme?.lowercased() == "https"
        }
        guard allowed else {
            fail(APIError.untrustedRedirect, task)
            return completionHandler(nil)
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, result) = lock.withLock { () -> (CheckedContinuation<(Data, URLResponse), any Error>?, Result<(Data, URLResponse), any Error>) in
            let waiting = self.continuation
            self.continuation = nil
            if let failure { return (waiting, .failure(failure)) }
            if let error { return (waiting, .failure(error)) }
            guard let response else { return (waiting, .failure(URLError(.badServerResponse))) }
            let data = body
            body = Data()
            return (waiting, .success((data, response)))
        }
        continuation?.resume(with: result)
    }
}
