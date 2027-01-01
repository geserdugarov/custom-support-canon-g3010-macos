import Foundation

struct Problem: Error, CustomStringConvertible, Equatable {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Keep user input and Bonjour data out of URI components until validated.
/// Only the G3010's IPv4 LAN transport is supported.
struct PrinterHost: Equatable, Sendable, CustomStringConvertible {
    let description: String
    let isAddress: Bool

    init(_ input: String) throws {
        let name = input.hasSuffix(".") ? String(input.dropLast()) : input
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        if labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
            guard input == name, Self.isLANAddress(name) else {
                throw Problem("Use a private or link-local IPv4 printer address.")
            }
            isAddress = true
        } else {
            guard name.utf8.count <= 253, labels.allSatisfy(Self.isLabel),
                labels.count > 1, labels.last?.lowercased() == "local"
            else { throw Problem("Use a Bonjour hostname such as printer.local or a LAN IPv4 address.") }
            isAddress = false
        }
        description = name.lowercased()
    }

    private static func isLabel(_ part: Substring) -> Bool {
        (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-"
            && part.utf8.allSatisfy { $0.isAlphaNumeric || $0 == 45 }
    }

    static func isLANAddress(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { UInt8($0) }
        guard octets.count == 4, octets.map(String.init).joined(separator: ".") == address else {
            return false
        }
        switch (octets[0], octets[1]) {
        case (10, _), (172, 16...31), (192, 168), (169, 254): return true
        default: return false
        }
    }
}

extension UInt8 {
    fileprivate var isAlphaNumeric: Bool {
        (65...90).contains(self) || (97...122).contains(self) || (48...57).contains(self)
    }
}

struct QueueName: Equatable, Sendable, CustomStringConvertible {
    static let defaultName = "Canon_G3010"
    let description: String
    init(_ name: String = Self.defaultName) throws {
        guard (1...127).contains(name.utf8.count), name.utf8.first?.isAlphaNumeric == true,
            name.utf8.allSatisfy({ $0.isAlphaNumeric || [45, 46, 95].contains($0) })
        else { throw Problem("Use a queue name starting with a letter or digit, e.g. Canon_G3010.") }
        description = name
    }
}

/// The UUID of a printer's Bonjour service. Its value identifies the printer.
/// CUPS finds the service of a device URI by the text instead: its resolver
/// compares the URI's UUID with the TXT record as strings, regardless of case
/// only. A TXT record may omit the separators, so keep the text as it came.
struct ServiceID: Equatable, Sendable {
    let uuid: UUID
    let text: String

    init(_ uuid: UUID) {
        self.uuid = uuid
        text = uuid.uuidString.lowercased()
    }

    /// Nothing but hexadecimal digits and the usual separators reaches a URI.
    init?(_ raw: String) {
        let groups = raw.split(separator: "-", omittingEmptySubsequences: false)
        var digits = groups.joined()
        guard groups.count == 1 || groups.map(\.count) == [8, 4, 4, 4, 12], digits.utf8.count == 32,
            digits.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { return nil }
        for index in [20, 16, 12, 8] {
            digits.insert("-", at: digits.index(digits.startIndex, offsetBy: index))
        }
        guard let uuid = UUID(uuidString: digits) else { return nil }
        self.uuid = uuid
        text = raw
    }
}

struct Printer: Equatable, Sendable {
    static let model = "Canon G3010 series"
    static let serviceType = "_printer._tcp"
    static let serviceURI = "dnssd://Canon%20G3010%20series._printer._tcp.local./"

    let host: PrinterHost
    let id: ServiceID?
    var uuid: UUID? { id?.uuid }

    init(host: PrinterHost, id: ServiceID? = nil) {
        self.host = host
        self.id = id
    }

    init(host: PrinterHost, uuid: UUID) { self.init(host: host, id: ServiceID(uuid)) }

    var printURI: String {
        if let id { return Self.serviceURI + "?uuid=" + id.text }
        return "lpd://\(host)/auto"
    }

    /// The same printer, however the URI spells its UUID.
    func matches(_ uri: String) -> Bool {
        if let id { return Self.serviceID(in: uri)?.uuid == id.uuid }
        return Self.lpdHost(in: uri) == host
    }

    /// Whether CUPS finds this printer under the URI, which takes the UUID
    /// as the printer advertises it.
    func resolves(_ uri: String) -> Bool {
        guard let id else { return matches(uri) }
        return Self.serviceID(in: uri)?.text.lowercased() == id.text.lowercased()
    }

    static func lpdHost(in uri: String) -> PrinterHost? {
        guard uri.hasPrefix("lpd://"), uri.hasSuffix("/auto") else { return nil }
        return try? PrinterHost(String(uri.dropFirst(6).dropLast(5)))
    }

    static func serviceID(in uri: String) -> ServiceID? {
        let prefix = serviceURI + "?uuid="
        guard uri.hasPrefix(prefix) else { return nil }
        return ServiceID(String(uri.dropFirst(prefix.count)))
    }
}
