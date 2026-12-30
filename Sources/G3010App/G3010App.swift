import G3010Kit
import SwiftUI

#if !APP_PREVIEW
    @main
    struct G3010App: App {
        @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
        @StateObject private var controller = Controller()

        var body: some Scene {
            WindowGroup("G3010") {
                Workspace(controller: controller).onAppear { delegate.controller = controller }
            }
            .windowStyle(HiddenTitleBarWindowStyle())
            .commands { CommandGroup(replacing: .newItem) {} }
        }
    }

    final class AppDelegate: NSObject, NSApplicationDelegate {
        weak var controller: Controller?
        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            guard let controller, controller.busy != nil else { return .terminateNow }
            NSSound.beep()
            sender.windows.first?.makeKeyAndOrderFront(nil)
            return .terminateCancel
        }
    }

#endif

enum Pane: String, CaseIterable, Identifiable {
    case scan = "Scan"
    case print = "Printing"
    case bridge = "Image Capture"
    case doctor = "Diagnostics"
    var id: Self { self }

    var icon: String {
        switch self {
        case .scan: "doc.viewfinder"
        case .print: "printer"
        case .bridge: "photo.on.rectangle"
        case .doctor: "stethoscope"
        }
    }

    var heading: String {
        switch self {
        case .scan: "Scan a document"
        case .print: "Set up printing"
        case .bridge: "Use Image Capture"
        case .doctor: "Check your setup"
        }
    }

    var hint: String {
        switch self {
        case .scan: "Place the page face down on the glass and close the lid."
        case .print: "Use the Canon G3000 driver to print over your local network."
        case .bridge: "Make the scanner available to macOS apps at login."
        case .doctor: "Check this Mac or test the scanner without moving the scan head."
        }
    }
}

struct Workspace: View {
    @ObservedObject var controller: Controller
    @State var pane = Pane.scan

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(pane.heading).font(.system(size: 25, weight: .bold))
                    Text(pane.hint).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, 23)
                address
                Divider().padding(.vertical, 18)
                Group {
                    switch pane {
                    case .scan: ScanPane()
                    case .print: PrintPane()
                    case .bridge: BridgePane()
                    case .doctor: DiagnosticPane()
                    }
                }
                .environmentObject(controller)
                .disabled(controller.busy != nil)
                Spacer(minLength: 12)
                Divider()
                footer.frame(height: 55)
            }
            .padding(.horizontal, 30)
            .padding(.top, 38)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(NSColor.controlBackgroundColor))
        }
        .frame(width: 742, height: 466)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            PrinterArt().scaleEffect(0.72).frame(height: 114).accessibilityHidden(true)
            Text("Canon G3010").font(.system(size: 18, weight: .semibold))
            Text("Network tools").font(.callout).foregroundColor(.secondary).padding(.top, 3)
            Spacer().frame(height: 32)
            ForEach(Pane.allCases) { item in
                Button {
                    pane = item
                    controller.report = nil
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.icon).frame(width: 20).foregroundColor(.accentColor)
                        Text(item.rawValue).fontWeight(pane == item ? .semibold : .regular)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 35)
                    .background(
                        RoundedRectangle(cornerRadius: 7).fill(
                            pane == item ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(controller.busy != nil)
                .accessibilityAddTraits(pane == item ? .isSelected : [])
                .padding(.bottom, 3)
            }
            Spacer()
            Text("G3010 for Mac  ·  \(Command.version)").font(.caption).foregroundColor(.secondary)
        }
        .padding(.horizontal, 13)
        .padding(.top, 32)
        .padding(.bottom, 20)
        .frame(width: 191)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var address: some View {
        FormRow("Printer") {
            TextField("Automatic, or enter an IP address", text: $controller.host)
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .accessibilityLabel("Printer hostname or local IPv4 address")
                .help("Leave blank for automatic selection, or enter a .local name or private IPv4 address.")
            Button("Find", action: controller.find)
                .help("Look up the default Canon G3010 series Bonjour service.")
        }
        .disabled(controller.busy != nil)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let progress = controller.busy {
                ProgressView().controlSize(.small)
                Text(progress)
                Spacer()
                if controller.scanning { Button("Cancel", action: controller.cancel) }
            } else if let report = controller.report {
                Image(systemName: report.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundColor(report.failed ? .orange : .green)
                Text(report.title).lineLimit(2).help(report.title)
                Spacer()
                if let url = report.output {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                Button("Details", action: controller.showReport)
            } else {
                Image(systemName: "wifi").foregroundColor(.secondary)
                Text("Connect the Mac and printer to the same network.").foregroundColor(.secondary)
                Spacer()
            }
        }
        .font(.callout)
    }
}

struct FormRow<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }
    var body: some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 82, alignment: .leading)
            content()
        }
        .frame(minHeight: 25)
    }
}
