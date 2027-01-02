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
    /// The time until the next query of an agent that launchd is stopping.
    var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    /// The nanoseconds of a clock that only runs forward, which times that wait.
    var uptime: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    private var domain: String { "gui/\(geteuid())" }
    private var target: String { "\(domain)/\(AgentFiles.label)" }

    /// What `launchctl print` exits with when launchd holds no such domain
    /// or no such service in it. `launchctl error` names both numbers.
    static let absent: Set<Int32> = [112, 113]

    /// The nanoseconds from one query of an agent that launchd is stopping
    /// to the next: a fifth of a second.
    static let stopInterval: UInt64 = 200_000_000

    /// How often launchd is asked at most whether an agent that it is
    /// stopping is gone. An agent that is stopping is loaded for as long as
    /// launchd gives it to exit, which it can need while a scan is under
    /// way. The queries go on for five seconds longer than that, so one wait
    /// spans the whole time in which a stopped agent ends. That time is
    /// measured by the clock. Queries that take time of their own leave room
    /// for fewer of them, and not for a longer wait.
    static let stopQueries = 5 * (AgentFiles.exitTimeout + 5)

    /// What a command says of a service that launchd holds under the
    /// agent's name although the files of the agent are gone. Nothing tells
    /// what it runs, so it is not this tool's to stop, and it still answers
    /// for the scanner if it is a bridge.
    var stray: Problem {
        Problem(
            "The files of the AirScan agent are gone, but launchd still holds a service named "
                + "\(AgentFiles.label). It was left running, because nothing tells what it is. "
                + "To stop it, run: launchctl bootout \(target)")
    }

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

    /// What answers for a printer on the port of the bridge.
    enum Answer: Equatable {
        /// Nothing, or a service for another printer.
        case none
        /// A bridge for the printer that is not this user's login service:
        /// one that runs in a terminal, or the login service of another
        /// user. The port is the same for every bridge on this Mac.
        case other
        /// The login service of this user, which names itself as such.
        case service

        var description: String {
            switch self {
            case .none: "unavailable"
            case .other: "answered by another bridge"
            case .service: "ready"
            }
        }
    }

    /// The UUID of the printer does not tell which bridge answers, because
    /// every bridge for that printer has it. The login service also names
    /// the user whose service it is. An interrupt that `cancel` records ends
    /// the request.
    static func answer(
        _ uuid: UUID, port: UInt16 = LoopbackServer.defaultPort, cancel: Cancellation = Cancellation(),
        user: uid_t = geteuid()
    ) -> Answer {
        guard
            let url = URL(string: "http://127.0.0.1:\(port)/eSCL/ScannerCapabilities"),
            let response = try? HTTPReceiver(limit: 128 * 1024).load(
                URLRequest(url: url), timeout: 1, cancel: cancel),
            response.status == 200, let root = try? Element.parse(response.data),
            root.name == "ScannerCapabilities", root.namespace == ESCL.scan,
            let id = root["UUID"]?.text, UUID(uuidString: id) == uuid
        else { return .none }
        return response.loginService == String(user) ? .service : .other
    }

    /// Whether any bridge answers for the printer, which is all that a
    /// client of AirScan needs.
    static func responds(_ uuid: UUID, port: UInt16 = LoopbackServer.defaultPort) -> Bool {
        answer(uuid, port: port) != .none
    }

    /// The agent is ready once the login service itself answers. launchd can
    /// hold an agent that cannot take the port, because another bridge for
    /// the same printer has it. That bridge answers with the same UUID, and
    /// is not the agent. The agent that answers is ready only for a caller
    /// that still waits. An interrupt can arrive during the request, which
    /// takes up to a second, and the answer to that request does not make up
    /// for it.
    static func waitForBridge(
        _ uuid: UUID, cancel: Cancellation, port: UInt16 = LoopbackServer.defaultPort,
        timeout: TimeInterval = 12
    ) throws {
        let deadline = DispatchTime.now() + timeout
        var last = Answer.none
        while DispatchTime.now() < deadline {
            if !cancel.cancelled { last = answer(uuid, port: port, cancel: cancel) }
            if cancel.cancelled { throw Problem("Interrupted before AirScan was ready.") }
            if last == .service { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        guard last == .other else {
            throw Problem("AirScan did not start. Check Login Items and port \(LoopbackServer.defaultPort).")
        }
        throw Problem(
            "Another bridge answers for this printer on port \(port) in place of the login service. "
                + "Stop it and try again. After an upgrade, run g3010 bridge doctor --repair.")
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
    /// A query is a launchctl of its own and takes time too. The next one is
    /// due a fifth of a second after this one began, and at once where this
    /// one took longer. None begins after the time is up, so the wait lasts
    /// that time and what the last query still takes to answer. A pause can
    /// last longer than it was asked to, so the clock is read again after it
    /// and decides whether the next query still begins.
    private func gone() throws -> Bool {
        var asked = uptime()
        let end = asked + UInt64(Self.stopQueries) * Self.stopInterval
        var failure: Error?
        // The first query is always made. Each further one begins only
        // while the clock, as it reads after the pause, is short of the end.
        repeat {
            do {
                if try !loaded() { return true }
                failure = nil
            } catch { failure = error }
            let now = uptime()
            let next = max(asked + Self.stopInterval, now)
            guard next < end else { break }
            if next > now { pause(TimeInterval(next - now) / 1_000_000_000) }
            asked = uptime()
        } while asked < end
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

    /// Install a printer whose UUID may not be settled yet. Where neither
    /// the command nor the printer names one, the printer keeps the UUID
    /// that the saved agent has for the same host, and gets a new one
    /// otherwise. Image Capture knows the scanner by that UUID. The saved
    /// agent is read under the lock, like the one that a repair installs
    /// again. Another command can have installed the printer while this one
    /// was still looking for it, and a UUID that was read before that is
    /// the one of an agent that is no longer there, or none at all.
    @discardableResult
    func install(host: PrinterHost, uuid: UUID?, cancel: Cancellation = Cancellation()) throws -> Bridge {
        try exclusive {
            let saved = try files.configuration()
            let kept = saved?.host == host ? saved?.uuid : nil
            let bridge = Bridge(host: host, uuid: uuid ?? kept ?? UUID())
            try replace(with: bridge, cancel: cancel)
            return bridge
        }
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

    /// The lock keeps this tool's other commands out, and nothing else. The
    /// previous agent can take half a minute to stop, and so can a new one
    /// that did not get ready, and the files can change meanwhile. They are
    /// therefore read again before anything is written over them. Once the
    /// previous agent is gone, the files have to be the ones that were
    /// found, as for a removal, and none where none were found. Before the
    /// previous files are put back, each file that was replaced has to be
    /// the one that this installation wrote. Files that something else put
    /// there are neither written over nor removed, and the previous agent
    /// is not started from them.
    private func replace(with bridge: Bridge, cancel: Cancellation) throws {
        let installed = try files.installation()
        let previous = installed?.bridge
        let backup = try files.backupBinary()
        let running = try loaded()
        guard !running || previous != nil else { throw Problem("LaunchAgent name already in use.") }
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw Problem("Cannot locate the g3010 executable.")
        }
        let payload = try Data(contentsOf: executable)
        if cancel.cancelled { throw Problem("Interrupted. The AirScan agent was not changed.") }
        let changed = Problem(
            "The files of the AirScan agent changed during the installation. Leaving them untouched.")
        // The files that the installation has replaced, once it has begun
        // to, each with what tells it from a file that took its place.
        var replaced: [AgentFiles.Part: [Int64]]?
        // What launchctl has said of the previous agent, once it was asked
        // to stop that one.
        var stop: Stop?
        // Whether the files were no longer the ones that were found when
        // the new ones were due.
        var foreign = false
        /// The files are the ones that were found. A definition that is
        /// not known by now ends this like one that was there from the
        /// start.
        func intact() throws {
            guard try files.installation() == installed else { throw changed }
        }
        /// Start the previous agent again. Where no file was replaced, its
        /// definition is the one that was found, and no other is started
        /// in its place.
        func restart() throws {
            if replaced == nil { try intact() }
            try bootstrap()
        }
        do {
            // The wait for the agent to be gone can end without an answer,
            // so this is taken back like the steps after it.
            if running, try loaded() { try bootout { stop = $0 } }
            if cancel.cancelled { throw Problem("Interrupted before the AirScan agent was replaced.") }
            // A foreground bridge for the same printer can answer the UUID
            // probe. Check for a conflicting listener after bootout.
            try checkPort()
            do { try intact() } catch {
                foreign = true
                throw running ? Problem("\(error) The agent that was running stays stopped.") : error
            }
            replaced = [:]
            try files.install(bridge, executable: payload) { replaced?[$0] = $1 }
            try bootstrap()
            try waitUntilReady(bridge.uuid, cancel)
        } catch let original {
            // Files that changed while the previous agent stopped stay as
            // they are, and that agent stays stopped, as after a removal.
            if foreign { throw original }
            // The interrupt that ended the installation does not end this.
            do {
                if let replaced {
                    // The files stay under a new agent that may be loaded.
                    try unloadOrConfirmGone()
                    guard try files.holds(replaced) else { throw changed }
                    try files.restore(previous, executable: backup, only: Set(replaced.keys))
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
                    try restart()
                case .unconfirmed:
                    if try gone() { try restart() }
                case nil:
                    if running, try !loaded() { try restart() }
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
            // An agent that launchd already holds has the port, unless
            // another bridge took it first. The wait is for the agent itself
            // to answer, so that bridge does not pass for it.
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

    /// Only an agent whose definition is known here is removed. The agent
    /// can take half a minute to stop, and its files can change meanwhile:
    /// the lock keeps this tool's other commands out, and nothing else.
    /// What is there once the agent is gone is therefore read again. A
    /// definition that is not known by then ends the removal like one that
    /// was there from the start. So does any other change, to the
    /// definition or to the program, because the agent that was found is
    /// the one that was asked to go. The files are left as they are, and
    /// the agent stays stopped. Files that are gone by then leave nothing
    /// to remove. Files that were gone from the start do not tell that no
    /// agent runs, because launchd keeps one that it has loaded. It is
    /// asked, and an agent that it holds without its files is not reported
    /// as absent.
    func uninstall() throws {
        try exclusive {
            guard let installed = try files.installation() else {
                if try loaded() { throw stray }
                return
            }
            try unload()
            guard let found = try files.installation() else { return }
            guard found == installed else {
                throw Problem(
                    "The files of the AirScan agent changed while it was stopped. Leaving them untouched.")
            }
            try files.restore(nil, executable: nil)
        }
    }
}
