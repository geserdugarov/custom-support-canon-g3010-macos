import SwiftUI

/// Rasterize the app's own SwiftUI artwork at each macOS icon size.
@main
enum Icon {
    @MainActor
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        let tile = RoundedRectangle(cornerRadius: 190, style: .continuous)
        let image = ZStack {
            tile.fill(
                LinearGradient(
                    gradient: Gradient(colors: [
                        Color(red: 0.90, green: 0.99, blue: 1),
                        Color(red: 0.25, green: 0.64, blue: 0.98),
                    ]), startPoint: .top, endPoint: .bottom)
            )
            .overlay(tile.strokeBorder(Color.white.opacity(0.4), lineWidth: 5))
            .frame(width: 824, height: 824)
            .shadow(color: Color.black.opacity(0.22), radius: 18, y: 15)
            PrinterArt().scaleEffect(4.8)
        }.frame(width: 1024, height: 1024)
        for size in [16, 32, 128, 256, 512] {
            for scale in 1...2 {
                let renderer = ImageRenderer(content: image)
                renderer.scale = CGFloat(size * scale) / 1024
                guard let cgImage = renderer.cgImage,
                    let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
                else { throw CocoaError(.fileWriteUnknown) }
                let filename = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
                try png.write(to: folder.appendingPathComponent(filename))
            }
        }
    }
}
