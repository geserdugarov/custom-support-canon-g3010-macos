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
        XCTAssertEqual(printer.printURI, Printer.serviceURI + "?uuid=\(uuid)")
        let fallback = try Bonjour.device(target: "pixma.local.", port: 515, txt: Data())
        XCTAssertEqual(fallback.printURI, "lpd://pixma.local/auto")
    }

    func testCompactBonjourUUIDReachesCUPSAsAdvertised() throws {
        let raw = "00112233445566778899AABBCCDDEEFF"
        let value = "uuid=" + raw
        let txt = Data([UInt8(value.utf8.count)]) + Data(value.utf8)
        let printer = try Bonjour.device(target: "printer.local", port: 515, txt: txt)
        XCTAssertEqual(printer.uuid?.uuidString, "00112233-4455-6677-8899-AABBCCDDEEFF")
        // CUPS compares the UUID of the URI with the TXT record as text.
        XCTAssertEqual(printer.printURI, Printer.serviceURI + "?uuid=" + raw)
        XCTAssertTrue(printer.resolves(printer.printURI))
        XCTAssertTrue(printer.resolves(Printer.serviceURI + "?uuid=" + raw.lowercased()))
        // With separators the URI names the same printer, which CUPS does
        // not find under it.
        let separated = Printer.serviceURI + "?uuid=00112233-4455-6677-8899-aabbccddeeff"
        XCTAssertTrue(printer.matches(separated))
        XCTAssertFalse(printer.resolves(separated))
        let other = try XCTUnwrap(ServiceID("00112233-4455-6677-8899-aabbccddeeff"))
        let hyphenated = Printer(host: printer.host, id: other)
        XCTAssertEqual(hyphenated.printURI, separated)
        XCTAssertTrue(hyphenated.resolves(Printer.serviceURI + "?uuid=" + other.text.uppercased()))
        XCTAssertTrue(hyphenated.matches(printer.printURI))
        XCTAssertFalse(hyphenated.resolves(printer.printURI))
        // The queue of either spelling selects the printer that Bonjour finds.
        let queue = try QueueName()
        for uri in [printer.printURI, separated] {
            let info = QueueInfo(deviceURI: uri, location: QueueInfo.marker, shared: false, pendingJobs: 0)
            XCTAssertTrue(info.managed)
            let lookup = PrinterLookup(inspect: { _ in info }, discover: { printer })
            XCTAssertEqual(try lookup.select(host: nil, queue: queue, named: true), printer)
        }
        // A UUID that the tool makes up is written the usual way.
        let made = UUID()
        XCTAssertEqual(ServiceID(made).text, made.uuidString.lowercased())
        XCTAssertEqual(ServiceID(made.uuidString)?.uuid, made)
        // Nothing else gets into a URI.
        for bad in [
            String(repeating: "-", count: 32), raw + "0", String(raw.dropLast()),
            String(raw.dropLast()) + "g",
            "0011223-34455-6677-8899-AABBCCDDEEFF", "00112233-4455-6677-8899AABBCCDDEEFF0",
            "00112233-4455-6677-8899-AABBCCDDEEFF-", raw + "&x=1", "{" + other.text + "}", " " + raw, "",
            "００１１２２３３445566778899AABBCCDDEEFF",
        ] {
            XCTAssertNil(ServiceID(bad), bad)
            XCTAssertNil(Printer.serviceID(in: Printer.serviceURI + "?uuid=" + bad), bad)
        }
        XCTAssertEqual(try Options(["--uuid", raw], values: ["--uuid"]).serviceID, printer.id)
        XCTAssertThrowsError(try Options(["--uuid", raw + "0"], values: ["--uuid"]).serviceID)
    }

    func testFirstEntryOfATXTKeyCountsAsItDoesForCUPS() throws {
        func device(_ items: [String]) throws -> Printer {
            let record = items.reduce(into: Data()) {
                $0.append(UInt8($1.utf8.count))
                $0.append(contentsOf: $1.utf8)
            }
            return try Bonjour.device(target: "pixma.local.", port: 515, txt: record)
        }
        let (first, second) = (UUID(), UUID())
        // CUPS resolves a queue by the first UUID and the first remote queue
        // of the record, whatever the case of the key.
        let printer = try device(["UUID=\(first)", "rp=auto", "uuid=\(second)", "RP=other", "Uuid=x"])
        XCTAssertEqual(printer.uuid, first)
        XCTAssertTrue(printer.resolves(printer.printURI))
        XCTAssertEqual(try device(["rp=", "rp=other", "uuid=\(second)", "UUID=\(first)"]).uuid, second)
        // A later entry does not make up for the first one.
        XCTAssertThrowsError(try device(["uuid=x", "UUID=\(first)"]))
        XCTAssertThrowsError(try device(["rp=other", "rp=auto", "UUID=\(first)"]))
        // A key without a value is an entry as well. CUPS finds no UUID and
        // no queue after it, and resolves the URI without either.
        let bare = try device(["UUID", "uuid=\(first)", "rp", "rp=other"])
        XCTAssertNil(bare.id)
        XCTAssertEqual(bare.printURI, "lpd://pixma.local/auto")
        // The key ends with the first "=" byte, also before a combining mark.
        XCTAssertThrowsError(try device(["uuid=\u{338}\(first)"]))
        XCTAssertEqual(try device(["uuid\u{338}=x", "UUID=\(first)"]).uuid, first)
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
