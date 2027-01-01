#if APP_PREVIEW
    import G3010Kit
    import SwiftUI

    @main
    enum Preview {
        @MainActor
        static func main() throws {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let check = Controller()
            precondition(check.destination.isEmpty && check.identity.isEmpty)
            check.queue = "Office"
            precondition(check.destination == ["--queue", "Office"] && check.identity == check.destination)
            check.host = " printer.local "
            precondition(check.destination == ["--queue", "Office", "--host", "printer.local"])
            precondition(check.queueName == "Office")
            check.queue = ""
            precondition(
                check.destination == ["--host", "printer.local"] && check.identity == check.destination)
            precondition(check.queueName == Command.defaultQueue)
            check.host = ""
            precondition(check.destination.isEmpty && check.identity.isEmpty)
            check.run(["doctor", "--offline"] + check.queueOptions, progress: "Checking…", success: "Done")
            let deadline = Date().addingTimeInterval(10)
            while check.busy != nil, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            guard let report = check.report, !report.failed, report.details.contains("G3000 PPD")
            else { throw CocoaError(.executableRuntimeMismatch) }

            for pane in Pane.allCases {
                let controller = Controller()
                let view = NSHostingView(rootView: Workspace(controller: controller, pane: pane))
                let window = NSWindow(
                    contentRect: CGRect(origin: .zero, size: view.fittingSize),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = view
                window.appearance = NSAppearance(
                    named: pane == .bridge || pane == .doctor ? .darkAqua : .aqua)
                view.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                view.cacheDisplay(in: view.bounds, to: rep)
                let url = URL(fileURLWithPath: ".build/\(pane.rawValue).png")
                try rep.representation(using: .png, properties: [:])?.write(to: url)
            }
        }
    }
#endif
