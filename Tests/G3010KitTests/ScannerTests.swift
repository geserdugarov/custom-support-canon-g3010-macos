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
        for token in [
            "", "<JobToken></JobToken>", "<JobToken>\(oversized)</JobToken>",
            "<JobToken>token<x/></JobToken>", "<o:JobToken xmlns:o=\"urn:other\">token</o:JobToken>",
        ] {
            device.calls = []
            device.job = "<JobId>17</JobId>" + token
            XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation()))
            XCTAssertEqual(
                device.calls, ["GetScannerElementsRequest", "CreateScanJobRequest", "CancelJobRequest"])
        }
    }

    func testOnlyAPlainWSScanJobNumberInRangeIsEverCancelled() {
        // Without a job number there is nothing to name in CancelJob.
        for id in [
            "<JobId>none</JobId>", "<JobId>0</JobId>", "<JobId>2147483649</JobId>",
            "<JobId>4294967295</JobId>", "<JobId>+17</JobId>", "<JobId>17<x/></JobId>",
            "<JobId><x>17</x></JobId>", "<o:JobId xmlns:o=\"urn:other\">17</o:JobId>",
            "<JobId>17</JobId><JobId>17</JobId>",
        ] {
            device.calls = []
            device.job = id + "<JobToken>token</JobToken>"
            XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation()), id)
            XCTAssertEqual(device.calls, ["GetScannerElementsRequest", "CreateScanJobRequest"], id)
        }
    }

    func testAdjustedScanRegionCancelsBeforeRetrieval() throws {
        // One inch from the left: 1000, 500, 2000 and 3000 mils in the ticket.
        let settings = try ScanSettings(region: ScanRegion(x: 300, y: 150, width: 600, height: 900))
        func region(_ x: Int?, _ y: Int?, _ width: String, _ height: Int) -> String {
            let offsets = [("X", x), ("Y", y)].map { axis, value in
                value.map { "<ScanRegion\(axis)Offset>\($0)</ScanRegion\(axis)Offset>" } ?? ""
            }.joined()
            return """
                <ScanRegion>\(offsets)<ScanRegionWidth>\(width)</ScanRegionWidth>
                <ScanRegionHeight>\(height)</ScanRegionHeight></ScanRegion>
                """
        }
        let kept = region(1000, 500, "2000", 3000)
        let cases = [
            ("", true), (kept, true),
            // The scanner's pixel grid at 300 dpi moves an edge by 3 mils at most.
            (region(1003, 497, "2003", 2997), true), (region(1004, 500, "2000", 3000), false),
            // Like its image, the selection can end before an unscanned strip
            // of a quarter inch, or an eighth of a shorter length.
            (region(1000, 500, "1750", 2750), true), (region(1000, 500, "1746", 3000), false),
            (region(1000, 500, "2000", 2746), false), (region(1000, 500, "2004", 3000), false),
            // The whole input media, with or without its zero offsets.
            (region(0, 0, "3000", 3500), true), (region(nil, nil, "3000", 3500), true),
            // Another part of the page of the same or another size.
            (region(0, 500, "2000", 3000), false), (region(1000, 0, "2000", 3000), false),
            (region(nil, nil, "2000", 3000), false), (region(1000, 500, "1000", 3000), false),
            (region(1000, 500, "2000", 1500), false), (region(0, 0, "8500", 11680), false),
            (region(1000, 500, "wide", 3000), false), (kept + kept, false),
        ]
        for (reported, accepted) in cases {
            device.calls = []
            device.job =
                Fixture.job + """
                    <DocumentFinalParameters><MediaSides><MediaFront>
                    <Resolution><Width>300</Width></Resolution>\(reported)
                    </MediaFront></MediaSides></DocumentFinalParameters>
                    """
            if accepted {
                XCTAssertNoThrow(try scanner.read(settings, cancel: Cancellation()), reported)
                XCTAssertEqual(device.calls.last, "RetrieveImageRequest", reported)
            } else {
                XCTAssertThrowsError(try scanner.read(settings, cancel: Cancellation()), reported)
                XCTAssertEqual(
                    device.calls, ["GetScannerElementsRequest", "CreateScanJobRequest", "CancelJobRequest"],
                    reported)
            }
        }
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
