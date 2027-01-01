import XCTest

@testable import G3010Kit

final class PrintingTests: XCTestCase {
    private struct Scheduler {
        var installed: QueueInfo?
        var calls: [SystemCommand] = []
        /// Jobs submitted after the first check and before the queue closes.
        var lateJobs = 0
        var failing: Set<String> = []
        /// A queue that another setup puts under the same name once it is closed.
        var replacement: QueueInfo?
        /// The step that the user interrupts, before or after it takes effect.
        var interrupt: (step: String, done: Bool)?

        mutating func update(jobs: Int? = nil, accepting: Bool) {
            guard let queue = installed else { return }
            installed = QueueInfo(
                deviceURI: queue.deviceURI, location: queue.location, shared: queue.shared,
                pendingJobs: jobs ?? queue.pendingJobs, accepting: accepting)
        }
    }
    private let queue = try! QueueName("Lab_A")
    private let printer = Printer(host: try! PrinterHost("printer.local"))
    private var scheduler = Scheduler()
    private var stop = Cancellation()
    private let locks = FileManager.default.temporaryDirectory.appendingPathComponent("Locks \(UUID())")

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: locks)
    }

    private func mock() -> Printing {
        Printing(
            inspect: { _ in self.scheduler.installed }, available: { _ in true },
            execute: { command, cancel in
                self.scheduler.calls.append(command)
                let tool = URL(fileURLWithPath: command.path).lastPathComponent
                let step = command.arguments.contains("-x") ? "remove" : tool
                let interrupt = self.scheduler.interrupt.flatMap { $0.step == step ? $0 : nil }
                if interrupt?.done == false { self.stop.cancel() }
                defer { if interrupt?.done == true { self.stop.cancel() } }
                // An interrupt ends the tool that it is passed on to.
                if cancel?.cancelled == true { throw Problem("\(step) stopped") }
                if self.scheduler.failing.contains(step) { throw Problem("\(step) failed") }
                if command.arguments.contains("-p") {
                    self.scheduler.installed = QueueInfo(
                        deviceURI: self.printer.printURI, location: QueueInfo.marker,
                        shared: false, pendingJobs: 0, accepting: true)
                } else if tool == "cupsreject" {
                    self.scheduler.update(jobs: self.scheduler.lateJobs, accepting: false)
                    if let other = self.scheduler.replacement { self.scheduler.installed = other }
                } else if tool == "cupsaccept" {
                    self.scheduler.update(accepting: true)
                } else if tool == "lp", let jobs = self.scheduler.installed?.pendingJobs {
                    self.scheduler.update(jobs: jobs + 1, accepting: true)
                } else if step == "remove" {
                    self.scheduler.installed = nil
                }
            }, report: { _ in }, locks: locks)
    }

    private var steps: [String] {
        scheduler.calls.map { command in
            let name = URL(fileURLWithPath: command.path).lastPathComponent
            return command.arguments.contains("-x") ? "remove" : name
        }
    }

    func testQueueDefaultsAndRemoval() throws {
        let tools = mock()
        try tools.install(printer, queue: queue, setDefault: false, test: false, dryRun: false)
        XCTAssertEqual(scheduler.calls.count, 1)
        let command = try XCTUnwrap(scheduler.calls.first)
        XCTAssertEqual(command.path, "/usr/sbin/lpadmin")
        XCTAssertEqual(
            command.arguments.prefix(7), ["-h", CUPS.socket, "-p", "Lab_A", "-E", "-v", printer.printURI])
        for arg in [
            "printer-is-shared=false", String(CUPS.ppd.dropFirst()), "PageSize=A4", "CNIJMediaType=0",
            "CNIJPrintQuality=10", "CNIJGrayScale=0", "sides-default=one-sided",
        ] {
            XCTAssertTrue(command.arguments.contains(arg))
        }
        XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: false, dryRun: false))
        try tools.uninstall(queue: queue, confirmed: true, dryRun: true)
        XCTAssertEqual(scheduler.calls.count, 1)
        try tools.uninstall(queue: queue, confirmed: true, dryRun: false)
        try tools.uninstall(queue: queue, confirmed: true, dryRun: false)
        XCTAssertEqual(steps, ["lpadmin", "cupsreject", "remove"])
        XCTAssertEqual(scheduler.calls[1].path, "/usr/sbin/cupsreject")
        XCTAssertEqual(scheduler.calls[1].arguments, ["-h", CUPS.socket, "Lab_A"])
        XCTAssertEqual(scheduler.calls.last?.arguments.suffix(2), ["-x", "Lab_A"])
    }

    func testRemovalClosesTheQueueAndKeepsAJobThatArrivesMeanwhile() throws {
        let tools = mock()
        try tools.install(printer, queue: queue, setDefault: false, test: false, dryRun: false)
        scheduler.calls = []
        scheduler.lateJobs = 1
        XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: true, dryRun: false))
        XCTAssertEqual(steps, ["cupsreject", "cupsaccept"])
        XCTAssertEqual(scheduler.calls[1].path, "/usr/sbin/cupsaccept")
        XCTAssertEqual(scheduler.calls[1].arguments, ["-h", CUPS.socket, "Lab_A"])
        XCTAssertEqual(scheduler.installed?.pendingJobs, 1)
        XCTAssertEqual(scheduler.installed?.accepting, true)
    }

    func testFailedRemovalRestoresThePreviousAcceptanceState() throws {
        let tools = mock()
        try tools.install(printer, queue: queue, setDefault: false, test: false, dryRun: false)
        // Nothing changes when the queue cannot be closed.
        scheduler.calls = []
        scheduler.failing = ["cupsreject"]
        XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: true, dryRun: false))
        XCTAssertEqual(steps, ["cupsreject"])
        XCTAssertEqual(scheduler.installed?.accepting, true)

        scheduler.calls = []
        scheduler.failing = ["remove"]
        XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: true, dryRun: false)) {
            XCTAssertEqual($0 as? Problem, Problem("remove failed"))
        }
        XCTAssertEqual(steps, ["cupsreject", "remove", "cupsaccept"])
        XCTAssertEqual(scheduler.installed?.accepting, true)

        // A queue that already rejected jobs is neither closed nor reopened.
        scheduler.calls = []
        scheduler.update(accepting: false)
        XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: true, dryRun: false))
        XCTAssertEqual(steps, ["remove"])
        XCTAssertEqual(scheduler.installed?.accepting, false)

        // The user learns how to reopen a queue that stays closed.
        scheduler.calls = []
        scheduler.update(accepting: true)
        scheduler.failing = ["remove", "cupsaccept"]
        XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: true, dryRun: false)) {
            XCTAssertTrue("\($0)".contains("cupsaccept Lab_A"))
        }
        XCTAssertEqual(scheduler.installed?.accepting, false)

        scheduler.calls = []
        scheduler.failing = []
        try tools.uninstall(queue: queue, confirmed: true, dryRun: false)
        XCTAssertEqual(steps, ["remove"])
        XCTAssertNil(scheduler.installed)
    }

    func testQueueReplacedDuringRemovalIsNeitherDeletedNorReopened() throws {
        let tools = mock()
        let original = QueueInfo(
            deviceURI: printer.printURI, location: QueueInfo.marker, shared: false, pendingJobs: 0,
            accepting: true)
        // Another managed printer, another setup's queue, and the same ones
        // closed: by this removal, if they took the name before it.
        for (uri, location) in [("lpd://other.local/auto", QueueInfo.marker), (printer.printURI, "Kitchen")] {
            for accepting in [true, false] {
                let other = QueueInfo(
                    deviceURI: uri, location: location, shared: false, pendingJobs: 0, accepting: accepting)
                scheduler = Scheduler(installed: original, replacement: other)
                XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: true, dryRun: false)) {
                    // The user learns how to reopen a queue that stays closed.
                    XCTAssertEqual("\($0)".contains("cupsaccept Lab_A"), !accepting, "\($0)")
                }
                XCTAssertEqual(steps, ["cupsreject"])
                XCTAssertEqual(scheduler.installed, other)
            }
        }
        // The same managed queue set up again is still the one to remove.
        scheduler = Scheduler(installed: original)
        scheduler.replacement = QueueInfo(
            deviceURI: printer.printURI, location: QueueInfo.marker, shared: true, pendingJobs: 0,
            accepting: false)
        try tools.uninstall(queue: queue, confirmed: true, dryRun: false)
        XCTAssertEqual(steps, ["cupsreject", "remove"])
    }

    func testSetupAndRemovalOfOneQueueExcludeEachOther() throws {
        var tools = mock()
        let other = mock()
        let busy = Problem("Another setup or removal of Lab_A is running. Try again when it is done.")
        func setUp(_ name: QueueName, dryRun: Bool = false) throws {
            try other.install(printer, queue: name, setDefault: false, test: true, dryRun: dryRun)
        }
        try setUp(queue)
        scheduler.update(jobs: 0, accepting: true)
        scheduler.calls = []
        // A second invocation sets the queue up again and prints its test page
        // once this removal has found the queue closed and empty.
        let execute = tools.execute
        tools.execute = { command, cancel in
            if command.arguments.contains("-x") {
                XCTAssertThrowsError(try setUp(self.queue)) { XCTAssertEqual($0 as? Problem, busy) }
                // CUPS holds one queue under both spellings of the name.
                XCTAssertThrowsError(try setUp(QueueName("LAB_a"))) {
                    XCTAssertTrue("\($0)".hasPrefix("Another setup or removal of LAB_a"), "\($0)")
                }
                XCTAssertThrowsError(
                    try other.uninstall(queue: self.queue, confirmed: true, dryRun: false)
                ) { XCTAssertEqual($0 as? Problem, busy) }
                // Reading the queue waits for no one.
                XCTAssertNoThrow(try setUp(self.queue, dryRun: true))
                XCTAssertNoThrow(try other.uninstall(queue: self.queue, confirmed: true, dryRun: true))
            }
            try execute(command, cancel)
        }
        try tools.uninstall(queue: queue, confirmed: true, dryRun: false)
        XCTAssertEqual(steps, ["cupsreject", "remove"])
        XCTAssertNil(scheduler.installed)

        // The removal of one queue does not hold up the setup of another.
        try setUp(queue)
        scheduler.update(jobs: 0, accepting: true)
        scheduler.calls = []
        tools.execute = { command, cancel in
            if command.arguments.contains("-x") {
                let installed = self.scheduler.installed
                self.scheduler.installed = nil
                XCTAssertNoThrow(try setUp(QueueName("Lab_B")))
                self.scheduler.installed = installed
            }
            try execute(command, cancel)
        }
        try tools.uninstall(queue: queue, confirmed: true, dryRun: false)
        XCTAssertEqual(steps, ["cupsreject", "lpadmin", "lp", "remove"])

        // A failed or finished change releases the queue.
        scheduler.failing = ["lpadmin"]
        XCTAssertThrowsError(try setUp(queue)) { XCTAssertEqual($0 as? Problem, Problem("lpadmin failed")) }
        scheduler.failing = []
        XCTAssertNoThrow(try setUp(queue))
    }

    func testFailedInspectionLeavesAnUnconfirmedQueueClosed() throws {
        var tools = mock()
        try tools.install(printer, queue: queue, setDefault: false, test: false, dryRun: false)
        scheduler.calls = []
        var inspections = 0
        tools.inspect = { _ in
            inspections += 1
            if inspections > 1 { throw Problem("offline") }
            return self.scheduler.installed
        }
        XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: true, dryRun: false)) {
            XCTAssertTrue("\($0)".contains("offline"), "\($0)")
            XCTAssertTrue("\($0)".contains("cupsaccept Lab_A"), "\($0)")
        }
        XCTAssertEqual(steps, ["cupsreject"])
    }

    func testInterruptedRemovalReopensTheQueueItClosed() throws {
        let tools = mock()
        try tools.install(printer, queue: queue, setDefault: false, test: false, dryRun: false)
        for (step, done, expected) in [
            // The tool stops before it closes the queue.
            ("cupsreject", false, ["cupsreject"]),
            // While the closed queue is inspected again.
            ("cupsreject", true, ["cupsreject", "cupsaccept"]),
            // While its removal awaits authorization.
            ("remove", false, ["cupsreject", "remove", "cupsaccept"]),
        ] {
            stop = Cancellation()
            scheduler.calls = []
            scheduler.interrupt = (step, done)
            XCTAssertThrowsError(
                try tools.uninstall(queue: queue, confirmed: true, dryRun: false, cancel: stop), step)
            XCTAssertEqual(steps, expected, step)
            XCTAssertEqual(scheduler.installed?.accepting, true, step)
        }
        // An earlier interrupt changes nothing.
        scheduler.calls = []
        XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: true, dryRun: false, cancel: stop))
        XCTAssertTrue(scheduler.calls.isEmpty)
        // One that arrives after the deletion has nothing left to restore.
        stop = Cancellation()
        scheduler.interrupt = ("remove", true)
        try tools.uninstall(queue: queue, confirmed: true, dryRun: false, cancel: stop)
        XCTAssertEqual(steps, ["cupsreject", "remove"])
        XCTAssertNil(scheduler.installed)
    }

    func testInterruptStopsARunningToolAndSignalsOnlyCancel() throws {
        // The tool is outside the terminal's process group, so it is stopped here.
        let token = Cancellation()
        let started = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { token.cancel() }
        XCTAssertFalse(try SystemCommand("/bin/sleep", ["30"]).invoke(cancel: token))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertTrue(try SystemCommand("/usr/bin/true", []).invoke(cancel: Cancellation()))

        // SIGINT and SIGTERM are recorded for the command instead of ending it.
        for number in [SIGINT, SIGTERM] {
            let signalled = Cancellation()
            withInterrupts(signalled) {
                kill(getpid(), number)
                let deadline = Date() + 5
                while !signalled.cancelled, Date() < deadline { usleep(10_000) }
            }
            XCTAssertTrue(signalled.cancelled)
        }
    }

    func testOptionalPrintAndDefaultOnlyAfterVerification() throws {
        var tools = mock()
        try tools.install(printer, queue: queue, setDefault: true, test: true, dryRun: false)
        XCTAssertEqual(
            scheduler.calls.map(\.path), ["/usr/sbin/lpadmin", "/usr/sbin/lpadmin", "/usr/bin/lp"])
        XCTAssertEqual(scheduler.calls[1].arguments.suffix(2), ["-d", "Lab_A"])
        XCTAssertEqual(scheduler.calls[2].arguments.last, CUPS.testPage)
        scheduler = Scheduler()
        tools.inspect = { _ in nil }
        XCTAssertThrowsError(
            try tools.install(printer, queue: queue, setDefault: true, test: true, dryRun: false))
        XCTAssertEqual(scheduler.calls.count, 1)
    }

    func testPreflightAndDryRunHaveNoSideEffects() throws {
        var tools = mock()
        tools.available = { _ in false }
        try tools.install(printer, queue: queue, setDefault: true, test: true, dryRun: true)
        XCTAssertThrowsError(
            try tools.install(printer, queue: queue, setDefault: true, test: true, dryRun: false))
        tools.available = { $0 == CUPS.ppd }
        XCTAssertThrowsError(
            try tools.install(printer, queue: queue, setDefault: true, test: true, dryRun: false))
        tools.inspect = { _ in throw Problem("offline") }
        XCTAssertThrowsError(
            try tools.install(printer, queue: queue, setDefault: true, test: false, dryRun: false))
        XCTAssertTrue(scheduler.calls.isEmpty)
    }

    func testProtectExistingQueues() throws {
        let tools = mock()
        for info in [
            QueueInfo(deviceURI: printer.printURI, location: "Kitchen", shared: false, pendingJobs: 0),
            QueueInfo(deviceURI: "ipp://other", location: QueueInfo.marker, shared: false, pendingJobs: 0),
            QueueInfo(deviceURI: printer.printURI, location: QueueInfo.marker, shared: false, pendingJobs: 1),
            QueueInfo(
                deviceURI: printer.printURI, location: QueueInfo.marker, shared: false, pendingJobs: nil),
        ] {
            scheduler.installed = info
            XCTAssertThrowsError(
                try tools.install(printer, queue: queue, setDefault: false, test: false, dryRun: false))
            XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: true, dryRun: false))
        }
        scheduler.installed = QueueInfo(
            deviceURI: "lpd://other.local/auto", location: QueueInfo.marker,
            shared: false, pendingJobs: 0)
        XCTAssertThrowsError(
            try tools.install(printer, queue: queue, setDefault: false, test: false, dryRun: true))
        // Without a known acceptance state there is nothing to restore.
        scheduler.installed = QueueInfo(
            deviceURI: printer.printURI, location: QueueInfo.marker, shared: false, pendingJobs: 0)
        XCTAssertThrowsError(try tools.uninstall(queue: queue, confirmed: true, dryRun: false))
        XCTAssertTrue(scheduler.calls.isEmpty)
    }

    func testRejectBadOptions() {
        for args in [
            ["--host"], ["--host", "--test"], ["--queue", ""], ["--yes", "--yes"],
            ["--host", "a.local", "--ip", "10.0.0.1"], ["--other"], ["--queue", "a", "--queue", "b"],
        ] {
            XCTAssertThrowsError(try Options(args, values: Options.printer, flags: ["--yes"]))
        }
        XCTAssertThrowsError(try Options(["--ip", "a.local"], values: Options.printer).host)
    }
}
