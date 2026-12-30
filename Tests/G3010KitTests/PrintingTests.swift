import XCTest

@testable import G3010Kit

final class PrintingTests: XCTestCase {
    private struct Scheduler {
        var installed: QueueInfo?
        var calls: [SystemCommand] = []
    }
    private let queue = try! QueueName("Lab_A")
    private let printer = Printer(host: try! PrinterHost("printer.local"))
    private var scheduler = Scheduler()

    private func mock() -> Printing {
        Printing(
            inspect: { _ in self.scheduler.installed }, available: { _ in true },
            execute: { command in
                self.scheduler.calls.append(command)
                if command.arguments.contains("-p") {
                    self.scheduler.installed = QueueInfo(
                        deviceURI: self.printer.printURI, location: QueueInfo.marker,
                        shared: false, pendingJobs: 0)
                } else if command.arguments.contains("-x") {
                    self.scheduler.installed = nil
                }
            }, report: { _ in })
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
        XCTAssertEqual(scheduler.calls.count, 2)
        XCTAssertEqual(scheduler.calls.last?.arguments.suffix(2), ["-x", "Lab_A"])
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
