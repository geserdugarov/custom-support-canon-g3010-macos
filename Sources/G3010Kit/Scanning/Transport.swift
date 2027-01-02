import Foundation

/// Shared between the command or eSCL job and its blocking network worker.
final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var cancelled: Bool { lock.withLock { value } }
    func cancel() { lock.withLock { value = true } }
    func check() throws {
        if cancelled { throw Problem("Scan cancelled.") }
    }
}

protocol ScanTransport {
    func post(_ data: Data, to url: URL, byteLimit: Int, timeout: TimeInterval, cancel: Cancellation) throws
        -> HTTPReply
}

struct LocalHTTP: ScanTransport {
    func post(_ data: Data, to url: URL, byteLimit: Int, timeout: TimeInterval, cancel: Cancellation) throws
        -> HTTPReply
    {
        try cancel.check()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/soap+xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.httpBody = data
        return try HTTPReceiver(limit: byteLimit).load(request, timeout: timeout, cancel: cancel)
    }
}

/// URLSession serializes delegate calls. The worker only reads the reply
/// after didCompleteWithError signals the semaphore.
final class HTTPReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private let limit: Int
    private var data = Data()
    private var failure: Error?
    private var reply: HTTPReply?

    init(limit: Int) { self.limit = limit }

    func load(_ request: URLRequest, timeout: TimeInterval, cancel: Cancellation) throws -> HTTPReply {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.connectionProxyDictionary = [
            "HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false,
            "ProxyAutoConfigEnable": false, "ProxyAutoDiscoveryEnable": false,
        ]
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        task.resume()
        let deadline = DispatchTime.now() + timeout
        while done.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            try cancel.check()
            if DispatchTime.now() >= deadline { throw Problem("The scanner request timed out.") }
        }
        if let failure { throw failure }
        guard let reply else { throw Problem("Expected an HTTP reply from the scanner.") }
        return reply
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if response.expectedContentLength > limit {
            failure = Problem("Scanner response exceeds the size limit.")
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard failure == nil, chunk.count <= limit - data.count else {
            failure = Problem("Scanner response exceeds the size limit.")
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { done.signal() }
        if let error {
            failure = failure ?? Problem("Scanner connection failed. \(error.localizedDescription)")
        } else if let response = task.response as? HTTPURLResponse {
            reply = HTTPReply(
                status: response.statusCode,
                contentType: response.value(forHTTPHeaderField: "Content-Type") ?? "", data: data,
                location: response.value(forHTTPHeaderField: "Location"),
                loginService: response.value(forHTTPHeaderField: BridgeReply.loginServiceField))
        }
    }
}
