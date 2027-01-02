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

    static func select(_ args: [String], previous: Bridge? = nil) throws -> Bridge {
        let options = try Options(args, values: Options.printer.union(["--uuid"]))
        let printer = try PrinterLookup().select(
            host: options.host, queue: options.queue, named: options["--queue"] != nil)
        let uuid = try options.serviceID?.uuid
        let saved = previous?.host == printer.host ? previous?.uuid : nil
        return Bridge(host: printer.host, uuid: uuid ?? printer.uuid ?? saved ?? UUID())
    }
}

extension Bridge {
    static func command(_ args: [String], agent: Agent = Agent()) throws {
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
                print("AirScan login service not installed.")
                return
            }
            print("Printer: \(saved.host) · \(saved.uuid.uuidString.lowercased())")
            print("Agent: \(try agent.loaded() ? "loaded" : "stopped")")
            print("AirScan: \(Agent.answer(saved.uuid).description)")
        default:
            let options = Array(args.dropFirst())
            switch args.first {
            case "run": try select(options).run()
            case "install":
                let bridge = try select(options, previous: agent.files.configuration())
                try withInterrupts(stop) { try agent.install(bridge, cancel: stop) }
                print("AirScan is ready for \(bridge.host) and will start at login.")
            default: throw Problem(Command.usage)
            }
        }
    }
}
