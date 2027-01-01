import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import G3010Kit

extension ScanFixtures {
    static func sample(width: Int = 300, height: Int = 150, highlight: CGRect? = nil) throws -> Data {
        let canvas = try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 0.9, green: 0.1, blue: 0.4, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if var highlight {
            // The scanner uses a top-left origin and Core Graphics draws bottom-up.
            highlight.origin.y = CGFloat(height) - highlight.maxY
            canvas.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            canvas.fill(highlight)
        }
        let output = NSMutableData()
        let target = try XCTUnwrap(
            CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        return output as Data
    }

    /// Settings for a reply of the given pixel size at 300 dpi.
    static func settings(
        _ width: Int = 300, _ height: Int = 150, color: ScanColor = .color, format: ScanFormat = .jpeg
    ) throws -> ScanSettings {
        try ScanSettings(color: color, format: format, region: ScanRegion(width: width, height: height))
    }

    static var square: ScanSettings { get throws { try settings(600, 600) } }

    /// The same pixels in another file type, with the given image properties.
    static func encoded(_ sample: Data, as type: UTType, _ properties: [CFString: Any] = [:]) throws -> Data {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(sample as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let output = NSMutableData()
        let target = try XCTUnwrap(
            CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        return output as Data
    }

    /// An uncompressed TIFF as a scanner writes it: the directory, then the rows.
    static func tiff(width: Int, height: Int, littleEndian: Bool) -> Data {
        func bytes(_ value: Int, _ count: Int) -> [UInt8] {
            let big = (0..<count).map { UInt8(value >> (8 * (count - 1 - $0)) & 0xFF) }
            return littleEndian ? big.reversed() : big
        }
        let rows = [UInt8](repeating: 128, count: 3 * width * height)
        // Twelve entries end at byte 158. The longer values and the rows follow.
        let (bits, density, strip) = (158, 164, 180)
        // Tag, type (3 short, 4 long, 5 rational), count, and the value or where it is.
        let entries = [
            (256, 3, 1, width), (257, 3, 1, height), (258, 3, 3, bits), (259, 3, 1, 1), (262, 3, 1, 2),
            (273, 4, 1, strip), (277, 3, 1, 3), (278, 3, 1, height), (279, 4, 1, rows.count),
            (282, 5, 1, density), (283, 5, 1, density + 8), (296, 3, 1, 2),
        ]
        var file = [UInt8](repeating: littleEndian ? 0x49 : 0x4D, count: 2) + bytes(42, 2) + bytes(8, 4)
        file += bytes(entries.count, 2)
        for (tag, type, count, value) in entries {
            file += bytes(tag, 2) + bytes(type, 2) + bytes(count, 4)
            file += type == 3 && count == 1 ? bytes(value, 2) + [0, 0] : bytes(value, 4)
        }
        file += bytes(0, 4) + [8, 8, 8].flatMap { bytes($0, 2) }
        file += [300, 1, 300, 1].flatMap { bytes($0, 4) }
        XCTAssertEqual(file.count, strip)
        return Data(file + rows)
    }
}

final class OutputTests: XCTestCase {
    private func assertOnlyHighlight(_ bytes: Data, size: CGSize) throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, Int(size.width))
        XCTAssertEqual(image.height, Int(size.height))
        let canvas = try XCTUnwrap(
            CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.draw(image, in: CGRect(origin: .zero, size: size))
        let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertTrue((0..<(image.width * image.height)).allSatisfy { pixels[4 * $0 + 1] > 240 })
    }

    func testOversizedFrameIsCroppedAtTheSelectedResolution() throws {
        let region = ScanRegion(x: 40, y: 20, width: 80, height: 40)
        for dpi in ScanSettings.resolutions {
            let settings = try ScanSettings(dpi: dpi, format: .png, region: region)
            let rect = CGRect(
                x: 40 * dpi / 300, y: 20 * dpi / 300,
                width: 80 * dpi / 300, height: 40 * dpi / 300)
            let full = try ScanFixtures.sample(height: 200, highlight: rect)
            let bytes = try ScanImage.convert(full, settings: settings)
            try assertOnlyHighlight(bytes, size: rect.size)
        }
    }

    func testWholeMediaWithOnePixelMarginsKeepsTheRequestedOrigin() throws {
        let region = ScanRegion(x: 1, y: 1, width: 100, height: 80)
        let settings = try ScanSettings(format: .png, region: region)
        let rect = CGRect(x: 1, y: 1, width: 100, height: 80)
        let full = try ScanFixtures.sample(width: 101, height: 81, highlight: rect)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        for geometry in [nil, ticket] {
            let frame = ScanImage(bytes: full, settings: settings, regionInMils: geometry)
            try assertOnlyHighlight(frame.convert(), size: rect.size)
        }
    }

    func testAlreadyCroppedFrameCanRoundUpByOnePixel() throws {
        let region = ScanRegion(x: 50, y: 20, width: 100, height: 80)
        let settings = try ScanSettings(format: .png, region: region)
        let rect = CGRect(x: 0, y: 0, width: 100, height: 80)
        let cropped = try ScanFixtures.sample(width: 101, height: 81, highlight: rect)
        try assertOnlyHighlight(ScanImage.convert(cropped, settings: settings), size: rect.size)
    }

    func testAlreadyCroppedFrameKeepsTheRoundedRegionLength() throws {
        // 666 mils at 150 dpi is 100 pixels, while the rounded edges of
        // the same ticket, 3 and 102, are only 99 pixels apart.
        let region = ScanRegion(x: 5, y: 5, width: 200, height: 200)
        let settings = try ScanSettings(dpi: 150, format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        XCTAssertEqual(ticket, ScanRegion(x: 17, y: 17, width: 666, height: 666, unitsPerInch: 1000))
        let page = CGRect(x: 0, y: 0, width: 100, height: 100)
        let cropped = try ScanFixtures.sample(width: 100, height: 100, highlight: page)
        for geometry in [nil, ticket] {
            let frame = ScanImage(bytes: cropped, settings: settings, regionInMils: geometry)
            try assertOnlyHighlight(frame.convert(), size: page.size)
        }
        // A whole-media reply is still cut at the absolute ticket edges.
        let edges = CGRect(x: 3, y: 3, width: 99, height: 99)
        let full = try ScanFixtures.sample(width: 102, height: 102, highlight: edges)
        let frame = ScanImage(bytes: full, settings: settings, regionInMils: ticket)
        try assertOnlyHighlight(frame.convert(), size: edges.size)
    }

    func testWholeMediaOnePixelShortOnOneAxisKeepsTheRequestedOrigin() throws {
        // At 150 dpi this ticket's media is 102 pixels long. A reply one
        // pixel short is also as long as a cropped page rounded up by one.
        let region = ScanRegion(x: 5, y: 5, width: 200, height: 200)
        let settings = try ScanSettings(dpi: 150, format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        for (width, height) in [(101, 102), (102, 101), (101, 150)] {
            let edges = CGRect(x: 3, y: 3, width: min(width, 102) - 3, height: min(height, 102) - 3)
            let full = try ScanFixtures.sample(width: width, height: height, highlight: edges)
            let frame = ScanImage(bytes: full, settings: settings, regionInMils: ticket)
            try assertOnlyHighlight(frame.convert(), size: edges.size)
        }
        // Without an offset an exact axis says nothing about the other one.
        let flush = ScanRegion(x: 0, y: 17, width: 666, height: 666, unitsPerInch: 1000)
        let page = CGRect(x: 0, y: 0, width: 100, height: 100)
        let cropped = try ScanFixtures.sample(width: 100, height: 101, highlight: page)
        let frame = ScanImage(bytes: cropped, settings: settings, regionInMils: flush)
        try assertOnlyHighlight(frame.convert(), size: page.size)
    }

    func testWholeMediaIsRecognizedWhenTheOffsetRoundsToNoPixels() throws {
        // 3 mils at 150 dpi is no pixel, but the media edge, 670 mils, is
        // 101 pixels away while the 667 mil page is only 100 pixels long.
        let region = ScanRegion(x: 1, y: 5, width: 200, height: 200)
        let settings = try ScanSettings(dpi: 150, format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        XCTAssertEqual(ticket, ScanRegion(x: 3, y: 17, width: 667, height: 666, unitsPerInch: 1000))
        let edges = CGRect(x: 0, y: 3, width: 101, height: 98)
        let full = try ScanFixtures.sample(width: 101, height: 101, highlight: edges)
        let frame = ScanImage(bytes: full, settings: settings, regionInMils: ticket)
        try assertOnlyHighlight(frame.convert(), size: edges.size)
    }

    func testOneReadingOfTheFrameHasToFitBothAxes() throws {
        // 101 pixels is the whole media across, but 80 down is 50 too few.
        let region = ScanRegion(x: 1, y: 50, width: 100, height: 80)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        let page = CGRect(x: 0, y: 0, width: 100, height: 80)
        let cropped = try ScanFixtures.sample(width: 101, height: 80, highlight: page)
        for geometry in [nil, ticket] {
            let frame = ScanImage(bytes: cropped, settings: settings, regionInMils: geometry)
            try assertOnlyHighlight(frame.convert(), size: page.size)
        }
        // Whole media across and a cropped page down is neither kind of frame.
        let offset = try ScanSettings(format: .png, region: ScanRegion(x: 50, y: 50, width: 100, height: 80))
        XCTAssertThrowsError(try ScanImage.convert(ScanFixtures.sample(height: 80), settings: offset))
        // Without a margin a short axis is the same in both readings.
        let flush = try ScanSettings(format: .png, region: ScanRegion(x: 50, width: 100, height: 80))
        let short = CGRect(x: 50, y: 0, width: 100, height: 76)
        let full = try ScanFixtures.sample(height: 76, highlight: short)
        try assertOnlyHighlight(ScanImage.convert(full, settings: flush), size: short.size)
    }

    func testUndersizedReplyIsRejectedOnEitherAxis() throws {
        // Half the negotiated length on both axes is a quarter of the page.
        let a4 = try ScanSettings(format: .pdf)
        let ticket = try a4.region.wsd(on: Platen(width: 8500, height: 11680))
        for (width, height) in [(1240, 1752), (2480, 1752), (1240, 3504)] {
            let reply = try ScanFixtures.sample(width: width, height: height)
            for geometry in [nil, ticket] {
                let frame = ScanImage(bytes: reply, settings: a4, regionInMils: geometry)
                XCTAssertThrowsError(try frame.convert(), "\(width) × \(height)")
            }
        }
        // An unscanned strip at the end of the bed is at most a quarter inch,
        // which is 75 pixels of this 2480 × 3504 pixel page.
        for (width, height, accepted) in [(2405, 3429, true), (2404, 3504, false), (2480, 3428, false)] {
            let reply = try ScanFixtures.sample(width: width, height: height)
            let frame = ScanImage(bytes: reply, settings: a4, regionInMils: ticket)
            XCTAssertEqual((try? frame.convert()) != nil, accepted, "\(width) × \(height)")
        }
    }

    func testReplyBeyondTheBedAtTheRequestedResolutionIsRejected() throws {
        // A 300 dpi raster for a 150 dpi ticket is twice the bed on each axis.
        // Its top left quarter is not the page.
        let a4 = try ScanSettings(dpi: 150, format: .pdf)
        let bed = Platen(width: 8500, height: 11680)
        let ticket = try a4.region.wsd(on: bed)
        func frame(_ width: Int, _ height: Int, device: Bool) throws -> ScanImage {
            let reply = try ScanFixtures.sample(width: width, height: height)
            return ScanImage(
                bytes: reply, settings: a4, regionInMils: device ? ticket : nil, bedInMils: bed)
        }
        for device in [true, false] {
            XCTAssertThrowsError(try frame(2480, 3504, device: device).convert())
            XCTAssertThrowsError(try frame(2480, 1752, device: device).convert())
            XCTAssertThrowsError(try frame(1240, 3504, device: device).convert())
        }
        // The bed is 1275 × 1752 pixels, whose far edges round to a pixel.
        for (width, height, accepted) in [
            (1275, 1752, true), (1276, 1753, true), (1277, 1752, false), (1275, 1754, false),
        ] {
            let result = try? frame(width, height, device: true).convert()
            XCTAssertEqual(result != nil, accepted, "\(width) × \(height)")
        }
        // Without the device's limits the nominal glass is 1276 × 1754 pixels.
        for (width, height, accepted) in [(1277, 1755, true), (1278, 1754, false), (1276, 1756, false)] {
            let result = try? frame(width, height, device: false).convert()
            XCTAssertEqual(result != nil, accepted, "\(width) × \(height)")
        }
    }

    func testAnnouncedFrameDecidesBetweenTheTwoReadings() throws {
        // 101 pixels are the 102 pixel media a pixel short, and the 100 pixel
        // page rounded up. The size alone selects the page.
        let region = ScanRegion(x: 2, y: 2, width: 100, height: 100)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        XCTAssertEqual(ticket, ScanRegion(x: 7, y: 7, width: 333, height: 333, unitsPerInch: 1000))
        func frame(_ side: Int, _ reported: ScanFrame?, highlight: CGRect? = nil) throws -> ScanImage {
            let reply = try ScanFixtures.sample(width: side, height: side, highlight: highlight)
            return ScanImage(bytes: reply, settings: settings, regionInMils: ticket, reported: reported)
        }
        let media = CGRect(x: 2, y: 2, width: 99, height: 99)
        let page = CGRect(x: 0, y: 0, width: 100, height: 100)
        let cases: [(ScanFrame?, CGRect)] = [(.media, media), (.selection, page), (nil, page)]
        for (reported, kept) in cases {
            let result = try frame(101, reported, highlight: kept).convert()
            try assertOnlyHighlight(result, size: kept.size)
        }
        // An announced selection is no larger than its page, and announced
        // media no shorter than the far edges of the selection.
        XCTAssertThrowsError(try frame(200, .selection).convert())
        XCTAssertNoThrow(try frame(200, .media).convert())
        XCTAssertThrowsError(try frame(100, .media).convert())
        XCTAssertNoThrow(try frame(100, .selection).convert())
    }

    func testColorScanNeedsAnImageWithColorChannels() throws {
        let sample = try ScanFixtures.sample()
        for source in [ScanFormat.png, .jpeg, .tiff] {
            let gray = try ScanImage.convert(
                sample, settings: ScanFixtures.settings(color: .gray, format: source))
            for format in ScanFormat.allCases {
                let color = try ScanFixtures.settings(format: format)
                XCTAssertThrowsError(try ScanImage.convert(gray, settings: color), "\(source) \(format)")
                let same = try ScanFixtures.settings(color: .gray, format: format)
                XCTAssertNoThrow(try ScanImage.convert(gray, settings: same), "\(source) \(format)")
            }
        }
    }

    func testSmallSelectionCanLoseAnEighthOfItsLength() throws {
        // Both readings of a reply have the same lower bound: the selection
        // at the origin of the bed, and a page the scanner cropped itself.
        for origin in [0, 50] {
            let region = ScanRegion(x: origin, y: origin, width: 80, height: 80)
            let settings = try ScanSettings(format: .png, region: region)
            for (width, height) in [(70, 80), (80, 70), (69, 80), (80, 69)] {
                let accepted = min(width, height) == 70
                let page = CGRect(x: 0, y: 0, width: width, height: height)
                let reply = try ScanFixtures.sample(width: width, height: height, highlight: page)
                let result = try? ScanImage.convert(reply, settings: settings)
                XCTAssertEqual(result != nil, accepted, "\(width) × \(height) at \(origin)")
                if let result { try assertOnlyHighlight(result, size: page.size) }
            }
        }
    }

    func testOddPixelSelectionAt600DpiKeepsEveryRequestedPixel() throws {
        // These pixel edges fall between units of 1/300 inch.
        let settings = try ESCL.settings(
            ScanFixtures.ticket(
                """
                <scan:XResolution>600</scan:XResolution><pwg:DocumentFormat>image/png</pwg:DocumentFormat>
                <pwg:ScanRegion>
                  <pwg:ContentRegionUnits>escl:Pixels</pwg:ContentRegionUnits>
                  <pwg:XOffset>1</pwg:XOffset><pwg:YOffset>3</pwg:YOffset>
                  <pwg:Width>601</pwg:Width><pwg:Height>301</pwg:Height>
                </pwg:ScanRegion>
                """))
        XCTAssertEqual(settings.region, ScanRegion(x: 1, y: 3, width: 601, height: 301, unitsPerInch: 600))
        let ticket = try settings.region.wsd(on: Platen(width: 8500, height: 11680))
        XCTAssertEqual(ticket, ScanRegion(x: 2, y: 5, width: 1001, height: 502, unitsPerInch: 1000))
        let rect = CGRect(x: 1, y: 3, width: 601, height: 301)
        let full = try ScanFixtures.sample(width: 602, height: 304, highlight: rect)
        let page = CGRect(origin: .zero, size: rect.size)
        let cropped = try ScanFixtures.sample(width: 601, height: 301, highlight: page)
        for geometry in [nil, ticket] {
            for reply in [full, cropped] {
                let frame = ScanImage(bytes: reply, settings: settings, regionInMils: geometry)
                try assertOnlyHighlight(frame.convert(), size: rect.size)
            }
        }
    }

    func testCropRejectsAmbiguousMarginsAndDisablesFullFrameJPEGPassThrough() throws {
        let settings = try ScanSettings(region: ScanRegion(x: 50, y: 10, width: 100, height: 80))
        XCTAssertThrowsError(try ScanImage.convert(ScanFixtures.sample(width: 120), settings: settings))
        let jpeg = try ScanImage.convert(ScanFixtures.sample(), settings: ScanFixtures.settings())
        let crop = try ScanImage.convert(jpeg, settings: settings)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(crop as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 100)
        XCTAssertEqual(image.height, 80)
        // The device may already have honored the selection. Never crop twice.
        XCTAssertEqual(try ScanImage.convert(crop, settings: settings), crop)
    }

    func testRasterColorModesAndSize() throws {
        let sample = try ScanFixtures.sample()
        for (format, type) in [(ScanFormat.jpeg, UTType.jpeg), (.png, .png), (.tiff, .tiff)] {
            for mode in ScanColor.allCases {
                let settings = try ScanFixtures.settings(color: mode, format: format)
                let page = try ScanImage.convert(sample, settings: settings)
                let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
                XCTAssertEqual(CGImageSourceGetType(source) as String?, type.identifier)
                let raster = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                XCTAssertEqual(raster.width, 300)
                XCTAssertEqual(raster.height, 150)
                XCTAssertEqual(raster.colorSpace?.model, mode == .color ? .rgb : .monochrome)
                let props = try XCTUnwrap(
                    CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
                XCTAssertEqual(try XCTUnwrap(props[kCGImagePropertyDPIWidth] as? Double), 300, accuracy: 0.1)
            }
        }
        XCTAssertThrowsError(try ScanImage.convert(Data("not an image".utf8), settings: ScanSettings()))
        XCTAssertThrowsError(try ScanImage.convert(sample.prefix(20), settings: ScanSettings()))
    }

    func testTruncatedJPEGIsRejectedBeforePassThroughOrConversion() throws {
        let settings = try ScanFixtures.square
        let jpeg = try ScanImage.convert(ScanFixtures.sample(width: 600, height: 600), settings: settings)
        XCTAssertEqual(try ScanImage.convert(jpeg, settings: settings), jpeg)
        for format in ScanFormat.allCases {
            let target = try ScanFixtures.settings(600, 600, format: format)
            XCTAssertNoThrow(try ScanImage.convert(jpeg, settings: target))
            XCTAssertThrowsError(try ScanImage.convert(jpeg.prefix(jpeg.count / 2), settings: target))
            XCTAssertThrowsError(try ScanImage.convert(jpeg.dropLast(), settings: target))
        }
    }

    func testTruncatedOrDamagedPNGIsRejectedForEveryOutput() throws {
        // Image I/O reads a PNG that was cut short as complete, with black rows.
        let png = try ScanFixtures.sample(width: 300, height: 300)
        var hole = png
        hole.removeSubrange((png.count / 2)..<(png.count / 2 + 100))
        var flipped = png
        flipped[png.count / 2] ^= 1
        // The last twelve bytes are the closing IEND chunk.
        let damaged = [
            png.dropLast(), png.dropLast(4), png.dropLast(12), png.dropLast(100), png.prefix(png.count / 2),
            png.prefix(8), hole, flipped, png + [0],
        ]
        for format in ScanFormat.allCases {
            let target = try ScanFixtures.settings(300, 300, format: format)
            XCTAssertNoThrow(try ScanImage.convert(png, settings: target))
            for (index, bytes) in damaged.enumerated() {
                XCTAssertThrowsError(try ScanImage.convert(bytes, settings: target), "\(format) \(index)")
            }
        }
        // A slice of a larger buffer is read from its own first byte.
        let slice = (Data([1, 2, 3]) + png).dropFirst(3)
        XCTAssertNoThrow(try ScanImage.convert(slice, settings: ScanFixtures.settings(300, 300)))
    }

    func testTruncatedTIFFIsRejectedForEveryOutput() throws {
        // Rows that lie beyond the end of the file are decoded as they come.
        for littleEndian in [true, false] {
            let tiff = ScanFixtures.tiff(width: 300, height: 300, littleEndian: littleEndian)
            for format in ScanFormat.allCases {
                let target = try ScanFixtures.settings(300, 300, format: format)
                XCTAssertNoThrow(try ScanImage.convert(tiff, settings: target), "\(format)")
                // The last row, most rows, the longer values and the directory.
                for count in [tiff.count - 1, tiff.count - 100, tiff.count / 2, 180, 170, 100, 8] {
                    XCTAssertThrowsError(
                        try ScanImage.convert(tiff.prefix(count), settings: target), "\(format) \(count)")
                }
            }
        }
        // Image I/O writes the directory and a color profile after the rows.
        let trailing = try ScanFixtures.encoded(ScanFixtures.sample(width: 300, height: 300), as: .tiff)
        let target = try ScanFixtures.settings(300, 300, format: .png)
        XCTAssertNoThrow(try ScanImage.convert(trailing, settings: target))
        for count in [trailing.count - 1, trailing.count - 4000, trailing.count / 2] {
            XCTAssertThrowsError(try ScanImage.convert(trailing.prefix(count), settings: target), "\(count)")
        }
    }

    func testTurnedOrMirroredRasterIsRejectedForEveryOutput() throws {
        let sample = try ScanFixtures.sample()
        let density: [CFString: Any] = [kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300]
        for type in [UTType.jpeg, .png, .tiff] {
            for orientation in 1...8 {
                let tagged = density.merging([kCGImagePropertyOrientation: orientation]) { $1 }
                let reply = try ScanFixtures.encoded(sample, as: type, tagged)
                for format in ScanFormat.allCases {
                    let result = try? ScanImage.convert(
                        reply, settings: ScanFixtures.settings(format: format))
                    XCTAssertEqual(result != nil, orientation == 1, "\(type) \(orientation) \(format)")
                    // An upright JPEG still passes through as it came.
                    if type == .jpeg, format == .jpeg, orientation == 1 { XCTAssertEqual(result, reply) }
                }
            }
        }
    }

    func testAnnouncedPixelSizeHasToMatchTheWholeReply() throws {
        // A 600 dpi raster of a one inch square fits the bed at 300 dpi, where
        // its top left quarter would pass for the page.
        let region = ScanRegion(width: 300, height: 300)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        func frame(_ width: Int, _ height: Int, announced: PixelSize?) throws -> ScanImage {
            let reply = try ScanFixtures.sample(width: width, height: height)
            return ScanImage(bytes: reply, settings: settings, regionInMils: ticket, announced: announced)
        }
        let square = PixelSize(width: 300, height: 300)
        XCTAssertNoThrow(try frame(300, 300, announced: square).convert())
        for (width, height) in [(600, 600), (600, 300), (300, 600), (301, 300), (300, 299)] {
            XCTAssertThrowsError(try frame(width, height, announced: square).convert()) {
                XCTAssertTrue("\($0)".contains("after announcing 300 × 300"), "\($0)")
            }
        }
        // The announced size is that of the reply, which can be the whole media.
        let offset = ScanRegion(x: 40, y: 20, width: 80, height: 40)
        let crop = try ScanSettings(format: .png, region: offset)
        let media = ScanImage(
            bytes: try ScanFixtures.sample(width: 120, height: 60), settings: crop,
            regionInMils: try offset.wsd(on: Platen(width: 8500, height: 11680)),
            announced: PixelSize(width: 120, height: 60))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(media.convert() as CFData, nil))
        let page = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual([page.width, page.height], [80, 40])
    }

    func testPDFHasCorrectPhysicalDimensions() throws {
        // 300 × 150 pixels at 150 dpi are 2 × 1 inches.
        let area = ScanRegion(width: 600, height: 300)
        let bytes = try ScanImage.convert(
            ScanFixtures.sample(), settings: ScanSettings(dpi: 150, format: .pdf, region: area))
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let document = try XCTUnwrap(CGPDFDocument(provider))
        XCTAssertEqual(document.numberOfPages, 1)
        let page = try XCTUnwrap(document.page(at: 1))
        XCTAssertEqual(page.getBoxRect(.mediaBox).size, CGSize(width: 144, height: 72))
    }

    func testOptionInferenceAndMismatches() throws {
        XCTAssertEqual(try ScanCommand(["--output", "file.tif"]).settings.format, .tiff)
        XCTAssertEqual(try ScanCommand(["--output", "file.PDF"]).settings.format, .pdf)
        XCTAssertEqual(try ScanCommand(["--format", "png"]).output.url.pathExtension, "png")
        XCTAssertThrowsError(try ScanCommand(["--format", "pdf", "--output", "file.jpg"]))
        XCTAssertThrowsError(try ScanCommand(["--list", "--output", "file.png"]))
        XCTAssertThrowsError(try ScanCommand(["--mode", "other"]))
        XCTAssertThrowsError(try ScanCommand(["--paper", "legal"]))
        XCTAssertThrowsError(try ScanCommand(["--resolution", "0"]))
    }

    func testPrivateAtomicWriteAndFailureCleanup() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let output = ScanOutput(url: folder.appendingPathComponent("A page.jpg"))
        let existing = Data("existing".utf8)
        let new = Data("new".utf8)

        XCTAssertThrowsError(try output.write { throw Problem("aborted") })
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertThrowsError(
            try output.write {
                try existing.write(to: output.url)
                return new
            })
        XCTAssertEqual(try Data(contentsOf: output.url), existing)
        XCTAssertThrowsError(
            try output.write {
                XCTFail("should fail before scanning")
                return new
            })
        try fm.removeItem(at: output.url)
        try fm.createSymbolicLink(
            at: output.url, withDestinationURL: folder.appendingPathComponent("missing"))
        XCTAssertThrowsError(
            try output.write {
                XCTFail("should reject symlinks")
                return new
            })
        try fm.removeItem(at: output.url)

        // An interrupt after the scan, while the file is written, withholds it.
        let stop = Cancellation()
        XCTAssertThrowsError(
            try output.write(cancel: stop) {
                stop.cancel()
                return new
            })
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])

        try output.write { new }
        XCTAssertEqual(try Data(contentsOf: output.url), new)
        let attributes = try fm.attributesOfItem(atPath: output.url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["A page.jpg"])
    }
}
