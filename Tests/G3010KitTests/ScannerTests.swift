import XCTest

@testable import G3010Kit

final class ScannerTests: XCTestCase {
    typealias Fixture = ScanFixtures

    private final class Device: ScanTransport {
        var calls: [String] = []
        var creationErrors = 0
        var onCreate: () -> Void = {}
        var retrieve: () throws -> HTTPReply = { Fixture.multipart(Data([27, 0, 255])) }

        func post(_ data: Data, to url: URL, byteLimit: Int, timeout: TimeInterval, cancel: Cancellation)
            throws -> HTTPReply
        {
            XCTAssertEqual(url, Fixture.endpoint)
            try cancel.check()
            let op = try XCTUnwrap(Element.parse(data)["Body"]?.children.first)
            calls.append(op.name)
            switch op.name {
            case "GetScannerElementsRequest":
                return Fixture.reply(.query, Fixture.configuration)
            case "CreateScanJobRequest":
                if creationErrors > 0 {
                    creationErrors -= 1
                    return Fixture.soap(Fixture.busy, status: 500)
                }
                onCreate()
                return Fixture.reply(.create, Fixture.job)
            case "RetrieveImageRequest":
                XCTAssertEqual(timeout, 300)
                XCTAssertEqual(op["JobToken"]?.text, "token&tag<2")
                return try retrieve()
            case "CancelJobRequest":
                XCTAssertEqual(op["JobId"]?.text, "17")
                XCTAssertEqual(timeout, 4)
                return Fixture.reply(.cancel, "")
            default: throw Problem("Unexpected WS-Scan request.")
            }
        }
    }

    private let device = Device()
    private var scanner: WSScanner { WSScanner(endpoint: Fixture.endpoint, transport: device) }

    func testProbeNeverMovesTheHead() throws {
        XCTAssertEqual(try scanner.probe().resolutions, [150, 300])
        XCTAssertEqual(device.calls, ["GetScannerElementsRequest"])
    }

    func testRetryBusyThenReadOneImage() throws {
        device.creationErrors = 1
        let output = try scanner.read(ScanSettings(), cancel: Cancellation())
        XCTAssertEqual(output, Data([27, 0, 255]))
        XCTAssertEqual(
            device.calls,
            [
                "GetScannerElementsRequest", "CreateScanJobRequest",
                "GetScannerElementsRequest", "CreateScanJobRequest", "RetrieveImageRequest",
            ])
    }

    func testStopAfterThreeBusyResponses() {
        device.creationErrors = 8
        XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation())) {
            XCTAssertTrue($0 is ScannerBusy)
        }
        XCTAssertEqual(device.calls.count, 6)
    }

    func testInterruptedCreationCancelsExactlyOnce() {
        let cancellation = Cancellation()
        device.onCreate = { cancellation.cancel() }
        XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: cancellation))
        XCTAssertEqual(
            device.calls, ["GetScannerElementsRequest", "CreateScanJobRequest", "CancelJobRequest"])
    }

    func testInterruptedTransferDoesNotStartAnotherPhysicalScan() {
        device.retrieve = { throw Problem("Interrupted") }
        XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation()))
        XCTAssertEqual(
            device.calls,
            [
                "GetScannerElementsRequest", "CreateScanJobRequest",
                "RetrieveImageRequest", "CancelJobRequest",
            ])
    }

    func testExclusiveFlatbedAccessAndRelease() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let lock = ScannerLock(file: file)
        try lock.withLock {
            XCTAssertThrowsError(try lock.withLock {}) { XCTAssertTrue($0 is ScannerBusy) }
        }
        XCTAssertThrowsError(try lock.withLock { throw Problem("Timeout") })
        XCTAssertNoThrow(try lock.withLock {})
    }
}
