import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import G3010Kit

extension ScanFixtures {
    static func sample(width: Int = 300, height: Int = 150) throws -> Data {
        let canvas = try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 0.9, green: 0.1, blue: 0.4, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let output = NSMutableData()
        let target = try XCTUnwrap(
            CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        return output as Data
    }
}

final class OutputTests: XCTestCase {
    func testRasterColorModesAndSize() throws {
        let sample = try ScanFixtures.sample()
        for (format, type) in [(ScanFormat.jpeg, UTType.jpeg), (.png, .png), (.tiff, .tiff)] {
            for mode in ScanColor.allCases {
                let settings = try ScanSettings(color: mode, format: format)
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

    func testPDFHasCorrectPhysicalDimensions() throws {
        let bytes = try ScanImage.convert(
            ScanFixtures.sample(), settings: ScanSettings(dpi: 150, format: .pdf))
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

        try output.write { new }
        XCTAssertEqual(try Data(contentsOf: output.url), new)
        let attributes = try fm.attributesOfItem(atPath: output.url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["A page.jpg"])
    }
}
