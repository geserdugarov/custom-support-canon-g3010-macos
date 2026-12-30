import Foundation

struct Agent {
    var files = AgentFiles()
    var executable = Bundle.main.executableURL
    var launch: ([String], Bool) throws -> Bool = { args, quiet in
        try SystemCommand("/bin/launchctl", args).invoke(quiet: quiet)
    }
    var waitUntilReady: (UUID) throws -> Void = Agent.waitForBridge
    private var domain: String { "gui/\(geteuid())" }
    private var target: String { "\(domain)/\(AgentFiles.label)" }

    func loaded() throws -> Bool { try launch(["print", target], true) }

    static func responds(_ uuid: UUID) -> Bool {
        guard
            let url = URL(string: "http://127.0.0.1:\(LoopbackServer.defaultPort)/eSCL/ScannerCapabilities"),
            let response = try? HTTPReceiver(limit: 128 * 1024).load(
                URLRequest(url: url), timeout: 1, cancel: Cancellation()),
            response.status == 200, let root = try? Element.parse(response.data),
            root.name == "ScannerCapabilities", root.namespace == ESCL.scan,
            let id = root["UUID"]?.text
        else { return false }
        return UUID(uuidString: id) == uuid
    }

    static func waitForBridge(_ uuid: UUID) throws {
        let deadline = DispatchTime.now() + 12
        while DispatchTime.now() < deadline {
            if responds(uuid) { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw Problem("AirScan did not start. Check Login Items and port \(LoopbackServer.defaultPort).")
    }

    private func unload() throws {
        guard try loaded() else { return }
        guard try launch(["bootout", target], false) else { throw Problem("Cannot stop the AirScan agent.") }
        for _ in 0..<60 {
            if try !loaded() { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw Problem("The AirScan agent is still stopping.")
    }

    private func bootstrap() throws {
        guard try launch(["bootstrap", domain, files.plist.path], false) else {
            throw Problem("Cannot start the AirScan agent in this login session.")
        }
    }

    func requireInstalled() throws -> Bridge {
        guard let bridge = try files.configuration() else {
            throw Problem("AirScan is not installed. Run g3010 bridge install first.")
        }
        return bridge
    }

    func install(_ bridge: Bridge) throws {
        let previous = try files.configuration()
        let backup = try files.backupBinary()
        let running = try loaded()
        guard !running || previous != nil else { throw Problem("LaunchAgent name already in use.") }
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw Problem("Cannot locate the g3010 executable.")
        }
        let payload = try Data(contentsOf: executable)
        if running { try unload() }
        do {
            try files.install(bridge, executable: payload)
            try bootstrap()
            try waitUntilReady(bridge.uuid)
        } catch let original {
            do {
                try unload()
                try files.restore(previous, executable: backup)
                if running { try bootstrap() }
            } catch {
                throw Problem(
                    "Install failed (\(original)). Could not restore the previous agent (\(error)).")
            }
            throw original
        }
    }

    func start() throws {
        let bridge = try requireInstalled()
        if try !loaded() { try bootstrap() }
        try waitUntilReady(bridge.uuid)
    }

    func stop() throws {
        _ = try requireInstalled()
        try unload()
    }

    func uninstall() throws {
        guard try files.configuration() != nil else { return }
        try unload()
        try files.restore(nil, executable: nil)
    }
}
