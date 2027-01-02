import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What a reply holds: the selection alone, or the whole input media around it.
enum ScanFrame: Equatable { case selection, media }

/// Keep the returned attachment and the geometry of its successful ticket
/// together while the caller releases the scanner lock before conversion.
struct ScanImage {
    let bytes: Data
    let settings: ScanSettings
    let regionInMils: ScanRegion?
    /// The device's bed, which goes with the ticket's region.
    var bedInMils: Platen? = nil
    /// The frame that the scanner announced for this job, if it named one.
    var reported: ScanFrame? = nil
    /// The input media that the scanner announced for this job, where the
    /// area that it reported can be that. Its pixel grid can move the near
    /// edges of the media a pixel from the origin of the bed.
    var mediaInMils: ScanRegion? = nil
    /// The pixel size that the scanner announced for this job, if it did.
    var announced: PixelSize? = nil

    /// The bed's length at 600 dpi, with room for a reported bed that is
    /// somewhat longer than the nominal one.
    static let longestSide = 7200
    /// The bed's width at 600 dpi, with the same room.
    static let widestSide = 5300

    static func convert(_ bytes: Data, settings: ScanSettings) throws -> Data {
        try ScanImage(bytes: bytes, settings: settings, regionInMils: nil).convert()
    }

    /// Only accept the single-page raster types negotiated with the printer.
    func convert() throws -> Data {
        let invalid = Problem("The scanner returned an incomplete or unsupported image.")
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
            let sourceType = CGImageSourceGetType(source) as String?,
            let kind = [UTType.jpeg, .tiff, .png].first(where: { $0.identifier == sourceType }),
            // Image I/O can report a complete image even when the file was
            // cut off before its end, and decode the rest as black.
            let held = RasterFile.samples(of: bytes, as: kind),
            CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            // No pixel is turned here, so the stored rows have to be upright.
            // Otherwise the page would depend on whether a format keeps the tag.
            properties[kCGImagePropertyOrientation].map({ $0 as? Int == 1 }) ?? true,
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            (1...Self.widestSide).contains(width), (1...Self.longestSide).contains(height),
            let image = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
            image.width == width, image.height == height,
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { throw invalid }
        // A larger raster can still fit the bed, where its corner would pass
        // for the page. The announced size is that of the whole reply.
        if let announced, announced != PixelSize(width: width, height: height) {
            throw Problem(
                "The scanner returned \(width) × \(height) pixels after announcing "
                    + "\(announced.width) × \(announced.height).")
        }

        // A color scan needs its color channels. Nothing restores them. The
        // file has to hold them, and not the decoded image alone. Image I/O
        // decodes a gray JPEG of twelve bits as red, green and blue.
        let space = image.colorSpace
        let colored = held != .gray && (space?.baseColorSpace ?? space)?.model == .rgb
        guard settings.color == .gray || colored else {
            throw Problem("The scanner returned an image without color for a color scan.")
        }
        // The density that the raster states for itself, where it does.
        let stated = [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight].compactMap {
            (properties[$0] as? NSNumber)?.doubleValue
        }
        let page = try samples(
            of: selection(in: image, density: stated), reordered: held == .differences)
        let dpi = settings.dpi
        if settings.format == .pdf { return try pdf(page) }
        // Avoid a second lossy pass when a complete JPEG already carries
        // the requested pixel density. It is the page as it was decoded,
        // neither cropped nor drawn again.
        if settings.format == .jpeg, kind == .jpeg, page === image,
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
    private func selection(in image: CGImage, density: [Double]) throws -> CGImage {
        let invalid = Problem("The returned image does not match the requested scan region.")
        let r = regionInMils ?? settings.region
        let scale = r.unitsPerInch
        func pixels(_ units: Int) -> Int { (units * settings.dpi + scale / 2) / scale }
        // The selection as it was asked for. The ticket can hold less of it,
        // which the device's bed has clipped.
        let asked = settings.region
        func requested(_ units: Int) -> Int {
            (units * settings.dpi + asked.unitsPerInch / 2) / asked.unitsPerInch
        }
        // Without the limits of the device, the nominal glass is the bed.
        let glass = ScanRegion.bed(unitsPerInch: scale)
        let bed = (regionInMils == nil ? nil : bedInMils) ?? Platen(width: glass.width, height: glass.height)
        /// The pixels to keep on one axis when the reply holds the whole input
        /// `media` and when it is an already cropped `page`, where each fits.
        /// `asked` is the length of the selection before it was clipped.
        /// The media that the scanner reported begins `start` units from the
        /// origin of the bed, and the first pixel of its image lies there.
        /// The edges of the selection are that many pixels nearer in it. A
        /// selection that begins before the media begins with its image.
        func bounds(
            _ extent: Int, offset: Int, length: Int, asked: Int, bed: Int, start: Int
        ) -> (media: Range<Int>?, page: Range<Int>?, exact: Bool) {
            let skipped = pixels(start)
            let origin = max(0, pixels(offset) - skipped)
            let end = max(origin + 1, pixels(offset + length) - skipped)
            // A scanner that crops sizes the page from the region length.
            // The difference of two rounded edges can be a pixel off.
            let size = max(1, pixels(length))
            // A reply that is shorter than the unscanned strip allows has
            // lost part of the page. The strip is allowed once, for the
            // length that was asked for. What clipping took counts as lost.
            func least(of kept: Int) -> Int {
                ScanRegion.least(of: requested(asked), kept: kept, unitsPerInch: settings.dpi)
            }
            // Without a margin a short reply starts at the same pixel either
            // way. Behind a margin the media can be a pixel short, which its
            // rounded edge explains. That pixel is one of the page, so the
            // page that is cropped from the media keeps the same least
            // length as one that the scanner cropped. No media is longer
            // than the bed at this resolution, whose far edge rounds to a
            // pixel. A longer reply has another resolution.
            let fits =
                extent >= origin + least(of: end - origin) && (origin == 0 || extent >= end - 1)
                && extent <= pixels(bed) + 1 - skipped
            let media = fits ? origin..<min(end, extent) : nil
            let page = (least(of: size)...(size + 1)).contains(extent) ? 0..<min(size, extent) : nil
            // The media length is evidence of whole media only where a cropped
            // page has another length, even if the offset rounds to no pixels.
            return (media, page, extent == end && end != size)
        }
        // The reported media is measured like the ticket, which it answers.
        let media = regionInMils == nil ? nil : mediaInMils
        let width = bounds(
            image.width, offset: r.x, length: r.width, asked: asked.width, bed: bed.width,
            start: media?.x ?? 0)
        let height = bounds(
            image.height, offset: r.y, length: r.height, asked: asked.height, bed: bed.height,
            start: media?.y ?? 0)
        // The reply is one kind of frame, so a reading has to fit both axes.
        // A scanner that announced its frame has settled which one it is.
        var frame: (x: Range<Int>, y: Range<Int>)?
        if reported != .media, let x = width.page, let y = height.page { frame = (x, y) }
        // Whole media a pixel short is as long as a cropped page rounded up
        // when the offset is a few pixels. Exact media dimensions on either
        // axis take precedence over that one-pixel rounding allowance.
        if reported != .selection, let x = width.media, let y = height.media,
            frame == nil || width.exact || height.exact
        {
            // A reply that is larger than the page is the whole media only at
            // the requested resolution. Its pixels are as many as the page has
            // at a higher one, which a raster that states its density names.
            // A unit of dots per centimeter rounds that by less than a percent.
            let dpi = Double(settings.dpi)
            if width.page == nil || height.page == nil,
                let other = density.first(where: { abs($0 - dpi) * 100 > dpi })
            {
                throw Problem(
                    "The scanner returned a \(image.width) × \(image.height) pixel image at "
                        + "\(Int(other.rounded())) dpi instead of the requested \(settings.dpi) dpi.")
            }
            frame = (x, y)
        }
        guard let (x, y) = frame else { throw invalid }
        if x.count == image.width, y.count == image.height { return image }
        let rectangle = CGRect(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count)
        guard let result = image.cropping(to: rectangle) else { throw invalid }
        return result
    }

    /// The client was told what a sample of the page is: eight bits of gray,
    /// or of red, green and blue each, and nothing besides. A raster that is
    /// deeper, that looks its colors up in a table or that is transparent in
    /// places would reach some output formats as it is, so it is drawn as
    /// those samples. One that holds them already is kept. A `reordered`
    /// raster holds its bytes in another order than it names them in. It
    /// shows its colors only where it is drawn as red, green and blue. An
    /// encoder reads the bytes as they are named, with red and blue
    /// exchanged, and so does the gray that is made of them. Such a raster
    /// is therefore drawn as its colors first, whatever the page is made of.
    private func samples(of image: CGImage, reordered: Bool) throws -> CGImage {
        let gray = settings.color == .gray
        let image = reordered ? try drawn(image, gray: false) : image
        let model: CGColorSpaceModel = gray ? .monochrome : .rgb
        let opaque: [CGImageAlphaInfo] = [.none, .noneSkipLast, .noneSkipFirst]
        if image.colorSpace?.model == model, image.bitsPerComponent == 8, opaque.contains(image.alphaInfo) {
            return image
        }
        return try drawn(image, gray: gray)
    }

    /// The raster in a bitmap of its own, with eight bits of gray or of red,
    /// green and blue for each pixel.
    private func drawn(_ image: CGImage, gray: Bool) throws -> CGImage {
        let model: CGColorSpaceModel = gray ? .monochrome : .rgb
        let failure = Problem("Cannot convert the scan to \(gray ? "grayscale" : "8-bit color").")
        // Samples that only get another depth stay in their own color space.
        // The colors of a table are those of the space under it.
        let own = image.colorSpace.map { $0.baseColorSpace ?? $0 }.flatMap {
            $0.model == model && $0.supportsOutput ? $0 : nil
        }
        let space = own ?? (gray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB())
        let alpha: CGImageAlphaInfo = gray ? .none : .noneSkipLast
        guard
            let context = CGContext(
                data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue)
        else { throw failure }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        // Where the raster is transparent, the page is blank paper.
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        context.draw(image, in: bounds)
        guard let result = context.makeImage() else { throw failure }
        return result
    }

    private func pdf(_ page: CGImage) throws -> Data {
        let output = NSMutableData()
        let scale = 72 / CGFloat(settings.dpi)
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
    func write(cancel: Cancellation = Cancellation(), _ scan: () throws -> Data) throws {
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
            // An interrupt during a slow write must still keep the file back.
            try cancel.check()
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
