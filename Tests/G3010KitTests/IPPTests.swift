import CUPS
import XCTest

@testable import G3010Kit

/// Use Apple's IPP attribute types without creating any real CUPS queues.
final class IPPTests: XCTestCase {
    func testQueueIdentityAndPendingJobs() throws {
        let response = try XCTUnwrap(ippNew())
        defer { ippDelete(response) }
        ippSetStatusCode(response, IPP_STATUS_OK)
        let uuid = UUID()
        let uri = Printer.serviceURI + "?uuid=" + uuid.uuidString
        ippAddString(response, IPP_TAG_PRINTER, IPP_TAG_URI, "device-uri", nil, uri)
        ippAddString(response, IPP_TAG_PRINTER, IPP_TAG_TEXT, "printer-location", nil, QueueInfo.marker)
        ippAddBoolean(response, IPP_TAG_PRINTER, "printer-is-shared", 0)
        ippAddInteger(response, IPP_TAG_PRINTER, IPP_TAG_INTEGER, "queued-job-count", 5)
        ippAddBoolean(response, IPP_TAG_PRINTER, "printer-is-accepting-jobs", 1)
        let queue = try XCTUnwrap(G3010Kit.CUPS.decode(response))
        XCTAssertTrue(queue.managed)
        XCTAssertEqual(queue.shared, false)
        XCTAssertEqual(queue.pendingJobs, 5)
        XCTAssertEqual(queue.accepting, true)
        let printer = Printer(host: try PrinterHost("pixma.local"), uuid: uuid)
        XCTAssertTrue(printer.matches(queue.deviceURI))
        XCTAssertFalse(printer.matches("lpd://pixma.local/auto"))
        XCTAssertFalse(printer.matches(Printer.serviceURI + "?uuid=" + UUID().uuidString))
    }

    func testMissingAttributesCannotLookLikeAnEmptyManagedQueue() throws {
        let response = try XCTUnwrap(ippNew())
        defer { ippDelete(response) }
        ippSetStatusCode(response, IPP_STATUS_OK)
        let info = try XCTUnwrap(G3010Kit.CUPS.decode(response))
        XCTAssertFalse(info.managed)
        XCTAssertNil(info.shared)
        XCTAssertNil(info.pendingJobs)
        XCTAssertNil(info.accepting)
        ippSetStatusCode(response, IPP_STATUS_ERROR_NOT_FOUND)
        XCTAssertNil(try G3010Kit.CUPS.decode(response))
        ippSetStatusCode(response, IPP_STATUS_ERROR_FORBIDDEN)
        XCTAssertThrowsError(try G3010Kit.CUPS.decode(response))
    }
}
