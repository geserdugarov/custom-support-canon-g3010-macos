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
        XCTAssertEqual(try lookup.select(host: nil, queue: name, named: false), discovered)
        XCTAssertEqual(try lookup.select(host: fixed, queue: name, named: false).host, fixed)
        func info(_ uri: String) -> QueueInfo {
            QueueInfo(deviceURI: uri, location: "", shared: nil, pendingJobs: nil)
        }
        lookup.inspect = { _ in info("lpd://10.0.2.25/auto") }
        XCTAssertEqual(try lookup.select(host: nil, queue: name, named: false).host, fixed)
        lookup.inspect = { _ in info(discovered.printURI) }
        XCTAssertEqual(try lookup.select(host: nil, queue: name, named: false), discovered)
        lookup.discover = { Printer(host: fixed, uuid: UUID()) }
        XCTAssertThrowsError(try lookup.select(host: nil, queue: name, named: false))
        XCTAssertEqual(try Bonjour.address(of: fixed), fixed)
    }

    func testNamedQueueHasToIdentifyItsPrinter() throws {
        let office = try QueueName("Office")
        let other = Printer(host: try PrinterHost("other.local"), uuid: UUID())
        func info(_ uri: String) -> QueueInfo {
            QueueInfo(deviceURI: uri, location: "", shared: nil, pendingJobs: nil)
        }
        var lookup = PrinterLookup(inspect: { _ in nil }, discover: { other })
        for uri in ["ipp://office.local/ipp/print", "lpd://office.local/print", ""] {
            lookup.inspect = { _ in info(uri) }
            XCTAssertThrowsError(try lookup.select(host: nil, queue: office, named: true), uri) {
                XCTAssertFalse("\($0)".contains("office.local"))
            }
            // The default queue name is not a choice of printer.
            XCTAssertEqual(try lookup.select(host: nil, queue: office, named: false), other)
        }
        let fixed = try PrinterHost("office.local")
        XCTAssertEqual(try lookup.select(host: fixed, queue: office, named: true).host, fixed)
        lookup.inspect = { _ in info("lpd://office.local/auto") }
        XCTAssertEqual(try lookup.select(host: nil, queue: office, named: true).host, fixed)
        // Discovery resolves exactly the default service that this URI names.
        lookup.inspect = { _ in info(Printer.serviceURI) }
        XCTAssertEqual(try lookup.select(host: nil, queue: office, named: true), other)
        // A missing queue or scheduler still leaves scanning to Bonjour.
        lookup.inspect = { _ in nil }
        XCTAssertEqual(try lookup.select(host: nil, queue: office, named: true), other)
        lookup.inspect = { _ in throw Problem("No CUPS") }
        XCTAssertEqual(try lookup.select(host: nil, queue: office, named: true), other)
    }
}
