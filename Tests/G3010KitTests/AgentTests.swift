import XCTest

@testable import G3010Kit

final class AgentTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("Test & Agent \(UUID())")
    private var files: AgentFiles { AgentFiles(home: home) }
    private var payload: URL { home.appendingPathComponent("program") }
    private let bridge = Bridge(host: try! PrinterHost("pixma.local"), uuid: UUID())
    private var loaded = false
    private var bootstrapFailures = 0
    private var ready = true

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
                switch args[0] {
                case "print":
                    XCTAssertTrue(quiet)
                    return self.loaded
                case "bootstrap":
                    XCTAssertEqual(args.last, self.files.plist.path)
                    if self.bootstrapFailures > 0 {
                        self.bootstrapFailures -= 1
                        return false
                    }
                    self.loaded = true
                case "bootout": self.loaded = false
                default: XCTFail("Unexpected launchctl operation")
                }
                return true
            },
            checkPort: { XCTAssertFalse(self.loaded) },
            waitUntilReady: { _ in if !self.ready { throw Problem("timeout") } })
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
        agent.waitUntilReady = { _ in XCTFail("The foreground listener must prevent bootstrap") }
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
        let selected = try Bridge.select(["--host", "pixma.local"], previous: agent.requireInstalled())
        XCTAssertEqual(selected, bridge)
        try agent.install(selected)
        XCTAssertTrue(loaded)
        XCTAssertEqual(try files.backupBinary(), Data("first version".utf8))
    }
}
