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

    private func gate(_ queue: QueueName, open: Bool) -> SystemCommand {
        let tool = open ? "/usr/sbin/cupsaccept" : "/usr/sbin/cupsreject"
        return SystemCommand(tool, Self.local + [queue.description])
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
        if let previous = try check(queue), !printer.matches(previous.deviceURI) {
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
        guard let actual = try inspect(queue), actual.managed, printer.matches(actual.deviceURI),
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
        guard let current = try check(queue) else {
            report("\(queue) is already absent.")
            return
        }
        guard !dryRun else {
            report("Would remove the empty \(queue) queue only.")
            return
        }
        guard confirmed else { throw Problem("Pass --yes to remove \(queue).") }
        guard let accepting = current.accepting else {
            throw Problem("Cannot read whether \(queue) accepts jobs. Try again.")
        }
        // Removal also deletes the queue's jobs. Close the queue first, so a
        // job sent after the check above is refused or counted below.
        if accepting { try execute(gate(queue, open: false)) }
        do {
            guard let closed = try check(queue) else {
                report("\(queue) is already absent.")
                return
            }
            guard closed.accepting == false else {
                throw Problem("Cannot stop new jobs for \(queue). Nothing was removed.")
            }
            try execute(admin(["-x", queue.description]))
            guard try inspect(queue) == nil else { throw Problem("CUPS still reports \(queue).") }
        } catch let original {
            // Only reopen a queue that this removal closed.
            guard accepting else { throw original }
            do { try execute(gate(queue, open: true)) } catch {
                throw Problem(
                    "\(original) If \(queue) remains, it rejects new jobs until you run cupsaccept \(queue).")
            }
            throw original
        }
        report("Removed \(queue).")
    }
}
