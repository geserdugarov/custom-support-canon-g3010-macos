import Foundation

struct Printing {
    var inspect: (QueueName) throws -> QueueInfo? = CUPS.inspect
    var available: (String) -> Bool = FileManager.default.isReadableFile
    var execute: (SystemCommand) throws -> Void = { try $0.run() }
    var report: (String) -> Void = { print($0) }

    private static let defaults = [
        "PageSize=A4", "CNIJMediaType=0", "CNIJPrintQuality=10", "CNIJGrayScale=0",
    ]
    private static let local = ["-h", CUPS.socket]

    private func admin(_ args: [String]) -> SystemCommand {
        SystemCommand("/usr/sbin/lpadmin", Self.local + args)
    }

    private func check(_ queue: QueueName) throws -> QueueInfo? {
        guard let current = try inspect(queue) else { return nil }
        guard current.managed else {
            throw Problem("The queue \(queue) belongs to another setup. Choose a different --queue NAME.")
        }
        guard current.pendingJobs == 0 else {
            throw Problem("Cannot verify that \(queue) is empty. Finish pending jobs and try again.")
        }
        return current
    }

    func install(_ printer: Printer, queue: QueueName, setDefault: Bool, test: Bool, dryRun: Bool) throws {
        let name = queue.description
        let options = Self.defaults.flatMap { ["-o", $0] }
        let configure = admin(
            [
                "-p", name, "-E", "-v", printer.printURI, "-m", String(CUPS.ppd.dropFirst()),
                "-D", Printer.model, "-L", QueueInfo.marker,
                "-o", "printer-is-shared=false", "-o", "sides-default=one-sided",
            ] + options)
        let driver = available(CUPS.ppd)
        let testReady = !test || available(CUPS.testPage)

        report("\(name) → \(printer.printURI)")
        report("A4, plain paper, normal quality, color, one-sided, sharing off")
        report("Set default: \(setDefault ? "yes" : "no"). Print a test page: \(test ? "yes" : "no").")
        let dependency = "Install Canon's G3000 driver from \(CUPS.driverURL)\nMissing \(CUPS.ppd)"
        if let previous = try check(queue), previous.deviceURI != printer.printURI {
            throw Problem(
                "\(queue) points to a different printer. Uninstall it first or use another --queue.")
        }
        if dryRun {
            if !driver { report(dependency) }
            if !testReady { report("Missing test page at \(CUPS.testPage)") }
            report("Dry run complete. CUPS is unchanged.")
            return
        }
        guard driver else { throw Problem(dependency) }
        guard testReady else { throw Problem("Missing test page at \(CUPS.testPage).") }
        try execute(configure)
        guard let actual = try inspect(queue), actual.managed, actual.deviceURI == printer.printURI,
            actual.shared == false
        else {
            throw Problem(
                "CUPS accepted the change but the queue or sharing setting could not be verified. Inspect \(name) in System Settings."
            )
        }
        report("Verified \(name) in CUPS.")
        if setDefault { try execute(admin(["-d", name])) }
        if test {
            try execute(SystemCommand("/usr/bin/lp", Self.local + ["-d", name] + options + [CUPS.testPage]))
        }
    }

    func uninstall(queue: QueueName, confirmed: Bool, dryRun: Bool) throws {
        guard try check(queue) != nil else {
            report("\(queue) is already absent.")
            return
        }
        guard !dryRun else {
            report("Would remove the empty \(queue) queue only.")
            return
        }
        guard confirmed else { throw Problem("Pass --yes to remove \(queue).") }
        try execute(admin(["-x", queue.description]))
        guard try inspect(queue) == nil else { throw Problem("CUPS still reports \(queue).") }
        report("Removed \(queue).")
    }
}
