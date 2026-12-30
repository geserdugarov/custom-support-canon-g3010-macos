import Foundation

struct Bridge {
    let host: PrinterHost
    let uuid: UUID

    func run() throws {
        guard geteuid() != 0 else { throw Problem("Run the scanner bridge as the signed-in user.") }
        let service = ScanService(uuid: uuid) { settings, cancel in
            try WSScanner(host: host).scan(settings, cancel: cancel)
        }
        let listener = try LoopbackServer(hostname: Publication.hostname(uuid), handle: service.handle)
        let publication = try Publication(uuid: uuid, port: listener.port)
        print("AirScan ready on 127.0.0.1:\(listener.port) for \(host). Press Control-C to stop.")
        let stop = Cancellation()
        try withInterrupts({ stop.cancel() }) {
            try listener.run(until: stop, check: publication.check, shutdown: service.stop)
        }
    }

    static func select(_ args: [String]) throws -> Bridge {
        let options = try Options(args, values: Options.printer.union(["--uuid"]))
        let printer = try PrinterLookup().select(host: options.host, queue: options.queue)
        let uuid = try options["--uuid"].map { value in
            guard let id = UUID(uuidString: value) else { throw Problem("Expected a valid --uuid.") }
            return id
        }
        return Bridge(host: printer.host, uuid: uuid ?? printer.uuid ?? UUID())
    }
}
