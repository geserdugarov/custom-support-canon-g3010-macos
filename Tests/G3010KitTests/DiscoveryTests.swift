import XCTest

@testable import G3010Kit

final class DiscoveryTests: XCTestCase {
    func testCanonicalService() throws {
        let uuid = UUID()
        let record = ["rp=auto", "ty=Canon G3010 series", "UUID=\(uuid)"].reduce(into: Data()) {
            $0.append(UInt8($1.utf8.count))
            $0.append(contentsOf: $1.utf8)
        }
        let printer = try Bonjour.device(target: "PIXMA.local.", port: 515, txt: record)
        XCTAssertEqual(printer.host.description, "pixma.local")
        XCTAssertEqual(printer.uuid, uuid)
        let fallback = try Bonjour.device(target: "pixma.local.", port: 515, txt: Data())
        XCTAssertEqual(fallback.printURI, "lpd://pixma.local/auto")
    }

    func testCompactBonjourUUIDRoundTripsThroughCUPS() throws {
        let raw = "00112233445566778899AABBCCDDEEFF"
        let value = "uuid=" + raw
        let txt = Data([UInt8(value.utf8.count)]) + Data(value.utf8)
        let printer = try Bonjour.device(target: "printer.local", port: 515, txt: txt)
        XCTAssertEqual(printer.uuid?.uuidString, "00112233-4455-6677-8899-AABBCCDDEEFF")
        XCTAssertTrue(printer.matches(Printer.serviceURI + "?uuid=" + raw))
        XCTAssertNil(Printer.serviceUUID(String(repeating: "-", count: 32)))
    }

    func testRejectUnexpectedService() throws {
        for record in [Data([5, 6]), Data("\u{6}UUID=x".utf8), Data("\u{5}rp=no".utf8)] {
            XCTAssertThrowsError(try Bonjour.device(target: "pixma.local.", port: 515, txt: record))
        }
        XCTAssertThrowsError(try Bonjour.device(target: "pixma.local.", port: 80, txt: Data()))
        XCTAssertThrowsError(try Bonjour.device(target: "pixma.local/other", port: 515, txt: Data()))
    }

    func testLookupRespectsExplicitHostAndQueueIdentity() throws {
        let name = try QueueName()
        let fixed = try PrinterHost("10.0.2.25")
        let discovered = Printer(host: try PrinterHost("pixma.local"), uuid: UUID())
        var lookup = PrinterLookup(inspect: { _ in throw Problem("No CUPS") }, discover: { discovered })
        XCTAssertEqual(try lookup.select(host: nil, queue: name), discovered)
        XCTAssertEqual(try lookup.select(host: fixed, queue: name).host, fixed)
        func info(_ uri: String) -> QueueInfo {
            QueueInfo(deviceURI: uri, location: "", shared: nil, pendingJobs: nil)
        }
        lookup.inspect = { _ in info("lpd://10.0.2.25/auto") }
        XCTAssertEqual(try lookup.select(host: nil, queue: name).host, fixed)
        lookup.inspect = { _ in info(discovered.printURI) }
        XCTAssertEqual(try lookup.select(host: nil, queue: name), discovered)
        lookup.discover = { Printer(host: fixed, uuid: UUID()) }
        XCTAssertThrowsError(try lookup.select(host: nil, queue: name))
        XCTAssertEqual(try Bonjour.address(of: fixed), fixed)
    }
}
