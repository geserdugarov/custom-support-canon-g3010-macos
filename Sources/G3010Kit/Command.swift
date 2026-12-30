import Foundation

public enum Command {
    public static let version = "1.0.0"
    static let usage = """
        g3010 \(version) · Canon G3010 network tools for macOS

          g3010 discover    Resolve the printer's Bonjour service
          g3010 install [--host HOST] [--queue NAME] [--dry-run] [--default] [--test]
          g3010 uninstall [--queue NAME] [--dry-run | --yes]
          g3010 scan [--host HOST | --ip ADDRESS] [--queue NAME] [--list]
                     [--resolution 150|300|600] [--mode color|gray] [--paper a4|letter|full]
                     [--format jpeg|png|tiff|pdf] [--output FILE]
          g3010 bridge run|install [--host HOST | --ip ADDRESS] [--queue NAME] [--uuid UUID]
          g3010 bridge start|stop|status|uninstall
          g3010 bridge doctor [--repair]
          g3010 doctor [--host HOST | --offline] [--queue NAME]
          g3010 --version   Print the version
        """

    public static func run(_ arguments: [String]) throws {
        switch arguments {
        case [], ["-h"], ["--help"]: print(usage)
        case ["--version"]: print("g3010 \(version)")
        case ["discover"]:
            let printer = try Bonjour.discover()
            print("\(Printer.model) at \(printer.host)\n\(printer.printURI)")
        default:
            let args = Array(arguments.dropFirst())
            if args == ["--help"] || args == ["-h"] {
                print(usage)
                return
            }
            switch arguments.first {
            case "doctor": try Diagnostics.run(args)
            case "bridge": try Bridge.command(args)
            case "scan": try ScanCommand(args).run()
            case "install":
                let options = try Options(
                    args, values: Options.printer,
                    flags: ["--dry-run", "--default", "--no-default", "--test"])
                guard !(options.has("--default") && options.has("--no-default")) else {
                    throw Problem("Choose one default printer setting.")
                }
                let queue = try options.queue
                let printer = try options.host.map { Printer(host: $0) } ?? Bonjour.discover()
                try Printing().install(
                    printer, queue: queue, setDefault: options.has("--default"),
                    test: options.has("--test"), dryRun: options.has("--dry-run"))
            case "uninstall":
                let options = try Options(args, values: ["--queue"], flags: ["--yes", "--dry-run"])
                try Printing().uninstall(
                    queue: options.queue, confirmed: options.has("--yes"), dryRun: options.has("--dry-run"))
            default: throw Problem(usage)
            }
        }
    }
}
