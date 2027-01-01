import XCTest

@testable import G3010Kit

final class DiagnosticTests: XCTestCase {
    func testAvoidPrintingUnrelatedQueueData() throws {
        let queue = try QueueName()
        let unrelated = QueueInfo(
            deviceURI: "ipp://unrelated.example/", location: "Other", shared: true, pendingJobs: 3)
        XCTAssertFalse(Diagnostics.describe(queue, unrelated).contains("unrelated.example"))
        XCTAssertTrue(Diagnostics.describe(queue, nil).contains("absent"))
        let own = QueueInfo(
            deviceURI: "lpd://printer.local/auto", location: QueueInfo.marker, shared: false, pendingJobs: 0)
        XCTAssertTrue(Diagnostics.describe(queue, own).contains("sharing off"))
    }

    func testOfflineAndRepairOptionsAreExplicit() {
        XCTAssertThrowsError(try Diagnostics.run(["--offline", "--host", "pixma.local"]))
        XCTAssertThrowsError(try Diagnostics.run(["--repair"]))
        XCTAssertThrowsError(try Command.run(["bridge", "status", "--repair"]))
        XCTAssertThrowsError(try Command.run(["bridge", "doctor", "--yes"]))
    }

    func testExplicitScannerSelectionOverridesSavedConfiguration() throws {
        XCTAssertTrue(try ScanCommand(["--list"]).preferSaved)
        XCTAssertFalse(try ScanCommand(["--host", "pixma.local"]).preferSaved)
        XCTAssertFalse(try ScanCommand(["--queue", "Office"]).preferSaved)
        XCTAssertTrue(try ScanCommand(["--queue", "Office"]).queueNamed)
        XCTAssertFalse(try ScanCommand(["--host", "pixma.local"]).queueNamed)
    }
}
