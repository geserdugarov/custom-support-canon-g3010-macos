import XCTest

@testable import G3010Kit

final class AgentTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("Test & Agent \(UUID())")
    private var files: AgentFiles { AgentFiles(home: home) }
    private var payload: URL { home.appendingPathComponent("program") }
    private let bridge = Bridge(host: try! PrinterHost("pixma.local"), uuid: UUID())
    private var loaded = false
    private var bootstrapFailures = 0
    /// What `launchctl bootstrap` ends with once it has loaded the agent all
    /// the same: an exit status, or nil inside for a signal.
    private var bootstrapStatus: Int32??
    private var ready = true
    /// What `launchctl print` exits with, where the state cannot be read.
    private var queryStatus: Int32??
    /// How many of the next queries fail.
    private var unreadable = 0
    /// How many queries fail once launchctl has stopped the agent.
    private var unreadableAfterBootout = 0
    /// How many queries after those still find the agent that launchctl has
    /// stopped, as long as it takes to end.
    private var lingering = 0
    private var bootedOut = false
    /// What `launchctl bootout` exits with, where it does not stop the agent.
    private var bootoutStatus: Int32 = 0
    /// What `launchctl bootout` ends with once launchd has taken the request
    /// all the same: an exit status, or nil inside for a signal.
    private var bootoutResult: Int32??
    /// How many queries fail once launchctl was asked to stop the agent,
    /// whether it did or not.
    private var unreadableAfterRequest = 0
    private var operations: [String] = []
    /// The nanoseconds of the clock that times the wait for an agent that
    /// stops. Only a pause and a query move it.
    private var clock: UInt64 = 0
    /// The nanoseconds that each query of the agent's state takes.
    private var queryTime: UInt64 = 0
    /// The nanoseconds that each pause lasts longer than it was asked to.
    private var oversleep: UInt64 = 0
    /// When launchctl was asked to stop the agent, when the last query
    /// began, and the pauses between the queries.
    private var (stopRequested, lastQuery, pauses): (UInt64, UInt64, [TimeInterval]) = (0, 0, [])

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("first version".utf8).write(to: payload)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: payload.path)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    private func agent() -> Agent {
        Agent(
            files: files, executable: payload,
            launch: { args, quiet in
                XCTAssertTrue(args[1].hasPrefix("gui/\(geteuid())"))
                self.operations.append(args[0])
                switch args[0] {
                case "print":
                    XCTAssertTrue(quiet)
                    self.lastQuery = self.clock
                    self.clock += self.queryTime
                    if let status = self.queryStatus { return status }
                    if self.unreadable > 0 {
                        self.unreadable -= 1
                        return 5
                    }
                    if self.bootedOut, self.unreadableAfterBootout > 0 {
                        self.unreadableAfterBootout -= 1
                        return 5
                    }
                    if self.bootedOut, self.lingering > 0 {
                        self.lingering -= 1
                        return 0
                    }
                    return self.loaded ? 0 : 113
                case "bootstrap":
                    XCTAssertEqual(args.last, self.files.plist.path)
                    // launchd loads no second agent beside one that it stops.
                    if self.bootedOut, self.lingering > 0 { return 37 }
                    if self.bootstrapFailures > 0 {
                        self.bootstrapFailures -= 1
                        return 5
                    }
                    (self.loaded, self.bootedOut) = (true, false)
                    if let status = self.bootstrapStatus { return status }
                case "bootout":
                    self.stopRequested = self.clock
                    if self.unreadableAfterRequest > 0 {
                        (self.unreadable, self.unreadableAfterRequest) = (self.unreadableAfterRequest, 0)
                    }
                    guard self.bootoutStatus == 0 else { return self.bootoutStatus }
                    (self.loaded, self.bootedOut) = (false, true)
                    if let status = self.bootoutResult { return status }
                default: XCTFail("Unexpected launchctl operation")
                }
                return 0
            },
            checkPort: { XCTAssertFalse(self.loaded) },
            waitUntilReady: { _, _ in if !self.ready { throw Problem("timeout") } },
            lock: ProcessLock("agent", in: home),
            // The wait for an agent that stops takes no time here. Queries
            // that take none are a fifth of a second apart.
            pause: {
                if self.queryTime == 0 { XCTAssertEqual($0, 0.2) }
                self.pauses.append($0)
                self.clock += UInt64(($0 * 1_000_000_000).rounded()) + self.oversleep
            },
            uptime: { self.clock })
    }

    func testAgentLifecycleOnlyRemovesItsOwnFiles() throws {
        let agent = agent()
        try agent.install(bridge)
        XCTAssertTrue(loaded)
        XCTAssertEqual(try files.configuration(), bridge)
        XCTAssertEqual(try files.backupBinary(), Data("first version".utf8))
        let plist = try Data(contentsOf: files.plist)
        let config = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
        XCTAssertEqual(
            config["ProgramArguments"] as? [String],
            [files.binary.path, "bridge", "run", "--host", "pixma.local", "--uuid", bridge.uuid.uuidString])
        let fm = FileManager.default
        for (file, mode) in [(files.binary, 0o700), (files.plist, 0o600), (files.support, 0o700)] {
            XCTAssertEqual(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, mode)
        }
        // One wait for an agent that stops outlasts the time that launchd
        // gives it to exit, at five queries a second.
        XCTAssertEqual(config["ExitTimeOut"] as? Int, AgentFiles.exitTimeout)
        XCTAssertGreaterThan(Agent.stopQueries, 5 * AgentFiles.exitTimeout)
        try agent.stop()
        XCTAssertFalse(loaded)
        try agent.start()
        XCTAssertTrue(loaded)
        let unrelated = files.support.appendingPathComponent("user file")
        try Data("keep".utf8).write(to: unrelated)
        try agent.uninstall()
        try agent.uninstall()
        XCTAssertFalse(loaded)
        XCTAssertNil(try files.configuration())
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep".utf8))
    }

    func testFailedUpdateRestoresBothFilesAndPreviousRunningState() throws {
        let agent = agent()
        try agent.install(bridge)
        let original = try files.backupBinary()
        try Data("other version".utf8).write(to: payload)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: payload.path)
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        bootstrapFailures = 1
        XCTAssertThrowsError(try agent.install(replacement))
        XCTAssertTrue(loaded)
        XCTAssertEqual(try files.configuration(), bridge)
        XCTAssertEqual(try files.backupBinary(), original)
        try agent.stop()
        ready = false
        XCTAssertThrowsError(try agent.install(replacement))
        XCTAssertFalse(loaded)
        XCTAssertEqual(try files.configuration(), bridge)
        XCTAssertEqual(try files.backupBinary(), original)
    }

    func testFailedStartUnloadsOnlyTheAgentItLoaded() throws {
        let agent = agent()
        try agent.install(bridge)
        try agent.stop()
        ready = false
        XCTAssertThrowsError(try agent.start()) { XCTAssertEqual($0 as? Problem, Problem("timeout")) }
        XCTAssertFalse(loaded)
        XCTAssertEqual(try files.configuration(), bridge)
        // An agent that was already loaded stays for the user to inspect.
        loaded = true
        XCTAssertThrowsError(try agent.start())
        XCTAssertTrue(loaded)
        ready = true
        try agent.stop()
        try agent.start()
        XCTAssertTrue(loaded)
    }

    func testUnreadableAgentStateChangesNothing() throws {
        let agent = agent()
        try agent.install(bridge)
        let binary = try files.backupBinary()
        try Data("other version".utf8).write(to: payload)
        // A communication error, a usage error, and a signal that ended launchctl.
        for status in [5, 64, 1, nil] as [Int32?] {
            queryStatus = .some(status)
            operations = []
            let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
            for change in [
                { try agent.install(replacement) }, { try agent.start() }, agent.stop, agent.uninstall,
            ] {
                XCTAssertThrowsError(try change()) { XCTAssertTrue("\($0)".contains("state"), "\($0)") }
            }
            XCTAssertThrowsError(try agent.loaded())
            // The agent that may be running keeps both of its files.
            XCTAssertEqual(Set(operations), ["print"])
            XCTAssertTrue(loaded)
            XCTAssertEqual(try files.configuration(), bridge)
            XCTAssertEqual(try files.backupBinary(), binary)
        }
        // launchd holds no such service, or no GUI domain for this user.
        loaded = false
        for status in [113, 112] as [Int32] {
            queryStatus = .some(status)
            XCTAssertFalse(try agent.loaded())
        }
        try agent.uninstall()
        XCTAssertNil(try files.configuration())
        XCTAssertFalse(operations.contains("bootout"))
    }

    func testOverlappingChangesAreRefusedWhileAnInstallationWaits() throws {
        var first = agent()
        let second = agent()
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        var refused = 0
        // The first installation times out after another one was started.
        first.waitUntilReady = { _, _ in
            for change in [
                { try second.install(replacement) }, { try second.start() }, second.stop, second.uninstall,
            ] {
                XCTAssertThrowsError(try change()) {
                    XCTAssertTrue("\($0)".contains("Another command"), "\($0)")
                    refused += 1
                }
            }
            XCTAssertEqual(try self.files.configuration(), self.bridge)
            throw Problem("timeout")
        }
        XCTAssertThrowsError(try first.install(bridge)) { XCTAssertEqual($0 as? Problem, Problem("timeout")) }
        XCTAssertEqual(refused, 4)
        XCTAssertNil(try files.configuration())
        XCTAssertFalse(loaded)
        // The second one has the agent to itself afterwards, and keeps it.
        try second.install(replacement)
        XCTAssertTrue(loaded)
        XCTAssertEqual(try files.configuration(), replacement)
        XCTAssertEqual(try files.backupBinary(), Data("first version".utf8))
    }

    func testInterruptedInstallationIsTakenBackBeforeItEnds() throws {
        var agent = agent()
        try agent.install(bridge)
        let original = try files.backupBinary()
        try Data("other version".utf8).write(to: payload)
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        // The interrupt arrives while the new agent is awaited.
        agent.waitUntilReady = { _, cancel in
            XCTAssertEqual(try self.files.backupBinary(), Data("other version".utf8))
            cancel.cancel()
            try Agent.waitForBridge(UUID(), cancel: cancel)
        }
        for running in [true, false] {
            loaded = running
            for change in [
                { try agent.install(replacement, cancel: $0) }, { _ = try agent.repair(cancel: $0) },
            ] {
                operations = []
                XCTAssertThrowsError(try change(Cancellation())) {
                    XCTAssertEqual($0 as? Problem, Problem("Interrupted before AirScan was ready."))
                }
                // The files and the state of the previous agent are back.
                XCTAssertEqual(loaded, running)
                XCTAssertEqual(try files.configuration(), bridge)
                XCTAssertEqual(try files.backupBinary(), original)
                XCTAssertEqual(operations.last, running ? "bootstrap" : "print")
            }
        }
        // An earlier interrupt changes nothing, also where an agent is running.
        let stop = Cancellation()
        stop.cancel()
        for running in [true, false] {
            loaded = running
            operations = []
            XCTAssertThrowsError(try agent.install(replacement, cancel: stop)) {
                XCTAssertEqual($0 as? Problem, Problem("Interrupted. The AirScan agent was not changed."))
            }
            XCTAssertThrowsError(try agent.repair(cancel: stop))
            XCTAssertEqual(Set(operations), ["print"])
            XCTAssertEqual(loaded, running)
            XCTAssertEqual(try files.backupBinary(), original)
        }
        // A first installation that is interrupted leaves no agent, and a
        // start unloads the agent that it loaded.
        try agent.uninstall()
        XCTAssertThrowsError(try agent.install(replacement, cancel: Cancellation()))
        XCTAssertNil(try files.configuration())
        XCTAssertFalse(loaded)
        try self.agent().install(bridge)
        try agent.stop()
        agent.waitUntilReady = { _, cancel in
            cancel.cancel()
            try Agent.waitForBridge(UUID(), cancel: cancel)
        }
        XCTAssertThrowsError(try agent.start(cancel: Cancellation()))
        XCTAssertFalse(loaded)
        XCTAssertThrowsError(try agent.start(cancel: stop)) {
            XCTAssertEqual($0 as? Problem, Problem("Interrupted. The AirScan agent was not started."))
        }
        XCTAssertEqual(try files.configuration(), bridge)
    }

    func testTerminationSignalDuringTheWaitRestoresThePreviousAgent() throws {
        var agent = agent()
        try agent.install(bridge)
        let original = try files.backupBinary()
        try Data("other version".utf8).write(to: payload)
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        for number in [SIGINT, SIGTERM] {
            // The signal is recorded instead of ending the installer, which
            // holds the only copy of the previous executable.
            agent.waitUntilReady = { _, cancel in
                kill(getpid(), number)
                let deadline = Date() + 5
                while !cancel.cancelled, Date() < deadline { usleep(10_000) }
                try Agent.waitForBridge(UUID(), cancel: cancel)
            }
            let stop = Cancellation()
            XCTAssertThrowsError(try withInterrupts(stop) { try agent.install(replacement, cancel: stop) }) {
                XCTAssertEqual($0 as? Problem, Problem("Interrupted before AirScan was ready."))
            }
            XCTAssertTrue(stop.cancelled)
            XCTAssertTrue(loaded)
            XCTAssertEqual(try files.configuration(), bridge)
            XCTAssertEqual(try files.backupBinary(), original)
            // The lock is free again for the next command.
            XCTAssertNoThrow(try self.agent().stop())
            XCTAssertNoThrow(try self.agent().start())
        }
    }

    func testInterruptWhileTheAgentAnswersStillEndsTheWait() throws {
        let service = ScanService(uuid: bridge.uuid, loginService: geteuid()) { _, _ in
            throw Problem("Unexpected scan")
        }
        // The interrupt arrives during the request that the agent answers,
        // at once or only after the interrupt was noticed.
        for delay in [0, 0.3] {
            let stop = Cancellation()
            let url = try serve { request in
                stop.cancel()
                Thread.sleep(forTimeInterval: delay)
                return service.handle(request)
            }
            let port = UInt16(try XCTUnwrap(url.port))
            var agent = agent()
            agent.waitUntilReady = { try Agent.waitForBridge($0, cancel: $1, port: port) }
            XCTAssertThrowsError(try agent.install(bridge, cancel: stop), "\(delay)") {
                XCTAssertEqual($0 as? Problem, Problem("Interrupted before AirScan was ready."))
            }
            // The agent that answered is taken back like one that never did.
            XCTAssertTrue(stop.cancelled)
            XCTAssertFalse(loaded)
            XCTAssertNil(try files.configuration())
            XCTAssertThrowsError(try Agent.waitForBridge(bridge.uuid, cancel: stop, port: port))
            // It is ready for a command that nothing interrupted.
            XCTAssertNoThrow(try Agent.waitForBridge(bridge.uuid, cancel: Cancellation(), port: port))
            XCTAssertTrue(Agent.responds(bridge.uuid, port: port))
        }
    }

    func testAgentThatStopsIsAwaitedThroughQueriesThatFailOrStillFindIt() throws {
        let agent = agent()
        try agent.install(bridge)
        let original = try files.backupBinary()
        // launchd takes the request to stop the agent. The next query fails,
        // the one after it still finds the agent, and the third finds none.
        (unreadableAfterBootout, lingering) = (1, 1)
        operations = []
        try agent.stop()
        XCTAssertEqual(operations, ["print", "bootout", "print", "print", "print"])
        XCTAssertFalse(loaded)
        try agent.start()
        // An update goes on from there.
        (unreadableAfterBootout, lingering) = (1, 1)
        operations = []
        XCTAssertEqual(try agent.repair(), bridge)
        XCTAssertEqual(operations, ["print", "print", "bootout", "print", "print", "print", "bootstrap"])
        XCTAssertTrue(loaded)
        // So does a removal, which leaves no file behind a stopped agent.
        (unreadableAfterBootout, lingering) = (1, 1)
        try agent.uninstall()
        XCTAssertFalse(loaded)
        XCTAssertNil(try files.configuration())
        try agent.install(bridge)

        try Data("other version".utf8).write(to: payload)
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        let changes = [{ try agent.install(replacement) }, { _ = try agent.repair() }]
        /// The update fails in the given way, and the previous agent runs
        /// again with its files. The result is what launchctl was asked.
        func assertRestored(_ failure: String, line: UInt = #line, _ change: () throws -> Void) -> [String] {
            operations = []
            XCTAssertThrowsError(try change(), line: line) {
                XCTAssertEqual($0 as? Problem, Problem(failure), line: line)
            }
            XCTAssertTrue(loaded, line: line)
            XCTAssertEqual(try? files.configuration(), bridge, line: line)
            XCTAssertEqual(try? files.backupBinary(), original, line: line)
            return operations
        }
        let unreadable = "Cannot read the AirScan agent's state. launchctl print returned 5."
        for change in changes {
            // An update that fails later starts the previous agent again.
            (unreadableAfterBootout, lingering) = (1, 1)
            bootstrapFailures = 1
            let later = assertRestored("Cannot start the AirScan agent in this login session.", change)
            XCTAssertEqual(later.suffix(4), ["bootstrap", "print", "print", "bootstrap"])
            // The queries fail for as long as the update waits, and the one
            // after them still finds the agent. That is the agent which
            // launchd is stopping, and not one that stays. It is awaited
            // again and started once it is gone.
            (unreadableAfterBootout, lingering) = (Agent.stopQueries, 1)
            let unread = assertRestored(unreadable, change)
            XCTAssertEqual(unread.count, 3 + Agent.stopQueries + 3)
            XCTAssertEqual(unread.suffix(3), ["print", "print", "bootstrap"])
            // The agent takes longer to stop than the update waits for it.
            lingering = Agent.stopQueries + 2
            let slow = assertRestored("The AirScan agent is still stopping.", change)
            XCTAssertEqual(slow.count, 3 + Agent.stopQueries + 4)
            XCTAssertEqual(slow.suffix(4), ["print", "print", "print", "bootstrap"])
        }
        // An agent that is not gone after the second wait either cannot be
        // started, and neither can one whose state stays unreadable. None is
        // started then, and the error says so.
        for change in changes {
            for stuck in [true, false] {
                (unreadableAfterBootout, lingering) = stuck ? (0, .max) : (.max, 0)
                let reason = stuck ? "The AirScan agent is still stopping." : unreadable
                operations = []
                XCTAssertThrowsError(try change(), "\(stuck)") {
                    let expected =
                        "Install failed (\(reason)). Could not restore the previous agent (\(reason))."
                    XCTAssertEqual($0 as? Problem, Problem(expected))
                }
                XCTAssertFalse(operations.contains("bootstrap"))
                XCTAssertEqual(operations.count, 3 + 2 * Agent.stopQueries)
                XCTAssertFalse(loaded)
                XCTAssertEqual(try files.configuration(), bridge)
                XCTAssertEqual(try files.backupBinary(), original)
                (unreadableAfterBootout, lingering) = (0, 0)
                try agent.start()
            }
        }
        // An agent that launchctl did not stop is still loaded when the time
        // to stop is up. That alone does not tell it from one that takes
        // longer to stop, so it is awaited once more. It is still loaded
        // after that wait, and is not started a second time.
        bootoutStatus = 5
        for change in changes {
            let refused = assertRestored("Cannot stop the AirScan agent.", change)
            XCTAssertEqual(refused.prefix(3), ["print", "print", "bootout"])
            XCTAssertEqual(refused.count, 3 + 2 * Agent.stopQueries)
            XCTAssertFalse(refused.contains("bootstrap"))
        }
    }

    func testAgentThatStopsBehindAFailedBootoutIsAwaitedLikeAnyOther() throws {
        let agent = agent()
        try agent.install(bridge)
        let original = try files.backupBinary()
        try Data("other version".utf8).write(to: payload)
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        let changes = [{ try agent.install(replacement) }, { _ = try agent.repair() }]
        let unreadable = "Cannot read the AirScan agent's state. launchctl print returned 5."
        /// The update fails in the given way, and the previous agent runs
        /// with its files. The result is what launchctl was asked.
        func assertRestored(_ failure: String, line: UInt = #line, _ change: () throws -> Void) -> [String] {
            operations = []
            XCTAssertThrowsError(try change(), line: line) {
                XCTAssertEqual($0 as? Problem, Problem(failure), line: line)
            }
            XCTAssertTrue(loaded, line: line)
            XCTAssertEqual(try? files.configuration(), bridge, line: line)
            XCTAssertEqual(try? files.backupBinary(), original, line: line)
            return operations
        }
        // launchd takes the request to stop the agent, and launchctl ends
        // with an error or by a signal. The next query still finds the agent,
        // which is gone by the one after it.
        for status in [36, 5, nil] as [Int32?] {
            bootoutResult = .some(status)
            // The agent counts as stopped once it is gone.
            lingering = 1
            operations = []
            try agent.stop()
            XCTAssertEqual(operations, ["print", "bootout", "print", "print"], "\(status as Any)")
            XCTAssertFalse(loaded)
            try agent.start()
            // An agent with a scan under way takes as long to stop as launchd
            // lets it. One wait lasts longer than that.
            lingering = 5 * AgentFiles.exitTimeout
            operations = []
            try agent.stop()
            XCTAssertEqual(operations.count, 2 + 5 * AgentFiles.exitTimeout + 1, "\(status as Any)")
            XCTAssertFalse(loaded)
            try agent.start()
            // An update goes on from there, and starts the new agent.
            lingering = 1
            operations = []
            XCTAssertEqual(try agent.repair(), bridge)
            XCTAssertEqual(
                operations, ["print", "print", "bootout", "print", "print", "bootstrap"], "\(status as Any)")
            XCTAssertTrue(loaded)
            XCTAssertEqual(try files.backupBinary(), Data("other version".utf8))
            try Data("first version".utf8).write(to: payload)
            XCTAssertEqual(try agent.repair(), bridge)
            try Data("other version".utf8).write(to: payload)
            for change in changes {
                // An update that fails later starts the previous agent again.
                lingering = 1
                bootstrapFailures = 1
                let later = assertRestored("Cannot start the AirScan agent in this login session.", change)
                XCTAssertEqual(later.suffix(4), ["bootstrap", "print", "print", "bootstrap"])
                // The queries fail for as long as the update waits, so
                // nothing tells whether launchd took the request. The wait
                // before the previous agent is started tells. The agent is
                // there for one more query, and is started once it is gone.
                (unreadableAfterRequest, lingering) = (Agent.stopQueries, 1)
                let unread = assertRestored(unreadable, change)
                XCTAssertEqual(unread.count, 3 + Agent.stopQueries + 3)
                XCTAssertEqual(unread.suffix(3), ["print", "print", "bootstrap"])
                // The agent takes longer to stop than the update waits for
                // it, and every query of that wait still finds it. That does
                // not tell that launchd refused the request. The agent is
                // awaited again, and started once it is gone.
                lingering = Agent.stopQueries + 2
                let slow = assertRestored("Cannot stop the AirScan agent.", change)
                XCTAssertEqual(slow.count, 3 + Agent.stopQueries + 4)
                XCTAssertEqual(slow.suffix(4), ["print", "print", "print", "bootstrap"])
                // No query tells it in either wait, and the error says so.
                unreadableAfterRequest = .max
                operations = []
                XCTAssertThrowsError(try change()) {
                    let expected =
                        "Install failed (\(unreadable)). Could not restore the previous agent (\(unreadable))."
                    XCTAssertEqual($0 as? Problem, Problem(expected))
                }
                XCTAssertFalse(operations.contains("bootstrap"))
                XCTAssertEqual(operations.count, 3 + 2 * Agent.stopQueries)
                self.unreadable = 0
                XCTAssertFalse(loaded)
                XCTAssertEqual(try files.configuration(), bridge)
                XCTAssertEqual(try files.backupBinary(), original)
                try agent.start()
            }
            // A removal leaves no file behind the agent that has stopped.
            lingering = 1
            try agent.uninstall()
            XCTAssertFalse(loaded)
            XCTAssertNil(try files.configuration())
            try Data("first version".utf8).write(to: payload)
            try agent.install(bridge)
            try Data("other version".utf8).write(to: payload)
        }
        // launchctl ends like that and the agent stays. The queries fail for
        // as long as the update waits, and find the agent afterwards for as
        // long as it waits again. It was not stopped, and is not started.
        bootoutResult = nil
        bootoutStatus = 5
        for change in changes {
            unreadableAfterRequest = Agent.stopQueries
            let kept = assertRestored(unreadable, change)
            XCTAssertEqual(kept.count, 3 + 2 * Agent.stopQueries)
            XCTAssertFalse(kept.contains("bootstrap"))
        }
        // A stop and a removal end with the error once the time is up.
        for change in [agent.stop, agent.uninstall] {
            operations = []
            XCTAssertThrowsError(try change()) {
                XCTAssertEqual($0 as? Problem, Problem("Cannot stop the AirScan agent."))
            }
            XCTAssertEqual(operations.count, 2 + Agent.stopQueries)
            XCTAssertTrue(loaded)
            XCTAssertEqual(try files.configuration(), bridge)
        }
    }

    func testWaitForAnAgentThatStopsEndsByTheClockWhateverItsQueriesTake() throws {
        let agent = agent()
        try agent.install(bridge)
        let second: UInt64 = 1_000_000_000
        let time = UInt64(Agent.stopQueries) * Agent.stopInterval
        XCTAssertEqual(time, UInt64(AgentFiles.exitTimeout + 5) * second)
        // launchd takes the request and the agent never ends. Each query is
        // a launchctl of its own, which takes no time, less than the fifth
        // of a second between two queries, or more than that.
        let cases: [(query: UInt64, queries: Int, pause: TimeInterval?)] = [
            (0, Agent.stopQueries, 0.2), (second / 20, Agent.stopQueries, 0.15),
            (second / 5, Agent.stopQueries, nil), (second / 2, 70, nil), (7 * second, 5, nil),
            (40 * second, 1, nil),
        ]
        for (query, queries, pause) in cases {
            (queryTime, lingering, operations, pauses) = (query, .max, [], [])
            XCTAssertThrowsError(try agent.stop(), "\(query)") {
                XCTAssertEqual($0 as? Problem, Problem("The AirScan agent is still stopping."))
            }
            // No query begins once the time is up, so the wait lasts that
            // time and what the last query takes. The time of the queries
            // is not added to that of the pauses.
            XCTAssertEqual(operations.count, 2 + queries, "\(query)")
            XCTAssertLessThan(lastQuery, stopRequested + time, "\(query)")
            XCTAssertLessThanOrEqual(clock, stopRequested + time + query, "\(query)")
            // A pause makes up the rest of a fifth of a second, and a query
            // that took that long is followed at once.
            XCTAssertEqual(pauses.count, pause == nil ? 0 : queries - 1, "\(query)")
            for length in pauses { XCTAssertEqual(length, pause ?? 0, accuracy: 1e-9, "\(query)") }
            (lingering, bootedOut, loaded) = (0, false, true)
        }
        // A pause can last longer than it was asked to, as any sleep can.
        // The clock is read again after it, and no query begins once the
        // time is up: not the one that a pause of 0.2 seconds from 34.65
        // would be in time for, 0.45 seconds later.
        for (late, queries) in [(second / 4, 78), (second, 30), (40 * second, 1)] {
            (queryTime, oversleep, lingering, operations, pauses) = (0, late, .max, [], [])
            XCTAssertThrowsError(try agent.stop(), "\(late)") {
                XCTAssertEqual($0 as? Problem, Problem("The AirScan agent is still stopping."))
            }
            XCTAssertEqual(operations.count, 2 + queries, "\(late)")
            XCTAssertLessThan(lastQuery, stopRequested + time, "\(late)")
            (lingering, bootedOut, loaded) = (0, false, true)
        }
        // A query that fails before such a pause is still the last answer.
        (oversleep, unreadableAfterBootout, lingering, operations) = (40 * second, 1, .max, [])
        XCTAssertThrowsError(try agent.stop()) {
            XCTAssertTrue("\($0)".contains("Cannot read the AirScan agent's state."), "\($0)")
        }
        XCTAssertEqual(operations, ["print", "bootout", "print"])
        (oversleep, unreadableAfterBootout, lingering, bootedOut, loaded) = (0, 0, 0, false, true)
        // The agent is gone by the third query, which ends the wait.
        (queryTime, lingering, operations) = (second / 2, 2, [])
        try agent.stop()
        XCTAssertEqual(operations, ["print", "bootout", "print", "print", "print"])
        XCTAssertEqual(clock, stopRequested + 3 * second / 2)
        try agent.start()
        // A bootout that fails is followed by that wait, and an update that
        // it ends by a second one before the previous agent is left as it
        // is. Both end by the clock.
        bootoutStatus = 5
        operations = []
        let began = clock
        XCTAssertThrowsError(try agent.repair()) {
            XCTAssertEqual($0 as? Problem, Problem("Cannot stop the AirScan agent."))
        }
        XCTAssertEqual(operations.count, 3 + 2 * 70)
        XCTAssertLessThanOrEqual(clock - began, 2 * (time + second / 2) + second)
        XCTAssertTrue(loaded)
    }

    func testNewAgentThatStopsBehindAFailedBootoutIsStillTakenBack() throws {
        var agent = agent()
        try agent.install(bridge)
        let original = try files.backupBinary()
        try Data("other version".utf8).write(to: payload)
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        // The new agent does not get ready. launchd takes the request to
        // stop it while launchctl ends with an error or by a signal, and the
        // next query still finds it.
        agent.waitUntilReady = { _, _ in
            self.lingering = 1
            throw Problem("timeout")
        }
        for status in [36, nil] as [Int32?] {
            for running in [true, false] {
                loaded = running
                bootoutResult = running ? nil : .some(status)
                agent.checkPort = { self.bootoutResult = .some(status) }
                operations = []
                XCTAssertThrowsError(try agent.install(replacement)) {
                    XCTAssertEqual($0 as? Problem, Problem("timeout"))
                }
                // It is awaited, and the previous one is back with its files.
                XCTAssertEqual(
                    operations.suffix(running ? 6 : 4),
                    ["print", "bootout", "print", "print"] + (running ? ["print", "bootstrap"] : []))
                XCTAssertEqual(loaded, running)
                XCTAssertEqual(try files.configuration(), bridge)
                XCTAssertEqual(try files.backupBinary(), original)
            }
            // A start unloads the agent that it loaded in the same way.
            loaded = false
            agent.checkPort = {}
            operations = []
            XCTAssertThrowsError(try agent.start()) { XCTAssertEqual($0 as? Problem, Problem("timeout")) }
            XCTAssertEqual(operations, ["print", "bootstrap", "print", "bootout", "print", "print"])
            XCTAssertFalse(loaded)
        }
    }

    func testNewAgentThatABootoutStoppedWithoutConfirmationIsStillTakenBack() throws {
        var agent = agent()
        try agent.install(bridge)
        let original = try files.backupBinary()
        try Data("other version".utf8).write(to: payload)
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        // The new agent does not get ready. launchctl stops it, and its next
        // query fails once.
        var failures = 1
        agent.waitUntilReady = { _, _ in
            self.unreadableAfterBootout = failures
            throw Problem("timeout")
        }
        for running in [true, false] {
            loaded = running
            operations = []
            XCTAssertThrowsError(try agent.install(replacement)) {
                XCTAssertEqual($0 as? Problem, Problem("timeout"))
            }
            // Another query finds no agent, and the previous one is back.
            XCTAssertEqual(
                operations.suffix(running ? 6 : 4),
                ["print", "bootout", "print", "print"] + (running ? ["print", "bootstrap"] : []))
            XCTAssertEqual(loaded, running)
            XCTAssertEqual(try files.configuration(), bridge)
            XCTAssertEqual(try files.backupBinary(), original)
        }
        // While the query keeps failing, nothing tells whether the new agent
        // is gone. Its files stay, and the error says so.
        failures = .max
        loaded = true
        XCTAssertThrowsError(try agent.install(replacement)) {
            XCTAssertTrue("\($0)".contains("Could not restore the previous agent"), "\($0)")
        }
        unreadableAfterBootout = 0
        XCTAssertFalse(loaded)
        XCTAssertEqual(try files.configuration(), replacement)
        XCTAssertEqual(try files.backupBinary(), Data("other version".utf8))
    }

    func testNewAgentIsTakenBackWhenTheFirstQueryOfItsStateFails() throws {
        var agent = agent()
        try agent.install(bridge)
        let original = try files.backupBinary()
        try Data("other version".utf8).write(to: payload)
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        // The new agent does not get ready, and launchd fails the query that
        // follows. Nothing has asked it to stop the agent by then.
        var failures = 1
        agent.waitUntilReady = { _, _ in
            self.unreadable = failures
            throw Problem("timeout")
        }
        for running in [true, false] {
            loaded = running
            operations = []
            XCTAssertThrowsError(try agent.install(replacement)) {
                XCTAssertEqual($0 as? Problem, Problem("timeout"))
            }
            // The second query finds the new agent, which is stopped like one
            // that the first has found. The previous one is back.
            XCTAssertEqual(
                operations.suffix(running ? 6 : 4),
                ["print", "print", "bootout", "print"] + (running ? ["print", "bootstrap"] : []))
            XCTAssertEqual(loaded, running)
            XCTAssertEqual(try files.configuration(), bridge)
            XCTAssertEqual(try files.backupBinary(), original)
        }
        // A start unloads the agent that it loaded in the same way.
        loaded = false
        operations = []
        XCTAssertThrowsError(try agent.start()) { XCTAssertEqual($0 as? Problem, Problem("timeout")) }
        XCTAssertEqual(operations, ["print", "bootstrap", "print", "print", "bootout", "print"])
        XCTAssertFalse(loaded)
        // While the query keeps failing, nothing tells whether the new agent
        // is loaded. It is left as it is, and the error says so.
        failures = 2
        operations = []
        XCTAssertThrowsError(try agent.start()) {
            XCTAssertTrue("\($0)".contains("Could not unload the agent again"), "\($0)")
        }
        XCTAssertEqual(operations, ["print", "bootstrap", "print", "print"])
        XCTAssertTrue(loaded)
        try agent.stop()
        operations = []
        XCTAssertThrowsError(try agent.install(replacement)) {
            XCTAssertTrue("\($0)".contains("Could not restore the previous agent"), "\($0)")
        }
        XCTAssertFalse(operations.contains("bootout"))
        XCTAssertTrue(loaded)
        XCTAssertEqual(try files.configuration(), replacement)
        XCTAssertEqual(try files.backupBinary(), Data("other version".utf8))
    }

    func testAgentThatAFailedBootstrapLoadedIsUnloadedAgain() throws {
        var agent = agent()
        try agent.install(bridge)
        let original = try files.backupBinary()
        try agent.stop()
        agent.waitUntilReady = { _, _ in XCTFail("launchctl reported no agent to wait for") }
        let failure = Problem("Cannot start the AirScan agent in this login session.")
        // launchd registers the service, and launchctl ends with an error or
        // by a signal before it says so.
        for status in [5, nil] as [Int32?] {
            bootstrapStatus = .some(status)
            operations = []
            XCTAssertThrowsError(try agent.start(), "\(status as Any)") {
                XCTAssertEqual($0 as? Problem, failure)
            }
            // No agent stays loaded under KeepAlive behind the error.
            XCTAssertEqual(operations, ["print", "bootstrap", "print", "bootout", "print"])
            XCTAssertFalse(loaded)
            XCTAssertEqual(try files.configuration(), bridge)
            // An installation takes such an agent back with its files.
            try Data("other version".utf8).write(to: payload)
            let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
            XCTAssertThrowsError(try agent.install(replacement)) { XCTAssertEqual($0 as? Problem, failure) }
            XCTAssertFalse(loaded)
            XCTAssertEqual(try files.configuration(), bridge)
            XCTAssertEqual(try files.backupBinary(), original)
        }
        // An agent that cannot be stopped again is named in the error.
        bootoutStatus = 5
        XCTAssertThrowsError(try agent.start()) {
            XCTAssertTrue("\($0)".contains("Could not unload the agent again"), "\($0)")
        }
        XCTAssertTrue(loaded)
        bootoutStatus = 0
        try agent.stop()
        // A bootstrap that loaded nothing leaves nothing to stop.
        bootstrapStatus = nil
        bootstrapFailures = 1
        operations = []
        XCTAssertThrowsError(try agent.start()) { XCTAssertEqual($0 as? Problem, failure) }
        XCTAssertEqual(operations, ["print", "bootstrap", "print"])
        XCTAssertFalse(loaded)
        // One that was already loaded is not started, and stays.
        loaded = true
        bootstrapStatus = .some(5)
        agent.waitUntilReady = { _, _ in }
        operations = []
        try agent.start()
        XCTAssertEqual(operations, ["print"])
        XCTAssertTrue(loaded)
    }

    func testFailedUpdateRestoresOnlyTheFilesItReplaced() throws {
        let agent = agent()
        try agent.install(bridge)
        let original = try files.backupBinary()
        try Data("other version".utf8).write(to: payload)
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        let fm = FileManager.default
        // The executable is replaced first. In a folder that takes no new
        // file, neither of the two was replaced, or only the executable.
        for folder in [files.support, files.agents] {
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            for running in [true, false] {
                loaded = running
                XCTAssertThrowsError(try agent.install(replacement), folder.path) {
                    XCTAssertFalse("\($0)".contains("Could not restore"), "\($0)")
                }
                // The file that stayed is not written again, which would fail
                // like the installation and leave the previous agent stopped.
                XCTAssertEqual(loaded, running, folder.path)
                XCTAssertEqual(try files.configuration(), bridge)
                XCTAssertEqual(try files.backupBinary(), original)
            }
        }
    }

    func testFailedRemovalLeavesTheExecutableWithItsDefinition() throws {
        let agent = agent()
        try agent.install(bridge)
        let fm = FileManager.default
        let program = Data("first version".utf8)
        /// The rights to the executable, which its owner can change in a
        /// folder that gives up no file as well.
        func permit(_ mode: Int) throws {
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: files.binary.path)
        }
        /// Both files of the agent are there, as they were installed, and
        /// the executable has the rights that it had.
        func assertInstalled(_ note: String, mode: Int = 0o700, line: UInt = #line) throws {
            XCTAssertEqual(try files.configuration(), bridge, note, line: line)
            let found = try fm.attributesOfItem(atPath: files.binary.path)[.posixPermissions] as? Int
            XCTAssertEqual(found, mode, note, line: line)
            try permit(0o700)
            XCTAssertEqual(try files.backupBinary(), program, note, line: line)
            try permit(mode)
        }
        // The executable is removed first. A folder that gives up no file
        // keeps the executable, or the definition. That one starts its
        // program at every login, so the executable is put back beside it.
        // One that cannot be read is put back like any other, since a file
        // gets another name by the rights to its folder alone.
        for (folder, kept) in [(files.support, files.binary), (files.agents, files.plist)] {
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            for mode in [0o700, 0o100, 0] {
                try permit(mode)
                XCTAssertEqual(try? files.backupBinary(), mode == 0o700 ? program : nil)
                for running in [true, false] {
                    loaded = running
                    XCTAssertThrowsError(try agent.uninstall(), "\(folder.path) \(mode)") {
                        XCTAssertEqual($0 as? Problem, Problem("Cannot remove \(kept.path)."))
                    }
                    XCTAssertFalse(loaded)
                    try assertInstalled("\(folder.path) \(mode)", mode: mode)
                }
            }
            try permit(0o700)
            // The agent that stayed is one that starts.
            try agent.start()
            XCTAssertTrue(loaded)
        }
        // Nothing but the two files is in their folders.
        for file in [files.binary, files.plist] {
            let folder = file.deletingLastPathComponent().path
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder), [file.lastPathComponent])
        }
        // An executable that cannot be read is removed all the same.
        try permit(0)
        try agent.uninstall()
        XCTAssertFalse(loaded)
        XCTAssertNil(try files.configuration())
        XCTAssertFalse(fm.fileExists(atPath: files.binary.path))
        XCTAssertFalse(fm.fileExists(atPath: files.support.path))

        // A first installation that does not start is taken back by the
        // removal of both files, and leaves no definition alone either.
        var first = self.agent()
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: files.agents.path) }
        first.waitUntilReady = { _, _ in
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: self.files.agents.path)
            throw Problem("timeout")
        }
        XCTAssertThrowsError(try first.install(bridge)) {
            XCTAssertTrue("\($0)".contains("Install failed (timeout)"), "\($0)")
            XCTAssertTrue("\($0)".contains("(Cannot remove \(files.plist.path).)"), "\($0)")
        }
        XCTAssertFalse(loaded)
        try assertInstalled("first installation")
    }

    func testAgentWhoseFilesChangeWhileItStopsIsNotRemoved() throws {
        // launchd gives the agent half a minute to stop. The lock keeps the
        // other commands of this tool out for that time, and nothing else.
        var agent = agent()
        let launch = agent.launch
        let fm = FileManager.default
        let program = Data("first version".utf8)
        /// What something else does to the files while the agent stops.
        var meanwhile: () throws -> Void = {}
        agent.launch = { args, quiet in
            let status = try launch(args, quiet)
            if args[0] == "bootout" { try meanwhile() }
            return status
        }
        /// A file with other contents in the place of another, as a tool
        /// puts it there that writes a file whole before it names it.
        func exchange(_ file: URL, for contents: Data) throws {
            let staged = file.deletingLastPathComponent().appendingPathComponent("staged")
            try contents.write(to: staged)
            XCTAssertEqual(rename(staged.path, file.path), 0)
        }
        /// The agent as it was installed, and running.
        func installed() throws {
            try? fm.removeItem(at: files.plist)
            try? fm.removeItem(at: files.binary)
            try files.install(bridge, executable: program)
            loaded = true
        }
        let changed = Problem(
            "The files of the AirScan agent changed while it was stopped. Leaving them untouched.")
        let unknown = Problem("Unrecognized LaunchAgent at \(files.plist.path). Leaving it untouched.")

        // Another tool puts its own definition in the place of the agent's.
        let foreign = try PropertyListSerialization.data(
            fromPropertyList: ["Label": AgentFiles.label, "ProgramArguments": ["/usr/bin/true"]],
            format: .xml, options: 0)
        try installed()
        meanwhile = { try exchange(self.files.plist, for: foreign) }
        operations = []
        XCTAssertThrowsError(try agent.uninstall()) { XCTAssertEqual($0 as? Problem, unknown) }
        XCTAssertEqual(operations, ["print", "bootout", "print"])
        XCTAssertFalse(loaded)
        XCTAssertEqual(try Data(contentsOf: files.plist), foreign)
        XCTAssertEqual(try Data(contentsOf: files.binary), program)
        // It stays there like one that was found from the start.
        XCTAssertThrowsError(try agent.uninstall()) { XCTAssertEqual($0 as? Problem, unknown) }
        XCTAssertEqual(try Data(contentsOf: files.plist), foreign)

        // A definition of this tool for another printer is not the agent
        // that was asked to go either.
        let other = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        try installed()
        meanwhile = { try exchange(self.files.plist, for: self.files.encoded(other)) }
        XCTAssertThrowsError(try agent.uninstall()) { XCTAssertEqual($0 as? Problem, changed) }
        XCTAssertFalse(loaded)
        XCTAssertEqual(try files.configuration(), other)
        XCTAssertEqual(try files.backupBinary(), program)

        // Neither is an agent with another program: a file that took the
        // place of the first one, and one that was written again, with
        // more bytes or with as many at a later time.
        let stamp = Date(timeIntervalSinceNow: 3600)
        let programs: [(String, () throws -> Void)] = [
            ("exchanged", { try exchange(self.files.binary, for: program) }),
            ("longer", { try Data("another version".utf8).write(to: self.files.binary) }),
            (
                "later",
                { try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: self.files.binary.path) }
            ),
            ("removed", { try fm.removeItem(at: self.files.binary) }),
        ]
        for (note, change) in programs {
            try installed()
            meanwhile = change
            XCTAssertThrowsError(try agent.uninstall(), note) {
                XCTAssertEqual($0 as? Problem, changed, note)
            }
            XCTAssertFalse(loaded, note)
            XCTAssertEqual(try files.configuration(), bridge, note)
            XCTAssertEqual(fm.fileExists(atPath: files.binary.path), note != "removed", note)
        }
        // A definition that lost its program is one without an agent.
        try installed()
        meanwhile = { try fm.removeItem(at: self.files.plist) }
        XCTAssertThrowsError(try agent.uninstall()) {
            XCTAssertEqual(
                $0 as? Problem, Problem("Found \(files.binary.path) without a matching LaunchAgent."))
        }
        XCTAssertEqual(try Data(contentsOf: files.binary), program)

        // Files that are gone by then leave nothing to remove.
        try installed()
        meanwhile = {
            try fm.removeItem(at: self.files.plist)
            try fm.removeItem(at: self.files.binary)
        }
        XCTAssertNoThrow(try agent.uninstall())
        XCTAssertFalse(loaded)
        XCTAssertNil(try files.configuration())
        // The same definition in another file is the same agent, and so is
        // a program that only got other rights. Both are removed.
        try installed()
        meanwhile = {
            try exchange(self.files.plist, for: self.files.encoded(self.bridge))
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: self.files.binary.path)
        }
        XCTAssertNoThrow(try agent.uninstall())
        XCTAssertFalse(loaded)
        XCTAssertNil(try files.configuration())
        XCTAssertFalse(fm.fileExists(atPath: files.binary.path))
        // An agent that was not running is not waited for, and is removed
        // as it was found.
        try installed()
        loaded = false
        meanwhile = { XCTFail("Nothing was asked to stop.") }
        XCTAssertNoThrow(try agent.uninstall())
        XCTAssertNil(try files.configuration())
    }

    func testAgentWhoseFilesChangeDuringAnInstallationIsNotWrittenOver() throws {
        // The lock keeps the other commands of this tool out, and nothing
        // else. The previous agent takes up to half a minute to stop, and
        // so does a new one that did not get ready. Files that something
        // else puts in the place of the agent's meanwhile are not the ones
        // that were found, or the ones that the installation wrote. They
        // are neither written over nor removed.
        var agent = agent()
        let launch = agent.launch
        let fm = FileManager.default
        let program = Data("first version".utf8)
        try Data("other version".utf8).write(to: payload)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: payload.path)
        /// What something else does to the files while an agent stops: the
        /// previous one first, then the new one that is taken back.
        var meanwhile: [() throws -> Void] = []
        agent.launch = { args, quiet in
            let status = try launch(args, quiet)
            if args[0] == "bootout", !meanwhile.isEmpty { try meanwhile.removeFirst()() }
            return status
        }
        /// A file with other contents in the place of another, as a tool
        /// puts it there that writes a file whole before it names it.
        func exchange(_ file: URL, for contents: Data) throws {
            let staged = file.deletingLastPathComponent().appendingPathComponent("staged")
            try contents.write(to: staged)
            XCTAssertEqual(rename(staged.path, file.path), 0)
        }
        /// The agent as it was installed, running or not.
        func installed(running: Bool = true) throws {
            try? fm.removeItem(at: files.plist)
            try? fm.removeItem(at: files.binary)
            try files.install(bridge, executable: program)
            (loaded, ready, operations) = (running, true, [])
        }
        let changed = Problem(
            "The files of the AirScan agent changed during the installation. Leaving them untouched.")
        let unknown = Problem("Unrecognized LaunchAgent at \(files.plist.path). Leaving it untouched.")
        let stopped = " The agent that was running stays stopped."
        let foreign = try PropertyListSerialization.data(
            fromPropertyList: ["Label": AgentFiles.label, "ProgramArguments": ["/usr/bin/true"]],
            format: .xml, options: 0)
        let other = Bridge(host: try PrinterHost("new.local"), uuid: UUID())

        // Another tool puts its own definition in the place of the agent's
        // while the previous agent stops. A repair would write the saved
        // printer over it. It stays, with the agent stopped, and nothing
        // is started from it.
        try installed()
        meanwhile = [{ try exchange(self.files.plist, for: foreign) }]
        XCTAssertThrowsError(try agent.repair()) {
            XCTAssertEqual($0 as? Problem, Problem("\(unknown)" + stopped))
        }
        XCTAssertEqual(operations, ["print", "print", "bootout", "print"])
        XCTAssertFalse(loaded)
        XCTAssertEqual(try Data(contentsOf: files.plist), foreign)
        XCTAssertEqual(try Data(contentsOf: files.binary), program)

        // A definition of this tool for another printer is not the agent
        // that was found either, and neither is another program: a file
        // that took the place of the first one, one that was written
        // again, and none.
        let stamp = Date(timeIntervalSinceNow: 3600)
        let changes: [(String, () throws -> Void)] = [
            ("definition", { try exchange(self.files.plist, for: self.files.encoded(other)) }),
            ("exchanged", { try exchange(self.files.binary, for: program) }),
            ("longer", { try Data("another version".utf8).write(to: self.files.binary) }),
            (
                "later",
                { try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: self.files.binary.path) }
            ),
            ("removed", { try fm.removeItem(at: self.files.binary) }),
        ]
        for (note, change) in changes {
            for update in [bridge, other] {
                try installed()
                meanwhile = [change]
                XCTAssertThrowsError(try agent.install(update), note) {
                    XCTAssertEqual($0 as? Problem, Problem("\(changed)" + stopped), note)
                }
                XCTAssertEqual(operations, ["print", "print", "bootout", "print"], note)
                XCTAssertFalse(loaded, note)
                XCTAssertEqual(try files.configuration(), note == "definition" ? other : bridge, note)
                let kept = note == "longer" ? Data("another version".utf8) : note == "removed" ? nil : program
                XCTAssertEqual(try files.backupBinary(), kept, note)
            }
        }
        // Files that are gone by then are not the agent that was found
        // either. Nothing is installed in their place.
        try installed()
        meanwhile = [
            {
                try fm.removeItem(at: self.files.plist)
                try fm.removeItem(at: self.files.binary)
            }
        ]
        XCTAssertThrowsError(try agent.repair()) {
            XCTAssertEqual($0 as? Problem, Problem("\(changed)" + stopped))
        }
        XCTAssertFalse(loaded)
        XCTAssertNil(try files.configuration())
        XCTAssertFalse(fm.fileExists(atPath: files.binary.path))

        // An installation that ends before it replaced a file starts the
        // previous agent again, but not from files that changed since.
        try installed()
        let stop = Cancellation()
        meanwhile = [
            {
                try exchange(self.files.plist, for: self.files.encoded(other))
                stop.cancel()
            }
        ]
        XCTAssertThrowsError(try agent.repair(cancel: stop)) {
            XCTAssertTrue("\($0)".hasPrefix("Install failed (Interrupted before the AirScan agent"), "\($0)")
            XCTAssertTrue("\($0)".hasSuffix("Could not restore the previous agent (\(changed))."), "\($0)")
        }
        XCTAssertFalse(operations.contains("bootstrap"))
        XCTAssertFalse(loaded)
        XCTAssertEqual(try files.configuration(), other)
        // With its files as they were found, it is started again.
        try installed()
        let again = Cancellation()
        meanwhile = [{ again.cancel() }]
        XCTAssertThrowsError(try agent.repair(cancel: again)) {
            XCTAssertEqual($0 as? Problem, Problem("Interrupted before the AirScan agent was replaced."))
        }
        XCTAssertEqual(operations.last, "bootstrap")
        XCTAssertTrue(loaded)
        XCTAssertEqual(try files.configuration(), bridge)
        XCTAssertEqual(try files.backupBinary(), program)

        // The same definition in another file is the same agent, and so is
        // a program that only got other rights. That agent is replaced.
        try installed()
        meanwhile = [
            {
                try exchange(self.files.plist, for: self.files.encoded(self.bridge))
                try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: self.files.binary.path)
            }
        ]
        XCTAssertNoThrow(try agent.install(other))
        XCTAssertTrue(loaded)
        XCTAssertEqual(try files.configuration(), other)
        XCTAssertEqual(try files.backupBinary(), Data("other version".utf8))

        // A new agent that does not get ready is stopped again, and the
        // previous files are put back in the place of the new ones. Files
        // that something else put there while the new agent stopped are
        // not the ones that this installation wrote. A first installation
        // would remove them, and an update would write the previous files
        // over them. They stay, and the previous agent is not started.
        let late: [(String, () throws -> Void, Data?, Data?)] = [
            (
                "definition", { try exchange(self.files.plist, for: foreign) }, foreign,
                Data("other version".utf8)
            ),
            (
                "program", { try exchange(self.files.binary, for: Data("other version".utf8)) }, nil,
                Data("other version".utf8)
            ),
            (
                "rewritten", { try Data("yet another".utf8).write(to: self.files.binary) }, nil,
                Data("yet another".utf8)
            ),
            ("removed", { try fm.removeItem(at: self.files.binary) }, nil, nil),
        ]
        for (note, change, definition, binary) in late {
            for first in [true, false] {
                let note = "\(note) \(first)"
                try installed(running: !first)
                if first {
                    try fm.removeItem(at: files.plist)
                    try fm.removeItem(at: files.binary)
                }
                ready = false
                // The previous agent stops first, where there is one.
                meanwhile = first ? [change] : [{}, change]
                XCTAssertThrowsError(try agent.install(other), note) {
                    XCTAssertEqual(
                        $0 as? Problem,
                        Problem(
                            "Install failed (timeout). Could not restore the previous agent (\(changed))."),
                        note)
                }
                XCTAssertTrue(meanwhile.isEmpty, note)
                XCTAssertEqual(operations.last, "print", note)
                XCTAssertEqual(operations.filter { $0 == "bootstrap" }.count, 1, note)
                XCTAssertFalse(loaded, note)
                let plist = try Data(contentsOf: files.plist)
                XCTAssertEqual(plist, try definition ?? files.encoded(other), note)
                XCTAssertEqual(try? Data(contentsOf: files.binary), binary, note)
            }
        }
        // Files that are as the installation wrote them are taken back.
        try installed()
        ready = false
        meanwhile = [{}, {}]
        XCTAssertThrowsError(try agent.install(other)) { XCTAssertEqual($0 as? Problem, Problem("timeout")) }
        XCTAssertTrue(loaded)
        XCTAssertEqual(try files.configuration(), bridge)
        XCTAssertEqual(try files.backupBinary(), program)
        try installed(running: false)
        try fm.removeItem(at: files.plist)
        try fm.removeItem(at: files.binary)
        ready = false
        XCTAssertThrowsError(try agent.install(other)) { XCTAssertEqual($0 as? Problem, Problem("timeout")) }
        XCTAssertFalse(loaded)
        XCTAssertNil(try files.configuration())
        XCTAssertFalse(fm.fileExists(atPath: files.binary.path))
    }

    func testAgentThatLaunchdHoldsWithoutItsFilesIsNotReportedAbsent() throws {
        // Removing the files of an agent does not stop it. launchd keeps
        // the agent that it has loaded, which goes on answering for the
        // scanner. Files that are gone therefore do not tell that the
        // service is absent. Nothing tells what launchd holds under the
        // name either, so it is not stopped, and the command says so.
        let agent = agent()
        let stray = Problem(
            "The files of the AirScan agent are gone, but launchd still holds a service named "
                + "local.g3010.airscan. It was left running, because nothing tells what it is. "
                + "To stop it, run: launchctl bootout gui/\(geteuid())/local.g3010.airscan")
        XCTAssertEqual(agent.stray, stray)
        try agent.install(bridge)
        try FileManager.default.removeItem(at: files.plist)
        try FileManager.default.removeItem(at: files.binary)
        XCTAssertNil(try files.configuration())
        for command in ["uninstall", "status"] {
            operations = []
            XCTAssertThrowsError(try Bridge.command([command], agent: agent), command) {
                XCTAssertEqual($0 as? Problem, stray, command)
            }
            XCTAssertEqual(operations, ["print"], command)
            XCTAssertTrue(loaded, command)
        }
        XCTAssertThrowsError(try agent.uninstall()) { XCTAssertEqual($0 as? Problem, stray) }
        // A state that cannot be read does not tell that no agent runs.
        queryStatus = .some(5)
        XCTAssertThrowsError(try agent.uninstall()) { XCTAssertTrue("\($0)".contains("state"), "\($0)") }
        queryStatus = nil
        // Once launchd holds none, the service is absent.
        loaded = false
        operations = []
        XCTAssertNoThrow(try Bridge.command(["uninstall"], agent: agent))
        XCTAssertNoThrow(try Bridge.command(["status"], agent: agent))
        XCTAssertEqual(operations, ["print", "print"])
    }

    func testInterruptDuringStopOrRemovalIsHeldUntilTheAgentIsGone() throws {
        var agent = agent()
        try agent.install(bridge)
        let launch = agent.launch
        var held: [Bool] = []
        agent.launch = { args, quiet in
            if args[0] == "bootout" {
                // An interrupt that is not held ends the program here, with
                // launchctl still at work and the lock released. Send one only
                // where it would not end the tests like that.
                let ignored = [SIGINT, SIGTERM].allSatisfy { number in
                    let previous = signal(number, SIG_IGN)
                    signal(number, previous)
                    return unsafeBitCast(previous, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
                }
                held.append(ignored)
                if ignored {
                    kill(getpid(), SIGINT)
                    kill(getpid(), SIGTERM)
                }
                // The lock is held for as long as launchctl runs.
                XCTAssertThrowsError(try self.agent().start()) {
                    XCTAssertTrue("\($0)".contains("Another command"), "\($0)")
                }
            }
            return try launch(args, quiet)
        }
        try Bridge.command(["stop"], agent: agent)
        XCTAssertEqual(held, [true])
        XCTAssertFalse(loaded)
        XCTAssertEqual(try files.configuration(), bridge)
        try agent.start()
        try Bridge.command(["uninstall"], agent: agent)
        XCTAssertEqual(held, [true, true])
        XCTAssertFalse(loaded)
        XCTAssertNil(try files.configuration())
        // The signals end the program again afterwards, and the lock is free.
        for number in [SIGINT, SIGTERM] {
            let previous = signal(number, SIG_DFL)
            XCTAssertEqual(unsafeBitCast(previous, to: Int.self), 0)
        }
        XCTAssertNoThrow(try self.agent().install(bridge))
    }

    func testRepairReadsTheSavedAgentUnderItsLock() throws {
        var first = agent()
        let second = agent()
        XCTAssertThrowsError(try first.repair()) { XCTAssertTrue("\($0)".contains("not installed"), "\($0)") }
        XCTAssertNil(try files.configuration())
        try first.install(bridge)
        // A repair installs the current executable for the saved printer.
        try Data("other version".utf8).write(to: payload)
        XCTAssertEqual(try first.repair(), bridge)
        XCTAssertEqual(try files.backupBinary(), Data("other version".utf8))
        XCTAssertTrue(loaded)
        // It is refused while another command changes the agent, and then
        // repairs what that command has saved.
        let replacement = Bridge(host: try PrinterHost("new.local"), uuid: UUID())
        var refused = false
        first.waitUntilReady = { _, _ in
            XCTAssertThrowsError(try second.repair()) {
                XCTAssertTrue("\($0)".contains("Another command"), "\($0)")
                refused = true
            }
        }
        try first.install(replacement)
        XCTAssertTrue(refused)
        XCTAssertEqual(try second.repair(), replacement)
        XCTAssertEqual(try files.configuration(), replacement)
        // An agent that was removed meanwhile is not put back.
        try first.uninstall()
        operations = []
        XCTAssertThrowsError(try second.repair())
        XCTAssertNil(try files.configuration())
        XCTAssertFalse(loaded)
        XCTAssertTrue(operations.isEmpty)
    }

    func testFailedFirstInstallLeavesNoAgent() throws {
        let agent = agent()
        ready = false
        XCTAssertThrowsError(try agent.install(bridge))
        XCTAssertNil(try files.configuration())
        XCTAssertFalse(loaded)
        XCTAssertThrowsError(try agent.start())
    }

    func testForegroundBridgeWithSameUUIDCannotSatisfyAgentReadiness() throws {
        let foreground = ScanService(uuid: bridge.uuid) { _, _ in throw Problem("Unexpected scan") }
        let url = try serve(foreground.handle)
        let port = UInt16(try XCTUnwrap(url.port))
        XCTAssertTrue(Agent.responds(bridge.uuid, port: port))

        var agent = agent()
        agent.checkPort = {
            XCTAssertFalse(self.loaded)
            try LoopbackServer.checkAvailable(port: port)
        }
        agent.waitUntilReady = { _, _ in XCTFail("The foreground listener must prevent bootstrap") }
        XCTAssertThrowsError(try agent.install(bridge))
        XCTAssertFalse(loaded)
        XCTAssertNil(try files.configuration())

        try files.install(bridge, executable: Data("previous".utf8))
        XCTAssertThrowsError(try agent.start())
        XCTAssertFalse(loaded)
        loaded = true
        XCTAssertThrowsError(try agent.install(bridge))
        XCTAssertTrue(loaded)
        XCTAssertEqual(try files.backupBinary(), Data("previous".utf8))
        XCTAssertTrue(Agent.responds(bridge.uuid, port: port))
    }

    func testOnlyTheLoginServiceItselfMakesALoadedAgentReady() throws {
        func listener(of user: uid_t?) throws -> UInt16 {
            let service = ScanService(uuid: bridge.uuid, loginService: user) { _, _ in
                throw Problem("Unexpected scan")
            }
            return UInt16(try XCTUnwrap(try serve(service.handle).port))
        }
        // A bridge in a terminal, the login service of another user, and
        // this user's. All three answer for the same printer.
        let foreground = try listener(of: nil)
        let foreign = try listener(of: geteuid() + 1)
        let own = try listener(of: geteuid())
        XCTAssertEqual(Agent.answer(bridge.uuid, port: foreground), .other)
        XCTAssertEqual(Agent.answer(bridge.uuid, port: foreign), .other)
        XCTAssertEqual(Agent.answer(bridge.uuid, port: own), .service)
        XCTAssertEqual(Agent.answer(bridge.uuid, port: own, user: geteuid() + 1), .other)
        XCTAssertEqual(Agent.answer(UUID(), port: own), .none)
        for port in [foreground, foreign, own] { XCTAssertTrue(Agent.responds(bridge.uuid, port: port)) }
        XCTAssertFalse(Agent.responds(UUID(), port: own))

        var agent = agent()
        try agent.install(bridge)
        // launchd holds the agent, which keeps failing to take the port that
        // another bridge has. That bridge does not make the agent ready.
        for port in [foreground, foreign] {
            agent.waitUntilReady = { try Agent.waitForBridge($0, cancel: $1, port: port, timeout: 0.2) }
            operations = []
            XCTAssertThrowsError(try agent.start(), "\(port)") {
                XCTAssertTrue("\($0)".contains("Another bridge answers for this printer"), "\($0)")
            }
            // An agent that was already loaded is not this command's to stop.
            XCTAssertEqual(operations, ["print"])
            XCTAssertTrue(loaded)
        }
        // An agent that this command loads is unloaded again, like one that
        // did not get ready. So is the agent of an installation, which the
        // other bridge can beat to the port after it was found free.
        loaded = false
        agent.checkPort = {}
        XCTAssertThrowsError(try agent.start())
        XCTAssertFalse(loaded)
        XCTAssertThrowsError(try agent.repair()) {
            XCTAssertTrue("\($0)".contains("Another bridge answers for this printer"), "\($0)")
        }
        XCTAssertFalse(loaded)
        XCTAssertEqual(try files.configuration(), bridge)
        loaded = true
        // Nothing that answers for the printer is no bridge at all.
        agent.waitUntilReady = { try Agent.waitForBridge(UUID(), cancel: $1, port: own, timeout: 0.2) }
        XCTAssertThrowsError(try agent.start()) {
            XCTAssertTrue("\($0)".contains("AirScan did not start"), "\($0)")
        }
        // The login service itself is ready.
        agent.waitUntilReady = { try Agent.waitForBridge($0, cancel: $1, port: own, timeout: 5) }
        operations = []
        XCTAssertNoThrow(try agent.start())
        XCTAssertEqual(operations, ["print"])
        XCTAssertTrue(loaded)
    }

    func testOnlyAProgramThatLaunchdStartedAsTheAgentIsTheLoginService() {
        XCTAssertEqual(AgentFiles.loginService(["XPC_SERVICE_NAME": AgentFiles.label]), geteuid())
        // A terminal, an app, another service and a program without the variable.
        for name in ["0", "application.com.apple.Terminal.1.2", AgentFiles.label + ".other", ""] {
            XCTAssertNil(AgentFiles.loginService(["XPC_SERVICE_NAME": name]), name)
        }
        XCTAssertNil(AgentFiles.loginService([:]))
        // The tests are no login service, and neither is a bridge they start.
        XCTAssertNil(AgentFiles.loginService())
    }

    func testRejectForeignPlistAndSymlink() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: files.agents, withIntermediateDirectories: true)
        let unrelated = Data("other".utf8)
        try unrelated.write(to: files.plist)
        XCTAssertThrowsError(try agent().install(bridge))
        XCTAssertThrowsError(try agent().uninstall())
        XCTAssertEqual(try Data(contentsOf: files.plist), unrelated)
        try fm.removeItem(at: files.plist)
        try fm.createSymbolicLink(at: files.plist, withDestinationURL: payload)
        XCTAssertThrowsError(try agent().install(bridge))
        XCTAssertThrowsError(try agent().uninstall())
        XCTAssertEqual(try Data(contentsOf: payload), Data("first version".utf8))
    }

    func testRepairMissingExecutableAndReuseSavedUUID() throws {
        let agent = agent()
        try agent.install(bridge)
        try agent.stop()
        try FileManager.default.removeItem(at: files.binary)
        let chosen = try Bridge.choose(["--host", "pixma.local"])
        XCTAssertEqual(chosen.host, bridge.host)
        XCTAssertNil(chosen.uuid)
        XCTAssertEqual(try agent.install(host: chosen.host, uuid: chosen.uuid), bridge)
        XCTAssertTrue(loaded)
        XCTAssertEqual(try files.configuration(), bridge)
        XCTAssertEqual(try files.backupBinary(), Data("first version".utf8))
    }

    func testInstallationChoosesTheSavedUUIDUnderItsLock() throws {
        let agent = agent()
        let host = bridge.host
        let other = try PrinterHost("new.local")
        // A printer that is installed by its host alone gets a UUID of its
        // own, and keeps it when it is installed again.
        let first = try agent.install(host: host, uuid: nil)
        XCTAssertEqual(first.host, host)
        XCTAssertEqual(try files.configuration(), first)
        XCTAssertEqual(try agent.install(host: host, uuid: nil), first)
        // A UUID that the command or the printer names takes its place,
        // and another host does not get the one that is saved.
        let named = UUID()
        XCTAssertEqual(try agent.install(host: host, uuid: named), Bridge(host: host, uuid: named))
        XCTAssertEqual(try agent.install(host: host, uuid: nil), Bridge(host: host, uuid: named))
        let moved = try agent.install(host: other, uuid: nil)
        XCTAssertEqual(moved.host, other)
        XCTAssertNotEqual(moved.uuid, named)
        XCTAssertEqual(try files.configuration(), moved)
        try agent.uninstall()

        // Another command installs the printer while this one still looks
        // for it. The UUID that is saved by then is the one to keep. Before
        // the search nothing was saved, and a UUID would have been made up.
        var searches = 0
        let lookup = PrinterLookup(
            inspect: { _ in nil },
            discover: {
                searches += 1
                try self.agent().install(self.bridge)
                return Printer(host: host)
            })
        try Bridge.command(["install"], agent: agent, lookup: lookup)
        XCTAssertEqual(searches, 1)
        XCTAssertEqual(try files.configuration(), bridge)
        XCTAssertTrue(loaded)
        // The agent that was saved before the search is replaced meanwhile.
        // Its UUID goes with it, whether the other command named one for
        // the same host or installed another printer.
        let replaced = Bridge(host: host, uuid: UUID())
        var meanwhile = replaced
        let later = PrinterLookup(
            inspect: { _ in nil },
            discover: {
                try self.agent().install(meanwhile)
                return Printer(host: host)
            })
        try Bridge.command(["install"], agent: agent, lookup: later)
        XCTAssertEqual(try files.configuration(), replaced)
        meanwhile = Bridge(host: other, uuid: UUID())
        try Bridge.command(["install"], agent: agent, lookup: later)
        let fresh = try XCTUnwrap(try files.configuration())
        XCTAssertEqual(fresh.host, host)
        XCTAssertFalse([bridge.uuid, replaced.uuid, meanwhile.uuid].contains(fresh.uuid))
        // A UUID that the printer or the command names still stands.
        let found = Printer(host: host, uuid: UUID())
        let advertised = PrinterLookup(inspect: { _ in nil }, discover: { found })
        try Bridge.command(["install"], agent: agent, lookup: advertised)
        XCTAssertEqual(try files.configuration(), Bridge(host: host, uuid: try XCTUnwrap(found.uuid)))
        try Bridge.command(["install", "--uuid", named.uuidString], agent: agent, lookup: advertised)
        XCTAssertEqual(try files.configuration(), Bridge(host: host, uuid: named))
    }
}
