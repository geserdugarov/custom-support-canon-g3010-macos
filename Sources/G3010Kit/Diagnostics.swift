import Foundation

enum Diagnostics {
    private static var architecture: String {
        #if arch(arm64)
            "arm64"
        #elseif arch(x86_64)
            "x86_64"
        #else
            "unknown"
        #endif
    }

    static func describe(_ name: QueueName, _ info: QueueInfo?) -> String {
        guard let info else { return "Queue \(name) is absent." }
        guard info.managed else { return "Queue \(name) is managed by another setup." }
        let sharing = info.shared.map { $0 ? "ON" : "off" } ?? "unknown"
        let jobs = info.pendingJobs.map(String.init) ?? "unknown"
        return "Queue \(name) → \(info.deviceURI) · sharing \(sharing) · pending jobs \(jobs)"
    }

    static func run(_ args: [String]) throws {
        let options = try Options(args, values: Options.printer, flags: ["--offline"])
        let host = try options.host
        let name = try options.queue
        let offline = options.has("--offline")
        guard !offline || host == nil else { throw Problem("Choose --offline or a printer address.") }

        print(
            "g3010 \(Command.version) · \(ProcessInfo.processInfo.operatingSystemVersionString) · \(architecture)"
        )
        if FileManager.default.isReadableFile(atPath: CUPS.ppd) {
            print("G3000 PPD found at \(CUPS.ppd)")
        } else {
            print("G3000 PPD missing (printing only). Get it from \(CUPS.driverURL)")
        }
        do { print(try describe(name, CUPS.inspect(name))) } catch { print("CUPS: \(error)") }

        var saved: Bridge?
        do {
            saved = try AgentFiles().configuration()
            if let saved {
                print("AirScan for \(saved.host) · agent \(try Agent().loaded() ? "loaded" : "stopped")")
                if !offline {
                    print(
                        Agent.responds(saved.uuid)
                            ? "Local AirScan service ready." : "Local AirScan service not responding.")
                }
            } else {
                print("No AirScan login service configured.")
            }
        } catch { print("AirScan: \(error)") }
        if offline { return }

        let named = options["--queue"] != nil
        let selected = host ?? (named ? nil : saved?.host)
        let printer = try PrinterLookup().select(host: selected, queue: name, named: named)
        try scanner(printer.host)
    }

    static func scanner(_ host: PrinterHost) throws {
        let scanner = try WSScanner(host: host)
        let profile = try scanner.probe()
        let resolutions = profile.resolutions.map(String.init).joined(separator: ", ")
        let colors = profile.colors.map(\.rawValue).joined(separator: ", ")
        print("WS-Scan flatbed at \(host) · \(resolutions) dpi · \(colors)")
    }

    static func bridge(agent: Agent, repair: Bool) throws {
        let saved: Bridge
        if repair {
            // An interrupt ends the wait for the agent and not the repair
            // before what it replaced is back.
            let stop = Cancellation()
            saved = try withInterrupts(stop) { try agent.repair(cancel: stop) }
        } else {
            saved = try agent.requireInstalled()
        }
        // A loaded agent is well only if it is the one that answers. Another
        // bridge for the same printer can hold the port in its place.
        let loaded = try agent.loaded()
        let answer = Agent.answer(saved.uuid)
        print("Login service \(loaded ? "loaded" : "stopped") · AirScan \(answer.description)")
        try scanner(saved.host)
        guard loaded && answer == .service else {
            throw Problem("Run g3010 bridge start, or g3010 bridge doctor --repair to reinstall the service.")
        }
    }
}
