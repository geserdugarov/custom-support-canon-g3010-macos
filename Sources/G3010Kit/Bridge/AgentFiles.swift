import Foundation

struct AgentFiles {
    static let label = "local.g3010.airscan"
    /// The seconds that launchd gives the agent to exit once it is asked to
    /// stop, before it kills it. The agent can need most of them: it lets
    /// the requests that are under way finish for up to 25 seconds.
    static let exitTimeout = 30
    var home = FileManager.default.homeDirectoryForCurrentUser
    var support: URL { home.appendingPathComponent("Library/Application Support/G3010") }
    var binary: URL { support.appendingPathComponent("g3010") }
    var agents: URL { home.appendingPathComponent("Library/LaunchAgents") }
    var plist: URL { agents.appendingPathComponent(Self.label + ".plist") }

    /// The user whose login service this process is, and nil for a program
    /// that something else has started, like a bridge in a terminal. launchd
    /// names the service that it starts a program as in this variable, which
    /// is the label of the agent here and of no other program.
    static func loginService(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> uid_t? {
        environment["XPC_SERVICE_NAME"] == label ? geteuid() : nil
    }

    private func definition(_ bridge: Bridge) -> [String: Any] {
        [
            "Label": Self.label,
            "ProgramArguments": [
                binary.path, "bridge", "run", "--host", bridge.host.description, "--uuid",
                bridge.uuid.uuidString,
            ],
            "LimitLoadToSessionType": "Aqua",
            "RunAtLoad": true, "KeepAlive": true, "ThrottleInterval": 15,
            "ExitTimeOut": Self.exitTimeout,
            "ProcessType": "Background",
        ]
    }

    func encoded(_ bridge: Bridge) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: definition(bridge), format: .xml, options: 0)
    }

    private func decode(_ bytes: Data) throws -> Bridge {
        let invalid = Problem("Unrecognized LaunchAgent at \(plist.path). Leaving it untouched.")
        guard
            let dict = try? PropertyListSerialization.propertyList(from: bytes, format: nil)
                as? [String: Any],
            let args = dict["ProgramArguments"] as? [String], args.count == 7,
            let host = try? PrinterHost(args[4]), let uuid = UUID(uuidString: args[6])
        else { throw invalid }
        let bridge = Bridge(host: host, uuid: uuid)
        guard NSDictionary(dictionary: definition(bridge)).isEqual(to: dict) else { throw invalid }
        return bridge
    }

    /// Never follow a symlink at a path the installer can replace or remove.
    private func exists(_ file: URL, directory: Bool = false) throws -> Bool {
        try inspect(file, directory: directory) != nil
    }

    /// What the system holds of a file of this user, and nil where there
    /// is none.
    private func inspect(_ file: URL, directory: Bool = false) throws -> stat? {
        var info = stat()
        if lstat(file.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw Problem("Cannot inspect \(file.path).")
        }
        let kind = info.st_mode & S_IFMT
        guard info.st_uid == geteuid(), kind == (directory ? S_IFDIR : S_IFREG) else {
            throw Problem("Unexpected file type or owner at \(file.path).")
        }
        return info
    }

    func configuration() throws -> Bridge? {
        _ = try exists(agents, directory: true)
        _ = try exists(support, directory: true)
        let hasBinary = try exists(binary)
        guard try exists(plist) else {
            if hasBinary { throw Problem("Found \(binary.path) without a matching LaunchAgent.") }
            return nil
        }
        return try decode(Data(contentsOf: plist))
    }

    func backupBinary() throws -> Data? {
        try exists(binary) ? Data(contentsOf: binary) : nil
    }

    /// The agent as it is installed: the printer of its definition, and
    /// what tells its program from a file that took its place or that was
    /// written again. That is where the program is kept, its size and when
    /// it was last written. The program itself is not read, because one
    /// that gives no right to read it is an agent's all the same.
    struct Installation: Equatable {
        let bridge: Bridge
        let program: [Int64]?
    }

    /// The agent that is installed, and nil where there is none. A
    /// definition that is not known here ends this like `configuration`.
    func installation() throws -> Installation? {
        guard let bridge = try configuration() else { return nil }
        return Installation(bridge: bridge, program: try inspect(binary).map(mark))
    }

    /// What tells a file from one that took its place or that was written
    /// again: where it is kept, its size and when it was last written.
    private func mark(_ info: stat) -> [Int64] {
        [
            Int64(info.st_dev), Int64(bitPattern: info.st_ino), info.st_size,
            Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec),
        ]
    }

    /// The two files of an agent. An installation that fails has replaced
    /// both of them, only the first or neither.
    enum Part: CaseIterable { case binary, plist }

    private func file(_ part: Part) -> URL { part == .binary ? binary : plist }

    /// `replaced` gets each file once the new one is in its place, with
    /// what tells that file from one that takes its place later.
    func install(_ bridge: Bridge, executable: Data, replaced: (Part, [Int64]) -> Void = { _, _ in }) throws {
        for folder in [agents, support] {
            if try !exists(folder, directory: true) {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            }
        }
        replaced(.binary, try replace(binary, data: executable, mode: 0o700))
        replaced(.plist, try replace(plist, data: encoded(bridge), mode: 0o600))
    }

    /// Whether each of the given files is still the one that an
    /// installation put in its place, by what `install` told of it. A file
    /// that is gone, that another file took the place of or that was
    /// written again is not.
    func holds(_ placed: [Part: [Int64]]) throws -> Bool {
        try placed.allSatisfy { part, placed in try inspect(file(part)).map(mark) == placed }
    }

    /// Put back the given files, or remove those that were not there. A file
    /// that an installation did not replace is as it was. Writing it again
    /// changes nothing and can fail for the reason that the installation did.
    /// The definition starts its program at every login and keeps it
    /// running, so it is not left behind without one. Where both files are
    /// to go, the program only gets another name in its folder until the
    /// definition is gone. That takes the right to remove it and none to
    /// read it. Where the definition cannot be removed, the program gets
    /// its name back, and the agent is as it was installed.
    func restore(_ bridge: Bridge?, executable: Data?, only parts: Set<Part> = Set(Part.allCases)) throws {
        if bridge == nil, executable == nil, parts.isSuperset(of: Part.allCases) {
            let aside = support.appendingPathComponent(".g3010-\(UUID().uuidString)")
            let held = try exists(binary)
            if held, rename(binary.path, aside.path) != 0 { throw Problem("Cannot remove \(binary.path).") }
            do { try remove(plist) } catch let failure {
                guard held, rename(aside.path, binary.path) != 0 else { throw failure }
                let reason = String(cString: strerror(errno))
                throw Problem("\(failure) Could not put back \(binary.path) either (\(reason)).")
            }
            if held, unlink(aside.path) != 0 { throw Problem("Cannot remove \(aside.path).") }
        } else {
            if parts.contains(.binary) { try put(executable, at: binary, mode: 0o700) }
            if parts.contains(.plist) { try put(bridge.map(encoded), at: plist, mode: 0o600) }
        }
        if executable == nil { rmdir(support.path) }  // Only succeeds on an empty directory.
    }

    /// A file with the given contents, or none where there are none.
    private func put(_ data: Data?, at file: URL, mode: mode_t) throws {
        if let data { try replace(file, data: data, mode: mode) } else { try remove(file) }
    }

    private func remove(_ file: URL) throws {
        if try exists(file), unlink(file.path) != 0 { throw Problem("Cannot remove \(file.path).") }
    }

    /// The result tells the new file from any other. It is read before the
    /// file gets its name, which changes none of it, so it is the file
    /// that was written here and not one that took the name since.
    @discardableResult
    private func replace(_ file: URL, data: Data, mode: mode_t) throws -> [Int64] {
        let stage = file.deletingLastPathComponent().appendingPathComponent(".g3010-\(UUID().uuidString)")
        try data.write(to: stage, options: .withoutOverwriting)
        var written = stat()
        guard chmod(stage.path, mode) == 0, lstat(stage.path, &written) == 0,
            rename(stage.path, file.path) == 0
        else {
            unlink(stage.path)
            throw Problem("Cannot update \(file.path).")
        }
        return mark(written)
    }
}
