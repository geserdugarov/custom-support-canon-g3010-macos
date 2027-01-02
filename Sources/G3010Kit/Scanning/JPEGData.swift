import Foundation

/// A JPEG that lost the end of its image data can still close with the
/// end-of-image marker, and Image I/O fills the rows it lacks with gray. Only
/// the Huffman codes of a scan tell how many blocks it holds, so follow them
/// through every block of the frame. No pixel is decoded, and the bits of a
/// coefficient are skipped. A decoder also needs the quantization table of
/// each component when its scan starts. Image I/O reads the strips of a TIFF
/// that lacks one as black, and a page whose tables hold zeros as one gray.
/// A decoder also builds the Huffman tables of a scan before it reads a code,
/// and refuses one that is no table for the frame. Image I/O then reads the
/// strips as black too, whether the scan uses the codes in question or not.
/// The frame states how many bits a sample has, which nothing in the codes
/// repeats. With a number that its kind of frame does not allow, Image I/O
/// decodes a black or a gray page. The frame also gives each component two
/// sampling factors, for the samples it has across and down where another
/// component has one. The codes can be followed with any factors. Image I/O
/// decodes the frames whose first component has one or two samples each way
/// for one of every other component. With other factors it decodes a black
/// page that it calls complete, or a page that it calls cut short. This reads
/// the sequential frames that a scanner writes as the page passes. Any other
/// kind of frame is not accepted. Of the segments that are not read here,
/// only those of an application and comments are passed over. No other
/// marker is accepted. Two segments of an application state the density of
/// the image: the JFIF header and the Exif data. Each is taken once, and
/// ahead of the image data. Image I/O reads either of them wherever it
/// stands before the first scan, and neither after it. Of two it reads the
/// first. A reader that takes the other one goes by a density that nothing
/// here has seen, so a file that holds one is not accepted. Image I/O does
/// not report the density of every header that it takes. It reports none
/// for a header that follows a segment of the same kind which is no header,
/// and none for the header of a JPEG whose samples have twelve bits. A
/// reader that looks for the header finds it there all the same. The
/// density of the header is therefore read here, from the segment itself,
/// and a header that ends before its density is not accepted.
extension RasterFile {
    /// Three components are a luminance with two color differences, or red,
    /// green and blue. Image I/O takes four for the inks of a print, and
    /// decodes no image of two. The density is the one of the JFIF header.
    static func jpeg(_ file: UnsafeRawBufferPointer) -> (samples: Samples, density: [Double])? {
        var codes = JPEGCodes()
        guard case .image(_, _, let components, _, _) = codes.follow(file) else { return nil }
        return (components >= 3 ? .color : .gray, codes.density)
    }
}

/// What a JPEG holds from its first marker to its last: an image of one
/// frame, with so many bits in each sample, or only tables for the images
/// that come after it. `sampling` is how many samples the first component
/// has across and down for one of each other component.
enum JPEGContent: Equatable {
    case image(width: Int, height: Int, components: Int, depth: Int, sampling: [Int])
    case tables
}

/// Four Huffman tables for the first coefficient of a block and four for the
/// others. Each has an entry for every 16 bits that can come next: the
/// length of the code they start with and its value, or 0 for no code. Of
/// the four quantization tables only the numbers of those that are defined
/// are kept, because no coefficient is read. The tables outlast the JPEG
/// that defines them, as the strips of a TIFF need.
struct JPEGCodes {
    private var entries = [UInt16](repeating: 0, count: 8 << 16)
    private var quantized: Set<UInt8> = []
    /// The largest value in each table for the first coefficient, which is
    /// the most bits that such a coefficient has.
    private var largest = [Int](repeating: 0, count: 4)
    /// The dots per inch across and down that the JFIF header of the JPEG
    /// states that was followed last. None where it has no such header, or
    /// one that states no density.
    private(set) var density: [Double] = []

    /// Go through one JPEG, which has to end with the last byte of `file`.
    mutating func follow(_ file: UnsafeRawBufferPointer) -> JPEGContent? {
        density = []
        let bytes = file.bindMemory(to: UInt8.self)
        guard let start = bytes.baseAddress, bytes.count >= 4, start[0] == 0xFF, start[1] == 0xD8 else {
            return nil
        }
        var data = JPEGReader(bytes: start, count: bytes.count, position: 2)
        var frame: JPEGFrame?
        var interval = 0
        // Whether a scan has come, and the kinds of segment that state a
        // density and have come.
        var scanned = false
        var stated: Set<UInt8> = []
        while let marker = data.marker() {
            switch marker {
            case 0xD9:
                guard data.position == bytes.count else { return nil }
                guard let frame else { return .tables }
                return frame.isComplete ? frame.content : nil
            case 0xC0, 0xC1:
                guard frame == nil, let segment = data.segment(),
                    let parsed = JPEGFrame(segment, extended: marker == 0xC1)
                else { return nil }
                frame = parsed
            case 0xC4:
                guard let segment = data.segment(), define(segment) else { return nil }
            case 0xDB:
                guard let segment = data.segment(), quantize(segment) else { return nil }
            case 0xDD:
                guard let segment = data.segment(), segment.count == 2 else { return nil }
                interval = Int(segment[0]) << 8 | Int(segment[1])
            case 0xDA:
                guard let segment = data.segment(),
                    let scan = frame?.scan(segment, quantized: quantized, largest: largest)
                else { return nil }
                let whole = entries.withUnsafeBufferPointer { codes in
                    codes.baseAddress.map { data.follow(scan, codes: $0, interval: interval) } ?? false
                }
                guard whole else { return nil }
                scanned = true
            // A decoder passes over what an application adds, and comments.
            // What states a density is not passed over as often as it comes.
            case 0xE0...0xEF, 0xFE:
                guard let segment = data.segment() else { return nil }
                if Self.statesDensity(marker, segment) {
                    guard !scanned, stated.insert(marker).inserted else { return nil }
                    // The Exif data is left to Image I/O, which reports its
                    // density wherever the segment stands.
                    if marker == 0xE0 {
                        guard let header = Self.density(ofHeader: segment) else { return nil }
                        density = header
                    }
                }
            // Progressive, lossless and arithmetic frames, a height that
            // follows the scan, and markers that stand alone or in a scan.
            // The rest are reserved, or belong to a hierarchy of frames and
            // to extensions that are not read here. Their segments have a
            // length too, so the codes could be followed behind them. Image
            // I/O decodes a TIFF strip that holds one as black.
            default: return nil
            }
        }
        return nil
    }

    /// Whether a segment of an application is one of the two that state a
    /// density, which its first bytes tell: the JFIF header in the first
    /// kind of segment, and the Exif data in the second. The same bytes in
    /// a segment of another kind are something else, and Image I/O reads
    /// no density from them.
    private static func statesDensity(_ marker: UInt8, _ segment: UnsafeBufferPointer<UInt8>) -> Bool {
        switch marker {
        case 0xE0: segment.starts(with: "JFIF\0".utf8)
        case 0xE1: segment.starts(with: "Exif\0\0".utf8)
        default: false
        }
    }

    /// The dots per inch across and down that a JFIF header states, and nil
    /// for a header that ends before the size of its thumbnail, which
    /// follows them. The name of the header and the version of the format
    /// come first, then a unit and the numbers across and down, of two
    /// bytes each. The unit is 1 for dots per inch and 2 for dots per
    /// centimeter. With 0 the two numbers are the shape of a pixel, like a
    /// resolution without a unit, and a density has no zero. Such a header
    /// states none, and neither does one with a unit that the format does
    /// not have.
    private static func density(ofHeader segment: UnsafeBufferPointer<UInt8>) -> [Double]? {
        guard segment.count >= 14 else { return nil }
        let inches: [UInt8: Double] = [1: 1, 2: 2.54]
        guard let scale = inches[segment[7]] else { return [] }
        let stated = [8, 10].map { Double(Int(segment[$0]) << 8 | Int(segment[$0 + 1])) * scale }
        return stated.allSatisfy { $0 > 0 } ? stated : []
    }

    /// Each table of a segment starts with its class and number. The count
    /// of codes of each length from 1 to 16 bits and their values follow.
    /// Codes of one length count up, and the next length goes on from there
    /// with one more bit. That leaves no code of ones alone, which would
    /// leave nothing to go on from. A value has one byte, so a table holds
    /// 256 of them at most. A decoder refuses any other table.
    private mutating func define(_ segment: UnsafeBufferPointer<UInt8>) -> Bool {
        var sizes = largest
        let valid = entries.withUnsafeMutableBufferPointer { entries in
            guard let tables = entries.baseAddress else { return false }
            var at = 0
            while at < segment.count {
                let (kind, number) = (Int(segment[at] >> 4), Int(segment[at] & 15))
                guard kind <= 1, number <= 3, segment.count - at >= 17 else { return false }
                let table = tables + ((kind * 4 + number) << 16)
                table.initialize(repeating: 0, count: 1 << 16)
                var (code, value) = (0, at + 17)
                for length in 1...16 {
                    for _ in 0..<Int(segment[at + length]) {
                        guard value < segment.count, value < at + 17 + 256, code < (1 << length) - 1 else {
                            return false
                        }
                        let entry = UInt16(length << 8) | UInt16(segment[value])
                        let first = code << (16 - length)
                        for slot in first..<(first + (1 << (16 - length))) { table[slot] = entry }
                        code += 1
                        value += 1
                    }
                    code <<= 1
                }
                if kind == 0 { sizes[number] = segment[(at + 17)..<value].max().map(Int.init) ?? 0 }
                at = value
            }
            return true
        }
        largest = sizes
        return valid
    }

    /// Each table of a segment starts with its precision and number. Its 64
    /// values follow, of one byte each or of two at the higher precision.
    /// A decoder multiplies each coefficient by its value, so none is zero.
    private mutating func quantize(_ segment: UnsafeBufferPointer<UInt8>) -> Bool {
        var at = 0
        while at < segment.count {
            let (wide, number) = (Int(segment[at] >> 4), segment[at] & 15)
            guard wide <= 1, number <= 3, segment.count - at >= 65 + 64 * wide else { return false }
            for value in stride(from: at + 1, to: at + 65 + 64 * wide, by: 1 + wide) {
                guard segment[value] != 0 || (wide == 1 && segment[value + 1] != 0) else { return false }
            }
            quantized.insert(number)
            at += 65 + 64 * wide
        }
        return true
    }
}

/// The blocks of one scan: for each of its components the two tables and
/// how many blocks a unit holds, and the number of units.
private struct JPEGScan {
    struct Part {
        let first: Int
        let others: Int
        let blocks: Int
    }
    var parts: [Part] = []
    var units = 0
}

private struct JPEGFrame {
    private struct Component {
        let id: UInt8
        let across: Int
        let down: Int
        let table: UInt8
        var scanned = false
    }
    private let depth: Int
    private let width: Int
    private let height: Int
    private var components: [Component]

    /// The sample precision, the height and width in pixels and the number
    /// of components, then the identifier, the two sampling factors and the
    /// quantization table of each one. A sample of a baseline frame has
    /// eight bits, and one of an `extended` frame eight or twelve. The first
    /// component has one or two samples across and down for one of each
    /// other component, which are the factors that Image I/O decodes.
    init?(_ segment: UnsafeBufferPointer<UInt8>, extended: Bool) {
        guard segment.count >= 6, segment.count == 6 + 3 * Int(segment[5]) else { return nil }
        depth = Int(segment[0])
        guard depth == 8 || (extended && depth == 12) else { return nil }
        height = Int(segment[1]) << 8 | Int(segment[2])
        width = Int(segment[3]) << 8 | Int(segment[4])
        components = (0..<Int(segment[5])).map {
            let sampling = segment[7 + 3 * $0]
            return Component(
                id: segment[6 + 3 * $0], across: Int(sampling >> 4), down: Int(sampling & 15),
                table: segment[8 + 3 * $0])
        }
        guard width > 0, height > 0, let first = components.first, components.count <= 4,
            (1...2).contains(first.across), (1...2).contains(first.down),
            components.dropFirst().allSatisfy({ $0.across == 1 && $0.down == 1 }),
            Set(components.map(\.id)).count == components.count
        else { return nil }
    }

    /// A sequential frame holds each component in one scan.
    var isComplete: Bool { components.allSatisfy(\.scanned) }

    var content: JPEGContent {
        .image(
            width: width, height: height, components: components.count, depth: depth,
            sampling: [components[0].across, components[0].down])
    }

    /// The number of components, then the identifier and the two tables of
    /// each one, and three bytes that a sequential scan leaves at 0, 63 and 0.
    /// The components of a scan come in the order that the frame gives them.
    /// Image I/O reads a strip of a TIFF whose scan names two of them in the
    /// other order with those two colors exchanged, next to strips that keep
    /// theirs. Such a scan is none of this frame.
    /// The quantization table that the frame names for a component has to be
    /// among the `quantized` ones by now. One that follows is too late. The
    /// first coefficient of a block has up to 11 bits where a sample has
    /// eight, and up to 15 where it has twelve. A table whose `largest`
    /// value is more is none for this frame, whichever of its codes occur.
    mutating func scan(
        _ segment: UnsafeBufferPointer<UInt8>, quantized: Set<UInt8>, largest: [Int]
    ) -> JPEGScan? {
        guard let count = segment.first.map(Int.init), segment.count == 4 + 2 * count,
            (1...components.count).contains(count),
            segment[1 + 2 * count] == 0, segment[2 + 2 * count] == 63, segment[3 + 2 * count] == 0
        else { return nil }
        func blocks(_ samples: Int, _ factor: Int) -> Int { (samples + 8 * factor - 1) / (8 * factor) }
        let across = components.map(\.across).max() ?? 1
        let down = components.map(\.down).max() ?? 1
        // A unit holds a block of 8 × 8 samples for each sampling factor of
        // every component, over the area of the largest ones.
        var scan = JPEGScan(units: blocks(width, across) * blocks(height, down))
        // The place in the frame of the component before this one.
        var previous = -1
        for item in 0..<count {
            let tables = segment[2 + 2 * item]
            guard let index = components.firstIndex(where: { $0.id == segment[1 + 2 * item] }),
                index > previous, !components[index].scanned, quantized.contains(components[index].table),
                tables >> 4 <= 3, tables & 15 <= 3, largest[Int(tables >> 4)] <= (depth == 8 ? 11 : 15)
            else { return nil }
            previous = index
            components[index].scanned = true
            let component = components[index]
            var part = component.across * component.down
            if count == 1 {
                // A scan of one component goes through its own blocks.
                let columns = (width * component.across + across - 1) / across
                let rows = (height * component.down + down - 1) / down
                scan.units = blocks(columns, 1) * blocks(rows, 1)
                part = 1
            }
            scan.parts.append(
                JPEGScan.Part(
                    first: Int(tables >> 4) << 16, others: (4 + Int(tables & 15)) << 16, blocks: part))
        }
        return scan
    }
}

private struct JPEGReader {
    let bytes: UnsafePointer<UInt8>
    let count: Int
    var position: Int
    /// Bits of a scan that were read and not used yet, from the top down.
    private var window: UInt64 = 0
    private var bits = 0

    init(bytes: UnsafePointer<UInt8>, count: Int, position: Int) {
        self.bytes = bytes
        self.count = count
        self.position = position
    }

    /// The marker at this place, which any number of 0xFF bytes can precede.
    mutating func marker() -> UInt8? {
        guard position < count, bytes[position] == 0xFF else { return nil }
        while position < count, bytes[position] == 0xFF { position += 1 }
        guard position < count, bytes[position] != 0 else { return nil }
        position += 1
        return bytes[position - 1]
    }

    /// What follows a marker: a length of two bytes that counts itself, and
    /// the segment.
    mutating func segment() -> UnsafeBufferPointer<UInt8>? {
        guard count - position >= 2 else { return nil }
        let length = Int(bytes[position]) << 8 | Int(bytes[position + 1])
        guard length >= 2, length <= count - position else { return nil }
        defer { position += length }
        return UnsafeBufferPointer(start: bytes + position + 2, count: length - 2)
    }

    /// Read whole bytes of a scan, up to the next marker. A zero follows
    /// each 0xFF that is data.
    private mutating func fill() {
        while bits <= 56, position < count {
            let byte = bytes[position]
            if byte == 0xFF {
                guard position + 1 < count, bytes[position + 1] == 0 else { return }
                position += 1
            }
            position += 1
            window |= UInt64(byte) << UInt64(56 - bits)
            bits += 8
        }
    }

    /// The scan has no more bits than its bytes before the next marker.
    private mutating func skip(_ length: Int) -> Bool {
        if bits < length { fill() }
        guard bits >= length else { return false }
        window <<= UInt64(length)
        bits -= length
        return true
    }

    private mutating func symbol(_ table: UnsafePointer<UInt16>) -> Int? {
        if bits < 16 { fill() }
        let entry = Int(table[Int(window >> 48)])
        guard entry != 0, skip(entry >> 8) else { return nil }
        return entry & 0xFF
    }

    /// Only the padding of the last byte is left, and a marker follows.
    private mutating func ended() -> Bool {
        guard bits < 8, count - position >= 2, bytes[position] == 0xFF, bytes[position + 1] != 0 else {
            return false
        }
        (window, bits) = (0, 0)
        return true
    }

    /// Go through the codes of every block of a scan. The code of the first
    /// coefficient is the number of bits that follow it. Each further code
    /// names a run of zero coefficients and the bits of the one after them.
    /// Without such bits it stands for sixteen zeros, or ends the block. The
    /// scan ends with its last block. Restart markers, numbered from 0 to 7
    /// in turn, divide it into intervals of so many units.
    mutating func follow(_ scan: JPEGScan, codes: UnsafePointer<UInt16>, interval: Int) -> Bool {
        (window, bits) = (0, 0)
        var number: UInt8 = 0
        for unit in 0..<scan.units {
            if interval > 0, unit > 0, unit % interval == 0 {
                guard ended(), marker() == 0xD0 | number else { return false }
                number = (number + 1) & 7
            }
            for part in scan.parts {
                for _ in 0..<part.blocks {
                    guard let size = symbol(codes + part.first), skip(size) else { return false }
                    var index = 1
                    while index < 64 {
                        guard let code = symbol(codes + part.others) else { return false }
                        if code & 15 == 0 {
                            guard code >> 4 == 15 else { break }
                            index += 16
                        } else {
                            index += (code >> 4) + 1
                            guard skip(code & 15) else { return false }
                        }
                    }
                    guard index <= 64 else { return false }
                }
            }
        }
        return ended()
    }
}
