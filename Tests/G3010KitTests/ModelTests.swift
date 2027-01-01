import XCTest

@testable import G3010Kit

final class ModelTests: XCTestCase {
    func testHostValidation() throws {
        for host in ["10.0.0.31", "172.16.12.2", "172.31.2.4", "192.168.5.103", "169.254.19.1"] {
            XCTAssertTrue(try PrinterHost(host).isAddress)
        }
        XCTAssertEqual(try PrinterHost("PIXMA-1.LOCAL.").description, "pixma-1.local")
        for bad in [
            "", ".", "a..local", ".local", "a.local..", "-v", "-p.local", "a-.local", "a@p.local",
            "http://printer.local", "a/b.local", "a.local:80", "aa\n.local", "é.local", "127.0.0.1",
            "192.168.08.1", "192.168.1.1.", "172.32.0.1", "10.2.3.256", "10.2.3",
            "8.8.8.8", "1.2.3.4.example.org", String(repeating: "a", count: 64) + ".local",
        ] {
            XCTAssertThrowsError(try PrinterHost(bad), bad)
        }
    }

    func testQueueAndTransport() throws {
        XCTAssertEqual(try QueueName().description, "Canon_G3010")
        for bad in ["-x", "Office printer", "x/y", "x\t", ".", "", String(repeating: "a", count: 128)] {
            XCTAssertThrowsError(try QueueName(bad))
        }
        let host = try PrinterHost("test.local.")
        XCTAssertEqual(Printer.lpdHost(in: Printer(host: host).printURI), host)
        XCTAssertNil(Printer.lpdHost(in: "lpd://printer.local/admin"))
        let uuid = UUID()
        XCTAssertEqual(Printer.serviceID(in: Printer(host: host, uuid: uuid).printURI)?.uuid, uuid)
        XCTAssertNil(Printer.serviceID(in: "dnssd://other/?uuid=\(uuid)"))
    }

    func testPhysicalBoundsAndRounding() throws {
        let bed = Platen(width: 8500, height: 11680)
        func mils(x: Int = 0, y: Int = 0, _ width: Int, _ height: Int) -> ScanRegion {
            ScanRegion(x: x, y: y, width: width, height: height, unitsPerInch: 1000)
        }
        XCTAssertEqual(try Paper.full.region.wsd(on: bed), mils(8500, 11680))
        XCTAssertEqual(try Paper.a4.region.wsd(on: bed), mils(8267, 11680))
        XCTAssertEqual(try Paper.letter.region.wsd(on: bed), mils(8500, 11000))
        let crop = ScanRegion(x: 1, y: 30, width: 10, height: 150)
        XCTAssertEqual(try crop.wsd(on: bed), mils(x: 3, y: 100, 34, 500))
        XCTAssertThrowsError(try crop.wsd(on: Platen(width: 8500, height: 11680, minWidth: 100)))
        XCTAssertThrowsError(try ScanRegion(x: 2550, width: 1, height: 1).wsd(on: bed))
        // The glass ends in the middle of a pixel at 150 dpi. A scan at that
        // resolution takes the pixel whole, as far as the scanner's bed goes.
        let wide = Platen(width: 8600, height: 11700)
        XCTAssertEqual(try Paper.full.region.wsd(on: wide, dpi: 150), mils(8507, 11693))
        XCTAssertEqual(
            try Paper.full.region.wsd(on: Platen(width: 8504, height: 11693), dpi: 150).width, 8504)
        XCTAssertEqual(try Paper.full.region.wsd(on: bed, dpi: 150), mils(8500, 11680))
        XCTAssertEqual(
            try ScanRegion(x: 100, width: 2451, height: 3508).wsd(on: wide, dpi: 150),
            mils(x: 333, 8174, 11693))
        // At the other resolutions it ends with a pixel, and so do the edges
        // of any other selection.
        for dpi in [300, 600] {
            XCTAssertEqual(try Paper.full.region.wsd(on: wide, dpi: dpi), mils(8503, 11693))
        }
        XCTAssertEqual(try Paper.full.region.wsd(on: wide), mils(8503, 11693))
        XCTAssertEqual(try ScanRegion(width: 2549, height: 3507).wsd(on: wide, dpi: 150), mils(8497, 11690))
        XCTAssertEqual(try Paper.a4.region.wsd(on: wide, dpi: 150), mils(8267, 11693))
        XCTAssertThrowsError(try ScanSettings(region: ScanRegion(x: Int.max, width: 1, height: 5)))
        XCTAssertThrowsError(try ScanSettings(region: ScanRegion(width: -1, height: 0)))
        XCTAssertThrowsError(try ScanSettings(dpi: 1200))
        XCTAssertEqual(try ScanSettings().region, Paper.a4.region)
        XCTAssertEqual(ScanFormat(extension: "JPG"), .jpeg)
        XCTAssertEqual(ScanFormat(extension: "tif"), .tiff)
    }

    func testClippingToTheBedTakesNoMoreThanAnUnscannedStrip() throws {
        let bed = Platen(width: 8500, height: 11680)
        func strip(y: Int, height: Int) -> ScanRegion { ScanRegion(y: y, width: 100, height: height) }
        // Five pixels at the end of the nominal glass are 16 mils. The bed
        // holds 3 of them, which is one pixel.
        XCTAssertThrowsError(try strip(y: 3503, height: 5).wsd(on: bed))
        // A short selection can lose an eighth: 13 of 226 mils, not of 93.
        XCTAssertEqual(
            try strip(y: 3440, height: 68).wsd(on: bed),
            ScanRegion(y: 11467, width: 333, height: 213, unitsPerInch: 1000))
        XCTAssertThrowsError(try strip(y: 3480, height: 28).wsd(on: bed))
        // A4 is 8267 × 11693 mils and can lose a quarter inch on each axis.
        XCTAssertNoThrow(try Paper.a4.region.wsd(on: Platen(width: 8017, height: 11443)))
        XCTAssertThrowsError(try Paper.a4.region.wsd(on: Platen(width: 8017, height: 11442)))
        XCTAssertThrowsError(try Paper.a4.region.wsd(on: Platen(width: 8016, height: 11443)))
        // Three units at the end of the glass are 10 mils, up to 8503. At
        // 150 dpi the ticket goes on to the end of that pixel, at 8507. What
        // a shorter bed leaves out of those 4 mils is not taken from the
        // selection, which lies on a bed of 8504 mils whole.
        let edge = ScanRegion(x: 2548, width: 3, height: 3508)
        for (width, kept) in [(8600, 14), (8504, 11), (8503, 10), (8502, 9)] {
            XCTAssertEqual(
                try edge.wsd(on: Platen(width: width, height: 11693), dpi: 150),
                ScanRegion(x: 8493, width: kept, height: 11693, unitsPerInch: 1000), "\(width)")
        }
        // A bed that ends before the selection does still takes part of it.
        XCTAssertThrowsError(try edge.wsd(on: Platen(width: 8501, height: 11693), dpi: 150))
    }

    func testPlatenMinimumAppliesToTheInputMediaAndNotTheSelection() throws {
        // The smallest document is one inch square. A smaller selection is
        // fine where its far edges are that far from the origin of the bed.
        let bed = Platen(width: 8500, height: 11680, minWidth: 1000, minHeight: 1000)
        XCTAssertEqual(
            try ScanRegion(x: 270, y: 270, width: 30, height: 30).wsd(on: bed),
            ScanRegion(x: 900, y: 900, width: 100, height: 100, unitsPerInch: 1000))
        XCTAssertNoThrow(try ScanRegion(width: 300, height: 300).wsd(on: bed))
        // Each axis of the media is checked on its own.
        XCTAssertThrowsError(try ScanRegion(x: 269, y: 270, width: 30, height: 30).wsd(on: bed))
        XCTAssertThrowsError(try ScanRegion(x: 270, y: 269, width: 30, height: 30).wsd(on: bed))
        XCTAssertThrowsError(try ScanRegion(width: 299, height: 300).wsd(on: bed))
    }
}
