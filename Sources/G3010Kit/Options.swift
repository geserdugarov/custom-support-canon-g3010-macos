import Foundation

/// Each command declares the flags and value options that it accepts.
struct Options {
    private var values: [String: String] = [:]
    private var flags: Set<String> = []
    static let printer: Set<String> = ["--host", "--ip", "--queue"]

    init(_ args: [String], values allowed: Set<String> = [], flags switches: Set<String> = []) throws {
        var tokens = args.makeIterator()
        while let key = tokens.next() {
            guard values[key] == nil && !flags.contains(key) else { throw Problem("Repeated option \(key).") }
            if switches.contains(key) {
                flags.insert(key)
            } else if allowed.contains(key) {
                guard let value = tokens.next(), !value.isEmpty, !value.hasPrefix("--") else {
                    throw Problem("\(key) needs a value.")
                }
                values[key] = value
            } else {
                throw Problem("Unexpected argument \(key). See g3010 --help.")
            }
        }
        if values["--host"] != nil && values["--ip"] != nil { throw Problem("Choose --host or --ip.") }
    }

    func has(_ flag: String) -> Bool { flags.contains(flag) }
    subscript(_ key: String) -> String? { values[key] }

    var host: PrinterHost? {
        get throws {
            if let ip = values["--ip"] {
                let parsed = try PrinterHost(ip)
                guard parsed.isAddress else { throw Problem("--ip requires a LAN IPv4 address.") }
                return parsed
            }
            return try values["--host"].map(PrinterHost.init)
        }
    }

    /// The UUID as the printer advertises it, with or without separators.
    var serviceID: ServiceID? {
        get throws {
            guard let value = values["--uuid"] else { return nil }
            guard let id = ServiceID(value) else { throw Problem("Expected a valid --uuid.") }
            return id
        }
    }

    var queue: QueueName {
        get throws { try QueueName(values["--queue"] ?? QueueName.defaultName) }
    }
}
