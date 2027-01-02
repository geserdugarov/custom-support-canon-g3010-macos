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
    /// The selection that the scanner announced for this job, where the
    /// area that it reported can be that. Its pixel grid can move the near
    /// edges of the selection a pixel from where the ticket has them.
    var selectionInMils: ScanRegion? = nil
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
        // The densities that the raster states for itself, where it does. A
        // resolution can come without a unit, as a TIFF and the Exif data of
        // a JPEG or a PNG allow. It is then the shape of a pixel, and no
        // density. Image I/O reports its numbers as dots per inch all the
        // same, so they are left out. A JPEG can state a density in its JFIF
        // header as well, and a PNG in its pHYs chunk, each with a unit of
        // its own. Image I/O reports the Exif numbers in place of either,
        // with or without a unit. A reader that goes by the header or the
        // chunk takes the page for as large as that one says, so each
        // density that is stated there counts beside the reported one.
        // Where the unit of a resolution is the centimeter, the value 3,
        // Image I/O reports whole dots per inch: 300 for 118 dots per
        // centimeter, which are 299.72, and 303 for 119.4, which are 303.28
        // and more than a percent from 300. It keeps the two numbers as they
        // came, so those are converted here in place of what it made of them.
        let named = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let unit = named?[kCGImagePropertyTIFFResolutionUnit] as? Int
        let unitless = unit == 1
        let axes = [
            (kCGImagePropertyDPIWidth, kCGImagePropertyTIFFXResolution),
            (kCGImagePropertyDPIHeight, kCGImagePropertyTIFFYResolution),
        ]
        let reported: [Double] =
            unitless
            ? []
            : axes.compactMap { rounded, exact in
                if unit == 3, let dots = (named?[exact] as? NSNumber)?.doubleValue, dots > 0 {
                    return dots * 2.54
                }
                return (properties[rounded] as? NSNumber)?.doubleValue
            }
        let stated =
            reported + Self.density(ofHeader: properties[kCGImagePropertyJFIFDictionary] as? [CFString: Any])
            + Self.density(ofChunk: properties[kCGImagePropertyPNGDictionary] as? [CFString: Any])
        let page = try samples(
            of: selection(in: image, density: stated), reordered: held == .differences)
        let dpi = settings.dpi
        if settings.format == .pdf { return try pdf(page) }
        // Avoid a second lossy pass when a complete JPEG already carries
        // the requested pixel density. It is the page as it was decoded,
        // neither cropped nor drawn again. Numbers without a unit would
        // pass for another density with a reader that takes them for one,
        // so a JPEG that holds any is encoded again, whatever its header
        // states. So is one that states another density anywhere, which a
        // reader of that place would go by, and one whose unit is not the
        // inch, which is the unit when none is named and the value 2.
        if settings.format == .jpeg, kind == .jpeg, page === image, (unit ?? 2) == 2,
            reported == [Double(dpi), Double(dpi)], stated.allSatisfy({ $0 == Double(dpi) })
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

    /// The dots per inch across and down that the JFIF header of a JPEG
    /// states. Its unit is 1 for dots per inch and 2 for dots per
    /// centimeter. With 0 the two numbers are the shape of a pixel, like a
    /// resolution without a unit, and a density has no zero. Image I/O
    /// reports no density for such a header either.
    private static func density(ofHeader header: [CFString: Any]?) -> [Double] {
        let inches: [Int: Double] = [1: 1, 2: 2.54]
        guard let header, let unit = header[kCGImagePropertyJFIFDensityUnit] as? Int,
            let scale = inches[unit]
        else { return [] }
        let stated = [kCGImagePropertyJFIFXDensity, kCGImagePropertyJFIFYDensity].compactMap {
            (header[$0] as? NSNumber).map { $0.doubleValue * scale }
        }
        return stated.count == 2 && stated.allSatisfy { $0 > 0 } ? stated : []
    }

    /// The dots per inch across and down that the pHYs chunk of a PNG
    /// states. Its unit is 1 for pixels per meter, which Image I/O reports
    /// as they are. With 0 the two numbers are the shape of a pixel, and
    /// Image I/O reports their ratio in place of them.
    private static func density(ofChunk chunk: [CFString: Any]?) -> [Double] {
        let stated = [kCGImagePropertyPNGXPixelsPerMeter, kCGImagePropertyPNGYPixelsPerMeter].compactMap {
            (chunk?[$0] as? NSNumber).map { $0.doubleValue * 0.0254 }
        }
        return stated.count == 2 && stated.allSatisfy { $0 > 0 } ? stated : []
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
        /// The scanner's pixel grid can move the near edge of the area that
        /// it reports, and the first pixel of its image lies at that edge:
        /// `start` units from the origin of the bed for the media, and
        /// where `cropped` starts for a page. Without a report the media
        /// starts at the origin, and a page with the selection. The
        /// selection lies as many pixels into the image as it begins after
        /// that pixel. A selection that begins before the image begins
        /// with it.
        func bounds(
            _ extent: Int, offset: Int, length: Int, asked: Int, bed: Int, start: Int,
            cropped: (start: Int, length: Int)?
        ) -> (media: Range<Int>?, page: Range<Int>?, exact: Bool) {
            // A reply that is shorter than the unscanned strip allows has
            // lost part of the page. The strip is allowed once, for the
            // length that was asked for. What clipping took counts as lost.
            func least(of kept: Int) -> Int {
                ScanRegion.least(of: requested(asked), kept: kept, unitsPerInch: settings.dpi)
            }
            /// The pixels of the image that are those of `span`, which
            /// counts from the origin of the bed, where the image begins
            /// `skipped` pixels from there. The image can begin after the
            /// span and end before it. Both take pixels of the selection,
            /// and together no more than the strip allows for the whole
            /// span. So a selection that is too short to lose a pixel is
            /// there from its first one to its last.
            func held(_ span: Range<Int>, after skipped: Int) -> Range<Int>? {
                let lower = max(0, span.lowerBound - skipped)
                let upper = min(span.upperBound - skipped, extent)
                return upper - lower >= least(of: span.count) ? lower..<upper : nil
            }
            let first = pixels(offset)
            let skipped = pixels(start)
            let origin = first - skipped
            let end = max(first + 1, pixels(offset + length)) - skipped
            // A scanner that crops sizes the page from the region length.
            // The difference of two rounded edges can be a pixel off.
            let size = max(1, pixels(length))
            // Without a margin a short reply starts at the same pixel either
            // way. Behind a margin the media can be a pixel short, which its
            // rounded edge explains. That pixel is one of the page, so the
            // page that is cropped from the media keeps the same least
            // length as one that the scanner cropped. No media is longer
            // than the bed at this resolution, whose far edge rounds to a
            // pixel. A longer reply has another resolution.
            let fits = (origin <= 0 || extent >= end - 1) && extent <= pixels(bed) + 1 - skipped
            let media = fits ? held(first..<(end + skipped), after: skipped) : nil
            // A page is as long as the scanner said that it is, or as the
            // ticket asked, and can round up by a pixel.
            let longest = max(size, pixels(cropped?.length ?? length)) + 1
            let begun = pixels(cropped?.start ?? offset)
            let page = extent <= longest ? held(first..<(first + size), after: begun) : nil
            // The media length is evidence of whole media only where a cropped
            // page has another length, even if the offset rounds to no pixels.
            return (media, page, extent == end && end != size)
        }
        // The reported areas are measured like the ticket, which they answer.
        let media = regionInMils == nil ? nil : mediaInMils
        let cropped = regionInMils == nil ? nil : selectionInMils
        let width = bounds(
            image.width, offset: r.x, length: r.width, asked: asked.width, bed: bed.width,
            start: media?.x ?? 0, cropped: cropped.map { ($0.x, $0.width) })
        let height = bounds(
            image.height, offset: r.y, length: r.height, asked: asked.height, bed: bed.height,
            start: media?.y ?? 0, cropped: cropped.map { ($0.y, $0.height) })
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
    /// What the folder of the output is opened for: the search for a name
    /// in it. A test gives what a kernel before macOS 13 makes of that.
    var access = O_SEARCH
    /// What brings the page to the disk once it is in the staging file. A
    /// test gives what something else does to that file meanwhile.
    var flush: (FileHandle) throws -> Void = { try $0.synchronize() }

    /// Reserve a private staging file alongside the destination before any
    /// movement of the scanner. Publish only complete data, without replacing
    /// an existing file, directory, or symlink even if it appeared mid-scan.
    /// The folder can get another name or place while the scanner moves,
    /// and takes the staging file along. Its old path then leads nowhere, or
    /// to another folder. The staging file is therefore reached through the
    /// folder itself, which stays open, wherever that is by then. The page
    /// still goes only to the path that was asked for, and a save that fails
    /// leaves nothing of it in the folder that moved. The name of the
    /// staging file can also get to another file while the scanner moves.
    /// That one is neither saved as the page nor removed. The staging file
    /// itself stays open as well. A save that fails empties it through that
    /// descriptor, wherever the file is and whether or not its name can
    /// still be removed, and says where a file stays behind. Something else
    /// can also write to the staging file while the scanner moves, under
    /// its own name or under another. The page is written only to a file
    /// that still has its name and is still empty, and a save that fails
    /// takes out only what it wrote itself. A file that holds anything else
    /// is neither emptied nor removed. Writing a large page takes its time
    /// too, and something else can write to the file meanwhile. The file is
    /// therefore read again once the page is on the disk. It is saved only
    /// where it holds the bytes of the page and no others, and a save that
    /// fails empties it only where it holds nothing but the page, as far as
    /// that was written. The page is also its owner's alone. The staging
    /// file is made with one name and for its owner, and a file that got a
    /// second name or other rights since then would let the page be read
    /// under that name, or by others. Such a file takes no page, and one
    /// that took it is not saved. Each of these looks tells what the file
    /// is at that moment. What holds it open can write to it after the last
    /// one, as it can after the save.
    func write(cancel: Cancellation = Cancellation(), _ scan: () throws -> Data) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var existing = stat()
        guard lstat(url.path, &existing) == -1, errno == ENOENT else {
            throw Problem("Choose a new output file. Cannot create \(url.path).")
        }
        let name = ".g3010-\(UUID().uuidString).partial"
        // Names are only looked up in the folder. That takes the right to
        // search it and none to list it, like a path that leads through it.
        // A kernel before macOS 13 does not know the request and opens the
        // folder to be read, which one that only takes files refuses. The
        // staging file is then reached by its path, which such a system
        // cannot follow to a folder that moved.
        let opened = open(folder.path, access | O_CLOEXEC)
        defer { if opened >= 0 { close(opened) } }
        let (directory, partial) =
            opened >= 0 ? (opened, name) : (AT_FDCWD, folder.appendingPathComponent(name).path)
        // The file is read again before it is saved or emptied.
        let fd = openat(directory, partial, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Problem("Cannot create a file in \(folder.path).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        /// What the system holds of the file that was opened, where that
        /// can be told.
        func held() -> stat? {
            var file = stat()
            return fstat(fd, &file) == 0 ? file : nil
        }
        // The file as it was made: its kind, its rights and its owner.
        let made = held()
        /// Whether the name of the staging file still leads to the file
        /// that was opened under it.
        func staged() -> Bool {
            var entry = stat()
            guard let file = held(), fstatat(directory, partial, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
                return false
            }
            return entry.st_dev == file.st_dev && entry.st_ino == file.st_ino
        }
        /// Whether the staging file is still its owner's alone: under one
        /// name, and with the rights and the owner that it was made with.
        func secluded() -> Bool {
            guard let made, let file = held() else { return false }
            return file.st_nlink == 1 && file.st_mode == made.st_mode && file.st_uid == made.st_uid
        }
        /// Whether the staging file holds the start of `page` and nothing
        /// else: all of the page where it is `whole`, and otherwise as much
        /// of it as was written, which can be none.
        func holds(_ page: Data, whole: Bool) -> Bool {
            guard let length = held().map({ Int($0.st_size) }),
                whole ? length == page.count : length <= page.count
            else { return false }
            var buffer = [UInt8](repeating: 0, count: min(length, 1 << 20))
            var offset = 0
            while offset < length {
                let count = pread(fd, &buffer, min(buffer.count, length - offset), off_t(offset))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                let same = page.withUnsafeBytes { bytes in
                    bytes.baseAddress.map { memcmp($0 + offset, buffer, count) == 0 } ?? false
                }
                guard same else { return false }
                offset += count
            }
            // What was added while the file was read is not the page either.
            return held().map { Int($0.st_size) } == length
        }
        let moved = Problem("Could not save \(url.path). Its staging file was moved or replaced.")
        let shared = Problem("Could not save \(url.path). Its staging file got another name or other rights.")
        let foreign = Problem("Could not save \(url.path). Something else wrote to its staging file.")
        // The page, once this save has begun to write it to the staging file.
        var page: Data?
        do {
            let bytes = try scan()
            guard !bytes.isEmpty else { throw Problem("Empty scan.") }
            // The scanner took its time. The page goes to the staging file
            // as it was left: under its name and no other, with the rights
            // that it was made with, and empty. What a file holds by now
            // that has another name, or that something wrote to, would be
            // written over, and the rest of it saved with the page.
            guard staged() else { throw moved }
            guard secluded() else { throw shared }
            guard held()?.st_size == 0 else { throw foreign }
            page = bytes
            try handle.write(contentsOf: bytes)
            try flush(handle)
            // An interrupt during a slow write must still keep the file back.
            try cancel.check()
            // The page went to the file that was opened. Another file that
            // has its name by now would be saved in place of it. The write
            // took its time as well. The file that is saved is still its
            // owner's alone, and holds the page and nothing else.
            guard staged() else { throw moved }
            guard secluded() else { throw shared }
            guard holds(bytes, whole: true) else { throw foreign }
            guard renameatx_np(directory, partial, AT_FDCWD, url.path, UInt32(RENAME_EXCL)) == 0 else {
                throw Problem("Could not save \(url.path) (\(String(cString: strerror(errno)))).")
            }
        } catch {
            // A folder that gives up no name any more keeps the staging
            // file, and a file that was moved has a name that is not known
            // here. The page is taken out of either through the descriptor.
            // Only the page is. A file that this save has not written to
            // holds nothing of it, and one that it has written to holds the
            // page as far as that got. What something else put there, over
            // the page or after it, is not this save's to take out or to
            // remove, and the page then stays with it.
            let own = holds(page ?? Data(), whole: false)
            let kept =
                !own
                ? "The staging file, with \(page == nil ? "" : "the scan and ")data that is not the scan's,"
                : page == nil || ftruncate(fd, 0) == 0 ? "An empty staging file" : "The scan"
            var reason = "its name leads elsewhere"
            // Another file under the name is not this one's to remove.
            var removed = false
            if staged() {
                removed = own && unlinkat(directory, partial, 0) == 0
                if !removed {
                    reason = own ? String(cString: strerror(errno)) : "it is not removed with that data"
                }
            }
            // A file without any name left is gone once it is closed. One
            // whose name was removed counts as gone where nothing tells
            // how many names it has.
            let names = held().map { Int($0.st_nlink) }
            if names == 0 || (removed && names == nil) { throw error }
            var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
            let known =
                fcntl(fd, F_GETPATH, &path) == 0
                ? String(decoding: path.prefix { $0 != 0 }, as: UTF8.self) : nil
            // The name that was removed was not the only one. The file
            // stays under the other, which the system does not always tell.
            if removed {
                guard let known, !known.hasSuffix("/" + name) else {
                    throw Problem("\(error) \(kept) stays under a name that something else gave it.")
                }
                throw Problem("\(error) \(kept) stays at \(known) (something else gave it that name).")
            }
            let place = known ?? folder.appendingPathComponent(name).path
            throw Problem("\(error) \(kept) stays at \(place) (\(reason)).")
        }
    }
}
