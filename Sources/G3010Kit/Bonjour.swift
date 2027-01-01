import Darwin
import Foundation
import dnssd

/// Each lookup owns one DNSServiceRef. Callbacks run synchronously inside
/// DNSServiceProcessResult on the polling thread. No run loop is required.
private final class Lookup<Value> {
    var result: Result<Value, Problem>?

    func wait(for ref: DNSServiceRef?, status: DNSServiceErrorType, timeout: TimeInterval) throws -> Value {
        guard status == 0, let ref else { throw Problem("Cannot start Bonjour lookup (\(status)).") }
        defer { DNSServiceRefDeallocate(ref) }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var fd = pollfd(fd: DNSServiceRefSockFD(ref), events: Int16(POLLIN), revents: 0)
        while true {
            if let result { return try result.get() }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw Problem("Bonjour timed out. Check the network or use --host.") }
            let ready = poll(&fd, 1, Int32(ceil(remaining * 1000)))
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { continue }
            guard ready > 0, fd.revents & Int16(POLLIN) != 0, DNSServiceProcessResult(ref) == 0
            else { throw Problem("Bonjour lookup interrupted.") }
        }
    }
}

enum Bonjour {
    static func discover(timeout: TimeInterval = 5) throws -> Printer {
        let lookup = Lookup<Printer>()
        var service: DNSServiceRef?
        let code = DNSServiceResolve(
            &service, 0, 0, Printer.model, Printer.serviceType, "local.",
            { _, _, _, error, _, target, port, size, record, context in
                guard let context else { return }
                let lookup = Unmanaged<Lookup<Printer>>.fromOpaque(context).takeUnretainedValue()
                guard error == 0, let target, let name = String(validatingCString: target) else {
                    lookup.result = .failure(Problem("Cannot resolve the G3010 service (\(error))."))
                    return
                }
                let txt = record.map { Data(bytes: $0, count: Int(size)) } ?? Data()
                do {
                    lookup.result = .success(
                        try Bonjour.device(target: name, port: UInt16(bigEndian: port), txt: txt))
                } catch {
                    lookup.result = .failure(Problem("Unexpected G3010 service. \(error)"))
                }
            }, Unmanaged.passUnretained(lookup).toOpaque())
        return try lookup.wait(for: service, status: code, timeout: timeout)
    }

    static func device(target: String, port: UInt16, txt: Data) throws -> Printer {
        guard port == 515 else { throw Problem("Expected LPD on port 515.") }
        let host = try PrinterHost(target)
        guard !host.isAddress else { throw Problem("Expected a Bonjour hostname.") }
        var data = txt[...]
        // The first entry of a key is the one that counts, also where it has
        // no value. RFC 6763 section 6.4 asks for that, and it is how CUPS
        // reads the record to resolve a queue. A key ends at the first "=" byte.
        var keys: Set<String> = []
        var values: [String: String] = [:]
        while let count = data.first {
            data = data.dropFirst()
            guard data.count >= Int(count) else { throw Problem("Truncated Bonjour TXT record.") }
            let item = data.prefix(Int(count))
            data = data.dropFirst(Int(count))
            let separator = item.firstIndex(of: UInt8(ascii: "="))
            let key = String(decoding: item[..<(separator ?? item.endIndex)], as: UTF8.self).lowercased()
            guard keys.insert(key).inserted, let separator else { continue }
            values[key] = String(decoding: item[item.index(after: separator)...], as: UTF8.self)
        }
        if let queue = values["rp"], !queue.isEmpty && queue != "auto" {
            throw Problem("Expected the auto print queue.")
        }
        let id = values["uuid"].flatMap { ServiceID($0) }
        if values["uuid"] != nil && id == nil { throw Problem("Invalid printer UUID.") }
        return Printer(host: host, id: id)
    }

    /// Resolve again at the start of each scan, then pin that address for all
    /// messages of the job, including cancellation.
    static func address(of host: PrinterHost, timeout: TimeInterval = 5) throws -> PrinterHost {
        if host.isAddress { return host }
        let lookup = Lookup<PrinterHost>()
        var ref: DNSServiceRef?
        let code = DNSServiceGetAddrInfo(
            &ref, 0, 0, UInt32(kDNSServiceProtocol_IPv4), "\(host).",
            { _, flags, _, error, _, address, _, context in
                guard let context else { return }
                let lookup = Unmanaged<Lookup<PrinterHost>>.fromOpaque(context).takeUnretainedValue()
                guard error == 0 else {
                    lookup.result = .failure(Problem("Cannot resolve printer IPv4 address (\(error))."))
                    return
                }
                guard let address, flags & UInt32(kDNSServiceFlagsAdd) != 0,
                    address.pointee.sa_family == AF_INET
                else { return }
                var ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_addr
                }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if let ptr = inet_ntop(AF_INET, &ipv4, &buf, socklen_t(buf.count)),
                    let ip = try? PrinterHost(String(cString: ptr))
                {
                    lookup.result = .success(ip)
                }
            }, Unmanaged.passUnretained(lookup).toOpaque())
        return try lookup.wait(for: ref, status: code, timeout: timeout)
    }
}

struct PrinterLookup {
    var inspect: (QueueName) throws -> QueueInfo? = CUPS.inspect
    var discover: () throws -> Printer = { try Bonjour.discover() }

    /// `named` marks a queue the user chose, as opposed to the default name.
    func select(host: PrinterHost?, queue: QueueName, named: Bool) throws -> Printer {
        if let host { return Printer(host: host) }
        // Scanning also works on machines without a print service.
        if let info = try? inspect(queue) {
            if let host = Printer.lpdHost(in: info.deviceURI) { return Printer(host: host) }
            if let id = Printer.serviceID(in: info.deviceURI) {
                let printer = try discover()
                guard printer.uuid == id.uuid else {
                    throw Problem(
                        "Bonjour found a different printer than \(queue). Verify it or supply --host.")
                }
                return printer
            }
            // A chosen queue has to name its printer. Only the default service
            // without a UUID is the one that Bonjour discovery resolves.
            guard !named || info.deviceURI == Printer.serviceURI else {
                throw Problem(
                    "\(queue) does not point to a G3010 address this tool recognizes. Supply --host.")
            }
        }
        return try discover()
    }
}
