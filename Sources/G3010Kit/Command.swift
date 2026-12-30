import Foundation

public enum Command {
    public static let version = "1.0.0"
    static let usage = """
        g3010 \(version) · Canon G3010 network tools for macOS

          g3010 discover    Resolve the printer's Bonjour service
          g3010 --version   Print the version
        """

    public static func run(_ arguments: [String]) throws {
        switch arguments {
        case [], ["-h"], ["--help"]: print(usage)
        case ["--version"]: print("g3010 \(version)")
        case ["discover"]:
            let printer = try Bonjour.discover()
            print("\(Printer.model) at \(printer.host)\n\(printer.printURI)")
        default: throw Problem(usage)
        }
    }
}
