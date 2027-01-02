import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
import zlib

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

    /// Pixels that no encoder can pack into a few bytes.
    static func noise(width: Int, height: Int) throws -> Data {
        let canvas = try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
        var state: UInt32 = 2027
        for index in 0..<(canvas.bytesPerRow * height) {
            state = state &* 1_664_525 &+ 1_013_904_223
            pixels[index] = UInt8(state >> 24)
        }
        let output = NSMutableData()
        let target = try XCTUnwrap(
            CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        return output as Data
    }

    /// A gray JPEG of one block of 8 × 8 samples, all at three quarters of
    /// their range, in a baseline or an extended sequential frame. The one
    /// coefficient of the block is that level above the middle, eight times
    /// over for the block and divided by the 16 of the quantization table:
    /// 32 for samples of eight bits and 512 for twelve. `first` are the
    /// counts and values of another table for that coefficient.
    static func flatJPEG(depth: Int, extended: Bool, first: [UInt8]? = nil) -> Data {
        func segment(_ marker: UInt8, _ body: [UInt8]) -> [UInt8] {
            [0xFF, marker, UInt8((body.count + 2) >> 8), UInt8((body.count + 2) & 0xFF)] + body
        }
        let deep = depth == 12
        var file: [UInt8] = [0xFF, 0xD8]
        file += segment(0xDB, [0] + [UInt8](repeating: 16, count: 64))
        file += segment(extended ? 0xC1 : 0xC0, [UInt8(depth), 0, 8, 0, 8, 1, 1, 0x11, 0])
        // Each table has one code of one bit: for a first coefficient of six
        // or ten bits, and for the end of the block.
        file += segment(0xC4, [0x00] + (first ?? [1] + [UInt8](repeating: 0, count: 15) + [deep ? 10 : 6]))
        file += segment(0xC4, [0x10, 1] + [UInt8](repeating: 0, count: 15) + [0])
        file += segment(0xDA, [1, 1, 0x00, 0, 63, 0])
        // The code, a one and zeros for the coefficient, and the end of the
        // block. Ones fill the last byte of the longer value.
        file += deep ? [0x40, 0x0F] : [0x40]
        return Data(file + [0xFF, 0xD9])
    }

    /// A JPEG of any size in one tone, in a baseline frame whose components
    /// have the given sampling factors, a byte for the two of each. Every
    /// component is at three quarters of its range. Its first block holds
    /// that level, and each block after it the same again, which is no
    /// difference. All of them use one set of tables, so the blocks can be
    /// told apart by their number alone. `first` gives each component a
    /// level of its own: a coefficient of six bits, from 32 through 63 or
    /// from -63 through -32, which is twice that many steps above or below
    /// the middle of the range.
    static func flatJPEG(width: Int, height: Int, sampling: [UInt8], first: [Int]? = nil) -> Data {
        func segment(_ marker: UInt8, _ body: [UInt8]) -> [UInt8] {
            [0xFF, marker, UInt8((body.count + 2) >> 8), UInt8((body.count + 2) & 0xFF)] + body
        }
        var file: [UInt8] = [0xFF, 0xD8]
        file += segment(0xDB, [0] + [UInt8](repeating: 16, count: 64))
        var frame = [8, height >> 8, height & 0xFF, width >> 8, width & 0xFF, sampling.count].map(UInt8.init)
        for (index, factors) in sampling.enumerated() { frame += [UInt8(index + 1), factors, 0] }
        file += segment(0xC0, frame)
        // The code 0 for a first coefficient of no bits, and 10 for one of
        // six. The one code of the other table ends the block.
        file += segment(0xC4, [0x00, 1, 1] + [UInt8](repeating: 0, count: 14) + [0, 6])
        file += segment(0xC4, [0x10, 1] + [UInt8](repeating: 0, count: 15) + [0])
        file += segment(
            0xDA, [UInt8(sampling.count)] + sampling.indices.flatMap { [UInt8($0 + 1), 0] } + [0, 63, 0])
        // A unit holds a block for each sampling factor of every component,
        // over the area of the largest ones. One component alone goes
        // through its own blocks.
        let across = sampling.map { Int($0 >> 4) }.max() ?? 1
        let down = sampling.map { Int($0 & 15) }.max() ?? 1
        let alone = sampling.count == 1
        let units =
            ((width + (alone ? 8 : 8 * across) - 1) / (alone ? 8 : 8 * across))
            * ((height + (alone ? 8 : 8 * down) - 1) / (alone ? 8 : 8 * down))
        var bits: [UInt8] = []
        /// The six bits of a coefficient, which count down from 63 where
        /// it is negative.
        func value(_ level: Int) -> [UInt8] {
            let bits = level < 0 ? level + 63 : level
            return (0..<6).map { UInt8(bits >> (5 - $0) & 1) }
        }
        for unit in 0..<units {
            for (index, factors) in sampling.enumerated() {
                for block in 0..<(alone ? 1 : Int(factors >> 4) * Int(factors & 15)) {
                    // The code for six bits and the level, which is 32
                    // unless another is given, then the end of the block.
                    bits += unit == 0 && block == 0 ? [1, 0] + value(first?[index] ?? 32) + [0] : [0, 0]
                }
            }
        }
        // Ones fill the last byte.
        bits += [UInt8](repeating: 1, count: (8 - bits.count % 8) % 8)
        for start in stride(from: 0, to: bits.count, by: 8) {
            let byte = bits[start..<(start + 8)].reduce(0) { $0 << 1 | $1 }
            file += byte == 0xFF ? [0xFF, 0] : [byte]
        }
        return Data(file + [0xFF, 0xD9])
    }

    /// The same PNG with other image data. `change` gets the compressed rows
    /// of all IDAT chunks, and each part it returns becomes a whole chunk.
    static func png(_ file: Data, rows change: (Data) -> [Data]) -> Data {
        let bytes = [UInt8](file)
        func number(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> (24 - 8 * $0) & 0xFF) } }
        func chunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
            let checked = Array(type.utf8) + data
            return number(data.count) + checked + number(Int(crc32(0, checked, uInt(checked.count))))
        }
        var (output, rows, offset) = (Array(bytes[..<8]), [UInt8](), 8)
        while offset + 12 <= bytes.count {
            let length = bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            let data = Array(bytes[(offset + 8)..<(offset + 8 + length)])
            if type == "IDAT" {
                rows += data
            } else {
                if type == "IEND" { output += change(Data(rows)).flatMap { chunk("IDAT", [UInt8]($0)) } }
                output += chunk(type, data)
            }
            offset += 12 + length
        }
        return Data(output)
    }

    /// The chunks of a PNG after its signature, each with its type and all
    /// of its bytes from the length through the checksum.
    static func chunks(of file: Data) -> [(type: String, bytes: Data)] {
        var (chunks, offset): ([(type: String, bytes: Data)], Int) = ([], 8)
        while offset + 12 <= file.count {
            let length = file[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            let type = String(decoding: file[(offset + 4)..<(offset + 8)], as: UTF8.self)
            chunks.append((type, file[offset..<(offset + 12 + length)]))
            offset += 12 + length
        }
        return chunks
    }

    /// A whole chunk of a PNG with the given type and data.
    static func chunk(_ type: String, _ data: [UInt8]) -> Data {
        let checked = Array(type.utf8) + data
        func number(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> (24 - 8 * $0) & 0xFF) } }
        return Data(number(data.count) + checked + number(Int(crc32(0, checked, uInt(checked.count)))))
    }

    /// The same PNG with the given chunks after its header, in place of any
    /// of their types that it holds. A type without data is only left out.
    static func png(_ file: Data, with added: [(type: String, data: [UInt8]?)]) -> Data {
        let kept = chunks(of: file).filter { held in !added.contains { $0.type == held.type } }
        return kept.enumerated().reduce(into: Data(file.prefix(8))) { output, held in
            output += held.element.bytes
            guard held.offset == 0 else { return }
            for new in added { output += new.data.map { chunk(new.type, $0) } ?? Data() }
        }
    }

    /// The data of a pHYs chunk: the pixels across and down in one unit,
    /// which is 1 for a meter and 0 for none.
    static func physical(_ x: Int, _ y: Int, unit: UInt8) -> [UInt8] {
        [x, y].flatMap { value in (0..<4).map { UInt8(value >> (24 - 8 * $0) & 0xFF) } } + [unit]
    }

    /// The data of an eXIf chunk that holds a resolution alone: a TIFF
    /// directory of the two numbers and their unit, which is 2 for inches,
    /// 3 for centimeters and 1 for none, or left out. Each number is a
    /// fraction, of as many parts as `over` gives to one.
    static func resolution(_ x: Int, _ y: Int, unit: Int?, over: Int = 1) -> [UInt8] {
        let file = tiff(width: 1, height: 1, littleEndian: false) { entries in
            entries = [(282, 5, [x, over]), (283, 5, [y, over])] + (unit.map { [(296, 3, [$0])] } ?? [])
        }
        // The builder ends the file with the three samples of its one pixel.
        return [UInt8](file.dropLast(3))
    }

    /// The same PNG with other scanlines. `change` gets the image data as it
    /// inflates, and what it leaves is compressed again into one chunk.
    static func png(_ file: Data, scanlines change: (inout [UInt8]) -> Void) -> Data {
        png(file) { rows in
            var size = uLong(1 << 24)
            var lines = [UInt8](repeating: 0, count: Int(size))
            let status = rows.withUnsafeBytes {
                uncompress(&lines, &size, $0.bindMemory(to: UInt8.self).baseAddress, uLong(rows.count))
            }
            XCTAssertEqual(status, Z_OK)
            lines.removeSubrange(Int(size)...)
            change(&lines)
            var length = compressBound(uLong(lines.count))
            var packed = [UInt8](repeating: 0, count: Int(length))
            XCTAssertEqual(compress(&packed, &length, lines, uLong(lines.count)), Z_OK)
            return [Data(packed[..<Int(length)])]
        }
    }

    /// An uncompressed TIFF as a scanner writes it: the directory, its longer
    /// values, then the image. `rows` are the rows that the one strip holds,
    /// with a byte count to match. A `tile` is a square of that many pixels.
    /// `planes` puts each of the three samples in a strip of its own. `data`
    /// are the bytes of each strip or tile, where they are not all the same
    /// gray. `edit` changes the entries of the directory before they are
    /// laid out.
    static func tiff(
        width: Int, height: Int, littleEndian: Bool, rows: Int? = nil, tile: Int? = nil, planes: Bool = false,
        data: [[UInt8]]? = nil, edit: (inout [(tag: Int, type: Int, values: [Int])]) -> Void = { _ in }
    ) -> Data {
        func bytes(_ value: Int, _ count: Int) -> [UInt8] {
            let big = (0..<count).map { UInt8(value >> (8 * (count - 1 - $0)) & 0xFF) }
            return littleEndian ? big.reversed() : big
        }
        // The size of each strip or tile in bytes.
        let pieces: [Int]
        if let data {
            pieces = data.map(\.count)
        } else if let tile {
            let count = ((width + tile - 1) / tile) * ((height + tile - 1) / tile)
            pieces = Array(repeating: 3 * tile * tile, count: count)
        } else if planes {
            pieces = Array(repeating: width * height, count: 3)
        } else {
            pieces = [3 * width * (rows ?? height)]
        }
        // Tag, type (3 short, 4 long, 5 rational) and values. The places of
        // the image data are filled in below.
        var entries: [(tag: Int, type: Int, values: [Int])] = [
            (256, 3, [width]), (257, 3, [height]), (258, 3, [8, 8, 8]), (259, 3, [1]), (262, 3, [2]),
            (277, 3, [3]), (282, 5, [300, 1]), (283, 5, [300, 1]), (296, 3, [2]),
        ]
        if planes { entries.append((284, 3, [2])) }
        if let tile {
            entries += [(322, 3, [tile]), (323, 3, [tile]), (324, 4, pieces), (325, 4, pieces)]
        } else {
            entries += [(273, 4, pieces), (278, 3, [height]), (279, 4, pieces)]
        }
        edit(&entries)
        entries.sort { $0.tag < $1.tag }
        func size(_ entry: (tag: Int, type: Int, values: [Int])) -> Int {
            entry.type == 5 ? 8 : (entry.type == 3 ? 2 : 4) * entry.values.count
        }
        let directory = 8 + 2 + 12 * entries.count + 4
        var image = directory + entries.map(size).filter { $0 > 4 }.reduce(0, +)
        for index in entries.indices where [273, 324].contains(entries[index].tag) {
            entries[index].values = pieces.map { length in
                defer { image += length }
                return image
            }
        }
        var file = [UInt8](repeating: littleEndian ? 0x49 : 0x4D, count: 2) + bytes(42, 2) + bytes(8, 4)
        file += bytes(entries.count, 2)
        var longer: [UInt8] = []
        for entry in entries {
            let width = entry.type == 3 ? 2 : 4
            let values = entry.values.flatMap { bytes($0, width) }
            file +=
                bytes(entry.tag, 2) + bytes(entry.type, 2)
                + bytes(entry.type == 5 ? 1 : entry.values.count, 4)
            if values.count > 4 {
                file += bytes(directory + longer.count, 4)
                longer += values
            } else {
                file += values + [UInt8](repeating: 0, count: 4 - values.count)
            }
        }
        file += bytes(0, 4) + longer
        return Data(file + (data?.flatMap { $0 } ?? [UInt8](repeating: 128, count: pieces.reduce(0, +))))
    }

    /// The gray of a pixel in a page whose every row and column differs
    /// from the ones beside it, so that none can pass for another.
    static func level(_ x: Int, _ y: Int) -> UInt8 { UInt8(16 + (7 * x + 13 * y) % 200) }

    /// That page as an uncompressed TIFF of a luminance with two color
    /// differences, both in the middle of their range. `across` and `down`
    /// are the pixels that share one sample of each difference, which the
    /// directory gives unless `named` is false. The data comes in blocks:
    /// the luminance of those pixels, row by row, then the two differences.
    /// `rows` are the rows of each strip, which otherwise is the only one,
    /// and a `tile` is a square of that many pixels. `planes` gives each of
    /// the three samples strips of its own, with a sample for every pixel.
    /// A `tone` is the luminance and the two differences of every pixel, in
    /// a page of that one color.
    static func luminance(
        width: Int, height: Int, across: Int = 1, down: Int = 1, named: Bool = true, rows: Int? = nil,
        tile: Int? = nil, planes: Bool = false, tone: [UInt8]? = nil
    ) -> Data {
        /// The bytes of the pixels from a corner on, with one sample of
        /// the three for each pixel or all of them in blocks.
        func area(_ x: Int, _ y: Int, _ columns: Int, _ lines: Int, sample: Int? = nil) -> [UInt8] {
            if let sample {
                return (0..<lines).flatMap { line in
                    (0..<columns).map { tone?[sample] ?? (sample == 0 ? level(x + $0, y + line) : 128) }
                }
            }
            var bytes: [UInt8] = []
            for top in stride(from: 0, to: lines, by: down) {
                for left in stride(from: 0, to: columns, by: across) {
                    for line in 0..<down {
                        bytes += (0..<across).map { tone?[0] ?? level(x + left + $0, y + top + line) }
                    }
                    bytes += [tone?[1] ?? 128, tone?[2] ?? 128]
                }
            }
            return bytes
        }
        var data: [[UInt8]] = []
        for sample in planes ? [0, 1, 2] : [nil] {
            if let tile {
                for top in stride(from: 0, to: height, by: tile) {
                    for left in stride(from: 0, to: width, by: tile) {
                        data.append(area(left, top, tile, tile, sample: sample))
                    }
                }
            } else {
                let strip = rows ?? height
                for top in stride(from: 0, to: height, by: strip) {
                    data.append(area(0, top, width, min(strip, height - top), sample: sample))
                }
            }
        }
        return tiff(width: width, height: height, littleEndian: true, tile: tile, planes: planes, data: data)
        {
            entries in
            for index in entries.indices {
                if entries[index].tag == 262 { entries[index].values = [6] }
                if entries[index].tag == 278, let rows { entries[index].values = [rows] }
            }
            if named { entries.append((530, 3, [across, down])) }
        }
    }

    /// A TIFF whose one strip is the given JPEG. The directory says what its
    /// samples stand for, how many of them a pixel has and, where it names
    /// them, the sampling factors of the first.
    static func tiff(
        width: Int, height: Int, jpeg: Data, photometric: Int, samples: Int = 3, subsampling: [Int]? = nil
    ) throws -> Data {
        var file = tiff(width: width, height: height, littleEndian: true) { entries in
            let changes = [
                258: Array(repeating: 8, count: samples), 259: [7], 262: [photometric], 277: [samples],
            ]
            for index in entries.indices {
                if let values = changes[entries[index].tag] { entries[index].values = values }
            }
            if let subsampling { entries.append((530, 3, subsampling)) }
        }
        // The strip has room for rows that are not compressed. The JPEG
        // takes the start of it, and the directory counts no byte after it.
        let offset = try tiff(file, tag: 273).values[0]
        file.replaceSubrange(offset..<(offset + jpeg.count), with: jpeg)
        return try tiff(file, tag: 279, set: [0: jpeg.count]).file
    }

    /// The values of a tag in the directory of a TIFF that Image I/O wrote,
    /// and the file with some of them changed or only the first `count` left.
    static func tiff(_ file: Data, tag: Int, count: Int? = nil, set changes: [Int: Int] = [:]) throws -> (
        values: [Int], file: Data
    ) {
        var bytes = [UInt8](file)
        let order = bytes[0] == 0x49 ? [3, 2, 1, 0] : [0, 1, 2, 3]
        func number(_ at: Int, _ width: Int) -> Int {
            order.filter { $0 < width }.reduce(0) { $0 << 8 | Int(bytes[at + $1]) }
        }
        func store(_ value: Int, at: Int, _ width: Int) {
            for (index, place) in order.filter({ $0 < width }).enumerated() {
                bytes[at + place] = UInt8(value >> (8 * (width - 1 - index)) & 0xFF)
            }
        }
        let directory = number(4, 4)
        let entry = try XCTUnwrap(
            (0..<number(directory, 2)).map { directory + 2 + 12 * $0 }.first { number($0, 2) == tag })
        let width = [1: 1, 2: 1, 3: 2, 6: 1, 7: 1][number(entry + 2, 2)] ?? 4
        let values = number(entry + 4, 4)
        let start = values * width > 4 ? number(entry + 8, 4) : entry + 8
        let before = (0..<values).map { number(start + width * $0, width) }
        for (index, value) in changes { store(value, at: start + width * index, width) }
        // A shorter list of more than four bytes stays where it is.
        if let count {
            XCTAssertGreaterThan(count * width, 4)
            store(count, at: entry + 4, 4)
        }
        return (before, Data(bytes))
    }

    /// A JPEG with the resolution of its Exif data left without a unit. That
    /// segment holds a TIFF directory, whose tag 296 names the unit: 2 for
    /// inches, and 1 for none. Nothing where the file has no such tag.
    static func unitless(_ jpeg: Data) -> Data? {
        let bytes = [UInt8](jpeg)
        var at = 2
        while at + 10 <= bytes.count, bytes[at] == 0xFF, bytes[at + 1] != 0xDA {
            let end = at + 2 + (Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]))
            if bytes[at + 1] == 0xE1, bytes[(at + 4)..<(at + 10)].elementsEqual("Exif\0\0".utf8) {
                guard let changed = try? tiff(Data(bytes[(at + 10)..<end]), tag: 296, set: [0: 1]),
                    changed.values == [2]
                else { return nil }
                return Data(bytes[..<(at + 10)]) + changed.file + Data(bytes[end...])
            }
            at = end
        }
        return nil
    }

    /// A JPEG with other Exif data: the given TIFF directory in place of the
    /// one that its Exif segment holds. Nothing where the file has no such
    /// segment.
    static func exif(_ jpeg: Data, _ directory: [UInt8]) -> Data? {
        let bytes = [UInt8](jpeg)
        var at = 2
        while at + 10 <= bytes.count, bytes[at] == 0xFF, bytes[at + 1] != 0xDA {
            let end = at + 2 + (Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]))
            if bytes[at + 1] == 0xE1, bytes[(at + 4)..<(at + 10)].elementsEqual("Exif\0\0".utf8) {
                let length = 8 + directory.count
                let start = bytes[..<(at + 2)] + [UInt8(length >> 8), UInt8(length & 0xFF)]
                return Data(start + bytes[(at + 4)..<(at + 10)] + directory + bytes[end...])
            }
            at = end
        }
        return nil
    }

    /// A JPEG with another density in its JFIF header, which is the first
    /// segment of the file. The header holds a unit, 1 for dots per inch, 2
    /// for dots per centimeter and 0 for none, then the numbers across and
    /// down. Nothing where the file does not start with such a header.
    static func header(_ jpeg: Data, unit: UInt8, _ x: Int, _ y: Int) -> Data? {
        var bytes = [UInt8](jpeg)
        guard bytes.count >= 18, bytes[2..<4].elementsEqual([0xFF, 0xE0]),
            bytes[6..<11].elementsEqual("JFIF\0".utf8)
        else { return nil }
        bytes.replaceSubrange(13..<18, with: [unit] + [x, y].flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
        return Data(bytes)
    }

    /// The segments of a JPEG ahead of its first scan, each with its marker
    /// and all of its bytes from the marker on, and the rest of the file
    /// from the header of that scan through the end of the image.
    static func segments(of jpeg: Data) -> (ahead: [(marker: UInt8, bytes: Data)], rest: Data) {
        let bytes = [UInt8](jpeg)
        var (ahead, at): ([(marker: UInt8, bytes: Data)], Int) = ([], 2)
        while at + 4 <= bytes.count, bytes[at] == 0xFF, bytes[at + 1] != 0xDA {
            let end = at + 2 + (Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]))
            ahead.append((bytes[at + 1], Data(bytes[at..<end])))
            at = end
        }
        return (ahead, Data(bytes[at...]))
    }

    /// A whole segment of a JPEG with the given marker and data.
    static func segment(_ marker: UInt8, _ data: [UInt8]) -> Data {
        Data([0xFF, marker, UInt8((data.count + 2) >> 8), UInt8((data.count + 2) & 0xFF)] + data)
    }

    /// The data of a JFIF header: its name and version, a unit, 1 for dots
    /// per inch, 2 for dots per centimeter and 0 for none, the numbers
    /// across and down, and the size of a thumbnail, which it has none of.
    static func jfif(unit: UInt8, _ x: Int, _ y: Int) -> [UInt8] {
        Array("JFIF\0".utf8) + [1, 1, unit] + [x, y].flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] } + [0, 0]
    }

    /// The data of a segment of Exif data that holds a resolution alone,
    /// in dots per inch.
    static func exif(_ dpi: Int) -> [UInt8] { Array("Exif\0\0".utf8) + resolution(dpi, dpi, unit: 2) }

    /// An entry of an access control list for everyone, as the system
    /// writes it: whether it allows or denies, with what marks it, and the
    /// rights that it is about.
    static func everyone(_ rule: String, _ rights: String) -> String {
        "group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:\(rule):\(rights)"
    }

    /// The entries of the access control list of what is at a path, as the
    /// system writes them. None where it has no list.
    static func entries(at path: String) -> [String] {
        guard let list = acl_get_file(path, ACL_TYPE_EXTENDED) else { return [] }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        guard let text = acl_to_text(list, nil) else { return ["unreadable"] }
        defer { acl_free(text) }
        return String(cString: text).split(separator: "\n").dropFirst().map(String.init)
    }

    /// Give what is at a path an access control list of the given entries,
    /// in place of the one that it has. No entries take the list away.
    static func list(_ entries: [String], at path: String) throws {
        let text = (["!#acl 1"] + entries).joined(separator: "\n") + "\n"
        let list = try XCTUnwrap(acl_from_text(text), text)
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        XCTAssertEqual(acl_set_file(path, ACL_TYPE_EXTENDED, list), 0, String(cString: strerror(errno)))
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
        // which is 75 pixels of the 2480 × 3508 that were asked for. The bed
        // has clipped four of those rows from the ticket, and they count.
        XCTAssertEqual(ticket, ScanRegion(width: 8267, height: 11680, unitsPerInch: 1000))
        for (width, height, accepted) in [
            (2405, 3433, true), (2404, 3504, false), (2480, 3432, false), (2405, 3429, false),
        ] {
            let reply = try ScanFixtures.sample(width: width, height: height)
            let frame = ScanImage(bytes: reply, settings: a4, regionInMils: ticket)
            XCTAssertEqual((try? frame.convert()) != nil, accepted, "\(width) × \(height)")
        }
    }

    func testClippingToTheBedCountsAgainstTheUnscannedStrip() throws {
        // 32 rows at the end of the nominal bed, of which a bed of 11680
        // mils holds 28. That is the eighth which a selection can lose.
        let bed = Platen(width: 8500, height: 11680)
        let region = ScanRegion(y: 3476, width: 300, height: 32)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: bed, dpi: 300)
        XCTAssertEqual(ticket, ScanRegion(y: 11587, width: 1000, height: 93, unitsPerInch: 1000))
        func convert(_ width: Int, _ height: Int, geometry: ScanRegion?) -> [Int]? {
            guard let reply = try? ScanFixtures.sample(width: width, height: height),
                let page = try? ScanImage(
                    bytes: reply, settings: settings, regionInMils: geometry, bedInMils: bed
                ).convert(), let source = CGImageSourceCreateWithData(page as CFData, nil),
                let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { return nil }
            return [image.width, image.height]
        }
        // No further row can be missing from the reply, which would be a
        // second eighth: seven of the 32 rows in a reply of 25.
        for (rows, kept) in [(29, 28), (28, 28), (27, nil), (25, nil), (24, nil)] as [(Int, Int?)] {
            XCTAssertEqual(convert(300, rows, geometry: ticket), kept.map { [300, $0] }, "\(rows)")
        }
        // The whole media holds those 28 rows at its end. Media that is a
        // row short holds 27 of them, which is no more of the page than a
        // reply of 27 rows. The bed's rounded edge can add a row, and none
        // of the page with it.
        XCTAssertEqual(convert(300, 3504, geometry: ticket), [300, 28])
        XCTAssertEqual(convert(300, 3505, geometry: ticket), [300, 28])
        for rows in [3503, 3502, 3501] { XCTAssertNil(convert(300, rows, geometry: ticket), "\(rows)") }
        // The other axis was not clipped, and can lose its own eighth.
        XCTAssertEqual(convert(263, 28, geometry: ticket), [263, 28])
        XCTAssertNil(convert(262, 28, geometry: ticket))
        // A selection that the bed holds whole loses the strip as before.
        let inside = ScanRegion(y: 3400, width: 300, height: 32)
        let whole = try ScanSettings(format: .png, region: inside)
        let unclipped = try inside.wsd(on: bed, dpi: 300)
        XCTAssertEqual(unclipped.height, 107)
        for (rows, accepted) in [(28, true), (27, false)] {
            let reply = try ScanFixtures.sample(width: 300, height: rows)
            let frame = ScanImage(bytes: reply, settings: whole, regionInMils: unclipped, bedInMils: bed)
            XCTAssertEqual((try? frame.convert()) != nil, accepted, "\(rows)")
        }
        // Its media ends at row 3432, and can be a row short as well. That
        // row is one of the four that the selection can still lose.
        for (rows, kept) in [(3432, 32), (3431, 31), (3430, nil)] as [(Int, Int?)] {
            let reply = try ScanFixtures.sample(width: 300, height: rows)
            let frame = ScanImage(bytes: reply, settings: whole, regionInMils: unclipped, bedInMils: bed)
            let page = (try? frame.convert()).flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            XCTAssertEqual(page.map { [$0.width, $0.height] }, kept.map { [300, $0] }, "\(rows)")
        }
        // A selection too short to lose a pixel keeps all of them in its
        // media, as it does in a reply of its own size.
        let short = ScanRegion(x: 30, y: 30, width: 300, height: 4)
        let few = try ScanSettings(format: .png, region: short)
        let rows = try short.wsd(on: bed, dpi: 300)
        for (height, accepted) in [(34, true), (33, false), (4, true), (3, false)] {
            let reply = try ScanFixtures.sample(width: height > 4 ? 330 : 300, height: height)
            let frame = ScanImage(bytes: reply, settings: few, regionInMils: rows, bedInMils: bed)
            XCTAssertEqual((try? frame.convert()) != nil, accepted, "\(height)")
        }
        // Without a ticket nothing was clipped either.
        XCTAssertEqual(convert(300, 28, geometry: nil), [300, 28])
        XCTAssertNil(convert(300, 27, geometry: nil))
        // A selection that would lose more to the bed gets no ticket.
        XCTAssertThrowsError(try ScanRegion(y: 3477, width: 300, height: 31).wsd(on: bed, dpi: 300))
        XCTAssertEqual(ScanRegion.least(of: 32, kept: 28, unitsPerInch: 300), 28)
        XCTAssertEqual(ScanRegion.least(of: 32, kept: 30, unitsPerInch: 300), 28)
        XCTAssertEqual(ScanRegion.least(of: 32, kept: 32, unitsPerInch: 300), 28)
        XCTAssertEqual(ScanRegion.least(of: 32, kept: 33, unitsPerInch: 300), 29)
        XCTAssertEqual(ScanRegion.least(of: 3508, kept: 3504, unitsPerInch: 300), 3433)
        XCTAssertEqual(ScanRegion.least(of: 4, kept: 3, unitsPerInch: 150), 3)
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

    func testWholeMediaThatStartsAPixelFromTheOriginIsCroppedFromThere() throws {
        // One inch from the left at 300 dpi: the selection is the pixels
        // from 300 to 900 of the bed, in 900 × 1050 pixels of input media.
        let region = ScanRegion(x: 300, y: 150, width: 600, height: 900)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        XCTAssertEqual(ticket, ScanRegion(x: 1000, y: 500, width: 2000, height: 3000, unitsPerInch: 1000))
        func mils(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> ScanRegion {
            ScanRegion(x: x, y: y, width: width, height: height, unitsPerInch: 1000)
        }
        let size = CGSize(width: 600, height: 900)
        // The scanner's pixel grid moves the near edges of the media that it
        // reports by 3 mils, which is one pixel. Its image starts there, so
        // the selection lies one pixel nearer to the first row and column.
        let cases: [(media: ScanRegion?, width: Int, height: Int, x: Int, y: Int)] = [
            // The media ends where it was asked to, a pixel shorter.
            (mils(3, 3, 2997, 3497), 899, 1049, 299, 149),
            // Either axis alone.
            (mils(3, 0, 2997, 3500), 899, 1050, 299, 150), (mils(0, 3, 3000, 3497), 900, 1049, 300, 149),
            // Media of the whole length ends a pixel beyond the selection.
            (mils(3, 3, 3000, 3500), 900, 1050, 299, 149),
            // Less than half a pixel moves nothing.
            (mils(1, 1, 3000, 3500), 900, 1050, 300, 150),
            // Media at the origin, and media that the scanner did not report.
            (mils(0, 0, 3000, 3500), 900, 1050, 300, 150), (nil, 900, 1050, 300, 150),
        ]
        for (media, width, height, x, y) in cases {
            let highlight = CGRect(origin: CGPoint(x: x, y: y), size: size)
            let reply = try ScanFixtures.sample(width: width, height: height, highlight: highlight)
            for reported in [ScanFrame.media, nil] {
                let frame = ScanImage(
                    bytes: reply, settings: settings, regionInMils: ticket, reported: reported,
                    mediaInMils: media)
                try assertOnlyHighlight(frame.convert(), size: size)
            }
        }
        // Without a report, media that is a pixel short still begins at the
        // origin, and has lost the last column and row of the selection.
        let short = CGRect(x: 300, y: 150, width: 599, height: 899)
        let unreported = ScanImage(
            bytes: try ScanFixtures.sample(width: 899, height: 1049, highlight: short), settings: settings,
            regionInMils: ticket)
        try assertOnlyHighlight(unreported.convert(), size: short.size)

        // A selection one pixel from the origin is its own media within a
        // pixel: 334 mils from 3, in 337 mils. An image of 101 pixels is as
        // long as that media from the origin. Where the scanner reported
        // that its area begins with the selection, the page does too.
        let near = ScanRegion(x: 1, y: 1, width: 100, height: 100)
        let flush = try ScanSettings(format: .png, region: near)
        let edges = try near.wsd(on: Platen(width: 8500, height: 11680))
        XCTAssertEqual(edges, mils(3, 3, 334, 334))
        let page = CGSize(width: 100, height: 100)
        for (media, corner) in [(mils(3, 3, 334, 334), 0), (mils(0, 0, 337, 337), 1)] {
            let highlight = CGRect(origin: CGPoint(x: corner, y: corner), size: page)
            let frame = ScanImage(
                bytes: try ScanFixtures.sample(width: 101, height: 101, highlight: highlight),
                settings: flush, regionInMils: edges, mediaInMils: media)
            try assertOnlyHighlight(frame.convert(), size: page)
        }
        // A selection at the origin begins with an image that starts after it.
        let corner = try ScanSettings(format: .png, region: ScanRegion(width: 600, height: 900))
        let first = try corner.region.wsd(on: Platen(width: 8500, height: 11680))
        let rest = CGRect(x: 0, y: 0, width: 599, height: 899)
        let late = ScanImage(
            bytes: try ScanFixtures.sample(width: 599, height: 899, highlight: rest), settings: corner,
            regionInMils: first, mediaInMils: mils(3, 3, 1997, 2997))
        try assertOnlyHighlight(late.convert(), size: rest.size)
    }

    func testCroppedPageThatStartsAPixelFromTheSelectionIsCroppedFromThere() throws {
        // One inch from the left at 300 dpi: 1000, 500, 2000 and 3000 mils
        // in the ticket, which are 600 × 900 pixels of the bed.
        let bed = Platen(width: 8500, height: 11680)
        let region = ScanRegion(x: 300, y: 150, width: 600, height: 900)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: bed)
        XCTAssertEqual(ticket, ScanRegion(x: 1000, y: 500, width: 2000, height: 3000, unitsPerInch: 1000))
        func mils(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> ScanRegion {
            ScanRegion(x: x, y: y, width: width, height: height, unitsPerInch: 1000)
        }
        // The scanner's pixel grid moves the near edges of the region that
        // it reports by 3 mils, which is one pixel. Its image starts there,
        // and the page is the pixels of it that the selection asked for.
        let cases: [(selection: ScanRegion?, width: Int, height: Int, kept: CGRect)] = [
            // A pixel early, and as much longer: the first column and row
            // are none of the selection, and the last ones are.
            (mils(997, 497, 2003, 3003), 601, 901, CGRect(x: 1, y: 1, width: 600, height: 900)),
            // Either axis alone.
            (mils(997, 500, 2003, 3000), 601, 900, CGRect(x: 1, y: 0, width: 600, height: 900)),
            (mils(1000, 497, 2000, 3003), 600, 901, CGRect(x: 0, y: 1, width: 600, height: 900)),
            // A pixel early at the asked length ends a pixel early as well.
            (mils(997, 497, 2000, 3000), 600, 900, CGRect(x: 1, y: 1, width: 599, height: 899)),
            // A pixel late: the selection begins with the image, and has
            // lost its first column and row.
            (mils(1003, 503, 1997, 2997), 599, 899, CGRect(x: 0, y: 0, width: 599, height: 899)),
            // At the asked length that image ends a pixel beyond the selection.
            (mils(1003, 503, 2000, 3000), 600, 900, CGRect(x: 0, y: 0, width: 599, height: 899)),
            // Less than half a pixel moves nothing.
            (mils(1001, 501, 2000, 3000), 600, 900, CGRect(x: 0, y: 0, width: 600, height: 900)),
            (mils(999, 499, 2001, 3001), 600, 900, CGRect(x: 0, y: 0, width: 600, height: 900)),
            // A region where it was asked for, and one that was not reported,
            // begin with the selection. A page can round up by a pixel.
            (mils(1000, 500, 2000, 3000), 601, 901, CGRect(x: 0, y: 0, width: 600, height: 900)),
            (nil, 601, 901, CGRect(x: 0, y: 0, width: 600, height: 900)),
        ]
        for (selection, width, height, kept) in cases {
            let reply = try ScanFixtures.sample(width: width, height: height, highlight: kept)
            for reported in [ScanFrame.selection, nil] {
                let frame = ScanImage(
                    bytes: reply, settings: settings, regionInMils: ticket, reported: reported,
                    selectionInMils: selection)
                try assertOnlyHighlight(frame.convert(), size: kept.size)
            }
        }
        // The image is no longer than the region that the scanner reported,
        // or the one that was asked for, and a pixel of rounding.
        for (selection, width, accepted) in [
            (mils(997, 500, 2003, 3000), 602, true), (mils(997, 500, 2003, 3000), 603, false),
            (mils(1000, 500, 2000, 3000), 602, false), (mils(1003, 500, 1997, 3000), 601, true),
            (mils(1003, 500, 1997, 3000), 602, false),
        ] {
            let frame = ScanImage(
                bytes: try ScanFixtures.sample(width: width, height: 900), settings: settings,
                regionInMils: ticket, reported: .selection, selectionInMils: selection)
            XCTAssertEqual((try? frame.convert()) != nil, accepted, "\(selection.x) \(width)")
        }

        // Four pixels are too few to lose one. An image that starts a pixel
        // into them has lost the first, whatever its length is, and one that
        // starts a pixel before them needs that pixel more.
        let narrow = ScanRegion(x: 300, y: 150, width: 4, height: 900)
        let few = try ScanSettings(format: .png, region: narrow)
        let columns = try narrow.wsd(on: bed)
        XCTAssertEqual(columns, mils(1000, 500, 13, 3000))
        let pages: [(selection: ScanRegion?, width: Int, first: Int?)] = [
            (mils(1000, 500, 13, 3000), 4, 0), (nil, 4, 0), (nil, 3, nil),
            (mils(1003, 500, 10, 3000), 3, nil), (mils(1003, 500, 13, 3000), 4, nil),
            (mils(997, 500, 16, 3000), 5, 1), (mils(997, 500, 13, 3000), 4, nil),
        ]
        for (selection, width, first) in pages {
            let kept = CGRect(x: first ?? 0, y: 0, width: 4, height: 900)
            let reported: ScanFrame? = selection == nil ? nil : .selection
            let frame = ScanImage(
                bytes: try ScanFixtures.sample(width: width, height: 900, highlight: kept), settings: few,
                regionInMils: columns, reported: reported, selectionInMils: selection)
            let note = "\(selection?.x ?? 0) \(width)"
            guard first != nil else {
                XCTAssertThrowsError(try frame.convert(), note)
                continue
            }
            XCTAssertNoThrow(try assertOnlyHighlight(frame.convert(), size: kept.size), note)
        }
    }

    func testPixelsBeforeAReportedAreaCountAgainstTheUnscannedStrip() throws {
        // Four pixels at the left edge of the bed: 13 mils in the ticket. An
        // eighth of them is no pixel, so the selection can lose none. Media
        // that starts 3 mils from the origin starts a pixel into it.
        let bed = Platen(width: 8500, height: 11680)
        func mils(_ x: Int, _ width: Int) -> ScanRegion {
            ScanRegion(x: x, y: 0, width: width, height: 3000, unitsPerInch: 1000)
        }
        /// The size of the page that a reply of `width` pixels converts to.
        /// A selection at the origin is its own media within a pixel, so the
        /// scanner's area is either, or both where it named no frame.
        func convert(_ region: ScanRegion, area: ScanRegion?, width: Int) throws -> [[Int]?] {
            let settings = try ScanSettings(format: .png, region: region)
            let ticket = try region.wsd(on: bed)
            let reply = try ScanFixtures.sample(width: width, height: 900)
            var frames: [(ScanFrame?, ScanRegion?, ScanRegion?)] = [(nil, nil, nil)]
            if let area { frames = [(nil, area, area), (.media, area, nil), (.selection, nil, area)] }
            return frames.map { reported, media, selection in
                let frame = ScanImage(
                    bytes: reply, settings: settings, regionInMils: ticket, bedInMils: bed,
                    reported: reported, mediaInMils: media, selectionInMils: selection)
                guard let page = try? frame.convert(),
                    let source = CGImageSourceCreateWithData(page as CFData, nil),
                    let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
                else { return nil }
                return [image.width, image.height]
            }
        }
        let four = ScanRegion(width: 4, height: 900)
        XCTAssertEqual(try four.wsd(on: bed), mils(0, 13))
        let narrow: [(area: ScanRegion?, width: Int, kept: Int?)] = [
            (mils(0, 13), 4, 4), (nil, 4, 4), (nil, 3, nil), (mils(0, 10), 3, nil),
            // A pixel late, the image has three of the four, however long it is.
            (mils(3, 10), 3, nil), (mils(3, 13), 4, nil), (mils(3, 13), 5, nil),
            // Less than half a pixel moves nothing.
            (mils(1, 12), 4, 4),
        ]
        for (area, width, kept) in narrow {
            for page in try convert(four, area: area, width: width) {
                XCTAssertEqual(page, kept.map { [$0, 900] }, "\(area?.x ?? -1) \(width)")
            }
        }
        // Eight pixels can lose one of them, at either end and not at both.
        let eight = ScanRegion(width: 8, height: 900)
        XCTAssertEqual(try eight.wsd(on: bed), mils(0, 27))
        let wider: [(area: ScanRegion?, width: Int, kept: Int?)] = [
            (mils(0, 27), 8, 8), (mils(0, 24), 7, 7), (mils(0, 20), 6, nil),
            (mils(3, 24), 7, 7), (mils(3, 24), 8, 7), (mils(3, 20), 6, nil),
        ]
        for (area, width, kept) in wider {
            for page in try convert(eight, area: area, width: width) {
                XCTAssertEqual(page, kept.map { [$0, 900] }, "\(area?.x ?? -1) \(width)")
            }
        }
        // A long selection still loses a quarter inch at most, of which the
        // late start takes a pixel: 75 of 600 pixels in all.
        let long = ScanRegion(width: 600, height: 900)
        for (width, kept) in [(599, 599), (525, 525), (524, nil)] as [(Int, Int?)] {
            for page in try convert(long, area: mils(3, 1997), width: width) {
                XCTAssertEqual(page, kept.map { [$0, 900] }, "\(width)")
            }
        }
    }

    func testColorScanNeedsAnImageWithColorChannels() throws {
        let sample = try ScanFixtures.sample()
        for (source, type) in [(ScanFormat.png, UTType.png), (.jpeg, .jpeg), (.tiff, .tiff)] {
            let gray = try ScanImage.convert(
                sample, settings: ScanFixtures.settings(color: .gray, format: source))
            // The file itself says what its pixels are made of.
            XCTAssertEqual(RasterFile.samples(of: gray, as: type), .gray, "\(source)")
            let colors = try ScanImage.convert(sample, settings: ScanFixtures.settings(format: source))
            XCTAssertEqual(RasterFile.samples(of: colors, as: type), .color, "\(source)")
            for format in ScanFormat.allCases {
                let color = try ScanFixtures.settings(format: format)
                XCTAssertThrowsError(try ScanImage.convert(gray, settings: color), "\(source) \(format)")
                let same = try ScanFixtures.settings(color: .gray, format: format)
                XCTAssertNoThrow(try ScanImage.convert(gray, settings: same), "\(source) \(format)")
            }
        }
        // Image I/O can decode a gray file with three channels, as it does
        // a JPEG whose one component has twelve bits. The file holds no
        // color all the same, and is no page of a color scan.
        let deep = ScanFixtures.flatJPEG(depth: 12, extended: true)
        XCTAssertEqual(RasterFile.samples(of: deep, as: .jpeg), .gray)
        let colorless = Problem("The scanner returned an image without color for a color scan.")
        for format in ScanFormat.allCases {
            let color = try ScanFixtures.settings(8, 8, format: format)
            XCTAssertThrowsError(try ScanImage.convert(deep, settings: color), "\(format)") {
                XCTAssertEqual($0 as? Problem, colorless)
            }
            let same = try ScanFixtures.settings(8, 8, color: .gray, format: format)
            XCTAssertNoThrow(try ScanImage.convert(deep, settings: same), "\(format)")
        }
        // A color table holds colors, and gray with transparency none.
        let header = Data([0, 0, 0, 1, 0, 0, 0, 1, 8])
        for (kind, samples) in [(0, 1), (2, 3), (3, 1), (4, 2), (6, 4)] {
            let rows = Data([0] + [UInt8](repeating: 0x80, count: samples))
            var packed = [UInt8](repeating: 0, count: 64)
            var length = uLong(packed.count)
            XCTAssertEqual(compress(&packed, &length, [UInt8](rows), uLong(rows.count)), Z_OK)
            var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            png += ScanFixtures.chunk("IHDR", [UInt8](header) + [UInt8(kind), 0, 0, 0])
            if kind == 3 { png += ScanFixtures.chunk("PLTE", [0xC0, 0x40, 0x80]) }
            png += ScanFixtures.chunk("IDAT", Array(packed[..<Int(length)]))
            png += ScanFixtures.chunk("IEND", [])
            let expected: RasterFile.Samples = kind == 0 || kind == 4 ? .gray : .color
            XCTAssertEqual(RasterFile.samples(of: png, as: .png), expected, "color type \(kind)")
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

    func testEveryOutputHasTheAdvertisedEightBitSamples() throws {
        let gray = CGColorSpaceCreateDeviceGray()
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let table = try XCTUnwrap(
            CGColorSpace(indexedBaseSpace: color, last: 0, colorTable: [0xC0, 0x40, 0x80]))
        /// A raster of 300 × 150 pixels that repeats the bytes of one, in a
        /// file that stores its samples as they are.
        func reply(
            _ pixel: [UInt8], bits: Int, _ space: CGColorSpace, alpha: CGImageAlphaInfo = .none,
            as type: UTType = .png
        ) throws -> Data {
            let bytes = Data((0..<(300 * 150)).flatMap { _ in pixel })
            let image = try XCTUnwrap(
                CGImage(
                    width: 300, height: 150, bitsPerComponent: bits, bitsPerPixel: 8 * pixel.count,
                    bytesPerRow: 300 * pixel.count, space: space,
                    bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                    provider: try XCTUnwrap(CGDataProvider(data: bytes as CFData)), decode: nil,
                    shouldInterpolate: false, intent: .defaultIntent))
            let output = NSMutableData()
            let target = try XCTUnwrap(
                CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(target, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(target))
            return output as Data
        }
        func decoded(_ file: Data) throws -> CGImage {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
            return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        }
        /// The samples of the first pixel, as the raster holds them.
        func first(_ image: CGImage) throws -> [UInt8] {
            let samples = image.colorSpace?.model == .monochrome ? 1 : 4
            let info: CGImageAlphaInfo = samples == 1 ? .none : .noneSkipLast
            let canvas = try XCTUnwrap(
                CGContext(
                    data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * samples, space: try XCTUnwrap(image.colorSpace),
                    bitmapInfo: info.rawValue))
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
            return (0..<(samples == 1 ? 1 : 3)).map { pixels[$0] }
        }
        // Sixteen bits for each sample, colors from a table, and pixels that
        // are transparent. The last are blank paper. Each comes with the mode
        // that it has the channels for, and its first pixel in eight bits.
        let deep: [UInt8] = [0xC0, 0xC0, 0x40, 0x40, 0x80, 0x80]
        let replies: [(name: String, file: Data, mode: ScanColor, pixel: [UInt8])] = [
            ("gray 16 png", try reply([0x80, 0x80], bits: 16, gray), .gray, [0x80]),
            ("gray 16 tiff", try reply([0x80, 0x80], bits: 16, gray, as: .tiff), .gray, [0x80]),
            ("color 16 png", try reply(deep, bits: 16, color), .color, [0xC0, 0x40, 0x80]),
            ("color 16 tiff", try reply(deep, bits: 16, color, as: .tiff), .color, [0xC0, 0x40, 0x80]),
            ("table", try reply([0], bits: 8, table), .color, [0xC0, 0x40, 0x80]),
            (
                "clear color", try reply([0xC0, 0x40, 0x80, 0], bits: 8, color, alpha: .last), .color,
                [255, 255, 255]
            ),
            ("clear gray", try reply([0x80, 0], bits: 8, gray, alpha: .last), .gray, [255]),
            // Image I/O names the transparency of a TIFF in its directory.
            (
                "clear color tiff",
                try reply([0xC0, 0x40, 0x80, 0], bits: 8, color, alpha: .last, as: .tiff),
                .color, [255, 255, 255]
            ),
            ("clear gray tiff", try reply([0x80, 0], bits: 8, gray, alpha: .last, as: .tiff), .gray, [255]),
        ]
        let opaque: [CGImageAlphaInfo] = [.none, .noneSkipLast, .noneSkipFirst]
        for (name, file, same, pixel) in replies {
            // Image I/O decodes the reply with the samples that it was made of.
            let source = try decoded(file)
            XCTAssertFalse(
                source.bitsPerComponent == 8 && source.colorSpace?.model != .indexed
                    && opaque.contains(source.alphaInfo), name)
            for mode in same == .gray ? [ScanColor.gray] : ScanColor.allCases {
                let samples = mode == .gray ? 1 : 3
                for format in ScanFormat.allCases {
                    let note = "\(name) \(mode) \(format)"
                    let settings = try ScanFixtures.settings(color: mode, format: format)
                    let page = try ScanImage.convert(file, settings: settings)
                    if format == .pdf { continue }
                    let raster = try decoded(page)
                    XCTAssertEqual(raster.bitsPerComponent, 8, note)
                    XCTAssertEqual(raster.colorSpace?.model, mode == .gray ? .monochrome : .rgb, note)
                    XCTAssertTrue(opaque.contains(raster.alphaInfo), note)
                    switch format {
                    case .png:
                        // The header of a PNG ends with its depth and color type.
                        XCTAssertEqual([page[24], page[25]], [8, mode == .gray ? 0 : 2], note)
                        if mode == same {
                            for (value, expected) in zip(try first(raster), pixel) {
                                XCTAssertEqual(Int(value), Int(expected), accuracy: 1, note)
                            }
                        }
                    case .tiff:
                        XCTAssertEqual(
                            try ScanFixtures.tiff(page, tag: 258).values, Array(repeating: 8, count: samples),
                            note)
                        XCTAssertEqual(try ScanFixtures.tiff(page, tag: 277).values, [samples], note)
                    default: break
                    }
                }
            }
        }
        // A JPEG of eight bits is still passed on as it came, in either mode.
        for mode in ScanColor.allCases {
            let settings = try ScanFixtures.settings(color: mode)
            let jpeg = try ScanImage.convert(ScanFixtures.sample(), settings: settings)
            XCTAssertEqual(try ScanImage.convert(jpeg, settings: settings), jpeg, "\(mode)")
        }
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

    /// Every output format takes the reply, or none does.
    private func assertConversion(
        _ accepted: Bool, of reply: Data, _ width: Int = 300, _ height: Int = 300, _ note: String = "",
        line: UInt = #line
    ) throws {
        for format in ScanFormat.allCases {
            let target = try ScanFixtures.settings(width, height, format: format)
            let result = try? ScanImage.convert(reply, settings: target)
            XCTAssertEqual(result != nil, accepted, "\(note) \(format)", line: line)
        }
    }

    /// The first segment with a marker in a JPEG, from that marker to the
    /// end of the segment. The header of the scan is the last one looked at,
    /// and the image data starts after it.
    private func segment(_ marker: UInt8, of jpeg: Data) throws -> Range<Int> {
        let bytes = [UInt8](jpeg)
        var at = 2
        while at + 4 <= bytes.count, bytes[at] == 0xFF {
            let end = at + 2 + (Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]))
            if bytes[at + 1] == marker { return at..<end }
            if bytes[at + 1] == 0xDA { break }
            at = end
        }
        throw Problem("The JPEG has no such segment.")
    }

    /// The JPEG without its segments of one kind.
    private func removing(_ marker: UInt8, from jpeg: Data) throws -> Data {
        var bytes = [UInt8](jpeg)
        bytes.removeSubrange(try segment(marker, of: jpeg))
        while let next = try? segment(marker, of: Data(bytes)) { bytes.removeSubrange(next) }
        return Data(bytes)
    }

    /// Where the values of each quantization table of a JPEG lie, which
    /// have one byte each or two.
    private func quantization(of jpeg: Data) -> [Range<Int>] {
        let bytes = [UInt8](jpeg)
        var (tables, at): ([Range<Int>], Int) = ([], 2)
        while at + 4 <= bytes.count, bytes[at] == 0xFF, bytes[at + 1] != 0xDA {
            let end = at + 2 + (Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]))
            var table = at + 4
            while bytes[at + 1] == 0xDB, table < end {
                let size = 64 * (1 + Int(bytes[table] >> 4))
                tables.append((table + 1)..<(table + 1 + size))
                table += 1 + size
            }
            at = end
        }
        return tables
    }

    /// Where each Huffman table of a JPEG lies: its class, the place of its
    /// sixteen counts, and the number of values that follow them.
    private func huffman(of jpeg: Data) -> [(kind: Int, counts: Int, values: Int)] {
        let bytes = [UInt8](jpeg)
        var (tables, at): ([(kind: Int, counts: Int, values: Int)], Int) = ([], 2)
        while at + 4 <= bytes.count, bytes[at] == 0xFF, bytes[at + 1] != 0xDA, bytes[at + 1] != 0xD9 {
            let end = at + 2 + (Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]))
            var table = at + 4
            while bytes[at + 1] == 0xC4, table < end {
                let values = bytes[(table + 1)...(table + 16)].reduce(0) { $0 + Int($1) }
                tables.append((Int(bytes[table] >> 4), table + 1, values))
                table += 17 + values
            }
            at = end
        }
        return tables
    }

    /// The JPEG with two bytes for each value of its quantization tables,
    /// the first of them zero.
    private func widened(_ jpeg: Data) -> Data {
        let bytes = [UInt8](jpeg)
        var (output, at) = (Array(bytes[..<2]), 2)
        while at + 4 <= bytes.count, bytes[at] == 0xFF, bytes[at + 1] != 0xDA {
            let end = at + 2 + (Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]))
            if bytes[at + 1] == 0xDB {
                var body: [UInt8] = []
                for table in stride(from: at + 4, to: end, by: 65) {
                    body += [0x10 | bytes[table]] + bytes[(table + 1)..<(table + 65)].flatMap { [0, $0] }
                }
                output += [0xFF, 0xDB, UInt8((body.count + 2) >> 8), UInt8((body.count + 2) & 0xFF)] + body
            } else {
                output += bytes[at..<end]
            }
            at = end
        }
        return Data(output + bytes[at...])
    }

    func testJPEGThatEndsBeforeItsLastBlockIsRejectedForEveryOutput() throws {
        // Image I/O reads image data that stops early as complete, with gray
        // rows, when the end-of-image marker follows it.
        let noise = try ScanFixtures.noise(width: 600, height: 600)
        let jpeg = try ScanFixtures.encoded(noise, as: .jpeg)
        let start = try segment(0xDA, of: jpeg).upperBound
        XCTAssertGreaterThan(jpeg.count - start, 50_000)
        let end = Data([0xFF, 0xD9])
        try assertConversion(true, of: jpeg, 600, 600)
        for keep in [start, start + 1, (start + jpeg.count) / 2, jpeg.count - 100, jpeg.count - 3] {
            try assertConversion(false, of: jpeg.prefix(keep) + end, 600, 600, "\(keep)")
        }
        // The data can also stop at the end of a restart interval.
        let bytes = [UInt8](jpeg)
        let restart = try XCTUnwrap(
            ((start + jpeg.count) / 2..<jpeg.count).first {
                bytes[$0] == 0xFF && (0xD0...0xD7).contains(bytes[$0 + 1])
            })
        try assertConversion(false, of: jpeg.prefix(restart) + end, 600, 600)
        // An interval that is missing in between leaves its number out.
        let next = try XCTUnwrap(
            (restart + 2..<jpeg.count).first { bytes[$0] == 0xFF && (0xD0...0xD7).contains(bytes[$0 + 1]) })
        try assertConversion(false, of: jpeg.prefix(restart) + jpeg.suffix(from: next), 600, 600)
        // Nothing but fill bytes lies between the last block and the marker,
        // and nothing after it.
        try assertConversion(true, of: jpeg.dropLast(2) + [0xFF] + end, 600, 600)
        try assertConversion(false, of: jpeg.dropLast(2) + [0x5A, 0x5A] + end, 600, 600)
        try assertConversion(false, of: jpeg + end, 600, 600)
        try assertConversion(false, of: jpeg.prefix(start) + jpeg, 600, 600)
    }

    func testEveryKindOfSequentialJPEGIsFollowedToItsLastBlock() throws {
        // Image I/O halves the color resolution below full quality, and a
        // side that is no multiple of the block size ends in a partial block.
        for (width, height) in [(600, 600), (601, 299), (17, 33), (1, 1), (8, 16)] {
            let noise = try ScanFixtures.noise(width: width, height: height)
            let gray = try ScanImage.convert(
                noise, settings: ScanFixtures.settings(width, height, color: .gray, format: .png))
            for (source, color) in [(noise, ScanColor.color), (gray, .gray)] {
                for quality in [0.3, 0.97, 1.0] {
                    let quality = [kCGImageDestinationLossyCompressionQuality: quality]
                    let jpeg = try ScanFixtures.encoded(source, as: .jpeg, quality)
                    let settings = try ScanFixtures.settings(width, height, color: color, format: .png)
                    let note = "\(width) × \(height) \(color) \(quality)"
                    XCTAssertNoThrow(try ScanImage.convert(jpeg, settings: settings), note)
                    let cut = jpeg.dropLast(3) + [0xFF, 0xD9]
                    XCTAssertThrowsError(try ScanImage.convert(cut, settings: settings), note)
                }
            }
        }
        // A progressive frame is not followed, so it is not accepted.
        let progressive = [kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true]]
        let jpeg = try ScanFixtures.encoded(
            ScanFixtures.noise(width: 300, height: 300), as: .jpeg, progressive)
        XCTAssertNotNil(
            CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap {
                CGImageSourceCreateImageAtIndex($0, 0, nil)
            })
        try assertConversion(false, of: jpeg)
    }

    func testJPEGNeedsTheQuantizationTableOfEveryComponent() throws {
        // The codes of a scan are followed without the quantization tables,
        // which only a decoder needs. It has no pixels to give without them.
        let noise = try ScanFixtures.noise(width: 300, height: 300)
        for color in ScanColor.allCases {
            let settings = try ScanFixtures.settings(300, 300, color: color, format: .png)
            let jpeg = try ScanFixtures.encoded(ScanImage.convert(noise, settings: settings), as: .jpeg)
            XCTAssertNoThrow(try ScanImage.convert(jpeg, settings: settings), "\(color)")
            for marker in [0xDB, 0xC4] as [UInt8] {
                let bare = try removing(marker, from: jpeg)
                XCTAssertFalse(RasterFile.isWhole(bare, as: .jpeg), "\(color) without \(marker)")
                XCTAssertThrowsError(try ScanImage.convert(bare, settings: settings), "\(color) \(marker)")
            }
            // The frame names a table for each component after its sampling
            // factors. One of them names a table that no segment defines.
            let frame = try segment(0xC0, of: jpeg)
            for component in 0..<Int(jpeg[frame.lowerBound + 9]) {
                var other = jpeg
                other[frame.lowerBound + 12 + 3 * component] = 3
                XCTAssertFalse(RasterFile.isWhole(other, as: .jpeg), "\(color) component \(component)")
            }
            // Tables that follow the scan come too late for it.
            let tables = try segment(0xDB, of: jpeg)
            var late = try removing(0xDB, from: jpeg)
            late.insert(contentsOf: jpeg[tables], at: late.count - 2)
            XCTAssertFalse(RasterFile.isWhole(late, as: .jpeg), "\(color) late tables")
        }
    }

    func testQuantizationTablesOfAJPEGHoldNoZero() throws {
        // A decoder multiplies every coefficient by the value that its table
        // has for it. Where all of them are zero, Image I/O decodes one gray
        // page and calls it complete.
        let jpeg = try ScanFixtures.encoded(ScanFixtures.noise(width: 300, height: 300), as: .jpeg)
        let tables = quantization(of: jpeg)
        XCTAssertFalse(tables.isEmpty)
        XCTAssertTrue(tables.allSatisfy { $0.count == 64 })
        var blank = jpeg
        for table in tables { blank.replaceSubrange(table, with: [UInt8](repeating: 0, count: 64)) }
        XCTAssertFalse(RasterFile.isWhole(blank, as: .jpeg))
        try assertConversion(false, of: blank)
        // One zero is enough, in the first place of a table or in the last.
        for table in tables {
            for index in [table.lowerBound, table.lowerBound + 31, table.upperBound - 1] {
                var other = jpeg
                other[index] = 0
                XCTAssertFalse(RasterFile.isWhole(other, as: .jpeg), "\(index)")
                try assertConversion(false, of: other, 300, 300, "\(index)")
            }
        }
        // A value of two bytes is zero only where both are.
        let wide = widened(jpeg)
        let pairs = quantization(of: wide)
        XCTAssertEqual(pairs.count, tables.count)
        XCTAssertTrue(pairs.allSatisfy { $0.count == 128 })
        XCTAssertTrue(RasterFile.isWhole(wide, as: .jpeg))
        for table in pairs {
            for index in [table.lowerBound, table.upperBound - 2] {
                for (value, whole) in [([0, 0], false), ([1, 0], true), ([0, 1], true)] as [([UInt8], Bool)] {
                    var other = wide
                    other.replaceSubrange(index..<(index + 2), with: value)
                    XCTAssertEqual(RasterFile.isWhole(other, as: .jpeg), whole, "\(index) \(value)")
                }
            }
        }
        XCTAssertFalse(RasterFile.isWhole(wide.dropLast(3) + [0xFF, 0xD9], as: .jpeg))
    }

    func testSamplesOfAJPEGHaveADepthThatItsFrameAllows() throws {
        // The frame gives the bits of a sample, which the image data does
        // not repeat. Image I/O takes a baseline frame that claims twelve for
        // samples of eight as it is and decodes a gray page, and a frame that
        // claims nine as a black one.
        let jpeg = try ScanFixtures.encoded(ScanFixtures.noise(width: 300, height: 300), as: .jpeg)
        let frame = try segment(0xC0, of: jpeg)
        XCTAssertEqual(jpeg[frame.lowerBound + 4], 8)
        try assertConversion(true, of: jpeg)
        for depth in [12, 9, 16, 7, 1, 0] as [UInt8] {
            var other = jpeg
            other[frame.lowerBound + 4] = depth
            XCTAssertFalse(RasterFile.isWhole(other, as: .jpeg), "\(depth)")
            try assertConversion(false, of: other, 300, 300, "\(depth)")
        }
        // An extended frame is read like a baseline one, and has no depth
        // besides eight and twelve bits either.
        var extended = jpeg
        extended[frame.lowerBound + 1] = 0xC1
        try assertConversion(true, of: extended)
        for depth in [9, 16, 7, 1, 0] as [UInt8] {
            extended[frame.lowerBound + 4] = depth
            XCTAssertFalse(RasterFile.isWhole(extended, as: .jpeg), "\(depth)")
            try assertConversion(false, of: extended, 300, 300, "extended \(depth)")
        }
        // Samples of twelve bits in an extended frame are a page, which is
        // drawn with the eight bits that every output has.
        let gray = try ScanFixtures.settings(8, 8, color: .gray, format: .png)
        for (depth, extended, level) in [(8, false, 192), (8, true, 192), (12, true, 191)] {
            let note = "\(depth) \(extended)"
            let flat = ScanFixtures.flatJPEG(depth: depth, extended: extended)
            XCTAssertTrue(RasterFile.isWhole(flat, as: .jpeg), note)
            let page = try ScanImage.convert(flat, settings: gray)
            XCTAssertEqual([page[24], page[25]], [8, 0], note)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let canvas = try XCTUnwrap(
                CGContext(
                    data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8,
                    space: try XCTUnwrap(image.colorSpace), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
            for index in [0, 63] { XCTAssertEqual(Int(pixels[index]), level, accuracy: 1, note) }
        }
        // A baseline frame has none of twelve bits, and no frame any other.
        for (depth, extended) in [(12, false), (9, true), (16, true), (0, false)] {
            let flat = ScanFixtures.flatJPEG(depth: depth, extended: extended)
            XCTAssertFalse(RasterFile.isWhole(flat, as: .jpeg), "\(depth) \(extended)")
            XCTAssertThrowsError(try ScanImage.convert(flat, settings: gray), "\(depth) \(extended)")
        }
    }

    func testHuffmanTablesOfAJPEGAreTablesForItsFrame() throws {
        // A decoder builds the tables of a scan before it reads a code. It
        // refuses a table for the first coefficient that names more bits
        // than such a coefficient has, and one with a code of ones alone.
        // Image I/O then reads the JPEG strips of a TIFF as black and calls
        // the page complete, also where the strips use no such code.
        let packed = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 7]]
        let tiff = try ScanFixtures.encoded(ScanFixtures.noise(width: 300, height: 900), as: .tiff, packed)
        try XCTSkipUnless(
            try ScanFixtures.tiff(tiff, tag: 259).values == [7], "Image I/O wrote no JPEG strips here.")
        let shared = Data(try ScanFixtures.tiff(tiff, tag: 347).values.map { UInt8($0) })
        let first = try XCTUnwrap(huffman(of: shared).first { $0.kind == 0 })
        // The last value of the shared table is the most bits of a first
        // coefficient where a sample has eight.
        let last = first.counts + 16 + first.values - 1
        XCTAssertEqual(shared[last], 11)
        try assertConversion(true, of: tiff, 300, 900)
        for bits in [12, 15, 16, 255] {
            let file = try ScanFixtures.tiff(tiff, tag: 347, set: [last: bits]).file
            XCTAssertFalse(RasterFile.isWhole(file, as: .tiff), "\(bits)")
            try assertConversion(false, of: file, 300, 900, "\(bits) bits")
        }
        // The one longest code, moved to the length before it, is all ones.
        let longest = try XCTUnwrap((0..<16).last { shared[first.counts + $0] > 0 })
        XCTAssertEqual(shared[first.counts + longest], 1)
        let shorter = first.counts + longest - 1
        let ones = try ScanFixtures.tiff(
            tiff, tag: 347, set: [shorter + 1: 0, shorter: Int(shared[shorter]) + 1]
        ).file
        XCTAssertFalse(RasterFile.isWhole(ones, as: .tiff))
        try assertConversion(false, of: ones, 300, 900, "code of ones")

        // The tables of a JPEG itself are held to the same.
        let jpeg = try ScanFixtures.encoded(ScanFixtures.noise(width: 300, height: 300), as: .jpeg)
        let own = huffman(of: jpeg).filter { $0.kind == 0 }
        XCTAssertFalse(own.isEmpty)
        XCTAssertTrue(RasterFile.isWhole(jpeg, as: .jpeg))
        for table in own {
            let last = table.counts + 16 + table.values - 1
            XCTAssertEqual(jpeg[last], 11)
            for bits in [12, 16] as [UInt8] {
                var other = jpeg
                other[last] = bits
                XCTAssertFalse(RasterFile.isWhole(other, as: .jpeg), "\(bits)")
                try assertConversion(false, of: other, 300, 300, "\(bits) bits")
            }
            let longest = try XCTUnwrap((0..<16).last { jpeg[table.counts + $0] > 0 })
            var ones = jpeg
            ones[table.counts + longest] -= 1
            ones[table.counts + longest - 1] += 1
            XCTAssertFalse(RasterFile.isWhole(ones, as: .jpeg))
        }

        /// A page of one block with another table for its first coefficient.
        func whole(_ depth: Int, _ counts: [UInt8], _ values: [UInt8]) -> Bool {
            let table = counts + [UInt8](repeating: 0, count: 16 - counts.count) + values
            return RasterFile.isWhole(
                ScanFixtures.flatJPEG(depth: depth, extended: depth == 12, first: table), as: .jpeg)
        }
        // The block uses the code of one bit. The table has one of two bits
        // as well, for up to 11 bits where a sample has eight and up to 15
        // where it has twelve.
        for (depth, used, most) in [(8, 6, 11), (12, 10, 15)] as [(Int, UInt8, UInt8)] {
            XCTAssertTrue(whole(depth, [1, 1], [used, most]), "\(depth)")
            XCTAssertFalse(whole(depth, [1, 1], [used, most + 1]), "\(depth)")
            XCTAssertFalse(whole(depth, [1, 1], [most + 1, used]), "\(depth)")
            // The second code of one bit is a one.
            XCTAssertFalse(whole(depth, [2], [used, most]), "\(depth)")
            XCTAssertFalse(whole(depth, [1, 2], [used, most, most]), "\(depth)")
            XCTAssertTrue(whole(depth, [1, 1, 1], [used, most, most]), "\(depth)")
        }
        // A table holds a code for each value of a byte at most: here one of
        // one bit and 255 of ten, and then one more of eleven.
        let zeros = [UInt8](repeating: 0, count: 8)
        XCTAssertTrue(whole(8, [1] + zeros + [255], [6] + [UInt8](repeating: 0, count: 255)))
        XCTAssertFalse(whole(8, [1] + zeros + [255, 1], [6] + [UInt8](repeating: 0, count: 256)))
    }

    func testComponentsOfAJPEGScanFollowTheOrderOfItsFrame() throws {
        // The header of a scan names its components: their number, then the
        // identifier and the tables of each, in the order of the frame.
        let noise = try ScanFixtures.noise(width: 300, height: 900)
        /// The JPEG that starts at `start` with two components of its scan
        /// exchanged, each with its tables or by its identifier alone.
        func exchanged(_ one: Int, _ other: Int, in file: Data, from start: Int = 0, tables: Bool) throws
            -> Data
        {
            let scan = start + (try segment(0xDA, of: Data(file[start...]))).lowerBound
            XCTAssertEqual(file[scan + 4], 3)
            var bytes = file
            for byte in 0..<(tables ? 2 : 1) {
                bytes.swapAt(scan + 5 + 2 * one + byte, scan + 5 + 2 * other + byte)
            }
            return bytes
        }
        let jpeg = try ScanFixtures.encoded(noise, as: .jpeg)
        try assertConversion(true, of: jpeg, 300, 900)
        // The two color components have the same size and the same tables,
        // so the codes of the scan can be followed in either order.
        for (one, other) in [(1, 2), (0, 1), (0, 2)] {
            for tables in [false, true] {
                let file = try exchanged(one, other, in: jpeg, tables: tables)
                XCTAssertNotEqual(file, jpeg)
                XCTAssertFalse(RasterFile.isWhole(file, as: .jpeg), "\(one) and \(other)")
                try assertConversion(false, of: file, 300, 900, "\(one) and \(other)")
            }
        }
        // Image I/O reads one strip of a TIFF with such a scan in other
        // colors than the strips around it, in a page it calls complete.
        let packed = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 7]]
        let tiff = try ScanFixtures.encoded(noise, as: .tiff, packed)
        try XCTSkipUnless(
            try ScanFixtures.tiff(tiff, tag: 259).values == [7], "Image I/O wrote no JPEG strips here.")
        let (offsets, _) = try ScanFixtures.tiff(tiff, tag: 273)
        XCTAssertGreaterThan(offsets.count, 2)
        try assertConversion(true, of: tiff, 300, 900)
        for strip in [0, 1, offsets.count - 1] {
            let file = try exchanged(1, 2, in: tiff, from: offsets[strip], tables: false)
            XCTAssertNotEqual(file, tiff)
            XCTAssertFalse(RasterFile.isWhole(file, as: .tiff), "strip \(strip)")
            try assertConversion(false, of: file, 300, 900, "strip \(strip)")
        }
    }

    /// The darkest sample of a page, which is 0 where Image I/O decoded
    /// rows as black.
    private func darkest(_ page: Data) throws -> Int {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let canvas = try XCTUnwrap(
            CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
        return (0..<(image.width * image.height)).reduce(255) { least, pixel in
            min(least, Int(pixels[4 * pixel]), Int(pixels[4 * pixel + 1]), Int(pixels[4 * pixel + 2]))
        }
    }

    /// A page in one tone is taken by every output and decoded as that tone,
    /// or refused by all of them. `decoded` is nil for a file that only the
    /// check of the file is asked about.
    private func assertTone(
        _ decoded: Bool?, whole: Bool, of reply: Data, as type: UTType, _ width: Int, _ height: Int,
        color: ScanColor, _ note: String, line: UInt = #line
    ) throws {
        XCTAssertEqual(RasterFile.isWhole(reply, as: type), whole, note, line: line)
        guard let decoded else { return }
        for format in ScanFormat.allCases {
            let target = try ScanFixtures.settings(width, height, color: color, format: format)
            let page = try? ScanImage.convert(reply, settings: target)
            XCTAssertEqual(page != nil, decoded, "\(note) \(format)", line: line)
            if format == .png, let page { XCTAssertGreaterThan(try darkest(page), 30, note, line: line) }
        }
    }

    func testSamplingFactorsOfAJPEGAreOnesThatImageIODecodes() throws {
        // The frame gives each component two sampling factors, and the codes
        // of a scan can be followed with any of them. Image I/O decodes the
        // page where the first component has one or two samples each way
        // for one of every other component. With the factors below it
        // decodes a black page that it calls complete, or calls the page
        // cut short.
        let black: [[UInt8]] = [
            [0x22, 0x22, 0x22], [0x44, 0x11, 0x11], [0x42, 0x21, 0x21], [0x33, 0x11, 0x11],
        ]
        let short: [[UInt8]] = [
            [0x41, 0x11, 0x11], [0x21, 0x21, 0x21], [0x12, 0x12, 0x12], [0x11, 0x21, 0x11],
            [0x11, 0x11, 0x22], [0x22, 0x21, 0x11], [0x31, 0x11, 0x11], [0x44], [0x33], [0x14],
        ]
        // Every decoder reads the first three of these and the gray one.
        // The others are held to the check of the file alone.
        let common: [[UInt8]] = [[0x11, 0x11, 0x11], [0x21, 0x11, 0x11], [0x22, 0x11, 0x11], [0x11]]
        let rarer: [[UInt8]] = [[0x12, 0x11, 0x11], [0x21], [0x12], [0x22]]
        // Whole units, and sides that end within one.
        for (width, height) in [(64, 48), (61, 43), (8, 8)] {
            for (factors, whole, decoded) in common.map({ ($0, true, true as Bool?) })
                + rarer.map({ ($0, true, nil) }) + (black + short).map({ ($0, false, false) })
            {
                let jpeg = ScanFixtures.flatJPEG(width: width, height: height, sampling: factors)
                let note = "\(factors.map { String($0, radix: 16) }) \(width) × \(height)"
                try assertTone(
                    decoded, whole: whole, of: jpeg, as: .jpeg, width, height,
                    color: factors.count == 1 ? .gray : .color, note)
                // The codes are followed to the last block with each of them.
                XCTAssertFalse(RasterFile.isWhole(jpeg.dropLast(3) + [0xFF, 0xD9], as: .jpeg), note)
            }
        }
    }

    func testOnlyApplicationAndCommentSegmentsOfAJPEGAreSkipped() throws {
        // A decoder passes over the segments of an application and over
        // comments. Every other marker that is not read here is reserved, or
        // belongs to a kind of JPEG that is not read. Its segment has a
        // length like any other, so the codes can be followed behind it.
        // Image I/O decodes a TIFF strip with such a segment as black, in a
        // page that it calls complete.
        let plain = ScanFixtures.flatJPEG(width: 64, height: 48, sampling: [0x22, 0x11, 0x11])
        let skipped: [UInt8] = [0xE0, 0xE1, 0xE2, 0xED, 0xEF, 0xFE]
        // Reserved markers, an arithmetic coder, a hierarchy of frames and
        // the extensions of the format.
        let others: [UInt8] = [0x02, 0x4F, 0xBF, 0xC8, 0xCC, 0xDE, 0xDF, 0xF0, 0xF7, 0xFD]
        for marker in skipped + others {
            for body in [[], [1, 2, 3]] as [[UInt8]] {
                // After the start of the image, and before its end.
                for place in [2, plain.count - 2] {
                    let segment = [0xFF, marker, 0, UInt8(body.count + 2)] + body
                    let jpeg = plain.prefix(place) + segment + plain.dropFirst(place)
                    let whole = skipped.contains(marker)
                    let note = "\(String(marker, radix: 16)) of \(body.count) bytes at \(place)"
                    try assertTone(whole, whole: whole, of: jpeg, as: .jpeg, 64, 48, color: .color, note)
                    let file = try ScanFixtures.tiff(
                        width: 64, height: 48, jpeg: jpeg, photometric: 6, subsampling: [2, 2])
                    try assertTone(whole, whole: whole, of: file, as: .tiff, 64, 48, color: .color, note)
                }
            }
        }
        // The tables that the strips of a TIFF share are held to the same.
        let packed = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 7]]
        let tiff = try ScanFixtures.encoded(ScanFixtures.noise(width: 300, height: 900), as: .tiff, packed)
        try XCTSkipUnless(
            try ScanFixtures.tiff(tiff, tag: 259).values == [7], "Image I/O wrote no JPEG strips here.")
        let (tables, _) = try ScanFixtures.tiff(tiff, tag: 347)
        // The first table of the shared ones gives way to a segment of the
        // same length with another marker.
        XCTAssertEqual(Array(tables[..<4].map(UInt8.init)), [0xFF, 0xD8, 0xFF, 0xDB])
        try assertConversion(true, of: tiff, 300, 900)
        for marker in [0x02, 0xF0] {
            let file = try ScanFixtures.tiff(tiff, tag: 347, set: [3: marker]).file
            try assertConversion(false, of: file, 300, 900, "tables with \(marker)")
        }
    }

    func testJPEGStripsOfATIFFHaveTheSamplingThatItsDirectoryGives() throws {
        // Image I/O writes red, green and blue, each with one sample for a
        // pixel. All three use the same tables, and 320 pixels are a whole
        // number of units either way. The codes of a strip can therefore be
        // followed with two samples across for each component as well.
        // Image I/O decodes the rows of such a strip as black.
        let packed = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 7]]
        let tiff = try ScanFixtures.encoded(ScanFixtures.noise(width: 320, height: 900), as: .tiff, packed)
        try XCTSkipUnless(
            try ScanFixtures.tiff(tiff, tag: 259).values == [7], "Image I/O wrote no JPEG strips here.")
        let (offsets, _) = try ScanFixtures.tiff(tiff, tag: 273)
        let (lengths, _) = try ScanFixtures.tiff(tiff, tag: 279)
        XCTAssertGreaterThan(offsets.count, 2)
        XCTAssertEqual(try ScanFixtures.tiff(tiff, tag: 262).values, [2])
        try assertConversion(true, of: tiff, 320, 900)
        for strip in [0, 1, offsets.count - 1] {
            let frame = try segment(0xC0, of: Data(tiff[offsets[strip]..<(offsets[strip] + lengths[strip])]))
            // The factors of the three components follow their identifiers.
            let factors = (0..<3).map { offsets[strip] + frame.lowerBound + 11 + 3 * $0 }
            XCTAssertEqual(factors.map { tiff[$0] }, [0x11, 0x11, 0x11])
            var wide = tiff
            for place in factors { wide[place] = 0x21 }
            XCTAssertFalse(RasterFile.isWhole(wide, as: .tiff), "strip \(strip)")
            try assertConversion(false, of: wide, 320, 900, "strip \(strip)")
            // The first component alone has two, as a luminance can. The
            // directory gives these samples no such layout, and the codes
            // do not fit it either.
            var first = tiff
            first[factors[0]] = 0x21
            try assertConversion(false, of: first, 320, 900, "first of strip \(strip)")
        }

        // One strip in one tone, whose codes fit the factors of its frame.
        // What the directory says of the samples decides which factors its
        // strips have. A luminance with two color differences, the value 6,
        // has as many samples as the directory gives, and two each way
        // where it gives none. Red, green and blue, 2, and gray, 1, come
        // one for one, whatever the directory gives. Image I/O decodes a
        // strip with other factors as black, in a page it calls complete.
        // The gray that counts down from white, 0, is not taken in a strip
        // of any factors.
        let cases: [(photometric: Int, given: [Int]?, factors: [UInt8], whole: Bool)] = [
            (6, [2, 2], [0x22, 0x11, 0x11], true), (6, nil, [0x22, 0x11, 0x11], true),
            (6, [2, 1], [0x21, 0x11, 0x11], true), (6, [1, 2], [0x12, 0x11, 0x11], true),
            (6, [1, 1], [0x11, 0x11, 0x11], true),
            (6, [2, 2], [0x21, 0x11, 0x11], false), (6, [2, 2], [0x11, 0x11, 0x11], false),
            (6, [2, 2], [0x12, 0x11, 0x11], false), (6, [1, 1], [0x22, 0x11, 0x11], false),
            (6, [2, 1], [0x22, 0x11, 0x11], false), (6, [2, 1], [0x12, 0x11, 0x11], false),
            (6, [1, 2], [0x21, 0x11, 0x11], false), (6, [1, 1], [0x21, 0x11, 0x11], false),
            (6, nil, [0x21, 0x11, 0x11], false), (6, [2], [0x22, 0x11, 0x11], false),
            (2, nil, [0x11, 0x11, 0x11], true), (2, [2, 2], [0x11, 0x11, 0x11], true),
            (2, nil, [0x22, 0x11, 0x11], false), (2, [2, 2], [0x22, 0x11, 0x11], false),
            (2, nil, [0x21, 0x11, 0x11], false), (2, [1, 2], [0x12, 0x11, 0x11], false),
            (1, nil, [0x11], true), (0, nil, [0x11], false), (1, [2, 2], [0x11], true),
            (1, nil, [0x22], false), (1, [2, 2], [0x22], false), (1, nil, [0x21], false),
            (0, nil, [0x12], false),
        ]
        for (photometric, given, factors, whole) in cases {
            let jpeg = ScanFixtures.flatJPEG(width: 64, height: 48, sampling: factors)
            XCTAssertTrue(RasterFile.isWhole(jpeg, as: .jpeg))
            let file = try ScanFixtures.tiff(
                width: 64, height: 48, jpeg: jpeg, photometric: photometric, samples: factors.count,
                subsampling: given)
            let note = "\(photometric) \(given ?? []) \(factors.map { String($0, radix: 16) })"
            // Two samples down and one across are held to the check alone.
            try assertTone(
                whole && factors[0] == 0x12 ? nil : whole, whole: whole, of: file, as: .tiff, 64, 48,
                color: factors.count == 1 ? .gray : .color, note)
            if whole {
                XCTAssertEqual(
                    RasterFile.samples(of: file, as: .tiff), photometric > 1 ? .color : .gray, note)
            }
        }
        // Without its factors in the directory, a luminance with color
        // differences has two samples each way. Image I/O takes the factors
        // of the first strip instead, which a reader of the directory alone
        // does not know. Such a strip is not taken here.
        let even = try ScanFixtures.tiff(
            width: 64, height: 48,
            jpeg: ScanFixtures.flatJPEG(width: 64, height: 48, sampling: [0x11, 0x11, 0x11]),
            photometric: 6)
        try assertConversion(false, of: even, 64, 48, "no factors in the directory")
    }

    func testGrayJPEGStripsThatCountDownFromWhiteAreNotTaken() throws {
        // The directory of a TIFF says which end of its gray is white: the
        // samples count up from black, the value 1, or down from white, 0.
        // A JPEG has no word for that, and Image I/O decodes a strip of one
        // as it decodes any gray JPEG, counting up from black. A light page
        // that counts down from white is a dark one, and would come out
        // light. Rows that are not compressed it reads as the directory
        // says. The page here has the level 240 in every sample.
        let light = ScanFixtures.flatJPEG(width: 64, height: 48, sampling: [0x11], first: [56])
        XCTAssertTrue(RasterFile.isWhole(light, as: .jpeg))
        let plain = [UInt8](repeating: 240, count: 64 * 48)
        for (photometric, level) in [(1, 240), (0, 15)] {
            let strip = try ScanFixtures.tiff(
                width: 64, height: 48, jpeg: light, photometric: photometric, samples: 1)
            let rows = ScanFixtures.tiff(width: 64, height: 48, littleEndian: true, data: [plain]) {
                entries in
                let changes = [258: [8], 262: [photometric], 277: [1]]
                for index in entries.indices {
                    if let values = changes[entries[index].tag] { entries[index].values = values }
                }
            }
            XCTAssertEqual(RasterFile.isWhole(strip, as: .tiff), photometric == 1)
            XCTAssertEqual(RasterFile.samples(of: rows, as: .tiff), .gray)
            for format in ScanFormat.allCases {
                let note = "\(photometric) \(format)"
                let target = try ScanFixtures.settings(64, 48, color: .gray, format: format)
                // The strip that counts down from white is no page.
                let packed = try? ScanImage.convert(strip, settings: target)
                XCTAssertEqual(packed != nil, photometric == 1, note)
                let pages = try [ScanImage.convert(rows, settings: target)] + [packed].compactMap { $0 }
                for page in pages {
                    for pixel in try corners(of: page, as: format).pixels {
                        XCTAssertEqual(pixel[0], level, accuracy: 4, note)
                    }
                }
            }
        }
    }

    func testFurtherSampleOfATIFFIsANamedTransparency() throws {
        // A pixel of a TIFF can hold a sample besides its gray or its
        // colors, and the ExtraSamples field of the directory says what
        // each is: 1 and 2 are a transparency, and 0 is other data, such
        // as the fourth byte that pads a pixel of three. Image I/O takes
        // the sample for a transparency whatever the directory says of it,
        // and also where the directory does not name it. A red page whose
        // padding is low then comes out as blank paper. The levels are 254
        // and 2, and 240 for gray.
        let (red, clear, opaque) = ([63, -63, -63], -63, 63)
        /// A page of 64 × 48 pixels in one tone, whose samples lie twice
        /// their level above or below the middle of the range: in rows that
        /// are not compressed, with or without a plane for each sample, or
        /// in one strip of JPEG data. `named` is what the directory calls
        /// the samples that a pixel holds besides its gray or its colors.
        func reply(_ levels: [Int], meaning: Int, named: [Int]?, packed: Bool = false, planes: Bool = false)
            -> Data
        {
            let pixel = levels.map { UInt8(128 + 2 * $0) }
            var data = [(0..<(64 * 48)).flatMap { _ in pixel }]
            if planes { data = pixel.map { [UInt8](repeating: $0, count: 64 * 48) } }
            if packed {
                let sampling = [UInt8](repeating: 0x11, count: levels.count)
                data = [
                    [UInt8](ScanFixtures.flatJPEG(width: 64, height: 48, sampling: sampling, first: levels))
                ]
            }
            return ScanFixtures.tiff(width: 64, height: 48, littleEndian: true, data: data) { entries in
                let depths = Array(repeating: 8, count: levels.count)
                let changes = [258: depths, 259: [packed ? 7 : 1], 262: [meaning], 277: [levels.count]]
                for index in entries.indices {
                    if let values = changes[entries[index].tag] { entries[index].values = values }
                }
                if let named { entries.append((338, 3, named)) }
                if planes { entries.append((284, 3, [2])) }
            }
        }
        /// What Image I/O makes of the first pixel: whether it takes it for
        /// transparent in places, and its gray on blank paper.
        func decoded(_ file: Data) throws -> (clear: Bool, gray: Int) {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let canvas = try XCTUnwrap(
                CGContext(
                    data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 64,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            canvas.setFillColor(gray: 1, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 48))
            let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
            let transparent: [CGImageAlphaInfo] = [.last, .first, .premultipliedLast, .premultipliedFirst]
            return (transparent.contains(image.alphaInfo), Int(pixels[0]))
        }
        /// Every output takes the reply as a page of one color, or none does.
        func assertPage(
            _ color: [Int]?, of file: Data, _ mode: ScanColor, _ note: String, line: UInt = #line
        ) throws {
            XCTAssertEqual(RasterFile.isWhole(file, as: .tiff), color != nil, note, line: line)
            for format in ScanFormat.allCases {
                let target = try ScanFixtures.settings(64, 48, color: mode, format: format)
                let page = try? ScanImage.convert(file, settings: target)
                XCTAssertEqual(page != nil, color != nil, "\(note) \(format)", line: line)
                guard let color, let page else { continue }
                for pixel in try corners(of: page, as: format).pixels {
                    for (value, expected) in zip(pixel, color) {
                        XCTAssertEqual(value, expected, accuracy: 4, "\(note) \(format)", line: line)
                    }
                }
            }
        }
        for packed in [false, true] {
            let kind = packed ? "strip" : "rows"
            // Three samples are the page, as they always were.
            try assertPage([254, 2, 2], of: reply(red, meaning: 2, named: nil, packed: packed), .color, kind)
            for named in [nil, [0], [1], [2]] as [[Int]?] {
                let note = "\(kind) \(named.map { "\($0)" } ?? "unnamed")"
                let transparency = named == [1] || named == [2]
                // Image I/O takes the fourth sample for a transparency
                // either way, and the page behind a low one for blank.
                let padded = reply(red + [clear], meaning: 2, named: named, packed: packed)
                XCTAssertTrue(try decoded(padded).clear, note)
                XCTAssertGreaterThan(try decoded(padded).gray, 240, note)
                // Only a sample that the directory names as a transparency
                // is one. The page is then red where it is opaque.
                let solid = reply(red + [opaque], meaning: 2, named: named, packed: packed)
                try assertPage(transparency ? [254, 2, 2] : nil, of: solid, .color, note)
                // A transparency that is not multiplied into the colors
                // leaves blank paper where it is low. Colors that were
                // multiplied by it are no brighter than it is, so the red
                // of this page is none of those.
                if named != [1] {
                    try assertPage(named == [2] ? [255, 255, 255] : nil, of: padded, .color, note)
                }
                let dim = reply([-63, -63, -63, clear], meaning: 2, named: named, packed: packed)
                try assertPage(transparency ? [255, 255, 255] : nil, of: dim, .color, "\(note) dim")
                // The same goes for the one sample beside a gray.
                let gray = reply([56, opaque], meaning: 1, named: named, packed: packed)
                try assertPage(transparency ? [240, 240, 240] : nil, of: gray, .gray, "\(note) gray")
            }
            // A directory that names a sample which no pixel holds, or
            // that gives it another meaning than the format has, is
            // damaged.
            let none = reply(red, meaning: 2, named: [2], packed: packed)
            try assertPage(nil, of: none, .color, "\(kind) named without a sample")
            let other = reply(red + [opaque], meaning: 2, named: [3], packed: packed)
            try assertPage(nil, of: other, .color, "\(kind) another meaning")
        }
        // Of two further samples Image I/O takes the first for the
        // transparency, and where the directory calls both other data it
        // multiplies the colors by it. No such pixel is accepted.
        for named in [[0, 0], [2, 0], [0, 2], [2, 2], [1, 1], [2]] {
            let file = reply(red + [opaque, opaque], meaning: 2, named: named)
            try assertPage(nil, of: file, .color, "\(named)")
        }
        // It does not read a transparency that has a plane of its own: the
        // page behind a low one stays red.
        try assertPage([254, 2, 2], of: reply(red, meaning: 2, named: nil, planes: true), .color, "planes")
        let apart = reply(red + [clear], meaning: 2, named: [2], planes: true)
        XCTAssertLessThan(try decoded(apart).gray, 200)
        try assertPage(nil, of: apart, .color, "a plane of its own")

        // A gray that counts down from white, the value 0, is the negative
        // of what its samples hold: 240 is the level 15. Beside a
        // transparency Image I/O reads it as counting up from black, and
        // the dark page comes out light.
        try assertPage([15, 15, 15], of: reply([56], meaning: 0, named: nil), .gray, "down from white")
        for named in [nil, [0], [1], [2]] as [[Int]?] {
            let file = reply([56, opaque], meaning: 0, named: named)
            XCTAssertEqual(try decoded(file).gray, 240, accuracy: 4, "\(String(describing: named))")
            try assertPage(nil, of: file, .gray, "down from white \(String(describing: named))")
        }

        // What the directory says its samples stand for tells how many of
        // them a pixel has. A meaning that is not known here does not, and
        // neither does a directory that leaves it out.
        for meaning in [4, 7, 32803, 32844, 32845] {
            for levels in [[56], red, red + [opaque]] {
                let file = reply(levels, meaning: meaning, named: nil)
                XCTAssertFalse(RasterFile.isWhole(file, as: .tiff), "\(meaning) \(levels.count)")
            }
        }
        let unsaid = ScanFixtures.tiff(width: 64, height: 48, littleEndian: true) { entries in
            entries.removeAll { $0.tag == 262 }
        }
        try assertPage(nil, of: unsaid, .color, "no meaning")
        // Four inks are the colors of their pixel, and no transparency.
        XCTAssertTrue(RasterFile.isWhole(reply(red + [clear], meaning: 5, named: nil), as: .tiff))
        XCTAssertFalse(RasterFile.isWhole(reply(red, meaning: 5, named: nil), as: .tiff))
        XCTAssertFalse(RasterFile.isWhole(reply(red + [clear], meaning: 5, named: [2]), as: .tiff))
        XCTAssertTrue(RasterFile.isWhole(reply(red + [clear, opaque], meaning: 5, named: [2]), as: .tiff))
    }

    func testJPEGStripsOfALuminanceWithColorDifferencesHoldThreeSamples() throws {
        // A red page: the luminance and one difference lie 64 steps below
        // the middle of their range, and the other difference 126 above it.
        // A fourth sample beside them is at the top of its range, where a
        // transparency is opaque. Image I/O decodes a strip of those four as
        // a page without any color, transparent all over, which it calls
        // complete and which comes out as blank paper. It decodes no strip
        // of one or two samples.
        let red = [-32, -32, 63, 63]
        let layouts: [(given: [Int], first: UInt8)] = [([1, 1], 0x11), ([2, 1], 0x21), ([2, 2], 0x22)]
        for (given, first) in layouts {
            for samples in 1...4 {
                let factors = [first] + [UInt8](repeating: 0x11, count: samples - 1)
                let jpeg = ScanFixtures.flatJPEG(
                    width: 64, height: 48, sampling: factors, first: Array(red.prefix(samples)))
                // The strip is a whole JPEG, and the directory names its samples.
                XCTAssertTrue(RasterFile.isWhole(jpeg, as: .jpeg))
                let file = try ScanFixtures.tiff(
                    width: 64, height: 48, jpeg: jpeg, photometric: 6, samples: samples, subsampling: given)
                XCTAssertEqual(try ScanFixtures.tiff(file, tag: 277).values, [samples])
                let note = "\(samples) samples, \(given)"
                XCTAssertEqual(RasterFile.isWhole(file, as: .tiff), samples == 3, note)
                for color in [ScanColor.color, .gray] {
                    for format in ScanFormat.allCases {
                        let target = try ScanFixtures.settings(64, 48, color: color, format: format)
                        let page = try? ScanImage.convert(file, settings: target)
                        XCTAssertEqual(page != nil, samples == 3, "\(note) \(color) \(format)")
                        // The page of three samples is red, and not blank.
                        guard color == .color, let page else { continue }
                        let corner = try corners(of: page, as: format).pixels[0]
                        for (value, expected) in zip(corner, [241, 0, 0]) {
                            XCTAssertEqual(value, expected, accuracy: 3, "\(note) \(format)")
                        }
                    }
                }
            }
        }
    }

    func testPNGWithoutAllOfItsImageDataIsRejectedForEveryOutput() throws {
        // Every chunk is whole and IEND closes the file, so Image I/O reads it
        // as complete, with black rows for the image data that is not there.
        let png = try ScanFixtures.noise(width: 300, height: 300)
        var rows = Data()
        let same = ScanFixtures.png(png) {
            rows = $0
            return [$0]
        }
        XCTAssertGreaterThan(rows.count, 100_000)
        let half = rows.count / 2
        try assertConversion(true, of: png)
        try assertConversion(true, of: same)
        try assertConversion(true, of: ScanFixtures.png(png) { [$0.prefix(half), $0.dropFirst(half)] })
        try assertConversion(true, of: ScanFixtures.png(png) { [Data(), $0, Data()] })
        let lacking: [(Data) -> [Data]] = [
            // The last chunk of two, the end of the only one, and all of them.
            { [$0.prefix(half)] }, { [$0.dropLast()] }, { [$0.dropLast(5)] }, { _ in [] }, { _ in [Data()] },
            // The stream ends before the image data does.
            { [$0, Data([0])] }, { [$0 + [0]] }, { [$0, $0] },
        ]
        for (index, change) in lacking.enumerated() {
            try assertConversion(false, of: ScanFixtures.png(png, rows: change), 300, 300, "\(index)")
        }
        // A complete stream of another image has too few rows, or too many.
        for height in [150, 299, 301, 600] {
            var other = Data()
            _ = ScanFixtures.png(try ScanFixtures.noise(width: 300, height: height)) {
                other = $0
                return [$0]
            }
            try assertConversion(false, of: ScanFixtures.png(png) { _ in [other] }, 300, 300, "\(height)")
        }
    }

    func testImageDataOfAPNGLiesInConsecutiveChunks() throws {
        // The IDAT chunks of a PNG follow each other. Where another chunk
        // lies between two of them, Image I/O reads the image data up to it
        // and the rows after that as black, in a page it calls complete.
        let png = try ScanFixtures.noise(width: 300, height: 300)
        let split = ScanFixtures.png(png) { [$0.prefix($0.count / 2), $0.dropFirst($0.count / 2)] }
        let chunks = ScanFixtures.chunks(of: split)
        let data = chunks.indices.filter { chunks[$0].type == "IDAT" }
        XCTAssertEqual(data.count, 2)
        XCTAssertEqual(data[1], data[0] + 1)
        XCTAssertEqual(chunks.last?.type, "IEND")
        /// The file with further chunks ahead of the one at `index`.
        func file(_ extra: [Data], before index: Int) -> Data {
            let parts = chunks[..<index].map(\.bytes) + extra + chunks[index...].map(\.bytes)
            return parts.reduce(split.prefix(8)) { $0 + $1 }
        }
        let text = ScanFixtures.chunk("tEXt", Array("Comment".utf8) + [0] + Array("Flatbed".utf8))
        XCTAssertEqual(file([], before: data[1]), split)
        try assertConversion(true, of: split)
        // A chunk of text is at home ahead of the image data and after it.
        try assertConversion(true, of: file([text], before: data[0]), 300, 300, "before")
        try assertConversion(true, of: file([text], before: data[1] + 1), 300, 300, "after")
        try assertConversion(true, of: file([text, text], before: data[1] + 1), 300, 300, "after")
        // Between the two it ends the image data, whatever its type is.
        for type in ["tEXt", "tIME", "zzZz"] {
            let other = ScanFixtures.chunk(type, Array("Comment".utf8) + [0])
            let between = file([other], before: data[1])
            XCTAssertFalse(RasterFile.isWhole(between, as: .png), type)
            try assertConversion(false, of: between, 300, 300, type)
        }
        // An IDAT chunk after it is one too, also where it holds nothing.
        let empty = ScanFixtures.chunk("IDAT", [])
        try assertConversion(true, of: file([empty], before: data[1] + 1), 300, 300, "empty")
        try assertConversion(false, of: file([text, empty], before: data[1] + 1), 300, 300, "late")
    }

    func testRowsOfEveryKindOfPNGAreCounted() throws {
        // An interlaced image holds seven passes, each with rows of its own.
        let interlaced = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGInterlaceType: 1]]
        for (width, height) in [(300, 300), (301, 151), (5, 3), (3, 9), (1, 1), (2, 1), (1, 8), (9, 2)] {
            let noise = try ScanFixtures.noise(width: width, height: height)
            let gray = try ScanImage.convert(
                noise, settings: ScanFixtures.settings(width, height, color: .gray, format: .png))
            for (source, color) in [(noise, ScanColor.color), (gray, .gray)] {
                for properties in [[:], interlaced] {
                    let png = try ScanFixtures.encoded(source, as: .png, properties)
                    XCTAssertEqual(png[28], properties.isEmpty ? 0 : 1)
                    let settings = try ScanFixtures.settings(width, height, color: color, format: .tiff)
                    let note = "\(width) × \(height) \(color) \(png[28])"
                    XCTAssertNoThrow(try ScanImage.convert(png, settings: settings), note)
                    let cut = ScanFixtures.png(png) { [$0.dropLast()] }
                    XCTAssertThrowsError(try ScanImage.convert(cut, settings: settings), note)
                }
            }
        }
    }

    func testScanlinesOfAPNGStartWithOneOfItsFilters() throws {
        // A scanline starts with the number of its filter, from 0 through 4.
        // Image I/O reads the rows from any other number on as black, in a
        // page of the right size that it calls complete.
        let sample = try ScanFixtures.sample(width: 300, height: 300)
        XCTAssertEqual([sample[24], sample[25], sample[28]], [8, 2, 0])
        let line = 1 + 3 * 300
        var count = 0
        try assertConversion(true, of: ScanFixtures.png(sample) { count = $0.count })
        XCTAssertEqual(count, 300 * line)
        for row in [0, 1, 150, 299] {
            for filter in [5, 6, 255] as [UInt8] {
                let file = ScanFixtures.png(sample) { $0[row * line] = filter }
                XCTAssertFalse(RasterFile.isWhole(file, as: .png), "\(filter) in row \(row)")
                try assertConversion(false, of: file, 300, 300, "\(filter) in row \(row)")
            }
            // Each of the five filters is one, and any byte after it a sample.
            for filter in 0...4 as ClosedRange<UInt8> {
                let file = ScanFixtures.png(sample) { $0[row * line] = filter }
                XCTAssertTrue(RasterFile.isWhole(file, as: .png), "\(filter) in row \(row)")
            }
            try assertConversion(true, of: ScanFixtures.png(sample) { $0[row * line + 1] = 5 })
        }
        // An interlaced image has the scanlines of seven passes, each with
        // a length of its own, and none where a pass has no pixel.
        let interlaced = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGInterlaceType: 1]]
        let passes = [
            (0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2),
        ]
        for (width, height) in [(300, 300), (301, 151), (5, 3), (3, 9), (1, 1), (9, 2)] {
            let png = try ScanFixtures.encoded(
                ScanFixtures.noise(width: width, height: height), as: .png, interlaced)
            XCTAssertEqual([png[24], png[25], png[28]], [8, 2, 1])
            // Where the first and the last scanline of each pass start.
            var (starts, end) = ([Int](), 0)
            for (x, y, dx, dy) in passes {
                let (columns, rows) = ((width - x + dx - 1) / dx, (height - y + dy - 1) / dy)
                guard columns > 0, rows > 0 else { continue }
                starts += [end, end + (rows - 1) * (1 + 3 * columns)]
                end += rows * (1 + 3 * columns)
            }
            let settings = try ScanFixtures.settings(width, height, format: .tiff)
            let note = "\(width) × \(height)"
            let same = ScanFixtures.png(png) { count = $0.count }
            XCTAssertNoThrow(try ScanImage.convert(same, settings: settings), note)
            XCTAssertEqual(count, end, note)
            for start in Set(starts) {
                let file = ScanFixtures.png(png) { $0[start] = 5 }
                XCTAssertFalse(RasterFile.isWhole(file, as: .png), "\(note) at \(start)")
                XCTAssertThrowsError(try ScanImage.convert(file, settings: settings), "\(note) at \(start)")
                let sound = ScanFixtures.png(png) { $0[start] = 0 }
                XCTAssertTrue(RasterFile.isWhole(sound, as: .png), "\(note) at \(start)")
            }
        }
    }

    func testUncompressedTIFFNeedsEveryRowOfEveryStrip() throws {
        // The one strip holds fewer rows than the image has, and its byte
        // count says so. Image I/O decodes the rest as black.
        for littleEndian in [true, false] {
            for rows in [150, 299, 0] {
                let tiff = ScanFixtures.tiff(width: 300, height: 300, littleEndian: littleEndian, rows: rows)
                try assertConversion(false, of: tiff, 300, 300, "\(rows)")
            }
            // Tiles, and a strip for each of the three samples, hold theirs.
            let tiled = ScanFixtures.tiff(width: 300, height: 300, littleEndian: littleEndian, tile: 128)
            try assertConversion(true, of: tiled)
            try assertConversion(
                false, of: ScanFixtures.tiff(tiled, tag: 325, set: [8: 3 * 128 * 128 - 1]).file)
            try assertConversion(false, of: ScanFixtures.tiff(tiled, tag: 324, count: 8).file)
            try assertConversion(false, of: ScanFixtures.tiff(tiled, tag: 325, count: 8).file)
            try assertConversion(false, of: ScanFixtures.tiff(tiled, tag: 322, set: [0: 160]).file)
            let planes = ScanFixtures.tiff(width: 300, height: 300, littleEndian: littleEndian, planes: true)
            try assertConversion(true, of: planes)
            try assertConversion(false, of: ScanFixtures.tiff(planes, tag: 279, set: [2: 300 * 300 - 1]).file)
            try assertConversion(false, of: ScanFixtures.tiff(planes, tag: 279, count: 2).file)
        }
        // Image I/O writes several strips, the last with the remaining rows.
        let tiff = try ScanFixtures.encoded(ScanFixtures.sample(width: 300, height: 300), as: .tiff)
        let (lengths, _) = try ScanFixtures.tiff(tiff, tag: 279)
        let (rows, _) = try ScanFixtures.tiff(tiff, tag: 278)
        let last = lengths.count - 1
        XCTAssertGreaterThan(last, 1)
        XCTAssertEqual(lengths.reduce(0, +), 3 * 300 * 300)
        XCTAssertEqual(lengths[last], 3 * 300 * (300 - rows[0] * last))
        try assertConversion(true, of: tiff)
        for (index, length) in [
            (0, lengths[0] - 1), (1, lengths[1] - 900), (last, lengths[last] - 1), (last, 0),
        ] {
            let short = try ScanFixtures.tiff(tiff, tag: 279, set: [index: length]).file
            try assertConversion(false, of: short, 300, 300, "\(index) \(length)")
        }
        // A strip may hold more than its rows, as long as the file does.
        try assertConversion(true, of: ScanFixtures.tiff(tiff, tag: 279, set: [0: lengths[0] + 1]).file)
        // Fewer strips, or longer ones of the same bytes, do not reach the end.
        for tag in [273, 279] {
            try assertConversion(
                false, of: ScanFixtures.tiff(tiff, tag: tag, count: last).file, 300, 300, "\(tag)")
        }
        try assertConversion(false, of: ScanFixtures.tiff(tiff, tag: 278, set: [0: rows[0] + 1]).file)
        try assertConversion(false, of: ScanFixtures.tiff(tiff, tag: 257, set: [0: 301]).file)
        try assertConversion(false, of: ScanFixtures.tiff(tiff, tag: 256, set: [0: 301]).file)
        // No ticket asks for LZW or PackBits, whose rows nothing here counts.
        // Image I/O reads both, and a strip that lost rows as black.
        for scheme in [5, 32773] {
            let packed = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: scheme]]
            let file = try ScanFixtures.encoded(
                ScanFixtures.noise(width: 300, height: 300), as: .tiff, packed)
            XCTAssertEqual(try ScanFixtures.tiff(file, tag: 259).values, [scheme])
            try assertConversion(false, of: file, 300, 300, "\(scheme)")
        }
    }

    /// The page of `ScanFixtures.level` is taken by every output, and the
    /// PNG has each pixel where the page has it.
    private func assertLevels(
        of reply: Data, _ width: Int, _ height: Int, _ note: String = "", line: UInt = #line
    ) throws {
        try assertConversion(true, of: reply, width, height, note, line: line)
        let settings = try ScanFixtures.settings(width, height, format: .png)
        guard let page = try? ScanImage.convert(reply, settings: settings) else { return }
        let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual([image.width, image.height], [width, height], note, line: line)
        // The samples are compared as the file has them, in its own colors.
        let canvas = try XCTUnwrap(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
        // The first pixel that is not the gray of its place, if there is one.
        let wrong = (0..<(width * height)).first { pixel in
            let level = Int(ScanFixtures.level(pixel % width, pixel / width))
            return (0..<3).contains { abs(Int(pixels[4 * pixel + $0]) - level) > 3 }
        }
        XCTAssertNil(wrong.map { "pixel \($0 % width), \($0 / width)" }, note, line: line)
    }

    func testUncompressedLuminanceWithColorDifferencesIsSizedByItsSampling() throws {
        // A luminance for each of 64 × 48 pixels, and one of each color
        // difference for two of them each way. A block is six bytes, a row
        // has 32 blocks and the image 24 such rows: 4,608 bytes, where three
        // samples for every pixel take 9,216.
        let quarter = ScanFixtures.luminance(width: 64, height: 48, across: 2, down: 2)
        XCTAssertEqual(try ScanFixtures.tiff(quarter, tag: 279).values, [4608])
        XCTAssertEqual(try ScanFixtures.tiff(quarter, tag: 530).values, [2, 2])
        XCTAssertEqual(RasterFile.samples(of: quarter, as: .tiff), .differences)
        try assertLevels(of: quarter, 64, 48)
        // Two each way is also what a directory without the field means.
        let unnamed = ScanFixtures.luminance(width: 64, height: 48, across: 2, down: 2, named: false)
        XCTAssertEqual(unnamed.count, quarter.count - 12)
        try assertLevels(of: unnamed, 64, 48, "no field")
        // The strip still has to hold every block of its rows.
        for missing in [1, 6, 192, 2304, 4608] {
            let short = try ScanFixtures.tiff(quarter, tag: 279, set: [0: 4608 - missing]).file
            XCTAssertFalse(RasterFile.isWhole(short, as: .tiff), "\(missing)")
            try assertConversion(false, of: short, 64, 48, "\(missing)")
        }
        try assertConversion(false, of: quarter.dropLast(), 64, 48, "cut")
        // It is too short for more samples of the color differences.
        for (across, down) in [(1, 1), (2, 1), (1, 2)] {
            let other = try ScanFixtures.tiff(quarter, tag: 530, set: [0: across, 1: down]).file
            XCTAssertFalse(RasterFile.isWhole(other, as: .tiff), "\(across) × \(down)")
        }

        // Every layout that Image I/O reads, with a last row of blocks that
        // ends below the image and with several strips, also ones whose rows
        // end within a block. The three that every decoder reads are held
        // to their pixels, and the others to the check of the file.
        let common = [[1, 1], [2, 1], [2, 2]]
        for factors in common + [[1, 2], [4, 1], [4, 2], [4, 4]] {
            let (across, down) = (factors[0], factors[1])
            for (width, height, rows) in [
                (64, 48, nil), (72, 49, nil), (8, 5, nil), (64, 50, 16), (64, 48, 7),
            ]
                as [(Int, Int, Int?)]
            {
                let file = ScanFixtures.luminance(
                    width: width, height: height, across: across, down: down, rows: rows)
                let note = "\(across) × \(down), \(width) × \(height) in strips of \(rows ?? height)"
                let (lengths, _) = try ScanFixtures.tiff(file, tag: 279)
                XCTAssertEqual(lengths.count, (height + (rows ?? height) - 1) / (rows ?? height), note)
                XCTAssertEqual(RasterFile.samples(of: file, as: .tiff), .differences, note)
                if common.contains(factors) { try assertLevels(of: file, width, height, note) }
                // Each strip is as long as its blocks, and no byte shorter.
                for strip in Set([0, lengths.count - 1]) {
                    let short = try ScanFixtures.tiff(file, tag: 279, set: [strip: lengths[strip] - 1]).file
                    XCTAssertFalse(RasterFile.isWhole(short, as: .tiff), "\(note), strip \(strip)")
                }
            }
            // The sizes of the blocks: 8 bits for each pixel and 16 for each
            // block, in rows of 64 pixels.
            let one = ScanFixtures.luminance(width: 64, height: 48, across: across, down: down)
            XCTAssertEqual(
                try ScanFixtures.tiff(one, tag: 279).values, [64 * 48 + 2 * (64 / across) * (48 / down)])
        }
    }

    func testLuminanceWithColorDifferencesIsTakenOnlyAsImageIOReadsIt() throws {
        /// The check of the file refuses it, and so does every output.
        func assertRefused(_ file: Data, _ width: Int, _ height: Int, _ note: String, line: UInt = #line)
            throws
        {
            XCTAssertFalse(RasterFile.isWhole(file, as: .tiff), note, line: line)
            try assertConversion(false, of: file, width, height, note, line: line)
        }
        // Image I/O takes the rows of such an image as if their pixels were
        // a multiple of four. The rows of any other width start in the
        // wrong place, in a page of the right size that it calls complete,
        // also where every pixel has all of its samples.
        for (across, down) in [(1, 1), (2, 1), (2, 2)] {
            for width in [62, 66, 70] {
                let file = ScanFixtures.luminance(width: width, height: 48, across: across, down: down)
                try assertRefused(file, width, 48, "\(across) × \(down), \(width) wide")
            }
            let fitting = ScanFixtures.luminance(width: 68, height: 48, across: across, down: down)
            try assertLevels(of: fitting, 68, 48, "\(across) × \(down), 68 wide")
        }
        // Red, green and blue of any width are read as they are.
        for width in [62, 66, 301] {
            let colors = ScanFixtures.tiff(width: width, height: 48, littleEndian: true)
            XCTAssertEqual(RasterFile.samples(of: colors, as: .tiff), .color, "\(width)")
            try assertConversion(true, of: colors, width, 48, "\(width)")
        }
        // With four pixels each way, it loses the last block of an odd
        // number across.
        for (width, whole) in [(64, true), (72, true), (68, false), (100, false)] {
            let file = ScanFixtures.luminance(width: width, height: 48, across: 4, down: 4)
            XCTAssertEqual(RasterFile.isWhole(file, as: .tiff), whole, "\(width)")
            if !whole { try assertConversion(false, of: file, width, 48, "\(width)") }
        }
        // It reads no image that is lower than a block.
        for (across, down, height) in [(2, 2, 1), (4, 2, 1), (4, 4, 3), (1, 2, 1)] {
            let file = ScanFixtures.luminance(width: 64, height: height, across: across, down: down)
            try assertRefused(file, 64, height, "\(across) × \(down), \(height) high")
        }
        XCTAssertTrue(
            RasterFile.isWhole(ScanFixtures.luminance(width: 64, height: 1, across: 2, down: 1), as: .tiff))
        // Four pixels down share no sample of fewer across. Other factors
        // than 1, 2 and 4 are none, and a pair has two.
        let quarter = ScanFixtures.luminance(width: 64, height: 48, across: 2, down: 2)
        for (across, down) in [(1, 4), (2, 4)] {
            let file = ScanFixtures.luminance(width: 64, height: 48, across: across, down: down)
            try assertRefused(file, 64, 48, "\(across) × \(down)")
        }
        for (across, down) in [(3, 1), (0, 0), (0, 2), (2, 0), (8, 2), (2, 3)] {
            let file = try ScanFixtures.tiff(quarter, tag: 530, set: [0: across, 1: down]).file
            XCTAssertFalse(RasterFile.isWhole(file, as: .tiff), "\(across) × \(down)")
        }
        let single = ScanFixtures.tiff(width: 64, height: 48, littleEndian: true) { entries in
            for index in entries.indices where entries[index].tag == 262 { entries[index].values = [6] }
            entries.append((530, 3, [1]))
        }
        XCTAssertFalse(RasterFile.isWhole(single, as: .tiff))
        // It reads most sizes of tile as a blank page, and fewer samples
        // than pixels in a plane of their own as one too.
        for (across, down) in [(1, 1), (2, 2)] {
            for tile in [16, 32, 64] {
                let file = ScanFixtures.luminance(
                    width: 64, height: 48, across: across, down: down, tile: tile)
                try assertRefused(file, 64, 48, "\(across) × \(down) in tiles of \(tile)")
            }
        }
        try assertLevels(of: ScanFixtures.luminance(width: 64, height: 48, planes: true), 64, 48, "planes")
        for (across, down, named) in [(2, 2, true), (2, 1, true), (1, 1, false)] {
            let file = ScanFixtures.luminance(
                width: 64, height: 48, across: across, down: down, named: named, planes: true)
            try assertRefused(file, 64, 48, "\(across) × \(down) in planes, named \(named)")
        }
        try assertRefused(
            ScanFixtures.luminance(width: 66, height: 48, planes: true), 66, 48, "planes, 66 wide")
        // Three samples of eight bits are a luminance with its differences.
        let whole = ScanFixtures.luminance(width: 64, height: 48)
        XCTAssertTrue(RasterFile.isWhole(whole, as: .tiff))
        XCTAssertFalse(
            RasterFile.isWhole(
                try ScanFixtures.tiff(whole, tag: 258, set: [0: 16, 1: 16, 2: 16]).file, as: .tiff))
        XCTAssertFalse(
            RasterFile.isWhole(try ScanFixtures.tiff(whole, tag: 277, set: [0: 4]).file, as: .tiff))
        XCTAssertFalse(
            RasterFile.isWhole(try ScanFixtures.tiff(whole, tag: 277, set: [0: 1]).file, as: .tiff))
        // What the directory gives for any other kind of sample changes
        // nothing: each pixel has all of its samples.
        let colors = ScanFixtures.tiff(width: 64, height: 48, littleEndian: true) {
            $0.append((530, 3, [2, 2]))
        }
        try assertConversion(true, of: colors, 64, 48, "red, green and blue")
        let lengths = try ScanFixtures.tiff(colors, tag: 279)
        XCTAssertEqual(lengths.values, [3 * 64 * 48])
        try assertConversion(
            false, of: ScanFixtures.tiff(colors, tag: 279, set: [0: 4608]).file, 64, 48, "a quarter")
    }

    /// The red, green and blue of the first and the last pixel of a page,
    /// in any output format, and how many pixels it has each way.
    private func corners(of page: Data, as format: ScanFormat) throws -> (size: [Int], pixels: [[Int]]) {
        let canvas: CGContext
        func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
            try XCTUnwrap(
                CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        }
        if format == .pdf {
            let document = try XCTUnwrap(CGPDFDocument(try XCTUnwrap(CGDataProvider(data: page as CFData))))
            let sheet = try XCTUnwrap(document.page(at: 1))
            // The page was made at 300 dpi, and a point is 1/72 inch.
            let box = sheet.getBoxRect(.mediaBox)
            canvas = try bitmap(Int((box.width * 300 / 72).rounded()), Int((box.height * 300 / 72).rounded()))
            canvas.scaleBy(x: 300 / 72, y: 300 / 72)
            canvas.drawPDFPage(sheet)
        } else {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            canvas = try bitmap(image.width, image.height)
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
        let last = canvas.width * canvas.height - 1
        return (
            [canvas.width, canvas.height],
            [0, last].map { pixel in (0..<3).map { Int(pixels[4 * pixel + $0]) } }
        )
    }

    func testColorsOfALuminanceWithColorDifferencesReachEveryOutput() throws {
        // A luminance of 76 with the differences 85 and 255 is red, and one
        // of 29 with 255 and 107 is blue. Image I/O decodes the rows of such
        // a TIFF to bytes of blue, green and red, in an image that names
        // them red, green and blue. An encoder that takes the bytes as they
        // are named writes the red page as a blue one. The gray of the
        // pages above is the same either way, and tells nothing of that.
        let tones: [(name: String, samples: [UInt8], colors: [UInt8])] = [
            ("red", [76, 85, 255], [254, 0, 0]), ("blue", [29, 255, 107], [0, 0, 254]),
        ]
        // The whole page, and a selection that is cut from the input media.
        let whole = ScanRegion(width: 64, height: 48)
        let part = ScanRegion(x: 20, y: 10, width: 44, height: 38)
        /// Every output of the page has the colors of the tone, and the
        /// gray that the same colors have where the file holds them as red,
        /// green and blue.
        func assertColors(of file: Data, _ colors: [UInt8], _ note: String, line: UInt = #line) throws {
            let plain = ScanFixtures.tiff(
                width: 64, height: 48, littleEndian: true, data: [(0..<(64 * 48)).flatMap { _ in colors }])
            XCTAssertEqual(RasterFile.samples(of: plain, as: .tiff), .color, line: line)
            for region in [whole, part] {
                for format in ScanFormat.allCases {
                    let text = "\(note) \(format), \(region.width) wide"
                    let color = try ScanSettings(format: format, region: region)
                    let page = try corners(of: ScanImage.convert(file, settings: color), as: format)
                    XCTAssertEqual(page.size, [region.width, region.height], text, line: line)
                    for pixel in page.pixels {
                        for (value, expected) in zip(pixel, colors) {
                            XCTAssertEqual(value, Int(expected), accuracy: 3, text, line: line)
                        }
                    }
                    let gray = try ScanSettings(color: .gray, format: format, region: region)
                    let made = try corners(of: ScanImage.convert(file, settings: gray), as: format)
                    let expected = try corners(of: ScanImage.convert(plain, settings: gray), as: format)
                    XCTAssertEqual(made.size, expected.size, text, line: line)
                    for (pixel, same) in zip(made.pixels, expected.pixels) {
                        for (value, level) in zip(pixel, same) {
                            XCTAssertEqual(value, level, accuracy: 3, "gray \(text)", line: line)
                        }
                    }
                }
            }
        }
        for (name, samples, colors) in tones {
            // Every layout that is taken: fewer samples of the differences
            // than pixels, a sample of each for every pixel, and a plane
            // for each of the three.
            for factors in [[1, 1], [2, 1], [2, 2], [1, 2], [4, 1], [4, 2], [4, 4]] {
                let file = ScanFixtures.luminance(
                    width: 64, height: 48, across: factors[0], down: factors[1], tone: samples)
                XCTAssertEqual(RasterFile.samples(of: file, as: .tiff), .differences, "\(factors)")
                try assertColors(of: file, colors, "\(name) \(factors)")
            }
            let planes = ScanFixtures.luminance(width: 64, height: 48, planes: true, tone: samples)
            XCTAssertEqual(RasterFile.samples(of: planes, as: .tiff), .differences)
            try assertColors(of: planes, colors, "\(name) in planes")
        }
        // The gray of red is not that of blue, so the gray pages above were
        // held to the right one.
        let gray = try ScanFixtures.settings(64, 48, color: .gray, format: .png)
        let levels = try tones.map { tone in
            let file = ScanFixtures.luminance(width: 64, height: 48, across: 2, down: 2, tone: tone.samples)
            return try corners(of: ScanImage.convert(file, settings: gray), as: .png).pixels[0][0]
        }
        XCTAssertGreaterThan(levels[0], levels[1] + 30)

        // The strips of a JPEG hold the same kind of samples. Image I/O
        // names their bytes as it decodes them, and they are colors like
        // any others. The luminance and one difference lie 64 steps below
        // the middle of their range, and the other difference 126 above it.
        let strips: [(name: String, first: [Int], colors: [UInt8])] = [
            ("red", [-32, -32, 63], [241, 0, 0]), ("blue", [-32, 63, -32], [0, 66, 255]),
        ]
        let layouts: [(given: [Int], factors: [UInt8])] = [
            ([2, 2], [0x22, 0x11, 0x11]), ([2, 1], [0x21, 0x11, 0x11]), ([1, 1], [0x11, 0x11, 0x11]),
        ]
        for (name, first, colors) in strips {
            for (given, factors) in layouts {
                let jpeg = ScanFixtures.flatJPEG(width: 64, height: 48, sampling: factors, first: first)
                let file = try ScanFixtures.tiff(
                    width: 64, height: 48, jpeg: jpeg, photometric: 6, subsampling: given)
                XCTAssertEqual(RasterFile.samples(of: file, as: .tiff), .color, "\(name) \(given)")
                for region in [whole, part] {
                    for format in ScanFormat.allCases {
                        let settings = try ScanSettings(format: format, region: region)
                        let page = try corners(of: ScanImage.convert(file, settings: settings), as: format)
                        for (value, expected) in zip(page.pixels[0] + page.pixels[1], colors + colors) {
                            XCTAssertEqual(
                                value, Int(expected), accuracy: 3, "\(name) \(given) \(format) strips")
                        }
                    }
                }
            }
        }
    }

    func testDamagedSampleCountOfATIFFSizesNothing() throws {
        for littleEndian in [true, false] {
            // One depth stands for every sample, of which the file claims
            // four billion. A list of that size would take all memory.
            let damaged = ScanFixtures.tiff(width: 300, height: 300, littleEndian: littleEndian) { entries in
                entries = entries.map { entry in
                    switch entry.tag {
                    case 258: (258, 3, [8])
                    case 277: (277, 4, [4_000_000_000])
                    default: entry
                    }
                }
            }
            XCTAssertFalse(RasterFile.isWhole(damaged, as: .tiff))
            // One depth also stands for the three colors of a pixel, and
            // for the transparency that the directory names beside them.
            // The strip of 2700 bytes holds five rows of sixteen samples,
            // which is as many as are sized here and more than the colors
            // of any pixel with one transparency.
            let counts: [(samples: Int, named: [Int]?, whole: Bool)] = [
                (3, nil, true), (4, [2], true), (4, nil, false), (16, nil, false), (17, nil, false),
                (0, nil, false),
            ]
            for (samples, named, whole) in counts {
                let file = ScanFixtures.tiff(width: 30, height: 30, littleEndian: littleEndian) { entries in
                    entries = entries.map { entry in
                        switch entry.tag {
                        case 257, 278: (entry.tag, 3, [5])
                        case 258: (258, 3, [8])
                        case 277: (277, 3, [samples])
                        default: entry
                        }
                    }
                    if let named { entries.append((338, 3, named)) }
                }
                XCTAssertEqual(RasterFile.isWhole(file, as: .tiff), whole, "\(samples)")
            }
        }
    }

    func testTagsOfATIFFDirectoryHoldAsManyValuesAsTheyStandFor() throws {
        for littleEndian in [true, false] {
            let plain = ScanFixtures.tiff(width: 32, height: 32, littleEndian: littleEndian) { entries in
                entries.append((284, 3, [1]))
            }
            try assertConversion(true, of: plain, 32, 32)
            // The size of the image, its compression, what its samples
            // stand for, how many a pixel has, the rows of a strip and the
            // layout are one number each. Image I/O reads no image whose
            // directory gives one of them twice, or not at all.
            for tag in [256, 257, 259, 262, 277, 278, 284] {
                for count in [2, 0] {
                    let file = ScanFixtures.tiff(width: 32, height: 32, littleEndian: littleEndian) {
                        entries in
                        entries.append((284, 3, [1]))
                        entries = entries.map { entry in
                            let values = Array(repeating: entry.values[0], count: count)
                            return entry.tag == tag ? (tag, 3, values) : entry
                        }
                    }
                    XCTAssertFalse(RasterFile.isWhole(file, as: .tiff), "\(tag) \(count)")
                    try assertConversion(false, of: file, 32, 32, "\(tag) \(count)")
                }
            }
            // So are the two sides of a tile.
            let tiled = ScanFixtures.tiff(width: 32, height: 32, littleEndian: littleEndian, tile: 16)
            try assertConversion(true, of: tiled, 32, 32)
            for tag in [322, 323] {
                let file = ScanFixtures.tiff(width: 32, height: 32, littleEndian: littleEndian, tile: 16) {
                    entries in
                    entries = entries.map { $0.tag == tag ? (tag, 3, [16, 16]) : $0 }
                }
                XCTAssertFalse(RasterFile.isWhole(file, as: .tiff), "\(tag)")
            }
            // A pixel has sixteen samples at most, and a depth for each.
            // There are two sampling factors, whatever the samples stand for.
            let counts: [(tag: Int, values: [Int], whole: Bool)] = [
                (258, Array(repeating: 8, count: 17), false), (258, [], false), (258, [8, 8, 8, 8], false),
                (530, [1, 1], true), (530, [2, 2], true), (530, [2], false), (530, [2, 2, 2], false),
                (530, [], false),
            ]
            for (tag, values, whole) in counts {
                let file = ScanFixtures.tiff(width: 32, height: 32, littleEndian: littleEndian) { entries in
                    entries.removeAll { $0.tag == tag }
                    entries.append((tag, 3, values))
                }
                XCTAssertEqual(RasterFile.isWhole(file, as: .tiff), whole, "\(tag) \(values)")
            }

            // A directory can claim as many values as the file has bytes for.
            // The width is then the first of 768 numbers, which are the rows
            // of the image. None of them is read to find that out.
            var rows = [UInt8](repeating: 128, count: 3 * 32 * 32)
            rows.replaceSubrange(0..<4, with: littleEndian ? [32, 0, 0, 0] : [0, 0, 0, 32])
            let strip = try ScanFixtures.tiff(
                ScanFixtures.tiff(width: 32, height: 32, littleEndian: littleEndian, data: [rows]), tag: 273
            ).values[0]
            let pointed = ScanFixtures.tiff(width: 32, height: 32, littleEndian: littleEndian, data: [rows]) {
                entries in
                entries = entries.map { $0.tag == 256 ? (256, 4, [strip]) : $0 }
            }
            XCTAssertEqual(try ScanFixtures.tiff(pointed, tag: 273).values, [strip])
            let claimed = try ScanFixtures.tiff(pointed, tag: 256, count: 768)
            XCTAssertEqual(claimed.values, [strip])
            XCTAssertEqual(try ScanFixtures.tiff(claimed.file, tag: 256).values.prefix(2), [32, 0x8080_8080])
            XCTAssertFalse(RasterFile.isWhole(claimed.file, as: .tiff))
            try assertConversion(false, of: claimed.file, 32, 32)
        }
    }

    func testOnlyTheStripsOrTilesOfTheImageAreReadFromATIFFDirectory() throws {
        for littleEndian in [true, false] {
            // One strip holds all 32 rows, and the directory lists another
            // that no row needs. Image I/O reads the page from the first.
            let rows = [UInt8](repeating: 128, count: 3 * 32 * 32)
            let extra = ScanFixtures.tiff(
                width: 32, height: 32, littleEndian: littleEndian, data: [rows, [7, 7, 7]])
            XCTAssertEqual(try ScanFixtures.tiff(extra, tag: 279).values, [rows.count, 3])
            try assertConversion(true, of: extra, 32, 32)
            // The place of that other strip is not read, so it can be one
            // that the file does not have.
            let beyond = try ScanFixtures.tiff(extra, tag: 273, set: [1: 0x7FFF_FFFF]).file
            try assertConversion(true, of: beyond, 32, 32)
            let longer = try ScanFixtures.tiff(extra, tag: 279, set: [1: 0x7FFF_FFFF]).file
            try assertConversion(true, of: longer, 32, 32)
            // The strip of the image still has to lie within the file, and
            // both lists have one entry for each strip.
            for (tag, value) in [(273, 0x7FFF_FFFF), (279, rows.count + 4), (279, rows.count - 1)] {
                let file = try ScanFixtures.tiff(extra, tag: tag, set: [0: value]).file
                try assertConversion(false, of: file, 32, 32, "\(tag) \(value)")
            }
            let uneven = ScanFixtures.tiff(width: 32, height: 32, littleEndian: littleEndian, data: [rows]) {
                entries in
                entries = entries.map { $0.tag == 279 ? (279, 4, [rows.count, 3]) : $0 }
            }
            XCTAssertFalse(RasterFile.isWhole(uneven, as: .tiff))

            // The sides of a tile are multiples of 16 pixels, which Image I/O
            // reads and no others. The largest image has 450 of them each
            // way, and a directory names no more places than that.
            for (across, down, whole) in [
                (16, 16, true), (32, 16, true), (16, 48, true), (128, 128, true), (100, 100, false),
                (8, 8, false), (1, 1, false), (17, 17, false), (24, 16, false), (16, 24, false),
                (16, 8, false), (40, 40, false),
            ] {
                let pieces = ((80 + across - 1) / across) * ((80 + down - 1) / down)
                let data = Array(repeating: [UInt8](repeating: 128, count: 3 * across * down), count: pieces)
                let file = ScanFixtures.tiff(
                    width: 80, height: 80, littleEndian: littleEndian, tile: across, data: data
                ) { entries in
                    entries = entries.map { $0.tag == 323 ? (323, 3, [down]) : $0 }
                }
                XCTAssertEqual(RasterFile.isWhole(file, as: .tiff), whole, "\(across) × \(down)")
                try assertConversion(whole, of: file, 80, 80, "\(across) × \(down)")
            }
        }
    }

    func testJPEGStripsOfATIFFAreFollowedThroughTheirRows() throws {
        // Image I/O writes 900 rows as seven strips. Each is a JPEG of its
        // own rows, with the tables that all of them share in the directory.
        let packed = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 7]]
        let noise = try ScanFixtures.noise(width: 300, height: 900)
        let tiff = try ScanFixtures.encoded(noise, as: .tiff, packed)
        try XCTSkipUnless(
            try ScanFixtures.tiff(tiff, tag: 259).values == [7], "Image I/O wrote no JPEG strips here.")
        let (offsets, _) = try ScanFixtures.tiff(tiff, tag: 273)
        let (lengths, _) = try ScanFixtures.tiff(tiff, tag: 279)
        let (rows, _) = try ScanFixtures.tiff(tiff, tag: 278)
        let (tables, _) = try ScanFixtures.tiff(tiff, tag: 347)
        let last = offsets.count - 1
        XCTAssertGreaterThan(last, 1)
        // The last strip holds the rows that are left, fewer than the others.
        XCTAssertTrue((1..<rows[0]).contains(900 - rows[0] * last))
        try assertConversion(true, of: tiff, 300, 900)

        // A directory that lists every strip but the last. Image I/O decodes
        // the rows of the missing one as black, in a page it calls complete.
        var listed = try ScanFixtures.tiff(tiff, tag: 273, count: last).file
        for tag in [273, 279] {
            try assertConversion(
                false, of: ScanFixtures.tiff(tiff, tag: tag, count: last).file, 300, 900, "\(tag)")
        }
        listed = try ScanFixtures.tiff(listed, tag: 279, count: last).file
        try assertConversion(false, of: listed, 300, 900, "six of seven strips")
        // A strip without data, and one that lost its end.
        for (index, length) in [(0, 0), (last, 0), (1, lengths[1] - 1), (2, lengths[2] / 2), (last, 2)] {
            let short = try ScanFixtures.tiff(tiff, tag: 279, set: [index: length]).file
            try assertConversion(false, of: short, 300, 900, "\(index) \(length)")
        }
        /// The file with the JPEG of one strip in the place of another.
        func moved(_ from: Int, to: Int) throws -> Data {
            let file = try ScanFixtures.tiff(tiff, tag: 273, set: [to: offsets[from]]).file
            return try ScanFixtures.tiff(file, tag: 279, set: [to: lengths[from]]).file
        }
        // A whole JPEG of fewer rows than its strip stands for leaves the
        // rest of them black.
        try assertConversion(true, of: moved(1, to: 0), 300, 900, "same rows")
        try assertConversion(false, of: moved(last, to: 0), 300, 900, "fewer rows")
        // The last strip may be as tall as the others, which some writers
        // make it. Image I/O reads the rows it needs.
        try assertConversion(true, of: moved(0, to: last), 300, 900, "tall last strip")
        // The strips need the shared tables to their end.
        XCTAssertGreaterThan(tables.count, 4)
        try assertConversion(
            false, of: ScanFixtures.tiff(tiff, tag: 347, count: tables.count - 1).file, 300, 900, "tables")
        // Without the quantization tables among them every strip can still
        // be followed to its end, and Image I/O decodes a black page.
        for marker in [0xDB, 0xC4] as [UInt8] {
            let fewer = try removing(marker, from: Data(tables.map { UInt8($0) }))
            let bytes = Dictionary(uniqueKeysWithValues: fewer.enumerated().map { ($0, Int($1)) })
            let file = try ScanFixtures.tiff(tiff, tag: 347, count: fewer.count, set: bytes).file
            try assertConversion(false, of: file, 300, 900, "tables without \(marker)")
        }
        // Tables with a zero among their values are no tables for the strips.
        // Image I/O decodes one gray page where all of them are zero.
        let places = quantization(of: Data(tables.map { UInt8($0) }))
        XCTAssertFalse(places.isEmpty)
        let zeros = Dictionary(uniqueKeysWithValues: places.flatMap { $0 }.map { ($0, 0) })
        try assertConversion(
            false, of: ScanFixtures.tiff(tiff, tag: 347, set: zeros).file, 300, 900, "zero tables")
        for place in [places[0].lowerBound, places[places.count - 1].upperBound - 1] {
            let file = try ScanFixtures.tiff(tiff, tag: 347, set: [place: 0]).file
            try assertConversion(false, of: file, 300, 900, "zero at \(place)")
        }
        // The frame of one strip claims twelve bits for a sample, and the
        // directory eight. Image I/O decodes the rows of that strip as black.
        // It does the same where the directory claims twelve as well.
        let frame = try segment(0xC0, of: Data(tiff[offsets[2]..<(offsets[2] + lengths[2])]))
        let depth = offsets[2] + frame.lowerBound + 4
        XCTAssertEqual(tiff[depth], 8)
        for claimed in [12, 9, 16] as [UInt8] {
            var deep = tiff
            deep[depth] = claimed
            try assertConversion(false, of: deep, 300, 900, "strip of \(claimed) bits")
        }
        XCTAssertEqual(try ScanFixtures.tiff(tiff, tag: 258).values, [8, 8, 8])
        for claimed in [12, 16] {
            let file = try ScanFixtures.tiff(tiff, tag: 258, set: [0: claimed, 1: claimed, 2: claimed]).file
            try assertConversion(false, of: file, 300, 900, "directory of \(claimed) bits")
        }
        // The rows have another width or length than the strips were made for.
        try assertConversion(false, of: ScanFixtures.tiff(tiff, tag: 256, set: [0: 299]).file, 299, 900)
        try assertConversion(
            false, of: ScanFixtures.tiff(tiff, tag: 278, set: [0: rows[0] + 8]).file, 300, 900)

        // One sample for each pixel, as a gray scan has.
        let gray = try ScanFixtures.settings(300, 900, color: .gray, format: .png)
        let single = try ScanFixtures.encoded(ScanImage.convert(noise, settings: gray), as: .tiff, packed)
        XCTAssertEqual(try ScanFixtures.tiff(single, tag: 259).values, [7])
        XCTAssertEqual(try ScanFixtures.tiff(single, tag: 277).values, [1])
        XCTAssertNoThrow(try ScanImage.convert(single, settings: gray))
        let count = try ScanFixtures.tiff(single, tag: 273).values.count
        var fewer = try ScanFixtures.tiff(single, tag: 273, count: count - 1).file
        fewer = try ScanFixtures.tiff(fewer, tag: 279, count: count - 1).file
        XCTAssertThrowsError(try ScanImage.convert(fewer, settings: gray))
    }

    func testOversizedReplyThatStatesAnotherDensityIsNotWholeMedia() throws {
        // A one inch square at 300 dpi. 600 × 600 pixels fit the bed, where
        // their top left quarter would pass for the page. They are also the
        // square itself at 600 dpi.
        let region = ScanRegion(width: 300, height: 300)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        func convert(_ side: Int, as type: UTType, density: (Int, Int)?, announced: Bool) throws -> [Int] {
            var properties: [CFString: Any] = [:]
            if let density {
                properties = [kCGImagePropertyDPIWidth: density.0, kCGImagePropertyDPIHeight: density.1]
            }
            let reply = try ScanFixtures.encoded(
                ScanFixtures.sample(width: side, height: side), as: type, properties)
            let frame = ScanImage(
                bytes: reply, settings: settings, regionInMils: ticket,
                announced: announced ? PixelSize(width: side, height: side) : nil)
            let converted = try frame.convert()
            let source = try XCTUnwrap(CGImageSourceCreateWithData(converted as CFData, nil))
            let page = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return [page.width, page.height]
        }
        for type in [UTType.jpeg, .png, .tiff] {
            for announced in [true, false] {
                // Whole media at the requested resolution is cropped.
                for density in [nil, (300, 300)] as [(Int, Int)?] {
                    XCTAssertEqual(
                        try convert(600, as: type, density: density, announced: announced), [300, 300])
                }
                for density in [(600, 600), (600, 300), (300, 600), (150, 150), (72, 72), (304, 304)] {
                    XCTAssertThrowsError(
                        try convert(600, as: type, density: density, announced: announced),
                        "\(type) \(density)"
                    ) { XCTAssertTrue("\($0)".contains("dpi instead of the requested 300 dpi"), "\($0)") }
                }
                // A unit of dots per centimeter rounds the requested density.
                XCTAssertNoThrow(try convert(600, as: type, density: (299, 301), announced: announced))
                // A reply of the page's own size is the page, whatever it states.
                XCTAssertEqual(
                    try convert(300, as: type, density: (72, 72), announced: announced), [300, 300])
                XCTAssertEqual(
                    try convert(301, as: type, density: (600, 600), announced: announced), [300, 300])
            }
        }
    }

    func testResolutionWithoutAUnitStatesNoDensity() throws {
        // A one inch square at 300 dpi, in the whole media of 600 × 600
        // pixels. A TIFF names the unit of its resolution: 2 for inches,
        // which it also is without the tag, 3 for centimeters and 1 for
        // none. Without a unit the two numbers are the shape of a pixel, and
        // a square one has 1 and 1. Image I/O reports them as dots per inch.
        let region = ScanRegion(width: 300, height: 300)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        func size(of page: Data) throws -> [Int] {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return [image.width, image.height]
        }
        func convert(unit: Int?, _ x: Int, _ y: Int) throws -> [Int] {
            let reply = ScanFixtures.tiff(width: 600, height: 600, littleEndian: true) { entries in
                entries.removeAll { $0.tag == 296 }
                entries = entries.map { entry in
                    switch entry.tag {
                    case 282: (282, 5, [x, 1])
                    case 283: (283, 5, [y, 1])
                    default: entry
                    }
                }
                if let unit { entries.append((296, 3, [unit])) }
            }
            return try size(of: ScanImage(bytes: reply, settings: settings, regionInMils: ticket).convert())
        }
        for (x, y) in [(1, 1), (2, 1), (72, 72), (300, 300), (600, 600)] {
            XCTAssertEqual(try convert(unit: 1, x, y), [300, 300], "\(x) : \(y)")
        }
        // In inches or centimeters the same numbers are a density, and any
        // other than the requested one is that of another page.
        let dense: [(Int?, Int, Int)] = [(2, 600, 600), (nil, 600, 600), (2, 1, 1), (3, 236, 236), (3, 1, 1)]
        for (unit, x, y) in dense {
            XCTAssertThrowsError(try convert(unit: unit, x, y), "\(unit ?? 0) \(x) : \(y)") {
                XCTAssertTrue("\($0)".contains("dpi instead of the requested 300 dpi"), "\($0)")
            }
        }
        for (unit, x, y) in [(2, 300, 300), (nil, 300, 300), (3, 118, 118)] as [(Int?, Int, Int)] {
            XCTAssertEqual(try convert(unit: unit, x, y), [300, 300], "\(unit ?? 0) \(x) : \(y)")
        }

        // The Exif data of a JPEG names the unit in the same way. A JPEG
        // that states the requested density passes through as it came. One
        // whose numbers have no unit states none, and is encoded with it.
        let target = try ScanSettings(format: .jpeg, region: region)
        let density: [CFString: Any] = [kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300]
        let jpeg = try ScanFixtures.encoded(ScanFixtures.sample(width: 300, height: 300), as: .jpeg, density)
        XCTAssertEqual(try ScanImage.convert(jpeg, settings: target), jpeg)
        let loose = try XCTUnwrap(ScanFixtures.unitless(jpeg), "Image I/O wrote no Exif resolution here.")
        XCTAssertEqual(loose.count, jpeg.count)
        let encoded = try ScanImage.convert(loose, settings: target)
        XCTAssertNotEqual(encoded, loose)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyDPIWidth] as? Int, 300)
        XCTAssertEqual(properties[kCGImagePropertyDPIHeight] as? Int, 300)
        let named = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertNotEqual(named?[kCGImagePropertyTIFFResolutionUnit] as? Int, 1)
        // The whole media as a JPEG, with 600 and 600 for its resolution.
        let doubled: [CFString: Any] = [kCGImagePropertyDPIWidth: 600, kCGImagePropertyDPIHeight: 600]
        let media = try ScanFixtures.encoded(ScanFixtures.sample(width: 600, height: 600), as: .jpeg, doubled)
        let inches = ScanImage(bytes: media, settings: settings, regionInMils: ticket)
        XCTAssertThrowsError(try inches.convert()) {
            XCTAssertTrue("\($0)".contains("600 dpi instead of the requested 300 dpi"), "\($0)")
        }
        let shaped = ScanImage(
            bytes: try XCTUnwrap(ScanFixtures.unitless(media)), settings: settings, regionInMils: ticket)
        XCTAssertEqual(try size(of: shaped.convert()), [300, 300])
    }

    func testDensityOfAJFIFHeaderStandsWhereTheExifDataHasNoUnit() throws {
        // A one inch square at 300 dpi, in the whole media of 600 × 600
        // pixels, which are also the square itself at 600 dpi. A JPEG can
        // state its density twice: in its JFIF header and in its Exif data,
        // each with a unit of its own. Image I/O reports the numbers of the
        // Exif data for both, also where those have no unit. A header that
        // states 600 dots per inch is then not among what it reports as the
        // density, and the top left quarter of the raster would pass for
        // the page.
        let region = ScanRegion(width: 300, height: 300)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        func size(of reply: Data) throws -> [Int] {
            let page = try ScanImage(bytes: reply, settings: settings, regionInMils: ticket).convert()
            let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return [image.width, image.height]
        }
        func stating(_ unit: UInt8, _ x: Int, _ y: Int, in file: Data) throws -> Data {
            try XCTUnwrap(ScanFixtures.header(file, unit: unit, x, y), "Image I/O wrote no JFIF header here.")
        }
        // Image I/O writes the density to the Exif data, and the same
        // numbers to a header that it leaves without a unit.
        let doubled: [CFString: Any] = [kCGImagePropertyDPIWidth: 600, kCGImagePropertyDPIHeight: 600]
        let media = try ScanFixtures.encoded(ScanFixtures.sample(width: 600, height: 600), as: .jpeg, doubled)
        let loose = try XCTUnwrap(ScanFixtures.unitless(media), "Image I/O wrote no Exif resolution here.")
        XCTAssertEqual(try size(of: loose), [300, 300])
        // Another density than the requested one is that of another page,
        // in dots per inch or per centimeter.
        let other: [(UInt8, Int, Int)] = [
            (1, 600, 600), (2, 236, 236), (1, 600, 300), (1, 300, 600), (1, 150, 150), (1, 72, 72), (2, 1, 1),
        ]
        for (unit, x, y) in other {
            XCTAssertThrowsError(try size(of: stating(unit, x, y, in: loose)), "\(unit) \(x) : \(y)") {
                XCTAssertTrue("\($0)".contains("dpi instead of the requested 300 dpi"), "\($0)")
            }
        }
        XCTAssertThrowsError(try size(of: stating(1, 600, 600, in: loose))) {
            XCTAssertTrue("\($0)".contains("at 600 dpi instead of the requested 300 dpi"), "\($0)")
        }
        // The requested density leaves the raster as whole media. So does a
        // header that states none: numbers without a unit, a density of
        // zero, and a unit that the header does not have.
        let same: [(UInt8, Int, Int)] = [
            (1, 300, 300), (2, 118, 118), (0, 600, 600), (0, 1, 1), (0, 2, 1), (1, 0, 0), (1, 600, 0),
            (3, 600, 600),
        ]
        for (unit, x, y) in same {
            XCTAssertEqual(try size(of: stating(unit, x, y, in: loose)), [300, 300], "\(unit) \(x) : \(y)")
        }
        // The header is all that a JPEG without Exif data states.
        let bare = try removing(0xE1, from: media)
        XCTAssertNil(ScanFixtures.unitless(bare))
        XCTAssertEqual(try size(of: bare), [300, 300])
        XCTAssertEqual(try size(of: stating(1, 300, 300, in: bare)), [300, 300])
        for (unit, x, y) in [(1, 600, 600), (2, 236, 236)] as [(UInt8, Int, Int)] {
            XCTAssertThrowsError(try size(of: stating(unit, x, y, in: bare)), "\(unit) \(x) : \(y)") {
                XCTAssertTrue("\($0)".contains("dpi instead of the requested 300 dpi"), "\($0)")
            }
        }

        // A JPEG of the page itself passes through as it came where its
        // header states the requested density. With Exif numbers that have
        // no unit beside that header, it is encoded again with the density.
        let target = try ScanSettings(format: .jpeg, region: region)
        let density: [CFString: Any] = [kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300]
        let jpeg = try ScanFixtures.encoded(ScanFixtures.sample(width: 300, height: 300), as: .jpeg, density)
        let plain = try stating(1, 300, 300, in: removing(0xE1, from: jpeg))
        XCTAssertEqual(try ScanImage.convert(plain, settings: target), plain)
        let mixed = try stating(1, 300, 300, in: XCTUnwrap(ScanFixtures.unitless(jpeg)))
        let encoded = try ScanImage.convert(mixed, settings: target)
        XCTAssertNotEqual(encoded, mixed)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyDPIWidth] as? Int, 300)
        XCTAssertEqual(properties[kCGImagePropertyDPIHeight] as? Int, 300)
        let named = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertNotEqual(named?[kCGImagePropertyTIFFResolutionUnit] as? Int, 1)
    }

    func testDensityOfAJFIFHeaderStandsBesideThatOfTheExifData() throws {
        // A one inch square at 300 dpi, in the whole media of 600 × 600
        // pixels, which are also the square itself at 600 dpi. Where the
        // Exif data of a JPEG and its JFIF header both state a density with
        // a unit, Image I/O reports that of the Exif data alone. A reader
        // that goes by the header takes the page for as large as that one
        // says.
        let region = ScanRegion(width: 300, height: 300)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        func size(of reply: Data) throws -> [Int] {
            let page = try ScanImage(bytes: reply, settings: settings, regionInMils: ticket).convert()
            let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return [image.width, image.height]
        }
        func stating(_ unit: UInt8, _ x: Int, _ y: Int, in file: Data) throws -> Data {
            try XCTUnwrap(ScanFixtures.header(file, unit: unit, x, y), "Image I/O wrote no JFIF header here.")
        }
        func properties(of file: Data) throws -> [CFString: Any] {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
            return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        }
        func encoded(_ side: Int, dpi: Int) throws -> Data {
            let density: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
            let file = try ScanFixtures.encoded(
                ScanFixtures.sample(width: side, height: side), as: .jpeg, density)
            // The Exif data states the density in inches.
            let named = try properties(of: file)[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            XCTAssertEqual(named?[kCGImagePropertyTIFFResolutionUnit] as? Int, 2)
            XCTAssertEqual(named?[kCGImagePropertyTIFFXResolution] as? Int, dpi)
            return file
        }
        let media = try encoded(600, dpi: 300)
        XCTAssertEqual(try size(of: media), [300, 300])
        // Image I/O still reports the density of the Exif data behind a
        // header of 600 dots per inch.
        let reported = try properties(of: stating(1, 600, 600, in: media))
        XCTAssertEqual(reported[kCGImagePropertyDPIWidth] as? Int, 300)
        XCTAssertEqual(reported[kCGImagePropertyDPIHeight] as? Int, 300)
        // Another density in the header is that of another page.
        let other: [(UInt8, Int, Int)] = [
            (1, 600, 600), (2, 236, 236), (1, 600, 300), (1, 300, 600), (1, 150, 150), (1, 72, 72),
        ]
        for (unit, x, y) in other {
            XCTAssertThrowsError(try size(of: stating(unit, x, y, in: media)), "\(unit) \(x) : \(y)") {
                XCTAssertTrue("\($0)".contains("dpi instead of the requested 300 dpi"), "\($0)")
            }
        }
        XCTAssertThrowsError(try size(of: stating(1, 600, 600, in: media))) {
            XCTAssertTrue("\($0)".contains("at 600 dpi instead of the requested 300 dpi"), "\($0)")
        }
        // A header that states the requested density, or none, leaves the
        // raster as whole media.
        let same: [(UInt8, Int, Int)] = [
            (1, 300, 300), (2, 118, 118), (0, 600, 600), (0, 2, 1), (1, 0, 0), (1, 600, 0), (3, 600, 600),
        ]
        for (unit, x, y) in same {
            XCTAssertEqual(try size(of: stating(unit, x, y, in: media)), [300, 300], "\(unit) \(x) : \(y)")
        }
        // The Exif data counts beside a header of the requested density.
        XCTAssertThrowsError(try size(of: stating(1, 300, 300, in: encoded(600, dpi: 600)))) {
            XCTAssertTrue("\($0)".contains("at 600 dpi instead of the requested 300 dpi"), "\($0)")
        }

        // A JPEG of the page itself passes through as it came only where
        // every density that it states is the requested one. Behind another
        // one in its header it is encoded again, with one density.
        let target = try ScanSettings(format: .jpeg, region: region)
        let jpeg = try encoded(300, dpi: 300)
        XCTAssertEqual(try ScanImage.convert(jpeg, settings: target), jpeg)
        for (unit, x, y) in [(1, 300, 300), (0, 300, 300), (0, 1, 1)] as [(UInt8, Int, Int)] {
            let agreed = try stating(unit, x, y, in: jpeg)
            XCTAssertEqual(try ScanImage.convert(agreed, settings: target), agreed, "\(unit) \(x) : \(y)")
        }
        // Dots per centimeter round the requested density, and do not state it.
        for (unit, x, y) in other + [(2, 118, 118)] {
            let mixed = try stating(unit, x, y, in: jpeg)
            let page = try ScanImage.convert(mixed, settings: target)
            XCTAssertNotEqual(page, mixed, "\(unit) \(x) : \(y)")
            let stated = try properties(of: page)
            XCTAssertEqual(stated[kCGImagePropertyDPIWidth] as? Int, 300)
            XCTAssertEqual(stated[kCGImagePropertyDPIHeight] as? Int, 300)
            // What came out states nothing else, and is kept as it is.
            XCTAssertEqual(try ScanImage.convert(page, settings: target), page, "\(unit) \(x) : \(y)")
        }
    }

    func testDensityOfAPNGChunkStandsBesideThatOfItsExifData() throws {
        // A one inch square at 300 dpi, in the whole media of 600 × 600
        // pixels, which are also the square itself at 600 dpi. A PNG states
        // its density in a pHYs chunk, as pixels for a meter: 23622 are 600
        // dots per inch, and 11811 are 300. It can hold Exif data with a
        // resolution as well. Image I/O reports the numbers of the Exif
        // data for both, also where those have no unit. A chunk that states
        // 600 dots per inch is then not among what it reports as the
        // density, and the top left quarter of the raster would pass for
        // the page.
        let region = ScanRegion(width: 300, height: 300)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        func size(of reply: Data) throws -> [Int] {
            let page = try ScanImage(bytes: reply, settings: settings, regionInMils: ticket).convert()
            let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return [image.width, image.height]
        }
        let media = try ScanFixtures.sample(width: 600, height: 600)
        /// The media with a chunk of pixels in a unit, and with Exif data
        /// of a resolution in a unit, where it has either.
        func stating(_ chunk: (Int, Int, UInt8)?, exif: (Int, Int, Int?)?, in file: Data? = nil) -> Data {
            ScanFixtures.png(
                file ?? media,
                with: [
                    ("pHYs", chunk.map { ScanFixtures.physical($0.0, $0.1, unit: $0.2) }),
                    ("eXIf", exif.map { ScanFixtures.resolution($0.0, $0.1, unit: $0.2) }),
                ])
        }
        func assertOther(_ reply: Data, _ note: String, dpi: Int? = nil, line: UInt = #line) {
            XCTAssertThrowsError(try size(of: reply), note, line: line) {
                let expected = "\(dpi.map { "at \($0) " } ?? "")dpi instead of the requested 300 dpi"
                XCTAssertTrue("\($0)".contains(expected), "\(note): \($0)", line: line)
            }
        }
        // Image I/O reports the Exif numbers without a unit, and the chunk
        // beside them.
        let loose = stating((23622, 23622, 1), exif: (1, 1, 1))
        XCTAssertTrue(RasterFile.isWhole(loose, as: .png))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(loose as CFData, nil))
        let reported = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let named = reported[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertEqual(named?[kCGImagePropertyTIFFResolutionUnit] as? Int, 1, "Image I/O read no Exif data.")
        XCTAssertEqual(reported[kCGImagePropertyDPIWidth] as? Int, 1)

        let shapes: [(Int, Int, Int?)] = [(1, 1, 1), (300, 300, 1), (600, 600, 1), (2, 1, 1)]
        for shape in shapes {
            // Another density than the requested one is that of another page.
            let other = [(23622, 23622), (23622, 11811), (11811, 23622), (5906, 5906), (2835, 2835), (1, 1)]
            for (x, y) in other {
                assertOther(stating((x, y, 1), exif: shape), "\(x) : \(y) behind \(shape)")
            }
            assertOther(stating((23622, 23622, 1), exif: shape), "\(shape)", dpi: 600)
            // The requested density leaves the raster as whole media. So
            // does a chunk that states none: numbers without a unit, and a
            // density of zero. So does Exif data without a chunk.
            let same: [(Int, Int, UInt8)?] = [
                (11811, 11811, 1), (23622, 23622, 0), (1, 1, 0), (2, 1, 0), (0, 0, 1), (23622, 0, 1), nil,
            ]
            for chunk in same {
                XCTAssertEqual(
                    try size(of: stating(chunk, exif: shape)), [300, 300], "\(String(describing: chunk))")
            }
        }
        // Exif data that states a density in inches or centimeters counts
        // beside the chunk, and each of the two has to be the requested one.
        for exif in [(300, 300, 2), (300, 300, nil), (118, 118, 3)] as [(Int, Int, Int?)] {
            XCTAssertEqual(try size(of: stating((11811, 11811, 1), exif: exif)), [300, 300], "\(exif)")
            XCTAssertEqual(try size(of: stating((23622, 23622, 0), exif: exif)), [300, 300], "\(exif)")
            XCTAssertEqual(try size(of: stating(nil, exif: exif)), [300, 300], "\(exif)")
            assertOther(stating((23622, 23622, 1), exif: exif), "\(exif)", dpi: 600)
        }
        for exif in [(600, 600, 2), (600, 600, nil), (236, 236, 3)] as [(Int, Int, Int?)] {
            for chunk in [(11811, 11811, 1), (23622, 23622, 1), (1, 1, 0), nil] as [(Int, Int, UInt8)?] {
                assertOther(stating(chunk, exif: exif), "\(exif) \(String(describing: chunk))")
            }
        }
        // The chunk is all that a PNG without Exif data states.
        XCTAssertEqual(try size(of: stating(nil, exif: nil)), [300, 300])
        XCTAssertEqual(try size(of: stating((11811, 11811, 1), exif: nil)), [300, 300])
        XCTAssertEqual(try size(of: stating((23622, 23622, 0), exif: nil)), [300, 300])
        assertOther(stating((23622, 23622, 1), exif: nil), "chunk alone", dpi: 600)

        // A reply of the page's own size is the page, whatever it states,
        // and comes out with the requested density in both places.
        let own = try ScanFixtures.sample(width: 300, height: 300)
        let frame = ScanImage(
            bytes: stating((23622, 23622, 1), exif: (1, 1, 1), in: own), settings: settings,
            regionInMils: ticket)
        let page = try frame.convert()
        XCTAssertEqual(try size(of: page), [300, 300])
        let output = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
        let stated = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(output, 0, nil) as? [CFString: Any])
        XCTAssertEqual(stated[kCGImagePropertyDPIWidth] as? Int, 300)
        let chunk = stated[kCGImagePropertyPNGDictionary] as? [CFString: Any]
        XCTAssertEqual(chunk?[kCGImagePropertyPNGXPixelsPerMeter] as? Int, 11811)
        let tags = stated[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertNotEqual(tags?[kCGImagePropertyTIFFResolutionUnit] as? Int, 1)
    }

    func testDensityOfAPNGIsStatedOnceAheadOfItsImageData() throws {
        // A one inch square at 300 dpi, in the whole media of 600 × 600
        // pixels, which are also the square itself at 600 dpi. A PNG has
        // one pHYs chunk at most, ahead of its image data, and one eXIf
        // chunk at most. Image I/O reads neither of them after the image
        // data, and only the first of two. A chunk of 600 dots per inch
        // that it does not read is not among what it reports, and the top
        // left quarter of the raster would pass for the page.
        let region = ScanRegion(width: 300, height: 300)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        let media = try ScanFixtures.sample(width: 600, height: 600)
        let chunks = ScanFixtures.chunks(of: media).filter { !["pHYs", "eXIf"].contains($0.type) }
        XCTAssertEqual(chunks.first?.type, "IHDR")
        XCTAssertEqual(chunks.last?.type, "IEND")
        XCTAssertEqual(chunks.dropLast().last?.type, "IDAT")
        /// The media with further chunks after its header, and after its
        /// image data.
        func file(_ early: [Data], late: [Data] = []) -> Data {
            let parts = [chunks[0].bytes] + early + chunks.dropFirst().dropLast().map(\.bytes) + late
            return (parts + [chunks[chunks.count - 1].bytes]).reduce(media.prefix(8)) { $0 + $1 }
        }
        /// A chunk of each kind that states so many dots per inch.
        func stating(_ dpi: Int) -> [(kind: String, chunk: Data)] {
            let meter = Int((Double(dpi) / 0.0254).rounded())
            return [
                ("pHYs", ScanFixtures.chunk("pHYs", ScanFixtures.physical(meter, meter, unit: 1))),
                ("eXIf", ScanFixtures.chunk("eXIf", ScanFixtures.resolution(dpi, dpi, unit: 2))),
            ]
        }
        /// The dots per inch that Image I/O reports for a file, if any.
        func reported(_ file: Data) throws -> Int? {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            return (properties?[kCGImagePropertyDPIWidth] as? NSNumber).map { Int($0.doubleValue.rounded()) }
        }
        func size(of reply: Data) throws -> [Int] {
            let page = try ScanImage(bytes: reply, settings: settings, regionInMils: ticket).convert()
            let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return [image.width, image.height]
        }
        func assertRefused(_ reply: Data, _ note: String, line: UInt = #line) {
            XCTAssertFalse(RasterFile.isWhole(reply, as: .png), note, line: line)
            XCTAssertThrowsError(try size(of: reply), note, line: line) {
                XCTAssertTrue(
                    "\($0)".contains("incomplete or unsupported image"), "\(note): \($0)", line: line)
            }
        }
        XCTAssertEqual(try size(of: file([])), [300, 300])
        let (same, other) = (stating(300), stating(600))
        for index in same.indices {
            let kind = same[index].kind
            // Ahead of the image data the density is read, and counts.
            XCTAssertEqual(try reported(file([same[index].chunk])), 300, kind)
            XCTAssertEqual(try size(of: file([same[index].chunk])), [300, 300], kind)
            XCTAssertEqual(try reported(file([other[index].chunk])), 600, kind)
            XCTAssertThrowsError(try size(of: file([other[index].chunk])), kind) {
                XCTAssertTrue("\($0)".contains("at 600 dpi instead of the requested 300 dpi"), "\($0)")
            }
            // After it Image I/O reports none, whatever the chunk states.
            for late in [other, same] {
                let reply = file([], late: [late[index].chunk])
                XCTAssertNil(try reported(reply), kind)
                assertRefused(reply, "\(kind) after the image data")
            }
            // Of two it reports the first, also where the second one
            // follows the image data.
            let twice = file([same[index].chunk, other[index].chunk])
            XCTAssertEqual(try reported(twice), 300, kind)
            assertRefused(twice, "\(kind) twice")
            assertRefused(file([same[index].chunk, same[index].chunk]), "\(kind) twice the same")
            let apart = file([same[index].chunk], late: [other[index].chunk])
            XCTAssertEqual(try reported(apart), 300, kind)
            assertRefused(apart, "\(kind) before and after")
            // The other kind can still stand beside it.
            let both = file([same[index].chunk, same[1 - index].chunk])
            XCTAssertEqual(try size(of: both), [300, 300], kind)
            assertRefused(
                file([same[index].chunk], late: [other[1 - index].chunk]), "\(kind) ahead of the other kind")
        }
        // A chunk that states no density is at home after the image data.
        let text = ScanFixtures.chunk("tEXt", Array("Comment".utf8) + [0] + Array("Flatbed".utf8))
        XCTAssertEqual(try size(of: file([same[0].chunk], late: [text, text])), [300, 300])
        // A reply of the page's own size is held to the same.
        let own = try ScanFixtures.sample(width: 300, height: 300)
        XCTAssertNoThrow(try ScanImage(bytes: own, settings: settings, regionInMils: ticket).convert())
        let end = try XCTUnwrap(ScanFixtures.chunks(of: own).last).bytes
        let late = own.dropLast(end.count) + other[0].chunk + end
        XCTAssertFalse(RasterFile.isWhole(Data(late), as: .png))
        XCTAssertThrowsError(
            try ScanImage(bytes: Data(late), settings: settings, regionInMils: ticket).convert())
    }

    func testDensityOfAJPEGIsStatedOnceAheadOfItsImageData() throws {
        // A one inch square at 300 dpi, in the whole media of 600 × 600
        // pixels, which are also the square itself at 600 dpi. A JPEG has
        // one JFIF header at most and Exif data in one segment at most,
        // ahead of its image data. Image I/O reads either of them wherever
        // it stands before the first scan, neither after it, and only the
        // first of two. A segment of 600 dots per inch that it does not
        // read is not among what it reports, and the top left quarter of
        // the raster would pass for the page.
        let region = ScanRegion(width: 300, height: 300)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        /// The segments of a JPEG that no application added, and the rest
        /// of it without the marker that ends the image.
        func parts(of jpeg: Data) -> (ahead: [Data], scan: Data) {
            let held = ScanFixtures.segments(of: jpeg)
            XCTAssertEqual(held.rest.suffix(2), Data([0xFF, 0xD9]))
            let plain = held.ahead.filter { !(0xE0...0xEF).contains($0.marker) }
            return (plain.map(\.bytes), held.rest.dropLast(2))
        }
        let media = parts(
            of: try ScanFixtures.encoded(ScanFixtures.sample(width: 600, height: 600), as: .jpeg))
        /// A JPEG with further segments at its start, between its tables
        /// and its scan, and after its image data.
        func file(
            _ early: [Data], last: [Data] = [], late: [Data] = [], of held: (ahead: [Data], scan: Data)? = nil
        ) -> Data {
            let held = held ?? media
            let ahead = (early + held.ahead + last).reduce(Data([0xFF, 0xD8])) { $0 + $1 }
            return late.reduce(ahead + held.scan) { $0 + $1 } + Data([0xFF, 0xD9])
        }
        /// A segment of each kind that states so many dots per inch.
        func stating(_ dpi: Int) -> [(kind: String, segment: Data)] {
            [
                ("JFIF", ScanFixtures.segment(0xE0, ScanFixtures.jfif(unit: 1, dpi, dpi))),
                ("Exif", ScanFixtures.segment(0xE1, ScanFixtures.exif(dpi))),
            ]
        }
        /// The dots per inch that Image I/O reports for a file, if any.
        func reported(_ file: Data) throws -> Int? {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            return (properties?[kCGImagePropertyDPIWidth] as? NSNumber).map { Int($0.doubleValue.rounded()) }
        }
        func size(of reply: Data) throws -> [Int] {
            let page = try ScanImage(bytes: reply, settings: settings, regionInMils: ticket).convert()
            let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return [image.width, image.height]
        }
        func assertRefused(_ reply: Data, _ note: String, line: UInt = #line) {
            XCTAssertFalse(RasterFile.isWhole(reply, as: .jpeg), note, line: line)
            XCTAssertThrowsError(try size(of: reply), note, line: line) {
                XCTAssertTrue(
                    "\($0)".contains("incomplete or unsupported image"), "\(note): \($0)", line: line)
            }
        }
        // The media states no density by itself.
        XCTAssertNil(try reported(file([])))
        XCTAssertEqual(try size(of: file([])), [300, 300])
        let (same, other) = (stating(300), stating(600))
        for index in same.indices {
            let kind = same[index].kind
            // Ahead of the image data the density is read, and counts, at
            // the start of the file and behind its tables and its frame.
            for place in ["first", "last"] {
                func placed(_ segment: Data) -> Data {
                    place == "first" ? file([segment]) : file([], last: [segment])
                }
                let note = "\(kind) \(place)"
                XCTAssertEqual(try reported(placed(same[index].segment)), 300, note)
                XCTAssertEqual(try size(of: placed(same[index].segment)), [300, 300], note)
                XCTAssertEqual(try reported(placed(other[index].segment)), 600, note)
                XCTAssertThrowsError(try size(of: placed(other[index].segment)), note) {
                    XCTAssertTrue("\($0)".contains("at 600 dpi instead of the requested 300 dpi"), "\($0)")
                }
            }
            // After it Image I/O reports none, whatever the segment states.
            for late in [other, same] {
                let reply = file([], late: [late[index].segment])
                XCTAssertNil(try reported(reply), kind)
                assertRefused(reply, "\(kind) after the image data")
            }
            // Of two it reports the first, wherever the second one stands.
            let twice = file([same[index].segment, other[index].segment])
            XCTAssertEqual(try reported(twice), 300, kind)
            assertRefused(twice, "\(kind) twice")
            assertRefused(file([same[index].segment, same[index].segment]), "\(kind) twice the same")
            let apart = file([same[index].segment], last: [other[index].segment])
            XCTAssertEqual(try reported(apart), 300, kind)
            assertRefused(apart, "\(kind) before and behind the tables")
            let split = file([same[index].segment], late: [other[index].segment])
            XCTAssertEqual(try reported(split), 300, kind)
            assertRefused(split, "\(kind) before and after")
            // The other kind can still stand beside it, in either order.
            let both = file([same[index].segment, same[1 - index].segment])
            XCTAssertEqual(try size(of: both), [300, 300], kind)
            XCTAssertThrowsError(try size(of: file([same[index].segment, other[1 - index].segment])), kind) {
                XCTAssertTrue("\($0)".contains("at 600 dpi instead of the requested 300 dpi"), "\($0)")
            }
            assertRefused(
                file([same[index].segment], late: [other[1 - index].segment]),
                "\(kind) ahead of the other kind")
        }
        // A segment that states no density is at home anywhere, as often as
        // it comes: a comment, and what an application adds besides. The
        // name of a header or of Exif data in another kind of segment is
        // neither of them, and Image I/O reads no density there.
        let comment = ScanFixtures.segment(0xFE, Array("Flatbed".utf8))
        let profile = ScanFixtures.segment(0xE2, Array("ICC_PROFILE\0".utf8) + [1, 1])
        let extension0 = ScanFixtures.segment(0xE0, Array("JFXX\0".utf8) + [0x13, 0, 0])
        let named = [
            ScanFixtures.segment(0xE1, ScanFixtures.jfif(unit: 1, 600, 600)),
            ScanFixtures.segment(0xE2, ScanFixtures.exif(600)),
            ScanFixtures.segment(0xE0, ScanFixtures.exif(600)),
        ]
        let padded = file(
            [same[0].segment, extension0, comment, comment] + named, last: [profile, profile] + named,
            late: [comment, profile] + named)
        XCTAssertEqual(try reported(padded), 300)
        XCTAssertTrue(RasterFile.isWhole(padded, as: .jpeg))
        XCTAssertEqual(try size(of: padded), [300, 300])

        // A reply of the page's own size is held to the same, also where it
        // would be saved as it came.
        let target = try ScanSettings(format: .jpeg, region: region)
        let density: [CFString: Any] = [kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300]
        let jpeg = try ScanFixtures.encoded(ScanFixtures.sample(width: 300, height: 300), as: .jpeg, density)
        let own = parts(of: jpeg)
        let single = file([same[0].segment, same[1].segment], of: own)
        XCTAssertEqual(try ScanImage.convert(single, settings: target), single)
        let doubled: [(String, Data)] = [
            ("a second header", file([same[0].segment, other[0].segment], of: own)),
            ("second Exif data", file([same[0].segment, same[1].segment, other[1].segment], of: own)),
            ("a late header", file([same[0].segment], late: [other[0].segment], of: own)),
            ("late Exif data", file([same[1].segment], late: [other[1].segment], of: own)),
        ]
        for (note, reply) in doubled {
            XCTAssertEqual(try reported(reply), 300, note)
            XCTAssertFalse(RasterFile.isWhole(reply, as: .jpeg), note)
            for format in ScanFormat.allCases {
                let settings = try ScanSettings(format: format, region: region)
                XCTAssertThrowsError(try ScanImage.convert(reply, settings: settings), "\(note) \(format)") {
                    XCTAssertTrue("\($0)".contains("incomplete or unsupported image"), "\(note): \($0)")
                }
            }
        }

        // The strip of a TIFF is a JPEG of its own, and is held to the same.
        let strip = parts(of: ScanFixtures.flatJPEG(width: 64, height: 48, sampling: [0x11, 0x11, 0x11]))
        func page(_ strip: Data) throws -> Data {
            try ScanFixtures.tiff(width: 64, height: 48, jpeg: strip, photometric: 6, subsampling: [1, 1])
        }
        XCTAssertNotNil(RasterFile.samples(of: try page(file([same[0].segment], of: strip)), as: .tiff))
        XCTAssertNil(
            RasterFile.samples(of: try page(file([same[0].segment, other[0].segment], of: strip)), as: .tiff))
        XCTAssertNil(
            RasterFile.samples(of: try page(file([], late: [other[1].segment], of: strip)), as: .tiff))
    }

    func testDensityInDotsPerCentimeterCountsAsItIsStated() throws {
        // A one inch square at 300 dpi, in the whole media of 600 × 600
        // pixels. A TIFF and the Exif data of a JPEG or a PNG can state
        // their resolution in dots per centimeter, the unit 3. Image I/O
        // reports that as whole dots per inch: 300 for 118 dots per
        // centimeter, which are 299.72, and 303 for 119.4, which are
        // 303.28. The first is within a percent of 300 either way. The
        // second is more than a percent off, and is not as it is reported.
        let region = ScanRegion(width: 300, height: 300)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        let density: [CFString: Any] = [kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300]
        func properties(of file: Data) throws -> [CFString: Any] {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
            return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        }
        func size(of reply: Data) throws -> [Int] {
            let page = try ScanImage(bytes: reply, settings: settings, regionInMils: ticket).convert()
            let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return [image.width, image.height]
        }
        /// A raster of each type that states so many parts of `over` to
        /// one, across and down, in a unit.
        func stating(_ dots: Int, over: Int, unit: Int, side: Int = 600) throws -> [(
            type: UTType, file: Data
        )] {
            let sample = try ScanFixtures.sample(width: side, height: side)
            let exif = ScanFixtures.resolution(dots, dots, unit: unit, over: over)
            let jpeg = try ScanFixtures.encoded(sample, as: .jpeg, density)
            let tiff = ScanFixtures.tiff(width: side, height: side, littleEndian: true) { entries in
                entries.removeAll { [282, 283, 296].contains($0.tag) }
                entries += [(282, 5, [dots, over]), (283, 5, [dots, over]), (296, 3, [unit])]
            }
            return [
                (.jpeg, try XCTUnwrap(ScanFixtures.exif(jpeg, exif), "Image I/O wrote no Exif data here.")),
                (.png, ScanFixtures.png(sample, with: [("pHYs", nil), ("eXIf", exif)])),
                (.tiff, tiff),
            ]
        }
        // Dots for ten centimeters, what Image I/O reports for them, and
        // whether they are the requested density within a percent: from
        // 297 through 303 dots per inch.
        let stated: [(dots: Int, reported: Int, same: Bool)] = [
            (1180, 300, true), (1181, 300, true), (1170, 297, true), (1192, 303, true), (1169, 297, false),
            (1193, 303, false), (1194, 303, false), (1160, 295, false), (2362, 600, false),
        ]
        for (dots, reported, same) in stated {
            for (type, file) in try stating(dots, over: 10, unit: 3) {
                let note = "\(dots) \(type.identifier)"
                let read = try properties(of: file)
                XCTAssertEqual(read[kCGImagePropertyDPIWidth] as? Double, Double(reported), note)
                let named = read[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                XCTAssertEqual(named?[kCGImagePropertyTIFFResolutionUnit] as? Int, 3, note)
                XCTAssertEqual(
                    try XCTUnwrap(named?[kCGImagePropertyTIFFXResolution] as? Double), Double(dots) / 10,
                    accuracy: 0.001, note)
                if same {
                    XCTAssertEqual(try size(of: file), [300, 300], note)
                } else {
                    XCTAssertThrowsError(try size(of: file), note) {
                        XCTAssertTrue("\($0)".contains("dpi instead of the requested 300 dpi"), "\($0)")
                    }
                }
            }
        }
        // In inches the same numbers are reported as they are.
        for (dots, same) in [(2970, true), (3030, true), (2969, false), (3031, false)] {
            for (type, file) in try stating(dots, over: 10, unit: 2) {
                XCTAssertEqual((try? size(of: file)) != nil, same, "\(dots) \(type.identifier)")
            }
        }

        // A JPEG of the page itself is saved as it came where it states
        // the requested density in inches. Dots per centimeter only round
        // it, also where Image I/O reports them as that density, so such a
        // page is encoded again and states it in inches.
        let target = try ScanSettings(format: .jpeg, region: region)
        let inches = try XCTUnwrap(stating(300, over: 1, unit: 2, side: 300).first).file
        XCTAssertEqual(try ScanImage.convert(inches, settings: target), inches)
        for (dots, over) in [(118, 1), (1181, 10), (30000, 254)] {
            let rounded = try XCTUnwrap(stating(dots, over: over, unit: 3, side: 300).first).file
            XCTAssertEqual(try properties(of: rounded)[kCGImagePropertyDPIWidth] as? Double, 300, "\(dots)")
            let page = try ScanImage.convert(rounded, settings: target)
            XCTAssertNotEqual(page, rounded, "\(dots)")
            let read = try properties(of: page)
            XCTAssertEqual(read[kCGImagePropertyDPIWidth] as? Double, 300, "\(dots)")
            let named = read[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            XCTAssertEqual(named?[kCGImagePropertyTIFFResolutionUnit] as? Int, 2, "\(dots)")
            XCTAssertEqual(named?[kCGImagePropertyTIFFXResolution] as? Double, 300, "\(dots)")
            // What came out states the density in inches, and is kept.
            XCTAssertEqual(try ScanImage.convert(page, settings: target), page, "\(dots)")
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

    func testFailedSaveLeavesNothingInAFolderThatMoved() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("Scans")
        let moved = root.appendingPathComponent("Archive")
        let output = ScanOutput(url: folder.appendingPathComponent("A page.jpg"))
        let page = Data("page".utf8)
        /// The folder gets another name while the scanner moves, and takes
        /// the staging file along.
        func move() throws {
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path).count, 1)
            try fm.moveItem(at: folder, to: moved)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: moved.path).count, 1)
        }
        /// Nothing of the page is left in the folder, which gets its name back.
        func assertEmptied(line: UInt = #line) throws {
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: moved.path), [], line: line)
            try? fm.removeItem(at: folder)
            try fm.moveItem(at: moved, to: folder)
        }

        // The path of the output leads nowhere, so the page is not saved.
        XCTAssertThrowsError(
            try output.write {
                try move()
                return page
            }
        ) { XCTAssertTrue("\($0)".contains("Could not save \(output.url.path)"), "\($0)") }
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
        try assertEmptied()
        // A scan that fails, and an interrupt, after the folder moved.
        XCTAssertThrowsError(
            try output.write {
                try move()
                throw Problem("aborted")
            }
        ) { XCTAssertEqual($0 as? Problem, Problem("aborted")) }
        try assertEmptied()
        let stop = Cancellation()
        XCTAssertThrowsError(
            try output.write(cancel: stop) {
                try move()
                stop.cancel()
                return page
            })
        try assertEmptied()
        // Another folder has the path by then, with a file of that name.
        // It is not replaced, and the page is not left where it was staged.
        let existing = Data("existing".utf8)
        XCTAssertThrowsError(
            try output.write {
                try move()
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                try existing.write(to: output.url)
                return page
            })
        XCTAssertEqual(try Data(contentsOf: output.url), existing)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["A page.jpg"])
        try assertEmptied()
        // A folder that has the path and no such file takes the page, which
        // is then at the path that was asked for.
        try output.write {
            try move()
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            return page
        }
        XCTAssertEqual(try Data(contentsOf: output.url), page)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["A page.jpg"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: moved.path), [])
    }

    func testFolderThatCannotBeListedStillTakesThePage() throws {
        // Creating a file needs the rights to search the folder and to write
        // to it. A folder that only takes files gives no right to list it.
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? fm.removeItem(at: folder)
        }
        // A kernel before macOS 13 takes the request to search a folder for
        // one to read it, which this folder refuses. The staging file is
        // then reached by its path.
        for access in [O_SEARCH, O_RDONLY | O_DIRECTORY] {
            try fm.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder.path)
            let searched = open(folder.path, access | O_CLOEXEC)
            XCTAssertEqual(searched < 0, access != O_SEARCH)
            if searched >= 0 { close(searched) }
            let output = ScanOutput(url: folder.appendingPathComponent("A page.jpg"), access: access)
            XCTAssertThrowsError(try output.write { throw Problem("aborted") }) {
                XCTAssertEqual($0 as? Problem, Problem("aborted"))
            }
            try output.write { Data("page".utf8) }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["A page.jpg"])
            XCTAssertEqual(try Data(contentsOf: output.url), Data("page".utf8))
            try fm.removeItem(at: output.url)
        }
    }

    func testOnlyTheFileThatWasStagedIsSavedOrRemoved() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let aside = folder.appendingPathComponent("Aside")
        let (page, other) = (Data("page".utf8), Data("other".utf8))
        /// The staging file gets another name while the scanner moves, or
        /// is removed. Another file can take its name.
        func exchange(removed: Bool = false, replaced: Bool) throws -> URL {
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.count, 1)
            let staged = folder.appendingPathComponent(names[0])
            if removed { try fm.removeItem(at: staged) } else { try fm.moveItem(at: staged, to: aside) }
            if replaced { try other.write(to: staged) }
            return staged
        }
        // The folder is reached through itself or by its path.
        for access in [O_SEARCH, O_WRONLY] {
            let output = ScanOutput(url: folder.appendingPathComponent("A page.jpg"), access: access)
            for replaced in [true, false] {
                // The page went to the file that has another name by now.
                // Neither the file that took its name nor nothing is saved,
                // and the page does not stay where nothing looks for it.
                var staged: URL?
                let note = "\(access) \(replaced)"
                XCTAssertThrowsError(
                    try output.write {
                        staged = try exchange(replaced: replaced)
                        return page
                    }, note
                ) {
                    XCTAssertTrue(
                        "\($0)".hasPrefix("Could not save \(output.url.path). Its staging"), "\($0)")
                    XCTAssertTrue("\($0)".contains("An empty staging file stays at "), "\($0)")
                    XCTAssertTrue("\($0)".hasSuffix("/Aside (its name leads elsewhere)."), "\($0)")
                }
                XCTAssertFalse(fm.fileExists(atPath: output.url.path), note)
                XCTAssertEqual(try Data(contentsOf: aside), Data(), note)
                // The file that took the name is not removed either, also
                // where the scan itself fails.
                let name = try XCTUnwrap(staged)
                XCTAssertEqual(try? Data(contentsOf: name), replaced ? other : nil, note)
                try fm.removeItem(at: aside)
                try? fm.removeItem(at: name)
                XCTAssertThrowsError(
                    try output.write {
                        staged = try exchange(replaced: replaced)
                        throw Problem("aborted")
                    }, note
                ) {
                    XCTAssertTrue("\($0)".hasPrefix("aborted An empty staging file stays at "), "\($0)")
                    XCTAssertTrue("\($0)".hasSuffix("/Aside (its name leads elsewhere)."), "\($0)")
                }
                XCTAssertEqual(try? Data(contentsOf: XCTUnwrap(staged)), replaced ? other : nil, note)
                try fm.removeItem(at: aside)
                try? fm.removeItem(at: XCTUnwrap(staged))
                // A staging file that was removed leaves nothing to say.
                XCTAssertThrowsError(
                    try output.write {
                        staged = try exchange(removed: true, replaced: replaced)
                        return page
                    }, note
                ) {
                    let expected =
                        "Could not save \(output.url.path). Its staging file was moved or replaced."
                    XCTAssertEqual($0 as? Problem, Problem(expected))
                }
                XCTAssertEqual(try? Data(contentsOf: XCTUnwrap(staged)), replaced ? other : nil, note)
                try? fm.removeItem(at: XCTUnwrap(staged))
                XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [], note)
            }
        }
    }

    func testOnlyThePageIsTakenOutOfAStagingFile() throws {
        // Something else can write to the staging file while the scanner
        // moves, under its own name or after it got another. The file is
        // still the one that was opened. A page that is written to it
        // would lie over the start of that data and be saved with the rest
        // of it, and a save that fails would empty it. The page is
        // therefore not written, and the data stays where it is.
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let aside = folder.appendingPathComponent("Aside")
        let (page, other) = (Data("page".utf8), Data("data of another kind".utf8))
        /// The staging file takes data that is not the scan's, in place.
        func reuse(moved: Bool) throws -> URL {
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.count, 1)
            var staged = folder.appendingPathComponent(names[0])
            if moved {
                try fm.moveItem(at: staged, to: aside)
                staged = aside
            }
            let handle = try FileHandle(forWritingTo: staged)
            try handle.write(contentsOf: other)
            try handle.close()
            return staged
        }
        // The folder is reached through itself or by its path.
        for access in [O_SEARCH, O_WRONLY] {
            let output = ScanOutput(url: folder.appendingPathComponent("A page.jpg"), access: access)
            for moved in [true, false] {
                for saved in [true, false] {
                    var staged: URL?
                    let note = "\(access) \(moved) \(saved)"
                    XCTAssertThrowsError(
                        try output.write {
                            staged = try reuse(moved: moved)
                            if saved { return page }
                            throw Problem("aborted")
                        }, note
                    ) {
                        let written =
                            moved
                            ? "Its staging file was moved or replaced."
                            : "Something else wrote to its staging file."
                        let failure = saved ? "Could not save \(output.url.path). \(written)" : "aborted"
                        let kept = " The staging file, with data that is not the scan's, stays at "
                        XCTAssertTrue("\($0)".hasPrefix(failure + kept), "\(note): \($0)")
                        let place =
                            moved
                            ? "/Aside (its name leads elsewhere)."
                            : ".partial (it is not removed with that data)."
                        XCTAssertTrue("\($0)".hasSuffix(place), "\(note): \($0)")
                    }
                    XCTAssertFalse(fm.fileExists(atPath: output.url.path), note)
                    let left = try XCTUnwrap(staged)
                    XCTAssertEqual(try Data(contentsOf: left), other, note)
                    try fm.removeItem(at: left)
                    XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [], note)
                }
            }
            // A staging file that nothing wrote to is empty, and is removed
            // as before. So is one that took the page and was not saved.
            XCTAssertThrowsError(try output.write { throw Problem("aborted") }) {
                XCTAssertEqual($0 as? Problem, Problem("aborted"))
            }
            let stop = Cancellation()
            XCTAssertThrowsError(
                try output.write(cancel: stop) {
                    stop.cancel()
                    return page
                })
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])
            try output.write { page }
            XCTAssertEqual(try Data(contentsOf: output.url), page)
            try fm.removeItem(at: output.url)
        }
    }

    func testPageDoesNotStayInAStagingFileThatCannotBeRemoved() throws {
        // A folder that loses the right to write to it while the scanner
        // moves gives up no name: the page is not saved, and its staging
        // file is not removed. That file is still open, and takes the whole
        // page. It is emptied, and the failure says where it stays.
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? fm.removeItem(at: folder)
        }
        let output = ScanOutput(url: folder.appendingPathComponent("A page.jpg"))
        let denied = String(cString: strerror(EACCES))
        for saved in [true, false] {
            XCTAssertThrowsError(
                try output.write {
                    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
                    if saved { return Data("page".utf8) }
                    throw Problem("aborted")
                }
            ) {
                let failure = saved ? "Could not save \(output.url.path) (\(denied))." : "aborted"
                XCTAssertTrue("\($0)".hasPrefix("\(failure) An empty staging file stays at "), "\($0)")
                XCTAssertTrue("\($0)".hasSuffix(".partial (\(denied))."), "\($0)")
            }
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.count, 1)
            XCTAssertTrue(names[0].hasPrefix(".g3010-") && names[0].hasSuffix(".partial"), names[0])
            let left = folder.appendingPathComponent(names[0])
            XCTAssertEqual(try Data(contentsOf: left), Data())
            XCTAssertEqual(try fm.attributesOfItem(atPath: left.path)[.posixPermissions] as? Int, 0o600)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try fm.removeItem(at: left)
        }
    }

    func testOnlyAStagingFileThatHoldsThePageAloneIsSaved() throws {
        // Writing a large page to the disk takes its time, and something
        // else can write to the staging file meanwhile. The file was empty
        // when the page went to it and is still the one that was opened,
        // so neither tells. It would be saved with that data after the
        // page or in it, and a save that fails would empty it. The file is
        // therefore read again: it is saved only as the page alone, and
        // emptied only where it holds nothing else.
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        // Eight megabytes, which are read back in several parts.
        var page = Data(count: 8 << 20)
        page.withUnsafeMutableBytes { bytes in
            var state: UInt32 = 2027
            for index in bytes.indices {
                state = state &* 1_664_525 &+ 1_013_904_223
                bytes[index] = UInt8(state >> 24)
            }
        }
        let extra = Data("other".utf8)
        /// The one file of the folder, which is the staging file.
        func staged() throws -> URL {
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.count, 1)
            return folder.appendingPathComponent(try XCTUnwrap(names.first))
        }
        /// What something else does to the staging file while the page is
        /// brought to the disk, and what the file holds afterwards.
        let changes: [(note: String, change: (FileHandle) throws -> Void, left: Data)] = [
            (
                "added after the page",
                {
                    try $0.seekToEnd()
                    try $0.write(contentsOf: extra)
                }, page + extra
            ),
            (
                "written over the end of the page",
                {
                    try $0.seek(toOffset: UInt64(page.count - extra.count))
                    try $0.write(contentsOf: extra)
                }, page.dropLast(extra.count) + extra
            ),
            (
                "written over the start of the page",
                {
                    try $0.seek(toOffset: 0)
                    try $0.write(contentsOf: extra)
                }, extra + page.dropFirst(extra.count)
            ),
            (
                "written over the page and past its end",
                {
                    try $0.seek(toOffset: UInt64(page.count - 2))
                    try $0.write(contentsOf: extra)
                }, page.dropLast(2) + extra
            ),
        ]
        // The folder is reached through itself or by its path.
        for access in [O_SEARCH, O_WRONLY] {
            var output = ScanOutput(url: folder.appendingPathComponent("A page.jpg"), access: access)
            for (note, change, left) in changes {
                // The save is refused, or fails for a reason of its own
                // after the file got the other data: an interrupt.
                for interrupted in [false, true] {
                    let stop = Cancellation()
                    output.flush = { handle in
                        try handle.synchronize()
                        let other = try FileHandle(forWritingTo: try staged())
                        try change(other)
                        try other.close()
                        if interrupted { stop.cancel() }
                    }
                    let note = "\(access) \(note) \(interrupted)"
                    XCTAssertThrowsError(try output.write(cancel: stop) { page }, note) {
                        let kept =
                            " The staging file, with the scan and data that is not the scan's, stays at "
                        if !interrupted {
                            let refused =
                                "Could not save \(output.url.path). Something else wrote to its staging file."
                            XCTAssertTrue("\($0)".hasPrefix(refused + kept), "\(note): \($0)")
                        }
                        XCTAssertTrue("\($0)".contains(kept), "\(note): \($0)")
                        XCTAssertTrue(
                            "\($0)".hasSuffix(".partial (it is not removed with that data)."),
                            "\(note): \($0)")
                    }
                    XCTAssertFalse(fm.fileExists(atPath: output.url.path), note)
                    // Nothing of the other data is taken out.
                    let file = try staged()
                    XCTAssertTrue(try Data(contentsOf: file) == left, note)
                    try fm.removeItem(at: file)
                }
            }
            // A file that lost the end of the page holds nothing else. It
            // is not saved as the page, and is emptied and removed.
            output.flush = { handle in
                try handle.synchronize()
                try handle.truncate(atOffset: UInt64(page.count - 1))
            }
            XCTAssertThrowsError(try output.write { page }) {
                let refused = "Could not save \(output.url.path). Something else wrote to its staging file."
                XCTAssertEqual($0 as? Problem, Problem(refused))
            }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])
            // So is the page that a save wrote before it failed for a
            // reason of its own, in part or whole.
            for written in [0, 1, page.count / 2, page.count] {
                output.flush = { handle in
                    try handle.truncate(atOffset: UInt64(written))
                    throw Problem("aborted")
                }
                XCTAssertThrowsError(try output.write { page }, "\(written)") {
                    XCTAssertEqual($0 as? Problem, Problem("aborted"), "\(written)")
                }
                XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [], "\(written)")
            }
            // The page alone is saved, all of it.
            output.flush = { try $0.synchronize() }
            try output.write { page }
            XCTAssertTrue(try Data(contentsOf: output.url) == page)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["A page.jpg"])
            try fm.removeItem(at: output.url)
        }
    }

    func testOnlyAStagingFileOfItsOwnerAloneTakesThePage() throws {
        // The staging file is made under one name, for its owner alone.
        // Another name for it or other rights change neither the file that
        // was opened nor what it holds. The page would be saved all the
        // same, and stay within reach under the other name, or of others.
        // Such a file takes no page, and one that took it is not saved.
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let elsewhere = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        defer {
            try? fm.removeItem(at: folder)
            try? fm.removeItem(at: elsewhere)
        }
        let linked = elsewhere.appendingPathComponent("Linked")
        let page = Data("page".utf8)
        func staged() throws -> URL {
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.count, 1)
            return folder.appendingPathComponent(try XCTUnwrap(names.first))
        }
        func rights(_ mode: Int) -> () throws -> Void {
            { try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: try staged().path) }
        }
        /// What something else does to the staging file, and whether that
        /// gives it a name elsewhere.
        let changes: [(note: String, change: () throws -> Void, named: Bool)] = [
            ("another name", { try fm.linkItem(at: try staged(), to: linked) }, true),
            (
                "another name that it was opened under",
                {
                    try fm.linkItem(at: try staged(), to: linked)
                    _ = try Data(contentsOf: linked)
                }, true
            ),
            ("rights for others to read", rights(0o644), false),
            ("rights for a group to write", rights(0o620), false),
            ("fewer rights", rights(0o400), false),
            ("the right to run it", rights(0o700), false),
            // An entry in its access control list leaves the mode as it is.
            (
                "an entry for others to read",
                { try ScanFixtures.list([ScanFixtures.everyone("allow", "read")], at: try staged().path) },
                false
            ),
            (
                "an entry that denies a right",
                { try ScanFixtures.list([ScanFixtures.everyone("deny", "write")], at: try staged().path) },
                false
            ),
        ]
        // The folder is reached through itself or by its path.
        for access in [O_SEARCH, O_WRONLY] {
            var output = ScanOutput(url: folder.appendingPathComponent("A page.jpg"), access: access)
            let refused =
                "Could not save \(output.url.path). Its staging file got another name or other rights."
            for (note, change, named) in changes {
                // The file changes while the scanner moves, or while the
                // page is brought to the disk.
                for late in [false, true] {
                    // The page gets to the disk only in a file that was
                    // still its owner's alone when the scanner was done.
                    var written = false
                    output.flush = { handle in
                        written = true
                        try handle.synchronize()
                        if late { try change() }
                    }
                    let note = "\(access) \(note) \(late)"
                    XCTAssertThrowsError(
                        try output.write {
                            if !late { try change() }
                            return page
                        }, note
                    ) {
                        // The name of the staging file is removed. A file
                        // with another name stays under that one, empty.
                        guard named else { return XCTAssertEqual($0 as? Problem, Problem(refused), note) }
                        XCTAssertTrue(
                            "\($0)".hasPrefix(refused + " An empty staging file stays "), "\(note): \($0)")
                        XCTAssertFalse("\($0)".contains(".partial"), "\(note): \($0)")
                        // The system does not always tell that name.
                        let told = "/Linked (something else gave it that name)."
                        let untold = "under a name that something else gave it."
                        XCTAssertTrue("\($0)".hasSuffix(told) || "\($0)".hasSuffix(untold), "\(note): \($0)")
                    }
                    XCTAssertEqual(written, late, note)
                    XCTAssertFalse(fm.fileExists(atPath: output.url.path), note)
                    XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [], note)
                    // Nothing of the page is left under the other name.
                    XCTAssertEqual(try? Data(contentsOf: linked), named ? Data() : nil, note)
                    try? fm.removeItem(at: linked)
                }
            }
            // A scan that fails still leaves nothing of such a file.
            XCTAssertThrowsError(
                try output.write {
                    try rights(0o644)()
                    throw Problem("aborted")
                }
            ) { XCTAssertEqual($0 as? Problem, Problem("aborted")) }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])
            // A name that is gone again, rights that are back and a list
            // that lost its entries leave the file as it was made.
            output.flush = { try $0.synchronize() }
            try output.write {
                try fm.linkItem(at: try staged(), to: linked)
                try fm.removeItem(at: linked)
                try rights(0o644)()
                try rights(0o600)()
                try ScanFixtures.list([ScanFixtures.everyone("allow", "read")], at: try staged().path)
                XCTAssertEqual(ScanFixtures.entries(at: try staged().path).count, 1)
                try ScanFixtures.list([], at: try staged().path)
                return page
            }
            XCTAssertEqual(try Data(contentsOf: output.url), page)
            let attributes = try fm.attributesOfItem(atPath: output.url.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            XCTAssertEqual(attributes[.referenceCount] as? Int, 1)
            XCTAssertEqual(ScanFixtures.entries(at: output.url.path), [])
            try fm.removeItem(at: output.url)
        }
    }

    func testPageIsKeptFromThoseThatItsFolderSharesItsFilesWith() throws {
        // A folder can hand entries of its access control list down to the
        // files that are made in it. An entry that lets everyone read gives
        // the page to others, behind a mode that shows it as its owner's
        // alone. The staging file takes no such entry, from the moment
        // that it is made, and the page is saved without one.
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let handed = [
            ScanFixtures.everyone("allow,file_inherit,directory_inherit", "read,readattr,readextattr"),
            ScanFixtures.everyone("deny,file_inherit", "writesecurity"),
        ]
        try ScanFixtures.list(handed, at: folder.path)
        // A file that is made there the plain way is everyone's to read.
        let plain = folder.appendingPathComponent("Plain")
        XCTAssertTrue(
            fm.createFile(atPath: plain.path, contents: nil, attributes: [.posixPermissions: 0o600]))
        XCTAssertEqual(try fm.attributesOfItem(atPath: plain.path)[.posixPermissions] as? Int, 0o600)
        let taken = ScanFixtures.entries(at: plain.path)
        XCTAssertEqual(taken.count, 2)
        XCTAssertTrue(
            taken.contains { $0.hasSuffix("allow,inherited:read,readattr,readextattr") }, "\(taken)")
        try fm.removeItem(at: plain)
        let page = Data("page".utf8)
        func staged() throws -> URL {
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.count, 1)
            return folder.appendingPathComponent(try XCTUnwrap(names.first))
        }
        // The folder is reached through itself or by its path.
        for access in [O_SEARCH, O_WRONLY] {
            var output = ScanOutput(url: folder.appendingPathComponent("A page.jpg"), access: access)
            // The staging file has no entry while the scanner moves, nor
            // while the page is brought to the disk.
            var looked = 0
            output.flush = { handle in
                try handle.synchronize()
                XCTAssertEqual(ScanFixtures.entries(at: try staged().path), [], "\(access)")
                looked += 1
            }
            try output.write {
                XCTAssertEqual(ScanFixtures.entries(at: try staged().path), [], "\(access)")
                looked += 1
                return page
            }
            XCTAssertEqual(looked, 2, "\(access)")
            XCTAssertEqual(try Data(contentsOf: output.url), page, "\(access)")
            XCTAssertEqual(ScanFixtures.entries(at: output.url.path), [], "\(access)")
            let mode = try fm.attributesOfItem(atPath: output.url.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600, "\(access)")
            try fm.removeItem(at: output.url)
            // A scan that fails leaves nothing there either.
            XCTAssertThrowsError(try output.write { throw Problem("aborted") }) {
                XCTAssertEqual($0 as? Problem, Problem("aborted"))
            }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [], "\(access)")
        }
        // The list of the folder is as it was.
        XCTAssertEqual(ScanFixtures.entries(at: folder.path).count, 2)
    }

    func testStagingFileIsLookedAtAgainOnceThePageWasReadBack() throws {
        // Reading a large page again takes its time. Meanwhile the name of
        // the staging file can get to another file, which would be saved
        // in place of the page. The file can get a second name or other
        // rights. Something can write over a part of the page that was
        // read already, which leaves the file as long as it was, and an
        // interrupt can arrive. None of that shows in the bytes that were
        // compared, so the file is looked at again after the read.
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let elsewhere = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        defer {
            try? fm.removeItem(at: folder)
            try? fm.removeItem(at: elsewhere)
        }
        let aside = elsewhere.appendingPathComponent("Aside")
        let (page, other) = (Data("the page of a scan".utf8), Data("other".utf8))
        let changed = other + page.dropFirst(other.count)
        func staged() throws -> URL {
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            XCTAssertEqual(names.count, 1)
            return folder.appendingPathComponent(try XCTUnwrap(names.first))
        }
        /// Bytes of the same number over the start of the page, written to
        /// the file or stored through a mapping of it. The mapping stays
        /// until it is taken away, and leaves the time of the last write
        /// to the file as it was.
        var mapped: UnsafeMutableRawPointer?
        func overwrite(through mapping: Bool) throws {
            let handle = try FileHandle(forUpdating: try staged())
            defer { try? handle.close() }
            guard mapping else { return try handle.write(contentsOf: other) }
            let memory = mmap(nil, page.count, PROT_READ | PROT_WRITE, MAP_SHARED, handle.fileDescriptor, 0)
            mapped = try XCTUnwrap(memory == MAP_FAILED ? nil : memory)
            other.withUnsafeBytes { mapped?.copyMemory(from: $0.baseAddress!, byteCount: other.count) }
        }
        func unmap() {
            if let mapped { munmap(mapped, page.count) }
            mapped = nil
        }
        defer { unmap() }
        let refused = "Could not save \(folder.path)/A page.jpg. "
        let kept = " The staging file, with the scan and data that is not the scan's, stays at "
        // The folder is reached through itself or by its path.
        for access in [O_SEARCH, O_WRONLY] {
            var output = ScanOutput(url: folder.appendingPathComponent("A page.jpg"), access: access)
            /// Save the page while `meanwhile` happens during the read
            /// after the write. A save that fails reads the file once more.
            func save(cancel: Cancellation = Cancellation(), _ meanwhile: @escaping () throws -> Void) throws
            {
                var reads = 0
                output.reread = {
                    reads += 1
                    guard reads == 1 else { return }
                    do { try meanwhile() } catch { XCTFail("\(error)") }
                }
                defer { output.reread = {} }
                try output.write(cancel: cancel) { page }
            }

            // Another file gets the name. It is neither saved nor removed,
            // and the page does not stay in the file that lost the name.
            XCTAssertThrowsError(
                try save {
                    let name = try staged()
                    try fm.moveItem(at: name, to: aside)
                    try other.write(to: name)
                }, "\(access)"
            ) {
                XCTAssertTrue(
                    "\($0)".hasPrefix(refused + "Its staging file was moved or replaced."), "\($0)")
                XCTAssertTrue("\($0)".contains(" An empty staging file stays at "), "\($0)")
                XCTAssertTrue("\($0)".hasSuffix("/Aside (its name leads elsewhere)."), "\($0)")
            }
            XCTAssertFalse(fm.fileExists(atPath: output.url.path), "\(access)")
            XCTAssertEqual(try Data(contentsOf: aside), Data(), "\(access)")
            XCTAssertEqual(try Data(contentsOf: try staged()), other, "\(access)")
            try fm.removeItem(at: aside)
            try fm.removeItem(at: try staged())

            // The file gets a second name, or rights for others.
            let shared = Problem(refused + "Its staging file got another name or other rights.")
            XCTAssertThrowsError(try save { try fm.linkItem(at: try staged(), to: aside) }, "\(access)") {
                XCTAssertTrue("\($0)".hasPrefix("\(shared) An empty staging file stays "), "\($0)")
                XCTAssertFalse("\($0)".contains(".partial"), "\($0)")
            }
            XCTAssertFalse(fm.fileExists(atPath: output.url.path), "\(access)")
            XCTAssertEqual(try Data(contentsOf: aside), Data(), "\(access)")
            try fm.removeItem(at: aside)
            let rights: [(String, (String) throws -> Void)] = [
                ("mode", { try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: $0) }),
                ("list", { try ScanFixtures.list([ScanFixtures.everyone("allow", "read")], at: $0) }),
            ]
            for (note, share) in rights {
                XCTAssertThrowsError(try save { try share(try staged().path) }, "\(access) \(note)") {
                    XCTAssertEqual($0 as? Problem, shared, "\(access) \(note)")
                }
                XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [], "\(access) \(note)")
            }

            // Something writes over the start of the page, which was read
            // by then. The file is not saved, and not emptied either: what
            // it holds now is not the page alone.
            for mapping in [false, true] {
                let note = "\(access) \(mapping)"
                XCTAssertThrowsError(try save { try overwrite(through: mapping) }, note) {
                    XCTAssertTrue(
                        "\($0)".hasPrefix(refused + "Something else wrote to its staging file." + kept),
                        "\(note): \($0)")
                    XCTAssertTrue(
                        "\($0)".hasSuffix(".partial (it is not removed with that data)."), "\(note): \($0)")
                }
                unmap()
                XCTAssertFalse(fm.fileExists(atPath: output.url.path), note)
                XCTAssertEqual(try Data(contentsOf: try staged()), changed, note)
                try fm.removeItem(at: try staged())
                // The same happens while a save that was interrupted reads
                // the file, to take the page out of it. The other data
                // stays where it is.
                let stop = Cancellation()
                output.flush = { handle in
                    try handle.synchronize()
                    stop.cancel()
                }
                XCTAssertThrowsError(try save(cancel: stop) { try overwrite(through: mapping) }, note) {
                    XCTAssertTrue("\($0)".hasPrefix("Scan cancelled." + kept), "\(note): \($0)")
                    XCTAssertTrue(
                        "\($0)".hasSuffix(".partial (it is not removed with that data)."), "\(note): \($0)")
                }
                output.flush = { try $0.synchronize() }
                unmap()
                XCTAssertEqual(try Data(contentsOf: try staged()), changed, note)
                try fm.removeItem(at: try staged())
            }

            // An interrupt during the read keeps the page back. The file
            // holds the page alone, and is emptied and removed.
            let stop = Cancellation()
            XCTAssertThrowsError(try save(cancel: stop) { stop.cancel() }, "\(access)") {
                XCTAssertEqual($0 as? Problem, Problem("Scan cancelled."), "\(access)")
            }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [], "\(access)")

            // A file that stays as it is while it is read is the page.
            var read = false
            try save { read = true }
            XCTAssertTrue(read, "\(access)")
            XCTAssertEqual(try Data(contentsOf: output.url), page, "\(access)")
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["A page.jpg"], "\(access)")
            try fm.removeItem(at: output.url)
        }
    }

    func testDensityOfAJFIFHeaderIsReadFromTheFileItself() throws {
        // A one inch square at 300 dpi, in the whole media of 600 × 600
        // pixels, which are also the square itself at 600 dpi. Image I/O
        // reports the density of a JFIF header only where no other segment
        // of its kind stands before it, and for no JPEG whose samples have
        // twelve bits. A reader that looks for the header finds its 600
        // dots per inch all the same, and the top left quarter of the
        // raster would pass for the page.
        let region = ScanRegion(width: 300, height: 300)
        let settings = try ScanSettings(format: .png, region: region)
        let ticket = try region.wsd(on: Platen(width: 8500, height: 11680))
        /// The segments of a JPEG that no application added, and the rest
        /// of it from its first scan on.
        func parts(of jpeg: Data) -> (ahead: [Data], rest: Data) {
            let held = ScanFixtures.segments(of: jpeg)
            return (held.ahead.filter { !(0xE0...0xEF).contains($0.marker) }.map(\.bytes), held.rest)
        }
        /// A JPEG with further segments at its start.
        func file(_ early: [Data], of held: (ahead: [Data], rest: Data)) -> Data {
            (early + held.ahead).reduce(Data([0xFF, 0xD8])) { $0 + $1 } + held.rest
        }
        func header(_ unit: UInt8, _ x: Int, _ y: Int) -> Data {
            ScanFixtures.segment(0xE0, ScanFixtures.jfif(unit: unit, x, y))
        }
        /// The dots per inch that Image I/O reports for a file, if any.
        func reported(_ file: Data) throws -> Int? {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            return (properties?[kCGImagePropertyDPIWidth] as? NSNumber).map { Int($0.doubleValue.rounded()) }
        }
        func size(of page: Data) throws -> [Int] {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(page as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return [image.width, image.height]
        }
        func converted(_ reply: Data) throws -> [Int] {
            try size(of: ScanImage(bytes: reply, settings: settings, regionInMils: ticket).convert())
        }
        let media = parts(
            of: try ScanFixtures.encoded(ScanFixtures.sample(width: 600, height: 600), as: .jpeg))
        XCTAssertEqual(try reported(file([header(1, 600, 600)], of: media)), 600)
        // Segments of the kind of the header that are none: the extension
        // that a header can have, and what another application adds.
        let first = [
            ("an extension", ScanFixtures.segment(0xE0, Array("JFXX\0".utf8) + [0x13, 0, 0])),
            ("another application", ScanFixtures.segment(0xE0, Array("Other\0".utf8))),
        ]
        for (note, segment) in first {
            // Image I/O reports no density for the header behind it.
            let other = file([segment, header(1, 600, 600)], of: media)
            XCTAssertNil(try reported(other), note)
            XCTAssertTrue(RasterFile.isWhole(other, as: .jpeg), note)
            XCTAssertEqual(RasterFile.contents(of: other, as: .jpeg)?.density, [600, 600], note)
            XCTAssertThrowsError(try converted(other), note) {
                XCTAssertTrue("\($0)".contains("at 600 dpi instead of the requested 300 dpi"), "\($0)")
            }
            XCTAssertThrowsError(try converted(file([segment, header(2, 236, 236)], of: media)), note) {
                XCTAssertTrue("\($0)".contains("dpi instead of the requested 300 dpi"), "\($0)")
            }
            // The requested density leaves the raster as whole media, and
            // so does a header that states none.
            for (unit, x, y) in [(1, 300, 300), (2, 118, 118), (0, 600, 600), (1, 600, 0), (3, 600, 600)]
                as [(UInt8, Int, Int)]
            {
                let same = file([segment, header(unit, x, y)], of: media)
                XCTAssertEqual(try converted(same), [300, 300], "\(note) \(unit) \(x) : \(y)")
            }
        }
        XCTAssertEqual(RasterFile.contents(of: file([], of: media), as: .jpeg)?.density, [])
        let metric = try XCTUnwrap(
            RasterFile.contents(of: file([header(2, 118, 236)], of: media), as: .jpeg)?.density)
        XCTAssertEqual(metric[0], 299.72, accuracy: 0.001)
        XCTAssertEqual(metric[1], 599.44, accuracy: 0.001)

        // A header that ends before its density states one that a reader
        // would have to make up, so such a file is not accepted.
        let whole = ScanFixtures.jfif(unit: 1, 600, 600)
        XCTAssertEqual(whole.count, 14)
        for length in [5, 7, 8, 12, 13] {
            let short = file([ScanFixtures.segment(0xE0, Array(whole.prefix(length)))], of: media)
            XCTAssertFalse(RasterFile.isWhole(short, as: .jpeg), "\(length)")
            XCTAssertThrowsError(try converted(short), "\(length)") {
                XCTAssertTrue("\($0)".contains("incomplete or unsupported image"), "\(length): \($0)")
            }
        }
        // What follows the density in a header is a thumbnail.
        let thumbnail = file([ScanFixtures.segment(0xE0, whole.dropLast(2) + [1, 1, 0, 0, 0])], of: media)
        XCTAssertThrowsError(try converted(thumbnail)) {
            XCTAssertTrue("\($0)".contains("at 600 dpi instead of the requested 300 dpi"), "\($0)")
        }

        // A reply of the page's own size is saved as it came only where
        // the header that Image I/O does not report states the requested
        // density as well. The Exif data states that one here.
        let target = try ScanSettings(format: .jpeg, region: region)
        let own = parts(of: try ScanFixtures.encoded(ScanFixtures.sample(width: 300, height: 300), as: .jpeg))
        let exif = ScanFixtures.segment(0xE1, ScanFixtures.exif(300))
        for (note, segment) in first {
            let agreed = file([segment, header(1, 300, 300), exif], of: own)
            XCTAssertEqual(try reported(agreed), 300, note)
            XCTAssertEqual(try ScanImage.convert(agreed, settings: target), agreed, note)
            let mixed = file([segment, header(1, 600, 600), exif], of: own)
            XCTAssertEqual(try reported(mixed), 300, note)
            let page = try ScanImage.convert(mixed, settings: target)
            XCTAssertNotEqual(page, mixed, note)
            XCTAssertEqual(try size(of: page), [300, 300], note)
            XCTAssertEqual(try reported(page), 300, note)
            // What came out states nothing else, and is kept as it is.
            XCTAssertEqual(try ScanImage.convert(page, settings: target), page, note)
        }

        // A JPEG with samples of twelve bits: one block of 8 × 8 pixels,
        // for a selection of half its sides. Image I/O reports no density
        // for its header, wherever that stands.
        let small = try ScanSettings(color: .gray, format: .png, region: ScanRegion(width: 4, height: 4))
        for (depth, deep) in [(8, false), (12, true)] {
            let flat = parts(of: ScanFixtures.flatJPEG(depth: depth, extended: true))
            let other = file([header(1, 600, 600)], of: flat)
            XCTAssertEqual(try reported(other), deep ? nil : 600, "\(depth)")
            XCTAssertThrowsError(try ScanImage.convert(other, settings: small), "\(depth)") {
                XCTAssertTrue("\($0)".contains("at 600 dpi instead of the requested 300 dpi"), "\($0)")
            }
            for same in [file([], of: flat), file([header(1, 300, 300)], of: flat)] {
                XCTAssertEqual(try size(of: ScanImage.convert(same, settings: small)), [4, 4], "\(depth)")
            }
        }
    }
}
