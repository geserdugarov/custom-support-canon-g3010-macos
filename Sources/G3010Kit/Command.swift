public enum Command {
    public static let version = "1.0.0"
    public static func run(_ arguments: [String]) throws {
        guard arguments == ["--version"] else {
            throw Problem("Usage: g3010 --version")
        }
        print("g3010 \(version)")
    }
}
