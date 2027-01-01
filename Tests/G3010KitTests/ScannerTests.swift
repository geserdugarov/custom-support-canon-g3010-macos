import ImageIO
import XCTest

@testable import G3010Kit

final class ScannerTests: XCTestCase {
    typealias Fixture = ScanFixtures

    private final class Device: ScanTransport {
        var calls: [String] = []
        var creationErrors = 0
        var configuration = Fixture.configuration
        var job = Fixture.job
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
                return Fixture.reply(.query, configuration)
            case "CreateScanJobRequest":
                if creationErrors > 0 {
                    creationErrors -= 1
                    return Fixture.soap(Fixture.busy, status: 500)
                }
                onCreate()
                return Fixture.reply(.create, job)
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
        XCTAssertEqual(output.bytes, Data([27, 0, 255]))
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

    func testWholeMediaIsCroppedUsingThePhysicalPlatenEdges() throws {
        let settings = try ScanSettings(
            format: .png, region: ScanRegion(x: 300, y: 300, width: 2251, height: 3208))
        device.retrieve = { Fixture.multipart(try Fixture.sample(width: 2550, height: 3504)) }
        let bytes = try scanner.read(settings, cancel: Cancellation()).convert()
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let page = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(page.width, 2250)
        XCTAssertEqual(page.height, 3204)
    }

    func testSubstitutedOrInvalidResolutionCancelsBeforeRetrieval() throws {
        device.configuration = Fixture.configuration.replacingOccurrences(
            of: "</Heights>", with: "<Height>600</Height></Heights>")
        let settings = try ScanSettings(dpi: 600, format: .pdf)
        for (x, y) in [(300, 300), (600, 300), (300, 600), (0, 600), (600, 600)] {
            device.calls = []
            device.job =
                Fixture.job + """
                    <DocumentFinalParameters><MediaSides><MediaFront><Resolution>
                    <Width>\(x)</Width><Height>\(y)</Height>
                    </Resolution></MediaFront></MediaSides></DocumentFinalParameters>
                    """
            if x == 600 && y == 600 {
                XCTAssertNoThrow(try scanner.read(settings, cancel: Cancellation()))
                XCTAssertEqual(device.calls.last, "RetrieveImageRequest")
            } else {
                XCTAssertThrowsError(try scanner.read(settings, cancel: Cancellation()))
                XCTAssertEqual(
                    device.calls, ["GetScannerElementsRequest", "CreateScanJobRequest", "CancelJobRequest"])
            }
        }
    }

    func testOmittedFinalHeightEqualsTheReportedWidth() throws {
        for (width, extra) in [(300, ""), (150, ""), (300, "<Height>150</Height>"), (300, "<Height/>")] {
            device.calls = []
            device.job =
                Fixture.job + """
                    <DocumentFinalParameters><MediaSides><MediaFront><Resolution>
                    <Width>\(width)</Width>\(extra)
                    </Resolution></MediaFront></MediaSides></DocumentFinalParameters>
                    """
            if width == 300 && extra.isEmpty {
                XCTAssertNoThrow(try scanner.read(ScanSettings(), cancel: Cancellation()))
                XCTAssertEqual(device.calls.last, "RetrieveImageRequest")
            } else {
                XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation()))
                XCTAssertEqual(
                    device.calls, ["GetScannerElementsRequest", "CreateScanJobRequest", "CancelJobRequest"])
            }
        }
    }

    func testUnusableJobTokenCancelsTheAllocatedJob() {
        let oversized = String(repeating: "a", count: 4097)
        for token in ["", "<JobToken></JobToken>", "<JobToken>\(oversized)</JobToken>"] {
            device.calls = []
            device.job = "<JobId>17</JobId>" + token
            XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation()))
            XCTAssertEqual(
                device.calls, ["GetScannerElementsRequest", "CreateScanJobRequest", "CancelJobRequest"])
        }
        // Without a job number there is nothing to name in CancelJob.
        device.calls = []
        device.job = "<JobId>none</JobId><JobToken>token</JobToken>"
        XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation()))
        XCTAssertEqual(device.calls, ["GetScannerElementsRequest", "CreateScanJobRequest"])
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
