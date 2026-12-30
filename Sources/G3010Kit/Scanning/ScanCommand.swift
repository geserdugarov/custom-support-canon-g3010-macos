import Foundation

struct ScanCommand {
    let host: PrinterHost?
    let queue: QueueName
    let probeOnly: Bool
    let settings: ScanSettings
    let output: ScanOutput

    init(_ args: [String]) throws {
        let scanOptions: Set<String> = ["--resolution", "--mode", "--paper", "--format", "--output"]
        let options = try Options(args, values: Options.printer.union(scanOptions), flags: ["--list"])
        host = try options.host
        queue = try options.queue
        probeOnly = options.has("--list")
        guard !probeOnly || scanOptions.allSatisfy({ options[$0] == nil }) else {
            throw Problem("Use --list with printer options only.")
        }
        guard let dpi = Int(options["--resolution"] ?? "300"),
            let mode = ScanColor(rawValue: options["--mode"]?.lowercased() ?? "color"),
            let paper = Paper(rawValue: options["--paper"]?.lowercased() ?? "a4")
        else {
            throw Problem("Choose 150/300/600 dpi, color/gray and a4/letter/full.")
        }
        let file = options["--output"].map { URL(fileURLWithPath: $0) }
        let ext = file?.pathExtension ?? ""
        let inferred = ScanFormat(extension: ext)
        guard ext.isEmpty || inferred != nil else {
            throw Problem("Use a .jpg, .png, .tif or .pdf filename.")
        }
        guard let format = ScanFormat(extension: options["--format"] ?? inferred?.rawValue ?? "jpeg"),
            inferred == nil || inferred == format
        else {
            throw Problem("Choose jpeg, png, tiff or pdf and a matching filename.")
        }
        settings = try ScanSettings(dpi: dpi, color: mode, format: format, region: paper.region)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let name = "G3010-\(formatter.string(from: Date())).\(format.suffix)"
        output = ScanOutput(url: file ?? URL(fileURLWithPath: name))
    }

    func run() throws {
        let printer = try PrinterLookup().select(host: host, queue: queue)
        let scanner = try WSScanner(host: printer.host)
        if probeOnly {
            let profile = try scanner.probe()
            let resolutions = profile.resolutions.map(String.init).joined(separator: ", ")
            print(
                "WS-Scan flatbed at \(printer.host) · \(resolutions) dpi · \(profile.colors.map(\.rawValue).joined(separator: ", "))"
            )
            return
        }

        let cancel = Cancellation()
        try withInterrupts({ cancel.cancel() }) {
            try output.write {
                print("Scanning at \(settings.dpi) dpi from \(printer.host)…")
                let bytes = try scanner.scan(settings, cancel: cancel)
                try cancel.check()
                return bytes
            }
        }
        print("Saved \(output.url.path)")
    }
}

extension WSScanner {
    func scan(_ settings: ScanSettings, cancel: Cancellation) throws -> Data {
        let image = try ScannerLock().withLock { try read(settings, cancel: cancel) }
        try cancel.check()
        return try ScanImage.convert(image, settings: settings)
    }
}

/// Keep network and filesystem cleanup out of POSIX signal handlers.
func withInterrupts(_ handler: @escaping @Sendable () -> Void, run: () throws -> Void) rethrows {
    let signals = [SIGINT, SIGTERM]
    let sources = signals.map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler(handler: handler)
        source.resume()
        return source
    }
    defer {
        sources.forEach { $0.cancel() }
        signals.forEach { signal($0, SIG_DFL) }
    }
    try run()
}
