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

/// The printer that a program of this user prints to when it names none.
struct DefaultPrinter: Equatable {
    /// What names that printer, in the order in which the CUPS library asks.
    enum Source: Equatable {
        /// The LPDEST variable, or PRINTER.
        case environment(String)
        /// The printer last used on this network, which macOS prefers until
        /// a default printer is chosen in System Settings.
        case lastUsed
        /// The Default line of the user's lpoptions file, or of the system's.
        case options(String)
        /// The scheduler's own default, which `lpadmin -d` sets.
        case scheduler
    }

    /// The printer that the CUPS library ends up with, without an instance.
    /// None where it finds no such printer.
    let name: String?
    /// The preference that names it ahead of any other.
    let source: Source

    /// `resolved` is the destination that the library ends up with for a
    /// program that names none, and nil where it finds no such printer. It
    /// is the default, whatever else is read here. The rest only tells which
    /// preference the library took it from. `library` is the default that it
    /// gives before it reads the lpoptions files. That is the scheduler's,
    /// unless a variable or the printer last used names another. `options`
    /// are those files in the order in which they are read, each with its
    /// text where it exists.
    static func effective(
        environment: [String: String], library: String?, scheduler: String?, resolved: String?,
        options: [(file: String, text: String?)]
    ) -> DefaultPrinter {
        func destination(_ text: String) -> String { String(text.prefix { $0 != "/" }) }
        // CUPS compares queue names without regard to case.
        func same(_ one: String?, _ other: String?) -> Bool { one?.lowercased() == other?.lowercased() }
        func named(by source: Source) -> DefaultPrinter { DefaultPrinter(name: resolved, source: source) }
        // Some systems set PRINTER to lp where no printer is meant.
        for variable in ["LPDEST", "PRINTER"] {
            if let value = environment[variable], variable == "LPDEST" || value != "lp" {
                return named(by: .environment(variable))
            }
        }
        if let library, !same(destination(library), scheduler) { return named(by: .lastUsed) }
        let line = options.lazy.compactMap { file, text in
            text.flatMap(Self.named).map { (file: file, name: $0) }
        }.first
        let unchanged = resolved != nil && same(resolved, scheduler)
        if let line {
            // The printer last used can be the scheduler's default as well.
            // The library gives one name for both, and reads a Default line
            // only where no printer was last used. Where it ends up with the
            // scheduler's default although the line names another printer,
            // it has not read the line.
            return named(by: unchanged && !same(resolved, line.name) ? .lastUsed : .options(line.file))
        }
        // Nothing but a Default line names another printer than the
        // scheduler's from here on. The library has read one that is not
        // read as such here, in one of the files that exist.
        let files = options.filter { $0.text != nil }.map(\.file)
        if resolved != nil, !unchanged, !files.isEmpty {
            return named(by: .options(files.joined(separator: " or ")))
        }
        return named(by: .scheduler)
    }

    /// The destination of the first Default line of an lpoptions file that
    /// has a value, as the CUPS library reads such a file. A line ends at a
    /// # that no backslash precedes. Its first word is compared without
    /// regard to case, and a line without a second one is passed over. The
    /// destination ends at a space or a tab, where options can follow, and
    /// at the slash before an instance. A line that names an instance alone
    /// is still the one that counts, and names no printer.
    static func named(in options: String) -> String? {
        let ends: [Character] = ["\n", "\r", "\r\n"]
        let blanks: [Character] = [" ", "\t", "\u{0B}", "\u{0C}"]
        for var line in options.split(whereSeparator: ends.contains) {
            if let mark = line.firstIndex(of: "#") {
                let before = mark > line.startIndex ? line.index(before: mark) : nil
                if let before, line[before] == "\\" { line.remove(at: before) } else { line = line[..<mark] }
            }
            let words = line.split(maxSplits: 1, whereSeparator: blanks.contains)
            guard words.count == 2, words[0].lowercased() == "default" else { continue }
            let value = words[1].drop(while: blanks.contains)
            guard !value.isEmpty else { continue }
            let name = value.prefix { !" \t/".contains($0) }
            return name.isEmpty ? nil : String(name)
        }
        return nil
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
        try ask(IPP_OP_GET_PRINTER_ATTRIBUTES, about: queue) { _, response in try decode(response) }
    }

    /// Send one request to the local scheduler, about a queue or about the
    /// scheduler itself. `read` gets the connection and the response.
    private static func ask<T>(
        _ operation: ipp_op_t, about queue: QueueName? = nil,
        _ read: (OpaquePointer, OpaquePointer) throws -> T
    ) throws -> T {
        guard let http = httpConnect2(socket, 631, nil, AF_UNSPEC, HTTP_ENCRYPTION_IF_REQUESTED, 1, 3000, nil)
        else { throw Problem("Cannot reach the local CUPS scheduler.") }
        defer { httpClose(http) }
        httpSetTimeout(http, 5, nil, nil)
        guard let request = ippNewRequest(operation) else { throw Problem("Cannot create a CUPS request.") }
        if let queue {
            ippAddString(
                request, IPP_TAG_OPERATION, IPP_TAG_URI, "printer-uri", nil,
                "ipp://localhost/printers/\(queue)")
        }
        guard let response = cupsDoRequest(http, request, "/") else { throw Problem("CUPS query failed.") }
        defer { ippDelete(response) }
        return try read(http, response)
    }

    /// The default printer of this user's programs. `lpadmin -d` sets the
    /// scheduler's default, and the CUPS library asks for that one last. The
    /// library itself tells what the variables and the printer last used
    /// name, and which destination it ends up with, over the same connection
    /// to the local scheduler. The user's lpoptions files are read here for
    /// their Default line alone, which tells why it is that destination.
    static func defaultPrinter() throws -> DefaultPrinter {
        try ask(IPP_OP_CUPS_GET_DEFAULT) { http, response in
            let status = ippGetStatusCode(response)
            // A scheduler without a default answers that it found none.
            guard status == IPP_STATUS_ERROR_NOT_FOUND || status.rawValue < 0x0100 else {
                throw Problem("CUPS query failed (\(status.rawValue)).")
            }
            let scheduler = ippFindAttribute(response, "printer-name", IPP_TAG_NAME)
                .flatMap { ippGetString($0, 0, nil) }.map { String(cString: $0) }
            let library = cupsGetDefault2(http).map { String(cString: $0) }
            // A default that names no printer of the scheduler resolves to none.
            let found = cupsGetNamedDest(http, nil, nil)
            defer { cupsFreeDests(1, found) }
            let resolved = found.flatMap { $0.pointee.name }.map { String(cString: $0) }
            // The library finds the two files by these variables as well.
            let environment = ProcessInfo.processInfo.environment
            let home = environment["HOME"] ?? NSHomeDirectory()
            let root = environment["CUPS_SERVERROOT"] ?? "/private/etc/cups"
            let files = [
                ("~/.cups/lpoptions", "\(home)/.cups/lpoptions"),
                ("/etc/cups/lpoptions", "\(root)/lpoptions"),
            ]
            let options = files.map { name, path in
                let bytes = FileManager.default.contents(atPath: path)
                return (file: name, text: bytes.map { String(decoding: $0, as: UTF8.self) })
            }
            return .effective(
                environment: environment, library: library, scheduler: scheduler, resolved: resolved,
                options: options)
        }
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
    /// from the terminal. Pass on the one that `cancel` has recorded. The
    /// result is the tool's exit status, and nil when a signal ended it.
    func status(quiet: Bool = false, cancel: Cancellation? = nil) throws -> Int32? {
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
        return process.terminationReason == .exit ? process.terminationStatus : nil
    }

    @discardableResult
    func invoke(quiet: Bool = false, cancel: Cancellation? = nil) throws -> Bool {
        try status(quiet: quiet, cancel: cancel) == 0
    }

    func run(cancel: Cancellation? = nil) throws {
        guard try invoke(cancel: cancel) else {
            throw Problem("\(URL(fileURLWithPath: path).lastPathComponent) failed. Review the message above.")
        }
    }
}

/// Let one process of the current user at a time work on a shared resource.
/// Leave the empty lock file in place so all processes lock the same inode.
struct ProcessLock {
    let file: URL

    init(file: URL) { self.file = file }

    init(_ name: String, in folder: URL = FileManager.default.temporaryDirectory) {
        file = folder.appendingPathComponent("g3010-\(name).lock")
    }

    /// The lock is never awaited. A holder can be waiting for the user.
    func withLock<T>(else busy: @autoclosure () -> Error, _ work: () throws -> T) throws -> T {
        let fd = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Problem("Cannot open the lock file \(file.path).") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw busy() }
        return try work()
    }
}
