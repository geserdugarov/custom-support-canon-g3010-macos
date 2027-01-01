import Foundation

struct WSScanner {
    let endpoint: URL
    var transport: any ScanTransport = LocalHTTP()
    var retryDelay: TimeInterval = 1

    init(host: PrinterHost) throws {
        let address = try Bonjour.address(of: host)
        guard let url = URL(string: "http://\(address):80/wsd/scanservice.cgi") else {
            throw Problem("Cannot build the WS-Scan URL.")
        }
        endpoint = url
    }

    init(endpoint: URL, transport: any ScanTransport, retryDelay: TimeInterval = 0) {
        self.endpoint = endpoint
        self.transport = transport
        self.retryDelay = retryDelay
    }

    private func send(_ operation: WSOperation, _ payload: String, cancel: Cancellation) throws -> (
        Element, MTOM?
    ) {
        let image = operation == .retrieve
        let timeout: TimeInterval = image ? 300 : (operation == .cancel ? 4 : 12)
        let limit = image ? 128 * 1024 * 1024 : 1_048_576
        let request = operation.envelope(to: endpoint, body: payload)
        let reply = try transport.post(
            request, to: endpoint, byteLimit: limit, timeout: timeout, cancel: cancel)
        return try operation.response(reply)
    }

    func probe(cancel: Cancellation = Cancellation()) throws -> ScannerProfile {
        let (response, _) = try send(.query, ScannerProfile.query, cancel: cancel)
        return try ScannerProfile(response)
    }

    func read(_ settings: ScanSettings, cancel: Cancellation) throws -> ScanImage {
        let (ticket, creation) = try begin(settings, cancel: cancel)
        // The scanner stays occupied once it has allocated a job number, so
        // anything else that is wrong with the reply is cancelled below.
        let id = try WSJob.id(in: creation)
        do {
            let job = try WSJob(creation)
            try cancel.check()
            let reported = try ticket.validateFinalParameters(in: creation)
            let (response, multipart) = try send(.retrieve, job.retrieval, cancel: cancel)
            guard let multipart else { throw Problem("Missing WS-Scan image attachment.") }
            try cancel.check()
            let bytes = try multipart.resolve(response)
            return ScanImage(
                bytes: bytes, settings: settings, regionInMils: ticket.regionInMils,
                bedInMils: ticket.bed, reported: reported)
        } catch {
            // A separate, short request can still reach the scanner when
            // the user has already interrupted the retrieval connection.
            _ = try? send(.cancel, WSJob.cancellation(id), cancel: Cancellation())
            if error is ScannerBusy { throw Problem("Scanner became busy while returning the image.") }
            throw error
        }
    }

    private func begin(_ settings: ScanSettings, cancel: Cancellation) throws -> (WSTicket, Element) {
        for attempt in 1...3 {
            do {
                try cancel.check()
                let ticket = try probe(cancel: cancel).ticket(for: settings)
                try cancel.check()
                // Finish this bounded exchange even after an interrupt, so a
                // newly allocated job number is available for CancelJob.
                let (response, _) = try send(.create, ticket.xml, cancel: Cancellation())
                return (ticket, response)
            } catch is ScannerBusy where attempt < 3 {
                let until = DispatchTime.now() + retryDelay * Double(attempt)
                while DispatchTime.now() < until {
                    try cancel.check()
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
        }
        throw ScannerBusy()
    }
}

/// Coordinate the CLI and the per-user Image Capture service. Leave the empty
/// lock file in place so all processes lock the same inode.
struct ScannerLock {
    var file = FileManager.default.temporaryDirectory.appendingPathComponent("g3010-flatbed.lock")

    func withLock<T>(_ work: () throws -> T) throws -> T {
        let fd = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Problem("Cannot open the scanner lock.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ScannerBusy() }
        return try work()
    }
}
