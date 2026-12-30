import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ScanImage {
    /// Only accept the single-page raster types negotiated with the printer.
    static func convert(_ bytes: Data, settings: ScanSettings) throws -> Data {
        let invalid = Problem("The scanner returned an incomplete or unsupported image.")
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
            let sourceType = CGImageSourceGetType(source) as String?,
            [UTType.jpeg, .tiff, .png].map(\.identifier).contains(sourceType),
            CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            (1...5300).contains(width), (1...7200).contains(height),
            let image = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
            image.width == width, image.height == height,
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { throw invalid }

        let selected = try selection(in: image, settings: settings)
        let gray = settings.color == .gray && selected.colorSpace?.model != .monochrome
        let page = try gray ? grayscale(selected) : selected
        let dpi = settings.dpi
        if settings.format == .pdf { return try pdf(page, dpi: dpi) }
        // Avoid a second lossy pass when a complete JPEG already carries
        // the requested pixel density.
        if settings.format == .jpeg, sourceType == UTType.jpeg.identifier, !gray,
            page.width == width, page.height == height,
            properties[kCGImagePropertyDPIWidth] as? Int == dpi,
            properties[kCGImagePropertyDPIHeight] as? Int == dpi
        {
            return bytes
        }
        let output = NSMutableData()
        let type: UTType =
            switch settings.format {
            case .jpeg: .jpeg
            case .png: .png
            case .tiff: .tiff
            case .pdf: .pdf
            }
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)
        else { throw Problem("Cannot create the image encoder.") }
        let options: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi,
            kCGImageDestinationLossyCompressionQuality: 0.97,
        ]
        CGImageDestinationAddImage(destination, page, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Problem("Image encoding failed.") }
        return output as Data
    }

    /// Some devices return the whole input media, including the margins
    /// before the requested region. Never pass that whole frame to the client.
    private static func selection(in image: CGImage, settings: ScanSettings) throws -> CGImage {
        let invalid = Problem("The returned image does not match the requested scan region.")
        func pixels(_ units: Int) -> Int { (units * settings.dpi + 150) / 300 }
        func bounds(_ extent: Int, offset: Int, length: Int) throws -> Range<Int> {
            let size = max(1, pixels(length))
            // WS-Scan rounds the edges to thousandths of an inch. Accept
            // one pixel of rounding or a shorter image at the platen edge.
            if extent <= size + 1 { return 0..<min(size, extent) }
            let origin = pixels(offset)
            guard origin < extent, extent >= origin + size - 1 else { throw invalid }
            return origin..<min(origin + size, extent)
        }
        let r = settings.region
        let x = try bounds(image.width, offset: r.x, length: r.width)
        let y = try bounds(image.height, offset: r.y, length: r.height)
        if x.count == image.width, y.count == image.height { return image }
        let rectangle = CGRect(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count)
        guard let result = image.cropping(to: rectangle) else { throw invalid }
        return result
    }

    private static func grayscale(_ image: CGImage) throws -> CGImage {
        let failure = Problem("Cannot convert the scan to grayscale.")
        guard
            let context = CGContext(
                data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { throw failure }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let result = context.makeImage() else { throw failure }
        return result
    }

    private static func pdf(_ page: CGImage, dpi: Int) throws -> Data {
        let output = NSMutableData()
        let scale = 72 / CGFloat(dpi)
        var box = CGRect(x: 0, y: 0, width: CGFloat(page.width) * scale, height: CGFloat(page.height) * scale)
        guard let consumer = CGDataConsumer(data: output),
            let context = CGContext(consumer: consumer, mediaBox: &box, nil)
        else { throw Problem("Cannot create the PDF page.") }
        context.beginPDFPage(nil)
        context.draw(page, in: box)
        context.endPDFPage()
        context.closePDF()
        return output as Data
    }
}

struct ScanOutput {
    let url: URL

    /// Reserve a private staging file alongside the destination before any
    /// movement of the scanner. Publish only complete data, without replacing
    /// an existing file, directory, or symlink even if it appeared mid-scan.
    func write(_ scan: () throws -> Data) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var existing = stat()
        guard lstat(url.path, &existing) == -1, errno == ENOENT else {
            throw Problem("Choose a new output file. Cannot create \(url.path).")
        }
        let partial = folder.appendingPathComponent(".g3010-\(UUID().uuidString).partial")
        let fd = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Problem("Cannot create a file in \(folder.path).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            let bytes = try scan()
            guard !bytes.isEmpty else { throw Problem("Empty scan.") }
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            try handle.close()
            guard renamex_np(partial.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
                throw Problem("Could not save \(url.path). \(String(cString: strerror(errno)))")
            }
        } catch {
            try? handle.close()
            unlink(partial.path)
            throw error
        }
    }
}
