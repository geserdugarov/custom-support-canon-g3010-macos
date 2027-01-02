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
        /// How the device packages a reply that has no image.
        var control: (HTTPReply) -> HTTPReply = { $0 }

        func post(_ data: Data, to url: URL, byteLimit: Int, timeout: TimeInterval, cancel: Cancellation)
            throws -> HTTPReply
        {
            XCTAssertEqual(url, Fixture.endpoint)
            try cancel.check()
            let op = try XCTUnwrap(Element.parse(data)["Body"]?.children.first)
            calls.append(op.name)
            switch op.name {
            case "GetScannerElementsRequest":
                return control(Fixture.reply(.query, configuration))
            case "CreateScanJobRequest":
                if creationErrors > 0 {
                    creationErrors -= 1
                    return control(Fixture.soap(Fixture.busy, status: 500))
                }
                onCreate()
                return control(Fixture.reply(.create, job))
            case "RetrieveImageRequest":
                XCTAssertEqual(timeout, 300)
                XCTAssertEqual(op["JobToken"]?.text, "token&tag<2")
                return try retrieve()
            case "CancelJobRequest":
                XCTAssertEqual(op["JobId"]?.text, "17")
                XCTAssertEqual(timeout, 4)
                return control(Fixture.reply(.cancel, ""))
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

    func testDeviceThatPackagesEveryReplyAsMultipartIsReadTheSame() throws {
        // The replies without an image come as a package of the envelope
        // alone. A busy scanner is tried again, and the job is created. The
        // package names its SOAP part, or has it first and without a name.
        for named in [false, true] {
            let id = named ? "<control>" : nil
            device.control = { Fixture.related($0, start: id, id: id) }
            device.retrieve = { Fixture.multipart(Data([27, 0, 255]), control: id, start: id) }
            device.creationErrors = 1
            XCTAssertEqual(try scanner.probe().resolutions, [150, 300])
            device.calls = []
            let output = try scanner.read(ScanSettings(), cancel: Cancellation())
            XCTAssertEqual(output.bytes, Data([27, 0, 255]))
            XCTAssertEqual(
                device.calls,
                [
                    "GetScannerElementsRequest", "CreateScanJobRequest",
                    "GetScannerElementsRequest", "CreateScanJobRequest", "RetrieveImageRequest",
                ])
        }
        // A page that comes without its image is no page, and its job is
        // cancelled on the scanner.
        device.calls = []
        device.retrieve = { Fixture.related(Fixture.reply(.retrieve, "<ScanData/>")) }
        XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation())) {
            XCTAssertEqual($0 as? Problem, Problem("Missing WS-Scan image attachment."))
        }
        XCTAssertEqual(device.calls.suffix(2), ["RetrieveImageRequest", "CancelJobRequest"])
        device.creationErrors = 8
        XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation())) {
            XCTAssertTrue($0 is ScannerBusy)
        }
    }

    func testStopAfterThreeBusyResponses() {
        device.creationErrors = 8
        XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation())) {
            XCTAssertTrue($0 is ScannerBusy)
        }
        XCTAssertEqual(device.calls.count, 6)
    }

    func testBusyStatusWithAnEmptyPackageIsTriedAgainLikeAFault() throws {
        // The scanner answers a new job with HTTP 503 and no body, under the
        // type of the packages that it sends otherwise.
        let package = "multipart/related; type=\"application/xop+xml\"; boundary=Example42"
        device.control = {
            $0.status == 500 ? HTTPReply(status: 503, contentType: package, data: Data()) : $0
        }
        device.creationErrors = 2
        let output = try scanner.read(ScanSettings(), cancel: Cancellation())
        XCTAssertEqual(output.bytes, Data([27, 0, 255]))
        let attempt = ["GetScannerElementsRequest", "CreateScanJobRequest"]
        XCTAssertEqual(device.calls, attempt + attempt + attempt + ["RetrieveImageRequest"])
        // It stays busy, and the caller learns that it can try again later.
        device.calls = []
        device.creationErrors = 8
        XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: Cancellation())) {
            XCTAssertTrue($0 is ScannerBusy, "\($0)")
        }
        XCTAssertEqual(device.calls, attempt + attempt + attempt)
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

    func testLastPixelOfTheBedAt150DpiReachesThePageFromTheTicket() throws {
        // Image Capture rounds the bed's 1275.5 pixels at 150 dpi to 1276.
        let format =
            "<scan:XResolution>150</scan:XResolution><pwg:DocumentFormat>image/png</pwg:DocumentFormat>"
        let pixels = try ESCL.settings(
            Fixture.ticket(
                """
                \(format)
                <pwg:ScanRegion><pwg:Width>1276</pwg:Width><pwg:Height>1754</pwg:Height></pwg:ScanRegion>
                """))
        // The same bed as a ticket names it in units of 1/300 inch or leaves
        // it out, and as the full glass of the app and the command.
        let units = try ESCL.settings(
            Fixture.ticket(
                """
                \(format)
                <pwg:ScanRegion>
                  <pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>
                  <pwg:Width>2551</pwg:Width><pwg:Height>3508</pwg:Height>
                </pwg:ScanRegion>
                """))
        let whole = try ESCL.settings(Fixture.ticket(format))
        let preset = try ScanCommand(["--resolution", "150", "--paper", "full", "--format", "png"]).settings
        XCTAssertEqual(pixels.region, ScanRegion(width: 1276, height: 1754, unitsPerInch: 150))
        XCTAssertEqual(
            [units.region, whole.region, preset.region], Array(repeating: Paper.full.region, count: 3))
        for settings in [pixels, units, whole, preset] { try assertLastPixelOfTheBed(settings) }
    }

    private func assertLastPixelOfTheBed(_ settings: ScanSettings) throws {
        // The scanner returns every pixel that the region of its ticket touches.
        device.retrieve = { Fixture.multipart(try Fixture.sample(width: 1276, height: 1754)) }
        // The far edge of that pixel is 8507 mils from the origin. A bed of
        // 216 mm still holds most of it, and one of 8500 mils none.
        for (bed, width) in [(8600, 1276), (8507, 1276), (8504, 1276), (8503, 1275), (8500, 1275)] {
            device.configuration = Fixture.configuration.replacingOccurrences(
                of: "<Width>8500</Width><Height>11680</Height>",
                with: "<Width>\(bed)</Width><Height>11700</Height>")
            let image = try scanner.read(settings, cancel: Cancellation())
            XCTAssertEqual(image.bedInMils?.width, bed)
            XCTAssertEqual(
                image.regionInMils, ScanRegion(width: min(bed, 8507), height: 11693, unitsPerInch: 1000))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(try image.convert() as CFData, nil))
            let page = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual([page.width, page.height], [width, 1754], "\(bed) \(settings.region)")
        }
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
            // An area without a width or a height is no part of the page.
            (region(1000, 500, "0", 3000), false), (region(1000, 500, "2000", 0), false),
            (region(0, 0, "0", 0), false),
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

    func testOmittedRegionIsTheWholeReportedInputMedia() throws {
        // One inch from the left: 1000, 500, 2000 and 3000 mils in the
        // ticket, in 3000 × 3500 mils of input media.
        let region = ScanRegion(x: 300, y: 150, width: 600, height: 900)
        let settings = try ScanSettings(format: .png, region: region)
        func input(_ size: String) -> String { "<InputSize>\(size)</InputSize>" }
        func media(_ width: String, _ height: Int) -> String {
            input("<InputMediaSize><Width>\(width)</Width><Height>\(height)</Height></InputMediaSize>")
        }
        let kept = """
            <ScanRegion>
            <ScanRegionXOffset>1000</ScanRegionXOffset><ScanRegionYOffset>500</ScanRegionYOffset>
            <ScanRegionWidth>2000</ScanRegionWidth><ScanRegionHeight>3000</ScanRegionHeight>
            </ScanRegion>
            """
        // WS-Scan defines a region that is left out as the input media from
        // its origin. That is the media of the ticket, within a pixel.
        let cases = [
            (media("3000", 3500), true), (media("3003", 3497), true), (media("2997", 3503), true),
            (media("3004", 3500), false), (media("3000", 3496), false),
            // Media of the selection's size lies at the origin, where it
            // holds another part of the page. So does any other size.
            (media("2000", 3000), false), (media("3000", 3000), false), (media("2000", 3500), false),
            (media("8500", 11680), false), (media("0", 0), false),
            // A size that cannot be read is none to go on with.
            (media("wide", 3500), false),
            (input("<InputMediaSize><Width>3000</Width></InputMediaSize>"), false),
            (media("3000", 3500) + media("3000", 3500), false),
            (input("<InputMediaSize/>"), false),
            // Media whose size the scanner detects, or leaves out, names no area.
            (input("<DocumentSizeAutoDetect>true</DocumentSizeAutoDetect>"), true), (input(""), true),
        ]
        for (document, accepted) in cases { assertRetrieval(accepted, of: settings, document: document) }
        // A region that the scanner does report is the area, whatever the media.
        assertRetrieval(true, of: settings, document: media("2000", 3000), front: kept)
        XCTAssertEqual(try scanner.read(settings, cancel: Cancellation()).reported, .selection)
        // The media is the frame that a reply without a region announces.
        // Its image holds the margins, and is never the selection alone.
        assertRetrieval(true, of: settings, document: media("3000", 3500))
        for (width, height, page) in [(900, 1050, [600, 900]), (600, 900, nil)] as [(Int, Int, [Int]?)] {
            device.retrieve = { Fixture.multipart(try Fixture.sample(width: width, height: height)) }
            let image = try scanner.read(settings, cancel: Cancellation())
            XCTAssertEqual(image.reported, .media)
            let source = (try? image.convert()).flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
            let cropped = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            XCTAssertEqual(cropped.map { [$0.width, $0.height] }, page, "\(width) × \(height)")
        }
        assertRetrieval(true, of: settings, document: input(""))
        XCTAssertNil(try scanner.read(settings, cancel: Cancellation()).reported)
        // A selection at the bed's origin is its own input media, and the
        // size of the image has to tell the two apart.
        let flush = try ScanSettings(region: ScanRegion(width: 600, height: 900))
        for (size, accepted) in [(media("2000", 3000), true), (media("3000", 3500), false)] {
            assertRetrieval(accepted, of: flush, document: size)
        }
        assertRetrieval(true, of: flush, document: media("2000", 3000))
        XCTAssertNil(try scanner.read(flush, cancel: Cancellation()).reported)
    }

    func testReportedRegionOfAClippedSelectionLosesNoFurtherStrip() throws {
        // 32 rows at the end of the nominal bed. This bed of 11680 mils
        // holds 93 of their 107 mils, less the eighth that they can lose.
        let settings = try ScanSettings(region: ScanRegion(y: 3476, width: 300, height: 32))
        func region(_ width: Int, _ height: Int) -> String {
            """
            <ScanRegion>
            <ScanRegionXOffset>0</ScanRegionXOffset><ScanRegionYOffset>11587</ScanRegionYOffset>
            <ScanRegionWidth>\(width)</ScanRegionWidth><ScanRegionHeight>\(height)</ScanRegionHeight>
            </ScanRegion>
            """
        }
        // The scanner's pixel grid moves an edge by 3 mils at most. A region
        // that ends before another strip would lose a second eighth.
        for (height, accepted) in [(93, true), (90, true), (89, false), (82, false), (79, false)] {
            assertRetrieval(accepted, of: settings, front: region(1000, height))
        }
        // The other axis was not clipped, and can end an eighth short.
        for (width, accepted) in [(875, true), (872, true), (871, false)] {
            assertRetrieval(accepted, of: settings, front: region(width, 93))
        }
    }

    func testEmptyReportedRegionOfASelectionOfOnePixelCancelsBeforeRetrieval() throws {
        // One pixel across at 300 dpi is 3 mils in the ticket, and the
        // scanner's own pixel grid can move an edge by as much. That makes
        // the region a pixel narrower at most, and never empty.
        let column = try ScanSettings(region: ScanRegion(x: 300, y: 150, width: 1, height: 900))
        func region(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> String {
            """
            <ScanRegion>
            <ScanRegionXOffset>\(x)</ScanRegionXOffset><ScanRegionYOffset>\(y)</ScanRegionYOffset>
            <ScanRegionWidth>\(width)</ScanRegionWidth><ScanRegionHeight>\(height)</ScanRegionHeight>
            </ScanRegion>
            """
        }
        for (width, accepted) in [(3, true), (6, true), (1, true), (0, false), (7, false)] {
            assertRetrieval(accepted, of: column, front: region(1000, 500, width, 3000))
        }
        let row = try ScanSettings(region: ScanRegion(x: 300, y: 150, width: 600, height: 1))
        for (height, accepted) in [(3, true), (1, true), (0, false)] {
            assertRetrieval(accepted, of: row, front: region(1000, 500, 2000, height))
        }
        // Input media without a region is held to the same. This selection
        // lies at the origin, where it is its own media, on a bed that takes
        // a document of that size.
        device.configuration = Fixture.configuration.replacingOccurrences(
            of: "<Width>10</Width><Height>10</Height>", with: "<Width>1</Width><Height>1</Height>")
        let corner = try ScanSettings(region: ScanRegion(width: 1, height: 900))
        func media(_ width: Int, _ height: Int) -> String {
            """
            <InputSize><InputMediaSize><Width>\(width)</Width><Height>\(height)</Height></InputMediaSize>
            </InputSize>
            """
        }
        for (width, height, accepted) in [(3, 3000, true), (0, 3000, false), (3, 0, false), (0, 0, false)] {
            assertRetrieval(accepted, of: corner, document: media(width, height))
        }
    }

    func testFormatThatTheConverterCannotReadCancelsBeforeRetrieval() throws {
        // The ticket asks for a format without insisting on it, and the
        // scanner reports the one that it will send. Any raster that a
        // ticket can ask for is a page, also another one than it asked for.
        for format in ScannerProfile.rasters + [" png\n"] {
            assertRetrieval(true, of: try ScanSettings(), document: "<Format>\(format)</Format>")
        }
        XCTAssertEqual(
            ScannerProfile.rasters,
            ["jfif", "exif", "png", "tiff-single-uncompressed", "tiff-single-jpeg-tn2"])
        // A document, a fax or several pages in one file are none.
        let others = [
            "pdf-a", "xps", "dib", "jbig", "jpeg2k", "tiff-single-g4", "tiff-single-g3mh",
            "tiff-multi-uncompressed", "tiff-multi-jpeg-tn2", "PNG", "jpeg", "",
        ]
        for format in others {
            assertRetrieval(false, of: try ScanSettings(), document: "<Format>\(format)</Format>")
        }
        // A format that cannot be read is none to go on with.
        for unreadable in [
            "<Format/>", "<Format><x>png</x></Format>", "<Format>png</Format><Format>png</Format>",
            "<o:Format xmlns:o=\"urn:other\">png</o:Format>",
        ] {
            assertRetrieval(false, of: try ScanSettings(), document: unreadable)
        }
        // The other settings are still held to the ticket.
        assertRetrieval(
            false, of: try ScanSettings(), document: "<Format>png</Format><Rotation>90</Rotation>")
    }

    /// A job with these final parameters is retrieved, or cancelled first.
    private func assertRetrieval(
        _ accepted: Bool, of settings: ScanSettings, document: String = "", front: String = "",
        line: UInt = #line
    ) {
        device.calls = []
        device.job =
            Fixture.job + """
                <DocumentFinalParameters>\(document)<MediaSides><MediaFront>
                <Resolution><Width>300</Width></Resolution>\(front)
                </MediaFront></MediaSides></DocumentFinalParameters>
                """
        let note = document + front
        if accepted {
            XCTAssertNoThrow(try scanner.read(settings, cancel: Cancellation()), note, line: line)
            XCTAssertEqual(device.calls.last, "RetrieveImageRequest", note, line: line)
        } else {
            XCTAssertThrowsError(try scanner.read(settings, cancel: Cancellation()), note, line: line)
            XCTAssertEqual(
                device.calls, ["GetScannerElementsRequest", "CreateScanJobRequest", "CancelJobRequest"],
                note, line: line)
        }
    }

    func testSubstitutedColorModeCancelsBeforeRetrieval() throws {
        // Gray is made from a color reply. Nothing makes color from gray.
        let cases: [(ScanColor, String, Bool)] = [
            (.color, "RGB24", true), (.color, " RGB24\n", true), (.color, "Grayscale8", false),
            (.color, "BlackAndWhite1", false), (.color, "RGB48", false), (.color, "", false),
            (.gray, "Grayscale8", true), (.gray, "RGB24", true), (.gray, "BlackAndWhite1", false),
            (.gray, "Grayscale4", false),
        ]
        for (requested, reported, accepted) in cases {
            let mode = "<ColorProcessing>\(reported)</ColorProcessing>"
            assertRetrieval(accepted, of: try ScanSettings(color: requested), front: mode)
        }
        let twice = "<ColorProcessing>RGB24</ColorProcessing><ColorProcessing>RGB24</ColorProcessing>"
        assertRetrieval(false, of: try ScanSettings(), front: twice)
        let nested = "<ColorProcessing><x>RGB24</x></ColorProcessing>"
        assertRetrieval(false, of: try ScanSettings(), front: nested)
    }

    func testScaledOrRotatedPageCancelsBeforeRetrieval() throws {
        func scaling(_ width: Int, _ height: Int?) -> String {
            let second = height.map { "<ScalingHeight>\($0)</ScalingHeight>" } ?? ""
            return "<Scaling><ScalingWidth>\(width)</ScalingWidth>\(second)</Scaling>"
        }
        let cases = [
            (scaling(100, 100) + "<Rotation>0</Rotation>", true), (scaling(100, 100), true),
            ("<Rotation> 0 </Rotation>", true),
            // Twice the size is four times the pixels of the requested page.
            (scaling(200, 200), false), (scaling(100, 50), false), (scaling(99, 100), false),
            (scaling(100, nil), false), ("<Scaling/>", false), (scaling(100, 100) + scaling(100, 100), false),
            ("<Rotation>90</Rotation>", false), ("<Rotation>180</Rotation>", false),
            ("<Rotation>270</Rotation>", false), ("<Rotation/>", false),
            ("<Rotation>0</Rotation><Rotation>0</Rotation>", false),
        ]
        for (transform, accepted) in cases {
            assertRetrieval(accepted, of: try ScanSettings(), document: transform)
        }
    }

    func testFeederOrSeveralImagesCancelBeforeRetrieval() throws {
        // The ticket asks for one page from the glass, and one image is all
        // that is retrieved.
        let cases = [
            ("<InputSource>Platen</InputSource><ImagesToTransfer>1</ImagesToTransfer>", true),
            ("<InputSource> Platen\n</InputSource>", true), ("<ImagesToTransfer>1</ImagesToTransfer>", true),
            // Zero stands for every page of the source, which is one on the glass.
            ("<InputSource>Platen</InputSource><ImagesToTransfer>0</ImagesToTransfer>", true),
            ("<ImagesToTransfer>0</ImagesToTransfer>", true),
            // A feeder draws in pages that nobody asked for.
            ("<InputSource>ADF</InputSource><ImagesToTransfer>5</ImagesToTransfer>", false),
            ("<InputSource>ADF</InputSource>", false),
            ("<InputSource>ADF</InputSource><ImagesToTransfer>1</ImagesToTransfer>", false),
            ("<InputSource>ADF</InputSource><ImagesToTransfer>0</ImagesToTransfer>", false),
            ("<InputSource>ADFDuplex</InputSource>", false), ("<InputSource>Film</InputSource>", false),
            // More images than the one that is retrieved.
            ("<InputSource>Platen</InputSource><ImagesToTransfer>5</ImagesToTransfer>", false),
            ("<ImagesToTransfer>2</ImagesToTransfer>", false),
            // Values that cannot be read are none to go on with.
            ("<InputSource/>", false), ("<InputSource>platen</InputSource>", false),
            ("<InputSource><x>Platen</x></InputSource>", false),
            ("<InputSource>Platen</InputSource><InputSource>Platen</InputSource>", false),
            ("<o:InputSource xmlns:o=\"urn:other\">Platen</o:InputSource>", false),
            ("<ImagesToTransfer/>", false), ("<ImagesToTransfer>one</ImagesToTransfer>", false),
            ("<ImagesToTransfer>-1</ImagesToTransfer>", false),
            ("<ImagesToTransfer>1</ImagesToTransfer><ImagesToTransfer>1</ImagesToTransfer>", false),
        ]
        for (reported, accepted) in cases {
            assertRetrieval(accepted, of: try ScanSettings(), document: reported)
        }
    }

    func testAnnouncedFrameReachesTheConverter() throws {
        // 7, 7, 333 and 333 mils in the ticket, in 340 mils of input media.
        let settings = try ScanSettings(
            format: .png, region: ScanRegion(x: 2, y: 2, width: 100, height: 100))
        func region(_ offset: Int, _ size: Int) -> String {
            """
            <ScanRegion>
            <ScanRegionXOffset>\(offset)</ScanRegionXOffset><ScanRegionYOffset>\(offset)</ScanRegionYOffset>
            <ScanRegionWidth>\(size)</ScanRegionWidth><ScanRegionHeight>\(size)</ScanRegionHeight>
            </ScanRegion>
            """
        }
        // 101 pixels are that media a pixel short, and the page rounded up.
        device.retrieve = { Fixture.multipart(try Fixture.sample(width: 101, height: 101)) }
        let cases: [(String, ScanFrame?, Int)] = [
            (region(0, 340), .media, 99), (region(7, 333), .selection, 100), ("", nil, 100),
        ]
        for (reported, frame, side) in cases {
            assertRetrieval(true, of: settings, front: reported)
            let image = try scanner.read(settings, cancel: Cancellation())
            XCTAssertEqual(image.reported, frame, reported)
            XCTAssertEqual(image.bedInMils, Platen(width: 8500, height: 11680, minWidth: 10, minHeight: 10))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(image.convert() as CFData, nil))
            let page = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual([page.width, page.height], [side, side], reported)
        }
        // Within a pixel of the bed's origin the selection is also the media:
        // 334 mils from 3, in 337 mils of input media.
        let flush = try ScanSettings(region: ScanRegion(x: 1, y: 1, width: 100, height: 100))
        assertRetrieval(true, of: flush, front: region(3, 334))
        XCTAssertNil(try scanner.read(flush, cancel: Cancellation()).reported)
    }

    func testReportedOriginOfTheInputMediaReachesTheConverter() throws {
        // One inch from the left: 1000, 500, 2000 and 3000 mils in the
        // ticket, in 3000 × 3500 mils of input media. That is the pixels
        // from 300 to 900 across, and from 150 to 1050 down.
        let settings = try ScanSettings(
            format: .png, region: ScanRegion(x: 300, y: 150, width: 600, height: 900))
        func region(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> String {
            """
            <ScanRegion>
            <ScanRegionXOffset>\(x)</ScanRegionXOffset><ScanRegionYOffset>\(y)</ScanRegionYOffset>
            <ScanRegionWidth>\(width)</ScanRegionWidth><ScanRegionHeight>\(height)</ScanRegionHeight>
            </ScanRegion>
            """
        }
        func mils(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> ScanRegion {
            ScanRegion(x: x, y: y, width: width, height: height, unitsPerInch: 1000)
        }
        // The scanner reports the media within a pixel: it starts 3 mils
        // from the origin, and the image has one row and column fewer. The
        // page still has every pixel of the selection, from its first one.
        let cases: [(String, ScanRegion, Int, Int)] = [
            (region(3, 3, 2997, 3497), mils(3, 3, 2997, 3497), 899, 1049),
            (region(3, 0, 2997, 3500), mils(3, 0, 2997, 3500), 899, 1050),
            (region(0, 0, 3000, 3500), mils(0, 0, 3000, 3500), 900, 1050),
        ]
        for (reported, media, width, height) in cases {
            let corner = CGRect(
                x: 300 - (900 - width), y: 150 - (1050 - height), width: 600, height: 900)
            device.retrieve = {
                Fixture.multipart(try Fixture.sample(width: width, height: height, highlight: corner))
            }
            assertRetrieval(true, of: settings, front: reported)
            let image = try scanner.read(settings, cancel: Cancellation())
            XCTAssertEqual(image.reported, .media, reported)
            XCTAssertEqual(image.mediaInMils, media, reported)
            XCTAssertNil(image.selectionInMils, reported)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(image.convert() as CFData, nil))
            let page = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual([page.width, page.height], [600, 900], reported)
            // Every pixel is one of the selection, which the reply marks.
            let canvas = try XCTUnwrap(
                CGContext(
                    data: nil, width: 600, height: 900, bitsPerComponent: 8, bytesPerRow: 2400,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            canvas.draw(page, in: CGRect(x: 0, y: 0, width: 600, height: 900))
            let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertTrue((0..<(600 * 900)).allSatisfy { pixels[4 * $0 + 1] > 240 }, reported)
        }
        // Media without a region lies at the origin, and a selection alone
        // or no final parameters name no media.
        let size =
            "<InputSize><InputMediaSize><Width>3000</Width><Height>3500</Height></InputMediaSize></InputSize>"
        assertRetrieval(true, of: settings, document: size)
        XCTAssertEqual(try scanner.read(settings, cancel: Cancellation()).mediaInMils, mils(0, 0, 3000, 3500))
        assertRetrieval(true, of: settings, front: region(1003, 503, 1997, 2997))
        let kept = try scanner.read(settings, cancel: Cancellation())
        XCTAssertEqual(kept.reported, .selection)
        XCTAssertNil(kept.mediaInMils)
        device.job = Fixture.job
        XCTAssertNil(try scanner.read(settings, cancel: Cancellation()).mediaInMils)
        // A selection within a pixel of the origin can be its own media.
        let flush = try ScanSettings(region: ScanRegion(x: 1, y: 1, width: 100, height: 100))
        assertRetrieval(true, of: flush, front: region(3, 3, 334, 334))
        let both = try scanner.read(flush, cancel: Cancellation())
        XCTAssertNil(both.reported)
        XCTAssertEqual(both.mediaInMils, mils(3, 3, 334, 334))
        XCTAssertEqual(both.selectionInMils, mils(3, 3, 334, 334))
    }

    func testReportedOriginOfTheSelectionReachesTheConverter() throws {
        // One inch from the left: 1000, 500, 2000 and 3000 mils in the
        // ticket, which are 600 × 900 pixels at 300 dpi.
        let settings = try ScanSettings(
            format: .png, region: ScanRegion(x: 300, y: 150, width: 600, height: 900))
        func region(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> String {
            """
            <ScanRegion>
            <ScanRegionXOffset>\(x)</ScanRegionXOffset><ScanRegionYOffset>\(y)</ScanRegionYOffset>
            <ScanRegionWidth>\(width)</ScanRegionWidth><ScanRegionHeight>\(height)</ScanRegionHeight>
            </ScanRegion>
            """
        }
        func mils(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> ScanRegion {
            ScanRegion(x: x, y: y, width: width, height: height, unitsPerInch: 1000)
        }
        // The scanner moves the region to its own pixel grid, and its image
        // starts where the region that it reports does. That is a pixel
        // before the selection, or a pixel into it. The reply marks the
        // pixels of the selection, and the page holds no other.
        let cases: [(ScanRegion, width: Int, height: Int, page: CGRect)] = [
            (mils(997, 497, 2003, 3003), 601, 901, CGRect(x: 1, y: 1, width: 600, height: 900)),
            (mils(997, 500, 2003, 3000), 601, 900, CGRect(x: 1, y: 0, width: 600, height: 900)),
            (mils(1003, 503, 1997, 2997), 599, 899, CGRect(x: 0, y: 0, width: 599, height: 899)),
            (mils(1000, 500, 2000, 3000), 600, 900, CGRect(x: 0, y: 0, width: 600, height: 900)),
        ]
        for (area, width, height, marked) in cases {
            let reported = region(area.x, area.y, area.width, area.height)
            device.retrieve = {
                Fixture.multipart(try Fixture.sample(width: width, height: height, highlight: marked))
            }
            assertRetrieval(true, of: settings, front: reported)
            let image = try scanner.read(settings, cancel: Cancellation())
            XCTAssertEqual(image.reported, .selection, reported)
            XCTAssertEqual(image.selectionInMils, area, reported)
            XCTAssertNil(image.mediaInMils, reported)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(image.convert() as CFData, nil))
            let page = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let (columns, rows) = (Int(marked.width), Int(marked.height))
            XCTAssertEqual([page.width, page.height], [columns, rows], reported)
            let canvas = try XCTUnwrap(
                CGContext(
                    data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: 4 * columns,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            canvas.draw(page, in: CGRect(x: 0, y: 0, width: columns, height: rows))
            let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertTrue((0..<(columns * rows)).allSatisfy { pixels[4 * $0 + 1] > 240 }, reported)
        }
        // A scanner that reports no final parameters names no selection.
        device.job = Fixture.job
        XCTAssertNil(try scanner.read(settings, cancel: Cancellation()).selectionInMils)
    }

    func testAnnouncedImageSizeReachesTheConverter() throws {
        func information(_ front: String) -> String {
            "<ImageInformation><MediaFrontImageInfo>\(front)</MediaFrontImageInfo></ImageInformation>"
        }
        func size(_ width: String, _ height: String) -> String {
            "<PixelsPerLine>\(width)</PixelsPerLine><NumberOfLines>\(height)</NumberOfLines>"
        }
        // A one inch square at 300 dpi, announced as 300 × 300 pixels.
        let settings = try ScanSettings(region: ScanRegion(width: 300, height: 300))
        let announced = information(size("300", " 300\n") + "<BytesPerLine>0</BytesPerLine>")
        for (side, accepted) in [(300, true), (600, false)] {
            device.calls = []
            device.job = Fixture.job + announced
            device.retrieve = {
                let density = [kCGImagePropertyDPIWidth: side, kCGImagePropertyDPIHeight: side]
                let sample = try Fixture.sample(width: side, height: side)
                return Fixture.multipart(try Fixture.encoded(sample, as: .jpeg, density))
            }
            let image = try scanner.read(settings, cancel: Cancellation())
            XCTAssertEqual(image.announced, PixelSize(width: 300, height: 300))
            XCTAssertEqual(device.calls.last, "RetrieveImageRequest")
            XCTAssertEqual((try? image.convert()) != nil, accepted, "\(side)")
        }
        // A size that is announced and returned alike is still that of
        // another resolution, which the raster states.
        device.job = Fixture.job + information(size("600", "600"))
        let doubled = try scanner.read(settings, cancel: Cancellation())
        XCTAssertEqual(doubled.announced, PixelSize(width: 600, height: 600))
        XCTAssertThrowsError(try doubled.convert()) {
            XCTAssertTrue("\($0)".contains("600 dpi instead of the requested 300 dpi"), "\($0)")
        }
        // A reply without image information announces no size.
        device.job = Fixture.job
        XCTAssertNil(try scanner.read(settings, cancel: Cancellation()).announced)
        // The largest image that the converter takes is still retrieved.
        device.calls = []
        device.job = Fixture.job + information(size("5300", "7200"))
        XCTAssertEqual(
            try scanner.read(settings, cancel: Cancellation()).announced,
            PixelSize(width: ScanImage.widestSide, height: ScanImage.longestSide))
        XCTAssertEqual(device.calls.last, "RetrieveImageRequest")
        // Information that names no usable size ends the job before retrieval.
        // So does a size that no page of the bed has, which the converter
        // would refuse once it was scanned and sent.
        for unusable in [
            "<ImageInformation/>", information(""), information(size("300", "")),
            information("<PixelsPerLine>300</PixelsPerLine>"), information(size("0", "300")),
            information(size("300", "0")), information(size("-300", "300")), information(size("wide", "300")),
            information(size("300", "300") + size("300", "300")), announced + announced,
            information("<o:PixelsPerLine xmlns:o=\"urn:other\">300</o:PixelsPerLine>"),
            information(size("9000", "13500")), information(size("5301", "300")),
            information(size("300", "7201")), information(size("99999999999999999999", "300")),
        ] {
            device.calls = []
            device.job = Fixture.job + unusable
            XCTAssertThrowsError(try scanner.read(settings, cancel: Cancellation()), unusable)
            XCTAssertEqual(
                device.calls, ["GetScannerElementsRequest", "CreateScanJobRequest", "CancelJobRequest"],
                unusable)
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
