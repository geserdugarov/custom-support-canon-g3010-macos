import Foundation

public enum Command {
    public static let driverURL = CUPS.driverURL
    public static let defaultQueue = QueueName.defaultName
    public static let version = "1.0.0"
    /// The UUID is the text that the printer advertises, which `--uuid` takes.
    public static func findPrinter() throws -> (host: String, id: String?) {
        let printer = try Bonjour.discover()
        return (printer.host.description, printer.id?.text)
    }

    static let usage = """
        g3010 \(version) · Canon G3010 network tools for macOS

          g3010 discover    Resolve the printer's Bonjour service
          g3010 install [--host HOST [--uuid UUID]] [--queue NAME] [--dry-run] [--default] [--test]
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
                    args, values: Options.printer.union(["--uuid"]),
                    flags: ["--dry-run", "--default", "--no-default", "--test"])
                guard !(options.has("--default") && options.has("--no-default")) else {
                    throw Problem("Choose one default printer setting.")
                }
                let queue = try options.queue
                let printer: Printer
                if let host = try options.host {
                    printer = try Printer(host: host, id: options.serviceID)
                } else {
                    guard options["--uuid"] == nil else { throw Problem("Pass --host with --uuid.") }
                    printer = try Bonjour.discover()
                }
                // An interrupt must not end this program before the CUPS tool
                // that it started, which would go on without the queue's lock.
                let stop = Cancellation()
                try withInterrupts(stop) {
                    try Printing().install(
                        printer, queue: queue, setDefault: options.has("--default"),
                        test: options.has("--test"), dryRun: options.has("--dry-run"), cancel: stop)
                }
            case "uninstall":
                let options = try Options(args, values: ["--queue"], flags: ["--yes", "--dry-run"])
                let (queue, confirmed) = (try options.queue, options.has("--yes"))
                // An interrupt must not leave the queue closed but installed.
                let stop = Cancellation()
                try withInterrupts(stop) {
                    try Printing().uninstall(
                        queue: queue, confirmed: confirmed, dryRun: options.has("--dry-run"), cancel: stop)
                }
            default: throw Problem(usage)
            }
        }
    }
}
