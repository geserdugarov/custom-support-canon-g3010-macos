import ImageIO
import XCTest

@testable import G3010Kit

extension ScanFixtures {
    static func ticket(_ fields: String) -> Data {
        Data(
            """
            <scan:ScanSettings xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03"
                               xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">
            <pwg:Version>2.0</pwg:Version>\(fields)</scan:ScanSettings>
            """.utf8)
    }

    static let post = BridgeRequest(
        method: "POST", path: "/eSCL/ScanJobs",
        body: ticket(
            """
            <pwg:InputSource>Platen</pwg:InputSource>
            <scan:ColorMode>Grayscale8</scan:ColorMode>
            <scan:XResolution>150</scan:XResolution><scan:YResolution>150</scan:YResolution>
            <pwg:DocumentFormat>image/png</pwg:DocumentFormat>
            <pwg:ScanRegions><pwg:ScanRegion>
              <pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>
              <pwg:XOffset>5</pwg:XOffset><pwg:YOffset>7</pwg:YOffset>
              <pwg:Width>1200</pwg:Width><pwg:Height>1800</pwg:Height>
            </pwg:ScanRegion></pwg:ScanRegions>
            """))
}

private final class Clock: @unchecked Sendable { var value: TimeInterval = 0 }

final class ServiceTests: XCTestCase {
    private let status = BridgeRequest(method: "GET", path: "/eSCL/ScannerStatus")

    func testSettingsUseExplicitUnitsAndHandlePixelCrops() throws {
        let explicit = try ESCL.settings(ScanFixtures.post.body)
        XCTAssertEqual(
            explicit,
            try ScanSettings(
                dpi: 150, color: .gray, format: .png,
                region: ScanRegion(x: 5, y: 7, width: 1200, height: 1800)))
        let pixels = ScanFixtures.ticket(
            """
            <scan:XResolution>600</scan:XResolution>
            <pwg:ScanRegions><pwg:ScanRegion><pwg:Width>1200</pwg:Width><pwg:Height>1800</pwg:Height>
            </pwg:ScanRegion></pwg:ScanRegions><scan:DocumentFormatExt>application/pdf</scan:DocumentFormatExt>
            """)
        XCTAssertEqual(
            try ESCL.settings(pixels),
            try ScanSettings(
                dpi: 600, format: .pdf, region: ScanRegion(width: 1200, height: 1800, unitsPerInch: 600)))
        let overview = ScanFixtures.ticket(
            """
            <scan:XResolution>150</scan:XResolution>
            <pwg:ScanRegion><pwg:XOffset>3</pwg:XOffset><pwg:Width>1272</pwg:Width>
            <pwg:Height>1754</pwg:Height></pwg:ScanRegion>
            """)
        XCTAssertEqual(
            try ESCL.settings(overview).region,
            ScanRegion(x: 3, width: 1272, height: 1754, unitsPerInch: 150))
    }

    func testRegionUnitsThatAreGivenAreReadWhole() throws {
        // The same rectangle is 1200 × 1800 pixels at 600 dpi, or units of
        // 1/300 inch, which are twice as long each way. Units that are
        // left out are pixels. Units that are given have to be one of the
        // two names, alone or behind one prefix.
        func region(_ units: String?) throws -> ScanRegion {
            let field = units.map { "<pwg:ContentRegionUnits>\($0)</pwg:ContentRegionUnits>" } ?? ""
            return try ESCL.settings(
                ScanFixtures.ticket(
                    """
                    <scan:XResolution>600</scan:XResolution>
                    <pwg:ScanRegion>\(field)<pwg:Width>1200</pwg:Width><pwg:Height>1800</pwg:Height>
                    </pwg:ScanRegion>
                    """)
            ).region
        }
        let pixels = ScanRegion(width: 1200, height: 1800, unitsPerInch: 600)
        let units = ScanRegion(width: 1200, height: 1800)
        XCTAssertEqual(try region(nil), pixels)
        // A prefix starts with a letter or an underscore, and goes on with
        // letters, digits, hyphens, underscores and periods.
        for stated in [
            "Pixels", "escl:Pixels", "scan:Pixels", " escl:Pixels\n", "e-s_c.l2:Pixels", "_:Pixels",
            "_1:Pixels",
            "E:Pixels", "a.:Pixels", "a-:Pixels",
        ] {
            XCTAssertEqual(try region(stated), pixels, stated)
        }
        for stated in [
            "ThreeHundredthsOfInches", "escl:ThreeHundredthsOfInches", "pwg:ThreeHundredthsOfInches",
            "_x-1.2:ThreeHundredthsOfInches",
        ] {
            XCTAssertEqual(try region(stated), units, stated)
        }
        // A value that holds no name is not a region without units, and one
        // that ends with a name is not that name.
        let malformed = [
            "", " ", ":", "::", "escl:", ":Pixels", "escl:Pixels:", "escl::Pixels", "a:b:Pixels",
            "a:b:ThreeHundredthsOfInches", ":ThreeHundredthsOfInches", "ThreeHundredthsOfInches:",
            "es cl:Pixels", "escl: Pixels", "escl:Pixels escl:Pixels", "é:Pixels", "escl:pixels", "Inches",
            "escl:Other",
            // What starts with a digit, a hyphen or a period is no prefix.
            "123:Pixels", ".:Pixels", "-:ThreeHundredthsOfInches", "1a:Pixels", "-a:Pixels", ".a:Pixels",
            "2escl:ThreeHundredthsOfInches", "-_:Pixels", "..:Pixels",
        ]
        for stated in malformed {
            XCTAssertThrowsError(try region(stated), "\"\(stated)\"") {
                XCTAssertEqual($0 as? Problem, ESCL.invalid, "\"\(stated)\"")
            }
        }
    }

    func testOddPixelRegionsAt600DpiKeepTheirEdgesUpToTheBedBoundary() throws {
        func region(width: Int) -> Data {
            ScanFixtures.ticket(
                """
                <scan:XResolution>600</scan:XResolution>
                <pwg:ScanRegion>
                  <pwg:ContentRegionUnits>escl:Pixels</pwg:ContentRegionUnits>
                  <pwg:XOffset>1</pwg:XOffset><pwg:YOffset>3</pwg:YOffset>
                  <pwg:Width>\(width)</pwg:Width><pwg:Height>7013</pwg:Height>
                </pwg:ScanRegion>
                """)
        }
        let exact = try ESCL.settings(region(width: 5101)).region
        XCTAssertEqual(exact, ScanRegion(x: 1, y: 3, width: 5101, height: 7013, unitsPerInch: 600))
        XCTAssertEqual(
            try exact.wsd(on: Platen(width: 8500, height: 11680)),
            ScanRegion(x: 2, y: 5, width: 8498, height: 11675, unitsPerInch: 1000))
        XCTAssertThrowsError(try ESCL.settings(region(width: 5102)))
    }

    func testBedRoundedToWholePixelsAt150DpiKeepsItsLastPixel() throws {
        // The 2551 unit bed is 1275.5 pixels wide at 150 dpi, and 1754 long.
        func region(_ x: Int, _ width: Int, _ height: Int = 1754, dpi: Int = 150, units: String = "") throws
            -> ScanRegion
        {
            try ESCL.settings(
                ScanFixtures.ticket(
                    """
                    <scan:XResolution>\(dpi)</scan:XResolution>
                    <pwg:ScanRegion>\(units)<pwg:XOffset>\(x)</pwg:XOffset>
                    <pwg:Width>\(width)</pwg:Width><pwg:Height>\(height)</pwg:Height></pwg:ScanRegion>
                    """)
            ).region
        }
        func grid(x: Int = 0, _ width: Int, _ height: Int = 1754) -> ScanRegion {
            ScanRegion(x: x, width: width, height: height, unitsPerInch: 150)
        }
        let pixels = "<pwg:ContentRegionUnits>escl:Pixels</pwg:ContentRegionUnits>"
        for units in ["", pixels] {
            // The selection stays in pixels, with the one that holds the edge.
            XCTAssertEqual(try region(0, 1276, units: units), grid(1276))
            XCTAssertEqual(try region(0, 1275, units: units), grid(1275))
            XCTAssertEqual(try region(3, 1273, units: units), grid(x: 3, 1273))
            XCTAssertEqual(try region(1275, 1, 1, units: units), grid(x: 1275, 1, 1))
            // A whole pixel more is beyond the bed, on either axis.
            XCTAssertThrowsError(try region(0, 1277, units: units))
            XCTAssertThrowsError(try region(1, 1276, units: units))
            XCTAssertThrowsError(try region(1276, 1, units: units))
            XCTAssertThrowsError(try region(0, 1276, 1755, units: units))
        }
        // The bed is a whole number of pixels and of units everywhere else.
        XCTAssertThrowsError(try region(0, 2552, 3508, dpi: 300))
        XCTAssertThrowsError(try region(0, 5103, 7016, dpi: 600))
        let units = "<pwg:ContentRegionUnits>escl:ThreeHundredthsOfInches</pwg:ContentRegionUnits>"
        XCTAssertEqual(try region(0, 2551, 3508, units: units), Paper.full.region)
        XCTAssertThrowsError(try region(0, 2552, 3508, units: units))
        // The ticket reaches the far edge of that pixel, 8507 mils from the
        // origin, on a scanner whose bed does.
        func mils(_ width: Int, _ height: Int) -> ScanRegion {
            ScanRegion(width: width, height: height, unitsPerInch: 1000)
        }
        let whole = try region(0, 1276)
        XCTAssertEqual(try whole.wsd(on: Platen(width: 8600, height: 11700)), mils(8507, 11693))
        XCTAssertEqual(try whole.wsd(on: Platen(width: 8504, height: 11693)), mils(8504, 11693))
        XCTAssertEqual(try whole.wsd(on: Platen(width: 8500, height: 11680)), mils(8500, 11680))
        XCTAssertEqual(try region(1275, 1, 1).wsd(on: Platen(width: 8600, height: 11700)).width, 7)
        XCTAssertThrowsError(try region(1275, 1, 1).wsd(on: Platen(width: 8500, height: 11680)))
        // The same edges in either unit are the same ticket.
        XCTAssertEqual(
            try region(3, 1272).wsd(on: Platen(width: 8500, height: 11680)),
            try region(6, 2544, 3508, units: units).wsd(on: Platen(width: 8500, height: 11680)))
        // Without a scanner the converter finds the bed 1276 pixels wide.
        let settings = try ScanSettings(dpi: 150, format: .png, region: whole)
        let page = try ScanImage.convert(ScanFixtures.sample(width: 1276, height: 1754), settings: settings)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual([image.width, image.height], [1276, 1754])
    }

    func testTicketWithBothRegionRepresentationsNeverScans() throws {
        func region(_ width: Int, _ height: Int) -> String {
            "<pwg:ScanRegion><pwg:Width>\(width)</pwg:Width><pwg:Height>\(height)</pwg:Height></pwg:ScanRegion>"
        }
        func wrapped(_ width: Int, _ height: Int) -> String {
            "<pwg:ScanRegions>\(region(width, height))</pwg:ScanRegions>"
        }
        let size = ScanRegion(width: 600, height: 300)
        XCTAssertEqual(try ESCL.settings(ScanFixtures.ticket(region(600, 300))).region, size)
        XCTAssertEqual(try ESCL.settings(ScanFixtures.ticket(wrapped(600, 300))).region, size)
        // The scanner would take one rectangle and the client mean the other.
        let service = ScanService(uuid: UUID()) { _, _ in
            XCTFail("Unexpected scan")
            return Data()
        }
        for fields in [
            wrapped(600, 300) + region(300, 600), region(300, 600) + wrapped(600, 300),
            wrapped(600, 300) + region(600, 300), "<pwg:ScanRegions/>" + region(600, 300),
            wrapped(600, 300) + "<pwg:ScanRegion/>", wrapped(600, 300) + wrapped(600, 300),
            region(600, 300) + region(600, 300),
        ] {
            let request = BridgeRequest(
                method: "POST", path: "/eSCL/ScanJobs", body: ScanFixtures.ticket(fields))
            XCTAssertEqual(service.handle(request).status, 400, fields)
        }
    }

    func testInvalidTicketsNeverScan() throws {
        let service = ScanService(uuid: UUID()) { _, _ in
            XCTFail("Unexpected scan")
            return Data()
        }
        for fields in [
            "<scan:XResolution>300.1</scan:XResolution>",
            "<scan:YResolution>600</scan:YResolution>",
            "<scan:ColorMode>RGB24</scan:ColorMode><scan:ColorMode>RGB24</scan:ColorMode>",
            "<pwg:InputSource>Feeder</pwg:InputSource>",
            "<pwg:DocumentFormat>application/zip</pwg:DocumentFormat>",
            "<scan:Duplex>true</scan:Duplex>",
            "<pwg:ScanRegions><pwg:ScanRegion/><pwg:ScanRegion/></pwg:ScanRegions>",
            "<pwg:ScanRegion><pwg:Width>1</pwg:Width><pwg:Height>9223372036854775807</pwg:Height></pwg:ScanRegion>",
            "<pwg:ScanRegion><pwg:Width>2000</pwg:Width><pwg:Height>4000</pwg:Height></pwg:ScanRegion>",
            "<pwg:ScanRegion><pwg:ContentRegionUnits>123:Pixels</pwg:ContentRegionUnits>"
                + "<pwg:Width>600</pwg:Width><pwg:Height>300</pwg:Height></pwg:ScanRegion>",
            "<pwg:ScanRegion><pwg:ContentRegionUnits>-:ThreeHundredthsOfInches</pwg:ContentRegionUnits>"
                + "<pwg:Width>600</pwg:Width><pwg:Height>300</pwg:Height></pwg:ScanRegion>",
        ] {
            let request = BridgeRequest(
                method: "POST", path: "/eSCL/ScanJobs", body: ScanFixtures.ticket(fields))
            XCTAssertEqual(service.handle(request).status, 400, fields)
        }
        XCTAssertThrowsError(try ESCL.settings(Data("<anything/>".utf8)))
    }

    func testCapabilitiesAndSingleUseJob() throws {
        let uuid = UUID()
        let service = ScanService(uuid: uuid) { settings, _ in
            XCTAssertEqual(settings.color, .gray)
            return Data([0, 1, 2])
        }
        let capabilities = BridgeRequest(method: "GET", path: "/eSCL/ScannerCapabilities")
        let reply = service.handle(capabilities)
        let xml = try Element.parse(reply.data)
        XCTAssertEqual(xml["UUID"]?.text, uuid.uuidString.lowercased())
        // Only the login service names the user that it runs for, in the
        // reply that tells a command whether the agent is ready.
        XCTAssertNil(reply.loginService)
        XCTAssertFalse(String(decoding: reply.headers, as: UTF8.self).contains("G3010-Login-Service"))
        let agent = ScanService(uuid: uuid, loginService: 501) { _, _ in Data() }
        let named = agent.handle(capabilities)
        XCTAssertEqual(named.data, reply.data)
        XCTAssertTrue(
            String(decoding: named.headers, as: UTF8.self).contains("\r\nG3010-Login-Service: 501\r\n"))
        XCTAssertNil(agent.handle(status).loginService)
        XCTAssertEqual(xml["Platen"]?["PlatenInputCaps"]?["MaxHeight"]?.text, "3508")
        let job = service.handle(ScanFixtures.post)
        XCTAssertEqual(job.status, 201)
        let path = try XCTUnwrap(job.location)
        let next = BridgeRequest(method: "GET", path: path + "/NextDocument")
        let image = service.handle(next)
        XCTAssertEqual(image.contentType, "image/png")
        XCTAssertEqual(image.data, Data([0, 1, 2]))
        XCTAssertEqual(service.handle(next).status, 404)
        let jobs = try Element.parse(service.handle(status).data).required("Jobs")
        XCTAssertEqual(jobs["JobInfo"]?["JobState"]?.text, "Completed")
        XCTAssertEqual(jobs["JobInfo"]?["ImagesCompleted"]?.text, "1")
        XCTAssertEqual(service.handle(BridgeRequest(method: "DELETE", path: path)).status, 200)
        XCTAssertEqual(service.handle(next).status, 404)
    }

    func testStatusAndCancelDuringScan() throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let service = ScanService(uuid: UUID()) { settings, cancellation in
            if settings.format == .jpeg { return Data([1]) }
            started.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            try cancellation.check()
            return Data([1])
        }
        let first = BridgeRequest(method: "POST", path: "/eSCL/ScanJobs", body: ScanFixtures.ticket(""))
        let completed = try XCTUnwrap(service.handle(first).location)
        let consumed = BridgeRequest(method: "GET", path: completed + "/NextDocument")
        XCTAssertEqual(service.handle(consumed).status, 200)
        let pending = try XCTUnwrap(service.handle(first).location)
        let queued = BridgeRequest(method: "GET", path: pending + "/NextDocument")
        let path = try XCTUnwrap(service.handle(ScanFixtures.post).location)
        let next = BridgeRequest(method: "GET", path: path + "/NextDocument")
        DispatchQueue.global().async {
            XCTAssertEqual(service.handle(next).status, 404)
            finished.signal()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(service.handle(next).status, 503)
        XCTAssertEqual(service.handle(queued).status, 503)
        XCTAssertEqual(service.handle(consumed).status, 404)
        XCTAssertEqual(try Element.parse(service.handle(status).data)["State"]?.text, "Processing")
        XCTAssertEqual(service.handle(BridgeRequest(method: "DELETE", path: path)).status, 200)
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(try Element.parse(service.handle(status).data)["State"]?.text, "Idle")
        XCTAssertEqual(service.handle(queued).status, 200)
    }

    func testJobOutlivesTheRetryIntervalOfItsLastRequest() throws {
        let time = Clock()
        let service = ScanService(uuid: UUID(), now: { time.value }, scan: { _, _ in throw ScannerBusy() })
        let path = try XCTUnwrap(service.handle(ScanFixtures.post).location)
        let next = BridgeRequest(method: "GET", path: path + "/NextDocument")
        // The reply at 299 seconds asks the client to come back in two.
        for moment in [299, 301, 600] as [TimeInterval] {
            time.value = moment
            XCTAssertEqual(service.handle(next).status, 503, "\(moment)")
        }
        // Status polls do not count as use of a job.
        time.value = 750
        let jobs = try Element.parse(service.handle(status).data).required("Jobs")
        XCTAssertEqual(jobs["JobInfo"]?["Age"]?.text, "750")
        time.value = 901
        XCTAssertEqual(service.handle(next).status, 404)
    }

    func testBoundPendingJobsExpireAndStop() throws {
        let time = Clock()
        let service = ScanService(
            uuid: UUID(), now: { time.value }, scan: { _, _ in throw Problem("unavailable") })
        for _ in 1...16 { XCTAssertEqual(service.handle(ScanFixtures.post).status, 201) }
        XCTAssertEqual(service.handle(ScanFixtures.post).status, 503)
        time.value = 301
        let path = try XCTUnwrap(service.handle(ScanFixtures.post).location)
        let next = BridgeRequest(method: "GET", path: path + "/NextDocument")
        XCTAssertEqual(service.handle(next).status, 409)
        XCTAssertEqual(service.handle(next).status, 409)
        service.stop()
        XCTAssertEqual(service.handle(ScanFixtures.post).status, 503)
    }
}
