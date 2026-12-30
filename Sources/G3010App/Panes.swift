import G3010Kit
import SwiftUI

struct ScanPane: View {
    @EnvironmentObject var controller: Controller

    var body: some View {
        VStack(spacing: 12) {
            FormRow("Paper") {
                Picker("Paper", selection: $controller.paper) {
                    Text("A4").tag("a4")
                    Text("US Letter").tag("letter")
                    Text("Full glass").tag("full")
                }
            }
            FormRow("Resolution") {
                Picker("Resolution", selection: $controller.dpi) {
                    ForEach([150, 300, 600], id: \.self) { Text("\($0) dpi").tag($0) }
                }
            }
            FormRow("Mode") {
                Picker("Mode", selection: $controller.mode) {
                    Text("Color").tag("color")
                    Text("Grayscale").tag("gray")
                }
            }
            FormRow("Save as") {
                Picker("Save as", selection: $controller.format) {
                    ForEach(["jpeg", "png", "tiff", "pdf"], id: \.self) { Text($0.uppercased()).tag($0) }
                }
            }
            HStack {
                Button("Check Scanner") {
                    controller.run(
                        ["scan", "--list"] + controller.destination,
                        progress: "Checking scanner…", success: "Scanner responded")
                }
                Spacer()
                Button("Scan to File…", action: controller.scan).buttonStyle(PrimaryAction())
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 15)
        }
        .labelsHidden()
        .pickerStyle(SegmentedPickerStyle())
    }
}

struct PrintPane: View {
    @EnvironmentObject var controller: Controller

    private func install(preview: Bool) {
        var args = ["install", "--queue", controller.queue] + controller.identity
        if controller.makeDefault { args.append("--default") }
        if controller.testPage { args.append("--test") }
        if preview { args.append("--dry-run") }
        controller.run(
            args, progress: preview ? "Preparing preview…" : "Configuring printer…",
            success: preview ? "Preview ready. No changes made." : "Printer configured", showDetails: preview)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            FormRow("Queue") {
                TextField("Canon_G3010", text: $controller.queue)
                    .textFieldStyle(RoundedBorderTextFieldStyle()).accessibilityLabel("Print queue")
            }
            Text("A4 plain paper  ·  Color  ·  One-sided  ·  Sharing off").foregroundColor(.secondary)
            Toggle("Make this the default printer", isOn: $controller.makeDefault)
            Toggle("Print one test page after setup", isOn: $controller.testPage)
            if let url = URL(string: Command.driverURL) {
                Link("Download the G3000 driver from Canon ↗", destination: url)
            }
            HStack {
                Button("Remove…") { controller.confirmRemoval(printer: true) }
                Spacer()
                Button("Preview") { install(preview: true) }
                Button("Set Up Printer") { install(preview: false) }.buttonStyle(PrimaryAction())
            }
            .padding(.top, 11)
        }
    }
}

struct BridgePane: View {
    @EnvironmentObject var controller: Controller

    private func act(_ action: String, title: String) {
        var args = ["bridge", action]
        if action == "install" { args += controller.identity }
        controller.run(
            args, progress: "Updating service status…", success: title, showDetails: action == "status")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(
                "Install a login service for this Mac account. It makes the flatbed visible under Shared in Image Capture while you’re signed in."
            )
            .fixedSize(horizontal: false, vertical: true)
            Text("Other accounts and apps on this Mac can access the scanner while the service is running.")
                .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Install & Start") { act("install", title: "Image Capture service installed") }
                    .buttonStyle(PrimaryAction())
                Button("Start") { act("start", title: "Service started") }
                Button("Stop") { act("stop", title: "Stopped until next login") }
                Button("Status") { act("status", title: "Service status available") }
                Spacer()
                Button("Remove…") { controller.confirmRemoval(printer: false) }
            }
            HStack {
                Spacer()
                Button("Open Image Capture") {
                    if let url = NSWorkspace.shared.urlForApplication(
                        withBundleIdentifier: "com.apple.Image_Capture")
                    {
                        NSWorkspace.shared.open(url)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 15)
        }
    }
}

struct DiagnosticPane: View {
    @EnvironmentObject var controller: Controller

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Mac only", systemImage: "desktopcomputer").font(.headline)
            Text("Check the driver, print queue and login service offline.").foregroundColor(.secondary)
            Button("Check Mac") {
                controller.run(
                    ["doctor", "--offline", "--queue", controller.queue],
                    progress: "Checking local settings…", success: "Local report ready", showDetails: true)
            }
            Divider().padding(.vertical, 2)
            Label("Mac and printer", systemImage: "network").font(.headline)
            Text("Also ask the printer for its scan settings.").foregroundColor(.secondary)
            Button("Check Both") {
                controller.run(
                    ["doctor", "--queue", controller.queue] + controller.destination,
                    progress: "Contacting scanner…", success: "Printer report ready", showDetails: true)
            }.buttonStyle(PrimaryAction())
        }
    }
}

private struct PrimaryAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 15)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
    }
}
