import Foundation

struct AgentFiles {
    static let label = "local.g3010.airscan"
    var home = FileManager.default.homeDirectoryForCurrentUser
    var support: URL { home.appendingPathComponent("Library/Application Support/G3010") }
    var binary: URL { support.appendingPathComponent("g3010") }
    var agents: URL { home.appendingPathComponent("Library/LaunchAgents") }
    var plist: URL { agents.appendingPathComponent(Self.label + ".plist") }

    private func definition(_ bridge: Bridge) -> [String: Any] {
        [
            "Label": Self.label,
            "ProgramArguments": [
                binary.path, "bridge", "run", "--host", bridge.host.description, "--uuid",
                bridge.uuid.uuidString,
            ],
            "LimitLoadToSessionType": "Aqua",
            "RunAtLoad": true, "KeepAlive": true, "ThrottleInterval": 15, "ExitTimeOut": 30,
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
        var info = stat()
        if lstat(file.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw Problem("Cannot inspect \(file.path).")
        }
        let kind = info.st_mode & S_IFMT
        guard info.st_uid == geteuid(), kind == (directory ? S_IFDIR : S_IFREG) else {
            throw Problem("Unexpected file type or owner at \(file.path).")
        }
        return true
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

    func install(_ bridge: Bridge, executable: Data) throws {
        for folder in [agents, support] {
            if try !exists(folder, directory: true) {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            }
        }
        try replace(binary, data: executable, mode: 0o700)
        try replace(plist, data: encoded(bridge), mode: 0o600)
    }

    func restore(_ bridge: Bridge?, executable: Data?) throws {
        if let executable { try replace(binary, data: executable, mode: 0o700) } else { try remove(binary) }
        if let bridge { try replace(plist, data: encoded(bridge), mode: 0o600) } else { try remove(plist) }
        if executable == nil { rmdir(support.path) }  // Only succeeds on an empty directory.
    }

    private func remove(_ file: URL) throws {
        if try exists(file), unlink(file.path) != 0 { throw Problem("Cannot remove \(file.path).") }
    }

    private func replace(_ file: URL, data: Data, mode: mode_t) throws {
        let stage = file.deletingLastPathComponent().appendingPathComponent(".g3010-\(UUID().uuidString)")
        try data.write(to: stage, options: .withoutOverwriting)
        guard chmod(stage.path, mode) == 0, rename(stage.path, file.path) == 0 else {
            unlink(stage.path)
            throw Problem("Cannot update \(file.path).")
        }
    }
}
