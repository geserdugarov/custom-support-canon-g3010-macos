import Foundation

struct BridgeRequest: Sendable {
    let method: String
    let path: String
    var body = Data()
}

struct BridgeReply: Error {
    let status: Int
    var contentType: String?
    var data: Data
    var location: String?
    /// The user whose login service sends the reply, where it is one.
    var loginService: uid_t?

    init(_ status: Int, type: String? = nil, data: Data = Data(), location: String? = nil) {
        self.status = status
        self.contentType = type
        self.data = data
        self.location = location
    }

    static func xml(_ string: String) -> Self {
        Self(200, type: "text/xml; charset=utf-8", data: Data(string.utf8))
    }
}

private struct Job {
    enum State: String {
        case pending = "Pending"
        case active = "Processing"
        case complete = "Completed"
        case aborted = "Aborted"
        case cancelled = "Canceled"
        var reason: String {
            switch self {
            case .pending: "JobQueued"
            case .active: "JobScanning"
            case .complete: "JobCompletedSuccessfully"
            case .aborted: "ErrorsDetected"
            case .cancelled: "JobCanceledByUser"
            }
        }
    }

    let id = UUID().uuidString.lowercased()
    let cancel = Cancellation()
    let settings: ScanSettings
    let created: TimeInterval
    /// The last request for the page or change of state.
    var used: TimeInterval
    var state = State.pending
    var path: String { "/eSCL/ScanJobs/" + id }

    func xml(now: TimeInterval) -> String {
        """
        <scan:JobInfo>
          <pwg:JobUri>\(path)</pwg:JobUri><pwg:JobUuid>\(id)</pwg:JobUuid>
          <pwg:Age>\(Int(now - created))</pwg:Age><pwg:JobState>\(state.rawValue)</pwg:JobState>
          <pwg:ImagesCompleted>\(state == .complete ? 1 : 0)</pwg:ImagesCompleted>
          <pwg:JobStateReasons><pwg:JobStateReason>\(state.reason)</pwg:JobStateReason></pwg:JobStateReasons>
        </scan:JobInfo>
        """
    }
}

/// The lock protects only job metadata. A blocking WS-Scan operation never
/// holds it, so another connection can poll status or cancel the active job.
final class ScanService: @unchecked Sendable {
    typealias Scan = @Sendable (ScanSettings, Cancellation) throws -> Data
    private let lock = NSLock()
    private let scan: Scan
    private let now: @Sendable () -> TimeInterval
    private let capabilities: BridgeReply
    private var jobs: [String: Job] = [:]
    private var active: String?
    private var stopping = false

    /// `loginService` is the user whose login service this is, and nil for
    /// a bridge that something else has started. The reply that a command
    /// asks for to see whether the agent is ready names that user.
    init(
        uuid: UUID, loginService: uid_t? = nil,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        scan: @escaping Scan
    ) {
        var capabilities = BridgeReply.xml(ESCL.capabilities(uuid: uuid))
        capabilities.loginService = loginService
        self.capabilities = capabilities
        self.now = now
        self.scan = scan
    }

    func stop() {
        lock.withLock {
            stopping = true
            for job in jobs.values { job.cancel.cancel() }
        }
    }

    func handle(_ request: BridgeRequest) -> BridgeReply {
        do {
            switch (request.method, request.path) {
            case ("GET", "/eSCL/ScannerCapabilities"): return capabilities
            case ("GET", "/eSCL/ScannerStatus"): return status()
            case ("POST", "/eSCL/ScanJobs"):
                return try enqueue(ESCL.settings(request.body))
            case ("GET", "/"), ("GET", "/eSCL"), ("GET", "/eSCL/"):
                return BridgeReply(200, type: "text/plain", data: Data("G3010 AirScan\n".utf8))
            default: break
            }
            let path = request.path.components(separatedBy: "/")
            guard path.count >= 4, path.prefix(3) == ["", "eSCL", "ScanJobs"] else { return BridgeReply(404) }
            let id = path[3].lowercased()
            if request.method == "GET", path.count == 5, path[4] == "NextDocument" {
                return try next(id)
            }
            if request.method == "DELETE", path.count == 4 { return remove(id) }
            return BridgeReply(404)
        } catch let reply as BridgeReply {
            return reply
        } catch {
            return BridgeReply(400)
        }
    }

    private func prune() {
        let cutoff = now() - 300
        jobs = jobs.filter { $0.key == active || $0.value.used > cutoff }
    }

    private func status() -> BridgeReply {
        let (state, snapshot) = lock.withLock {
            prune()
            return (active == nil ? "Idle" : "Processing", Array(jobs.values))
        }
        let time = now()
        let items = snapshot.sorted { $0.created > $1.created }.map { $0.xml(now: time) }.joined()
        return .xml(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <scan:ScannerStatus \(ESCL.namespaces)>
              <pwg:Version>2.0</pwg:Version><pwg:State>\(state)</pwg:State>
              <scan:Jobs>\(items)</scan:Jobs>
            </scan:ScannerStatus>
            """)
    }

    private func enqueue(_ settings: ScanSettings) throws -> BridgeReply {
        try lock.withLock {
            prune()
            if jobs.count >= 16,
                let oldest = jobs.values.filter({ $0.state != .pending && $0.id != active })
                    .min(by: { $0.created < $1.created })
            {
                jobs.removeValue(forKey: oldest.id)
            }
            guard !stopping, jobs.count < 16 else { throw BridgeReply(503) }
            let time = now()
            let job = Job(settings: settings, created: time, used: time)
            jobs[job.id] = job
            return BridgeReply(201, location: job.path)
        }
    }

    private func remove(_ id: String) -> BridgeReply {
        lock.withLock {
            guard let job = jobs.removeValue(forKey: id) else { return BridgeReply(404) }
            job.cancel.cancel()
            return BridgeReply(200)
        }
    }

    private func next(_ id: String) throws -> BridgeReply {
        let job = try lock.withLock {
            prune()
            guard !stopping, let job = jobs[id] else { throw BridgeReply(404) }
            // A client that is told to retry has to find the job again.
            jobs[id]?.used = now()
            switch job.state {
            case .complete, .cancelled: throw BridgeReply(404)
            case .aborted: throw BridgeReply(409)
            case .active: throw BridgeReply(503)
            case .pending:
                guard active == nil else { throw BridgeReply(503) }
            }
            active = id
            jobs[id]?.state = .active
            return job
        }
        let result = Result { try scan(job.settings, job.cancel) }
        return lock.withLock {
            active = nil
            jobs[id]?.used = now()
            guard !job.cancel.cancelled else {
                jobs[id]?.state = .cancelled
                return BridgeReply(404)
            }
            switch result {
            case .success(let bytes):
                jobs[id]?.state = .complete
                return BridgeReply(200, type: job.settings.format.mime, data: bytes)
            case .failure(is ScannerBusy):
                jobs[id]?.state = .pending
                return BridgeReply(503)
            case .failure:
                jobs[id]?.state = .aborted
                return BridgeReply(409)
            }
        }
    }
}
