import Darwin
import Foundation
import dnssd

/// A dedicated loopback A record lets Image Capture resolve the service
/// without pointing it at the Mac's LAN address. Both records are local-only.
final class Publication {
    private let address = Registration()
    private let service = Registration()

    static func hostname(_ uuid: UUID) -> String {
        "g3010-\(uuid.uuidString.prefix(12).lowercased()).local"
    }

    static func txt(_ uuid: UUID, name: String) throws -> Data {
        let formats = ScanFormat.allCases.map(\.mime).joined(separator: ",")
        let pairs = [
            "txtvers=1", "vers=2.0", "rs=eSCL", "ty=\(name)", "product=(\(name))",
            "UUID=\(uuid.uuidString.lowercased())", "pdl=\(formats)",
            "cs=grayscale,color", "is=platen", "duplex=F", "Scan=T",
        ]
        var txt = Data()
        for pair in pairs {
            guard let length = UInt8(exactly: pair.utf8.count) else {
                throw Problem("Bonjour field too long.")
            }
            txt.append(length)
            txt.append(contentsOf: pair.utf8)
        }
        return txt
    }

    init(uuid: UUID, port: UInt16, name: String = Printer.model) throws {
        let host = Self.hostname(uuid) + "."
        let local = kDNSServiceInterfaceIndexLocalOnly
        let txt = try Self.txt(uuid, name: name)
        let result = DNSServiceCreateConnection(&address.ref)
        guard result == 0, let connection = address.ref else {
            throw Problem("Cannot connect to Bonjour (\(result)).")
        }
        var record: DNSRecordRef?
        var loopback = INADDR_LOOPBACK.bigEndian
        let registered = DNSServiceRegisterRecord(
            connection, &record, UInt32(kDNSServiceFlagsUnique), local, host,
            UInt16(kDNSServiceType_A), UInt16(kDNSServiceClass_IN), 4, &loopback, 0,
            { _, _, _, error, context in Registration.result(error, context) }, address.context)
        try address.confirm(registered)

        let published = txt.withUnsafeBytes { bytes in
            DNSServiceRegister(
                &service.ref, UInt32(kDNSServiceFlagsNoAutoRename), local, name, "_uscan._tcp", "local.",
                host, port.bigEndian, UInt16(bytes.count), bytes.baseAddress,
                { _, _, error, _, _, _, context in Registration.result(error, context) }, service.context)
        }
        try service.confirm(published)
    }

    func check() throws {
        try address.pollResult()
        try service.pollResult()
    }
}

private final class Registration {
    var ref: DNSServiceRef?
    private var status: DNSServiceErrorType?
    var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    deinit { if let ref { DNSServiceRefDeallocate(ref) } }

    static func result(_ status: DNSServiceErrorType, _ pointer: UnsafeMutableRawPointer?) {
        if let pointer { Unmanaged<Registration>.fromOpaque(pointer).takeUnretainedValue().status = status }
    }

    func confirm(_ result: DNSServiceErrorType) throws {
        guard result == 0 else { throw Problem("Cannot register AirScan with Bonjour (\(result)).") }
        let deadline = DispatchTime.now() + 5
        while status == nil {
            guard DispatchTime.now() < deadline else { throw Problem("Bonjour registration timed out.") }
            try pollResult(timeout: 100)
        }
    }

    func pollResult(timeout: Int32 = 0) throws {
        guard let ref else { throw Problem("Bonjour registration closed.") }
        var fd = pollfd(fd: DNSServiceRefSockFD(ref), events: Int16(POLLIN), revents: 0)
        let result = poll(&fd, 1, timeout)
        if result == 0 || (result < 0 && errno == EINTR) { return }
        guard result > 0, fd.revents & Int16(POLLIN) != 0, DNSServiceProcessResult(ref) == 0 else {
            throw Problem("Bonjour registration interrupted.")
        }
        if let status, status != 0 {
            throw Problem("Cannot publish AirScan (\(status)). Check for another bridge.")
        }
    }
}
