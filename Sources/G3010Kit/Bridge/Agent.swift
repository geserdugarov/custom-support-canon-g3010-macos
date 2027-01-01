import Foundation

struct Agent {
    var files = AgentFiles()
    var executable = Bundle.main.executableURL
    /// The exit status of launchctl, and nil when a signal ended it.
    var launch: ([String], Bool) throws -> Int32? = { args, quiet in
        try SystemCommand("/bin/launchctl", args).status(quiet: quiet)
    }
    var checkPort: () throws -> Void = { try LoopbackServer.checkAvailable() }
    /// An interrupt that the token records ends the wait with an error.
    var waitUntilReady: (UUID, Cancellation) throws -> Void = { try Agent.waitForBridge($0, cancel: $1) }
    var lock = ProcessLock("agent")
    /// The time between two queries of an agent that launchd is stopping.
    var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    private var domain: String { "gui/\(geteuid())" }
    private var target: String { "\(domain)/\(AgentFiles.label)" }

    /// What `launchctl print` exits with when launchd holds no such domain
    /// or no such service in it. `launchctl error` names both numbers.
    static let absent: Set<Int32> = [112, 113]

    /// How often launchd is asked whether an agent that it is stopping is
    /// gone, a fifth of a second apart. An agent that is stopping is loaded
    /// for as long as launchd gives it to exit, which it can need while a
    /// scan is under way. The queries go on for five seconds longer than
    /// that, so one wait spans the whole time in which a stopped agent ends.
    static let stopQueries = 5 * (AgentFiles.exitTimeout + 5)

    /// Any other failure of the query says nothing about the agent, which
    /// may be running. Nothing is changed on the strength of it.
    func loaded() throws -> Bool {
        let status = try launch(["print", target], true)
        if status == 0 { return true }
        guard let status else {
            throw Problem("Cannot read the AirScan agent's state. A signal ended launchctl.")
        }
        guard Self.absent.contains(status) else {
            throw Problem("Cannot read the AirScan agent's state. launchctl print returned \(status).")
        }
        return false
    }

    /// An installation keeps the previous files, to restore them if the new
    /// agent does not start. Another change in between, from this or another
    /// process of the user, would be undone with them.
    private func exclusive<T>(_ change: () throws -> T) throws -> T {
        let busy = Problem("Another command is changing the AirScan agent. Try again when it is done.")
        return try lock.withLock(else: busy, change)
    }

    /// An interrupt that `cancel` records ends the request.
    static func responds(
        _ uuid: UUID, port: UInt16 = LoopbackServer.defaultPort, cancel: Cancellation = Cancellation()
    ) -> Bool {
        guard
            let url = URL(string: "http://127.0.0.1:\(port)/eSCL/ScannerCapabilities"),
            let response = try? HTTPReceiver(limit: 128 * 1024).load(
                URLRequest(url: url), timeout: 1, cancel: cancel),
            response.status == 200, let root = try? Element.parse(response.data),
            root.name == "ScannerCapabilities", root.namespace == ESCL.scan,
            let id = root["UUID"]?.text
        else { return false }
        return UUID(uuidString: id) == uuid
    }

    /// The agent that answers is ready only for a caller that still waits.
    /// An interrupt can arrive during the request, which takes up to a
    /// second, and the answer to that request does not make up for it.
    static func waitForBridge(
        _ uuid: UUID, cancel: Cancellation, port: UInt16 = LoopbackServer.defaultPort
    ) throws {
        let deadline = DispatchTime.now() + 12
        while DispatchTime.now() < deadline {
            let ready = !cancel.cancelled && responds(uuid, port: port, cancel: cancel)
            if cancel.cancelled { throw Problem("Interrupted before AirScan was ready.") }
            if ready { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw Problem("AirScan did not start. Check Login Items and port \(LoopbackServer.defaultPort).")
    }

    private func unload() throws {
        guard try loaded() else { return }
        try bootout()
    }

    /// What launchctl has said of an agent that it was asked to stop.
    private enum Stop {
        /// launchd took the request. The agent is gone, or on its way out.
        case taken
        /// launchctl ended with an error or by a signal. launchd can have
        /// taken the request all the same, and no query has found the agent
        /// gone yet. One that still finds it does not tell that it stays.
        case unconfirmed
    }

    /// Stop the agent that a query has found, and wait until launchd holds
    /// none. launchd can take the request while launchctl ends with an error
    /// or by a signal. The agent is then loaded only until it has stopped,
    /// so one query that still finds it does not tell that it stays. It is
    /// awaited like any agent that stops, and this ends with an error when
    /// the time for that is up. Nothing has confirmed the request by then,
    /// and nothing has shown that launchd refused it either. `note` learns
    /// how far the request got, also where this ends with an error.
    private func bootout(_ note: (Stop) -> Void = { _ in }) throws {
        if try requestStop() {
            note(.taken)
            try awaitGone()
        } else {
            note(.unconfirmed)
            guard try gone() else { throw Problem("Cannot stop the AirScan agent.") }
            note(.taken)
        }
    }

    /// Ask launchd to stop the agent. It does so after it has answered. Only
    /// an exit status of 0 says that it took the request.
    private func requestStop() throws -> Bool {
        try launch(["bootout", target], false) == 0
    }

    /// Wait until launchd holds no agent, once it has taken the request to
    /// stop one.
    private func awaitGone() throws {
        guard try gone() else { throw Problem("The AirScan agent is still stopping.") }
    }

    /// Ask launchd whether it holds no agent any more, until it says so or
    /// the time to stop is up. An agent that it is stopping does not stay,
    /// so a query that still finds it says only that it is not gone yet, and
    /// a query that fails says nothing about it. The next query follows
    /// either. The result is false when the last one still found the agent.
    private func gone() throws -> Bool {
        var failure: Error?
        for _ in 0..<Self.stopQueries {
            do {
                if try !loaded() { return true }
                failure = nil
            } catch { failure = error }
            pause(0.2)
        }
        if let failure { throw failure }
        return false
    }

    /// Take back an agent that this command has loaded. launchd can fail one
    /// query of the agent's state and answer the next. A first query that
    /// fails has stopped nothing, so it is asked once more, and the agent
    /// that the second one finds is stopped like any other. The wait for an
    /// agent that stops can end before a query has found it gone. One more
    /// query tells whether it is. The agent counts as loaded while no query
    /// says otherwise.
    private func unloadOrConfirmGone() throws {
        let present: Bool
        do { present = try loaded() } catch { present = try loaded() }
        guard present else { return }
        do { try bootout() } catch let failure {
            guard try !loaded() else { throw failure }
        }
    }

    private func bootstrap() throws {
        guard try launch(["bootstrap", domain, files.plist.path], false) == 0 else {
            throw Problem("Cannot start the AirScan agent in this login session.")
        }
    }

    func requireInstalled() throws -> Bridge {
        guard let bridge = try files.configuration() else {
            throw Problem("AirScan is not installed. Run g3010 bridge install first.")
        }
        return bridge
    }

    /// The program stays until an installation is complete or taken back,
    /// with the files it keeps to restore. An interrupt that `cancel` records
    /// ends only the wait for the new agent, which then counts as not started.
    func install(_ bridge: Bridge, cancel: Cancellation = Cancellation()) throws {
        try exclusive { try replace(with: bridge, cancel: cancel) }
    }

    /// Install the saved printer again with the current executable. The
    /// configuration is read under the lock, so this neither puts back what
    /// another command has replaced nor what it has removed.
    @discardableResult
    func repair(cancel: Cancellation = Cancellation()) throws -> Bridge {
        try exclusive {
            let saved = try requireInstalled()
            try replace(with: saved, cancel: cancel)
            return saved
        }
    }

    private func replace(with bridge: Bridge, cancel: Cancellation) throws {
        let previous = try files.configuration()
        let backup = try files.backupBinary()
        let running = try loaded()
        guard !running || previous != nil else { throw Problem("LaunchAgent name already in use.") }
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw Problem("Cannot locate the g3010 executable.")
        }
        let payload = try Data(contentsOf: executable)
        if cancel.cancelled { throw Problem("Interrupted. The AirScan agent was not changed.") }
        // The files that the installation has replaced, once it has begun to.
        var replaced: Set<AgentFiles.Part>?
        // What launchctl has said of the previous agent, once it was asked
        // to stop that one.
        var stop: Stop?
        do {
            // The wait for the agent to be gone can end without an answer,
            // so this is taken back like the steps after it.
            if running, try loaded() { try bootout { stop = $0 } }
            if cancel.cancelled { throw Problem("Interrupted before the AirScan agent was replaced.") }
            // A foreground bridge for the same printer can answer the UUID
            // probe. Check for a conflicting listener after bootout.
            try checkPort()
            replaced = []
            try files.install(bridge, executable: payload) { replaced?.insert($0) }
            try bootstrap()
            try waitUntilReady(bridge.uuid, cancel)
        } catch let original {
            // The interrupt that ended the installation does not end this.
            do {
                if let replaced {
                    // The files stay under a new agent that may be loaded.
                    try unloadOrConfirmGone()
                    try files.restore(previous, executable: backup, only: replaced)
                }
                // The previous agent is started where launchd holds none. One
                // that launchd is stopping is loaded only until it has
                // stopped, and nothing would start it after that. A query
                // that finds it is therefore no reason to leave it. It is
                // awaited again, and started once it is gone. Where launchctl
                // did not say whether launchd took the request, the same
                // wait tells, also after a first one that the agent outlasted.
                // An agent that is still loaded at the end of this one was
                // not stopped, and stays with its files, like one that
                // nothing has asked launchd to stop.
                switch stop {
                case .taken:
                    try awaitGone()
                    try bootstrap()
                case .unconfirmed:
                    if try gone() { try bootstrap() }
                case nil:
                    if running, try !loaded() { try bootstrap() }
                }
            } catch {
                throw Problem(
                    "Install failed (\(original)). Could not restore the previous agent (\(error)).")
            }
            throw original
        }
    }

    /// An interrupt that `cancel` records ends the wait for the agent, which
    /// is unloaded again like one that did not get ready.
    func start(cancel: Cancellation = Cancellation()) throws {
        try exclusive { try launchInstalled(cancel: cancel) }
    }

    private func launchInstalled(cancel: Cancellation) throws {
        let bridge = try requireInstalled()
        let running = try loaded()
        if !running {
            if cancel.cancelled { throw Problem("Interrupted. The AirScan agent was not started.") }
            try checkPort()
        }
        do {
            // launchd can load the agent while launchctl ends with an error
            // or by a signal. A bootstrap that fails is therefore taken back
            // like an agent that did not get ready.
            if !running { try bootstrap() }
            try waitUntilReady(bridge.uuid, cancel)
        } catch let original {
            // KeepAlive would keep relaunching an agent that never got ready.
            // One that was already loaded is not this call's to stop.
            guard !running else { throw original }
            do { try unloadOrConfirmGone() } catch {
                throw Problem("\(original) Could not unload the agent again (\(error)).")
            }
            throw original
        }
    }

    func stop() throws {
        try exclusive {
            _ = try requireInstalled()
            try unload()
        }
    }

    func uninstall() throws {
        try exclusive {
            guard try files.configuration() != nil else { return }
            try unload()
            try files.restore(nil, executable: nil)
        }
    }
}
