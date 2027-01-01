import Foundation

struct Printing {
    var inspect: (QueueName) throws -> QueueInfo? = CUPS.inspect
    var available: (String) -> Bool = FileManager.default.isReadableFile
    /// An interrupt that the token records ends the command early.
    var execute: (SystemCommand, Cancellation?) throws -> Void = { try $0.run(cancel: $1) }
    /// The printer that this user's programs print to by default.
    var defaultPrinter: () throws -> DefaultPrinter = CUPS.defaultPrinter
    var report: (String) -> Void = { print($0) }
    /// The folder of the lock files, one for each queue name.
    var locks = FileManager.default.temporaryDirectory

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

    /// Setup and removal each inspect a queue and then change it. Another one
    /// in between, from this or another process of the user, would undo what
    /// the first has checked. A dry run only reads the queue.
    private func exclusive(_ queue: QueueName, unless dryRun: Bool, _ work: () throws -> Void) throws {
        if dryRun { return try work() }
        // CUPS compares queue names without regard to case.
        let lock = ProcessLock("queue-" + queue.description.lowercased(), in: locks)
        let busy = Problem("Another setup or removal of \(queue) is running. Try again when it is done.")
        try lock.withLock(else: busy, work)
    }

    /// An interrupt that `cancel` records ends the setup before its next
    /// step, and the tool of the step that is running. The lock is held
    /// until that tool has ended, so it changes nothing behind another setup.
    func install(
        _ printer: Printer, queue: QueueName, setDefault: Bool, test: Bool, dryRun: Bool,
        cancel: Cancellation = Cancellation()
    ) throws {
        try exclusive(queue, unless: dryRun) {
            try setUp(
                printer, queue: queue, setDefault: setDefault, test: test, dryRun: dryRun, cancel: cancel)
        }
    }

    private func setUp(
        _ printer: Printer, queue: QueueName, setDefault: Bool, test: Bool, dryRun: Bool, cancel: Cancellation
    ) throws {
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
        /// `state` is what the queue is like when the step has not begun.
        func step(_ command: SystemCommand, before state: String) throws {
            if cancel.cancelled { throw Problem("Interrupted. \(state)") }
            do { try execute(command, cancel) } catch {
                guard cancel.cancelled else { throw error }
                let tool = URL(fileURLWithPath: command.path).lastPathComponent
                throw Problem("Interrupted during \(tool). Inspect \(queue) before trying again.")
            }
        }
        try step(configure, before: "\(queue) was not changed.")
        // CUPS finds the printer by the UUID as the URI spells it.
        guard let actual = try inspect(queue), actual.managed, printer.resolves(actual.deviceURI),
            actual.shared == false
        else {
            throw Problem(
                "CUPS accepted the change but the queue or sharing setting could not be verified. Inspect \(name) in System Settings."
            )
        }
        report("Verified \(name) in CUPS.")
        // What keeps the queue from being the default that was asked for.
        var preferred: String?
        if setDefault {
            try step(admin(["-d", name]), before: "\(queue) is set up, but not as the default printer.")
            preferred = otherDefault(than: queue)
            if preferred == nil { report("\(name) is the default printer.") }
        }
        if test {
            // Where its arguments leave an option out, lp takes what the user
            // saved for the queue with lpoptions, and then what the queue has
            // for it. That can be several copies, and a banner sheet before
            // and after the job.
            let once = ["-n", "1", "-o", "job-sheets=none,none"]
            let page = Self.local + ["-d", name] + once + options + [CUPS.testPage]
            try step(SystemCommand("/usr/bin/lp", page), before: "\(queue) is set up. No test page was sent.")
        }
        // The test page names its queue, so it did not wait for the default.
        if let preferred {
            throw Problem("\(queue) is set up\(test ? " and its test page was sent" : ""), but \(preferred)")
        }
    }

    /// `lpadmin -d` sets the default of the scheduler. A variable, the
    /// printer last used or an lpoptions file can name another printer to
    /// the user's programs ahead of it. The result says which one stays
    /// their default and why, and is nil where the queue is. A preference
    /// can also name a printer that CUPS does not have. The library then
    /// ends up with no printer, and no other one stays the default. The
    /// result says so, and names the preference all the same. A default that
    /// cannot be read is not one that was set either.
    private func otherDefault(than queue: QueueName) -> String? {
        let chosen: DefaultPrinter
        do { chosen = try defaultPrinter() } catch {
            return "the default printer could not be verified (\(error))."
        }
        // CUPS compares queue names without regard to case.
        if chosen.name?.lowercased() == queue.description.lowercased() { return nil }
        let other = chosen.name.flatMap { $0.isEmpty ? nil : $0 }
        let outcome =
            other.map { "\($0) stays the default printer of this account." }
            ?? "this account has no default printer."
        let names = other == nil ? "names a printer that CUPS does not have," : "names it"
        switch chosen.source {
        case .scheduler:
            return "CUPS does not report it as the default printer that it accepted. "
                + "Inspect the default in System Settings > Printers & Scanners."
        case .environment(let variable):
            return "\(outcome) The \(variable) environment variable \(names) ahead of the default of CUPS."
        case .lastUsed:
            let missing = other == nil ? ", which CUPS does not have" : ""
            return "\(outcome) macOS prefers the printer last used on this network\(missing). "
                + "Choose \(queue) as the default printer in System Settings > Printers & Scanners."
        case .options(let file):
            return "\(outcome) The Default line in \(file) \(names) ahead of the default of CUPS. "
                + "Run lpoptions -d \(queue) to change it."
        }
    }

    /// An interrupt that `cancel` records stops the removal between its
    /// steps, or ends the step that is running.
    func uninstall(
        queue: QueueName, confirmed: Bool, dryRun: Bool, cancel: Cancellation = Cancellation()
    ) throws {
        try exclusive(queue, unless: dryRun) {
            try remove(queue, confirmed: confirmed, dryRun: dryRun, cancel: cancel)
        }
    }

    private func remove(_ queue: QueueName, confirmed: Bool, dryRun: Bool, cancel: Cancellation) throws {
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
        func proceed() throws {
            if cancel.cancelled { throw Problem("Interrupted. \(queue) was not removed.") }
        }
        do {
            try proceed()
            // Removal also deletes the queue's jobs. Close the queue first, so a
            // job sent after the check above is refused or counted below.
            if accepting { try execute(gate(queue, open: false), cancel) }
            try proceed()
            guard let closed = try check(queue) else {
                report("\(queue) is already absent.")
                return
            }
            // Another setup can put its own queue under this name meanwhile.
            guard closed.deviceURI == current.deviceURI else {
                throw Problem("\(queue) changed during removal. Nothing was removed.")
            }
            guard closed.accepting == false else {
                throw Problem("Cannot stop new jobs for \(queue). Nothing was removed.")
            }
            try proceed()
            try execute(admin(["-x", queue.description]), cancel)
            guard try inspect(queue) == nil else { throw Problem("CUPS still reports \(queue).") }
        } catch let failure {
            // Only reopen a queue that this removal closed.
            guard accepting else { throw failure }
            try reopen(queue, closed: current, after: failure)
            throw failure
        }
        report("Removed \(queue).")
    }

    /// Reopen the queue that a failed removal closed. A queue that took its
    /// name meanwhile is not this one's to change, whoever closed it.
    private func reopen(_ queue: QueueName, closed original: QueueInfo, after failure: Error) throws {
        let manual = Problem(
            "\(failure) If \(queue) remains, it rejects new jobs until you run cupsaccept \(queue).")
        let present: QueueInfo?
        do { present = try inspect(queue) } catch { throw manual }
        guard let present, present.accepting != true else { return }
        guard present.managed, present.deviceURI == original.deviceURI else {
            throw Problem(
                "\(failure) Another queue now has this name and was left as it is. "
                    + "If it should accept jobs, run cupsaccept \(queue).")
        }
        // The interrupt that stopped the removal does not stop its repair.
        do { try execute(gate(queue, open: true), nil) } catch { throw manual }
    }
}
