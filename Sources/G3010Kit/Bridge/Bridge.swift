import Foundation

struct Bridge: Equatable {
    let host: PrinterHost
    let uuid: UUID

    func run() throws {
        guard geteuid() != 0 else { throw Problem("Run the scanner bridge as the signed-in user.") }
        let service = ScanService(uuid: uuid, loginService: AgentFiles.loginService()) { settings, cancel in
            try WSScanner(host: host).scan(settings, cancel: cancel)
        }
        let listener = try LoopbackServer(hostname: Publication.hostname(uuid), handle: service.handle)
        let publication = try Publication(uuid: uuid, port: listener.port)
        print("AirScan ready on 127.0.0.1:\(listener.port) for \(host). Press Control-C to stop.")
        let stop = Cancellation()
        try withInterrupts(stop) {
            try listener.run(until: stop, check: publication.check, shutdown: service.stop)
        }
    }

    /// The printer that the options name, and the UUID that they or the
    /// printer itself give it. A printer that is reached by its host alone
    /// names none. Finding the printer can take a search of the network.
    static func choose(
        _ args: [String], lookup: PrinterLookup = PrinterLookup()
    ) throws -> (host: PrinterHost, uuid: UUID?) {
        let options = try Options(args, values: Options.printer.union(["--uuid"]))
        let printer = try lookup.select(
            host: options.host, queue: options.queue, named: options["--queue"] != nil)
        let uuid = try options.serviceID?.uuid
        return (printer.host, uuid ?? printer.uuid)
    }

    /// A bridge in a terminal saves nothing, and gets a UUID of its own
    /// where nothing names one.
    static func select(_ args: [String], lookup: PrinterLookup = PrinterLookup()) throws -> Bridge {
        let chosen = try choose(args, lookup: lookup)
        return Bridge(host: chosen.host, uuid: chosen.uuid ?? UUID())
    }
}

extension Bridge {
    static func command(
        _ args: [String], agent: Agent = Agent(), lookup: PrinterLookup = PrinterLookup()
    ) throws {
        guard geteuid() != 0 else { throw Problem("Run g3010 bridge as the signed-in user, without sudo.") }
        // An interrupt must not end this program while an agent that may not
        // get ready is loaded, or before the files it replaced are back. Nor
        // may it end a stop or a removal, whose launchctl is out of reach of
        // Control-C and would go on without the agent's lock.
        let stop = Cancellation()
        switch args {
        case ["start"]:
            try withInterrupts(stop) { try agent.start(cancel: stop) }
            print("AirScan is ready.")
        case ["stop"]:
            try withInterrupts(stop) { try agent.stop() }
            print("Stopped AirScan until the next login or manual start.")
        case ["uninstall"]:
            try withInterrupts(stop) { try agent.uninstall() }
            print("The AirScan login service is absent.")
        case ["doctor"], ["doctor", "--repair"]:
            try Diagnostics.bridge(agent: agent, repair: args.contains("--repair"))
        case ["status"]:
            guard let saved = try agent.files.configuration() else {
                // launchd keeps an agent that it has loaded without its files.
                if try agent.loaded() { throw agent.stray }
                print("AirScan login service not installed.")
                return
            }
            print("Printer: \(saved.host) · \(saved.uuid.uuidString.lowercased())")
            print("Agent: \(try agent.loaded() ? "loaded" : "stopped")")
            print("AirScan: \(Agent.answer(saved.uuid).description)")
        default:
            let options = Array(args.dropFirst())
            switch args.first {
            case "run": try select(options, lookup: lookup).run()
            case "install":
                // The search for the printer can outlast another command
                // that installs one. The agent that is saved is therefore
                // not read here, ahead of the search and of the lock.
                let chosen = try choose(options, lookup: lookup)
                let bridge = try withInterrupts(stop) {
                    try agent.install(host: chosen.host, uuid: chosen.uuid, cancel: stop)
                }
                print("AirScan is ready for \(bridge.host) and will start at login.")
            default: throw Problem(Command.usage)
            }
        }
    }
}
