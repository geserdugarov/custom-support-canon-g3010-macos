import AppKit
import G3010Kit
import SwiftUI
import UniformTypeIdentifiers

/// Keep UI actions on the same CLI path as Terminal users. The app has a
/// private, signed copy of the helper and never searches the user's PATH.
@MainActor
final class Controller: ObservableObject {
    struct Report {
        let title: String
        let details: String
        var failed = false
        var output: URL?
    }

    @Published var report: Report?
    @Published private(set) var busy: String?
    @Published private(set) var scanning = false
    @Published var host = ""
    @Published var queue = Command.defaultQueue

    @Published var dpi = 300
    @Published var mode = "color"
    @Published var paper = "a4"
    @Published var format = "jpeg"
    @Published var makeDefault = false
    @Published var testPage = false

    private var found: (host: String, id: UUID?)?
    private var process: Process?

    // An empty field means the default queue shown as its placeholder.
    var queueName: String { queue.isEmpty ? Command.defaultQueue : queue }

    // Only a custom queue should bypass the saved scanner host.
    var queueOptions: [String] {
        queueName == Command.defaultQueue ? [] : ["--queue", queueName]
    }

    var destination: [String] {
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return queueOptions + (address.isEmpty ? [] : ["--host", address])
    }

    var identity: [String] {
        if host == found?.host, let uuid = found?.id {
            return destination + ["--uuid", uuid.uuidString]
        }
        return destination
    }

    func find() {
        guard busy == nil else { return }
        busy = "Looking for the printer…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Command.findPrinter() }
            DispatchQueue.main.async {
                self.busy = nil
                switch result {
                case .success(let device):
                    self.found = device
                    self.host = device.host
                    self.report = Report(title: "Found Canon G3010 series", details: device.host)
                case .failure(let error):
                    self.report = Report(
                        title: "Enter the printer’s IP address or .local name.",
                        details: String(describing: error), failed: true)
                }
            }
        }
    }

    func run(
        _ args: [String], progress: String, success: String, output: URL? = nil, showDetails: Bool = false
    ) {
        guard busy == nil, let executable = Bundle.main.executableURL else { return }
        let task = Process()
        task.executableURL = executable.deletingLastPathComponent().appendingPathComponent("g3010")
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        task.standardInput = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            report = Report(
                title: "Cannot open the g3010 helper", details: error.localizedDescription, failed: true)
            return
        }
        process = task
        busy = progress
        scanning = output != nil
        DispatchQueue.global(qos: .userInitiated).async {
            let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let message = String(decoding: bytes, as: UTF8.self).trimmingCharacters(
                in: .whitespacesAndNewlines)
            let ok = task.terminationReason == .exit && task.terminationStatus == 0
            DispatchQueue.main.async {
                self.process = nil
                self.busy = nil
                self.scanning = false
                let reason = message.components(separatedBy: .newlines).first { $0.hasPrefix("g3010: ") }
                self.report = Report(
                    title: ok ? success : reason.map { String($0.dropFirst(7)) } ?? "Action failed",
                    details: message, failed: !ok, output: ok ? output : nil)
                if showDetails { self.showReport() }
            }
        }
    }

    func cancel() {
        guard scanning, let process, process.isRunning else { return }
        busy = "Cancelling scan…"
        scanning = false
        process.interrupt()
    }

    func scan() {
        let panel = NSSavePanel()
        let ext = format == "jpeg" ? "jpg" : format
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd-HHmmss"
        panel.title = "Save scan"
        panel.prompt = "Scan"
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Scan-\(date.string(from: Date())).\(ext)"
        if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let settings = [
            "--resolution", String(dpi), "--mode", mode, "--paper", paper,
            "--format", format, "--output", url.path,
        ]
        run(
            ["scan"] + destination + settings, progress: "Scanning at \(dpi) dpi…",
            success: "Saved \(url.lastPathComponent)", output: url)
    }

    func showReport() {
        guard let report else { return }
        let alert = NSAlert()
        alert.messageText = report.title
        alert.informativeText = report.details
        alert.alertStyle = report.failed ? .warning : .informational
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Copy Details")
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report.details, forType: .string)
        }
    }

    func confirmRemoval(printer: Bool) {
        let alert = NSAlert()
        alert.messageText = printer ? "Remove \(queueName)?" : "Remove the Image Capture service?"
        alert.informativeText =
            printer
            ? "This removes the empty print queue. The Canon driver and scanning settings stay in place."
            : "This stops the bridge and removes its login item. You can still scan directly in G3010."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        let args = printer ? ["uninstall", "--queue", queueName, "--yes"] : ["bridge", "uninstall"]
        run(args, progress: "Removing…", success: printer ? "Print queue removed" : "Login service removed")
    }
}
