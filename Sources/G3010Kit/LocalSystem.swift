import CUPS
import Foundation

struct QueueInfo: Equatable {
    let deviceURI: String
    let location: String
    let shared: Bool?
    let pendingJobs: Int?
    var accepting: Bool? = nil

    static let marker = "G3010 for Mac (managed by g3010)"
    var managed: Bool {
        location == Self.marker
            && (Printer.lpdHost(in: deviceURI) != nil || Printer.serviceID(in: deviceURI) != nil)
    }
}

enum CUPS {
    static let socket = "/private/var/run/cupsd"
    static let ppd = "/Library/Printers/PPDs/Contents/Resources/CanonIJG3000series.ppd.gz"
    static let testPage = "/usr/share/cups/data/testprint"
    static let driverURL = "https://asia.canon/en/support/0101155813"

    /// Query only the local scheduler. Avoid parsing localized lpstat output,
    /// user lpoptions files, and the CUPS_SERVER environment variable.
    static func inspect(_ queue: QueueName) throws -> QueueInfo? {
        guard let http = httpConnect2(socket, 631, nil, AF_UNSPEC, HTTP_ENCRYPTION_IF_REQUESTED, 1, 3000, nil)
        else { throw Problem("Cannot reach the local CUPS scheduler.") }
        defer { httpClose(http) }
        httpSetTimeout(http, 5, nil, nil)
        guard let request = ippNewRequest(IPP_OP_GET_PRINTER_ATTRIBUTES) else {
            throw Problem("Cannot create a CUPS request.")
        }
        ippAddString(
            request, IPP_TAG_OPERATION, IPP_TAG_URI, "printer-uri", nil, "ipp://localhost/printers/\(queue)")
        guard let response = cupsDoRequest(http, request, "/") else { throw Problem("CUPS query failed.") }
        defer { ippDelete(response) }
        return try decode(response)
    }

    static func decode(_ response: OpaquePointer) throws -> QueueInfo? {
        let status = ippGetStatusCode(response)
        if status == IPP_STATUS_ERROR_NOT_FOUND { return nil }
        guard status.rawValue < 0x0100 else { throw Problem("CUPS query failed (\(status.rawValue)).") }
        func string(_ name: String) -> String {
            guard let item = ippFindAttribute(response, name, IPP_TAG_ZERO),
                let value = ippGetString(item, 0, nil)
            else { return "" }
            return String(cString: value)
        }
        let sharing = ippFindAttribute(response, "printer-is-shared", IPP_TAG_BOOLEAN)
        let jobs = ippFindAttribute(response, "queued-job-count", IPP_TAG_INTEGER)
        let accepting = ippFindAttribute(response, "printer-is-accepting-jobs", IPP_TAG_BOOLEAN)
        return QueueInfo(
            deviceURI: string("device-uri"), location: string("printer-location"),
            shared: sharing.map { ippGetBoolean($0, 0) != 0 },
            pendingJobs: jobs.map { Int(ippGetInteger($0, 0)) },
            accepting: accepting.map { ippGetBoolean($0, 0) != 0 })
    }
}

/// Commands get an argument vector directly. No shell or PATH lookup.
struct SystemCommand: Equatable {
    let path: String
    let arguments: [String]

    init(_ path: String, _ arguments: [String]) {
        self.path = path
        self.arguments = arguments
    }

    /// The tool runs in its own process group, out of reach of an interrupt
    /// from the terminal. Pass on the one that `cancel` has recorded.
    @discardableResult
    func invoke(quiet: Bool = false, cancel: Cancellation? = nil) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if quiet {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        try process.run()
        while let cancel, process.isRunning {
            if cancel.cancelled { process.terminate() }
            Thread.sleep(forTimeInterval: 0.05)
        }
        process.waitUntilExit()
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    func run(cancel: Cancellation? = nil) throws {
        guard try invoke(cancel: cancel) else {
            throw Problem("\(URL(fileURLWithPath: path).lastPathComponent) failed. Review the message above.")
        }
    }
}
