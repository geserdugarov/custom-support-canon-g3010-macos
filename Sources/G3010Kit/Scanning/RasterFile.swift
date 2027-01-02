import Foundation
import UniformTypeIdentifiers
import zlib

/// Image I/O can report a complete image for a file that was cut short, and
/// decode the missing part as black or gray. Each raster type says where it
/// ends, and how much image data its rows need.
enum RasterFile {
    /// What a pixel is made of, as the file itself says: gray alone, with or
    /// without transparency, or colors. Image I/O decodes some gray files
    /// with three channels, so the image that it returns does not tell.
    /// `differences` are the colors of a TIFF whose rows are not compressed
    /// and hold a luminance with two color differences. Image I/O decodes
    /// them to bytes of blue, green and red, in an image that names them
    /// red, green and blue.
    enum Samples: Equatable { case gray, color, differences }

    static func isWhole(_ bytes: Data, as type: UTType) -> Bool { samples(of: bytes, as: type) != nil }

    /// What the pixels of a whole file are made of. None for a file that is
    /// not whole.
    static func samples(of bytes: Data, as type: UTType) -> Samples? {
        contents(of: bytes, as: type)?.samples
    }

    /// What a whole file holds: what its pixels are made of, and the dots
    /// per inch across and down that it states in the JFIF header of a
    /// JPEG, which Image I/O does not always report. None for a file that
    /// is not whole.
    static func contents(of bytes: Data, as type: UTType) -> (samples: Samples, density: [Double])? {
        bytes.withUnsafeBytes { file in
            switch type {
            case .jpeg: jpeg(file)
            case .png: png(file).map { ($0, []) }
            case .tiff: tiff(file).map { ($0, []) }
            default: nil
            }
        }
    }

    /// The converter takes no image with a longer side, so none is inflated
    /// to find that out. The sizes below stay far from overflow.
    private static let side = 1...ScanImage.longestSide

    /// A PNG is its signature and whole chunks through IEND. A chunk holds
    /// its length, type, data and a checksum of the type and data. The first
    /// one is the header, and the IDAT chunks together hold the rows. They
    /// follow each other with no other chunk in between. Image I/O reads the
    /// rows of an IDAT chunk that comes after another chunk as black. The
    /// header gives the color type: 0 for gray and 4 for gray with
    /// transparency. The other types are colors, also those of a table. A
    /// pHYs chunk states the density of the image, and so can the Exif data
    /// of an eXIf chunk. Each is taken once, and ahead of the image data.
    /// Image I/O reads neither of them after the image data, and only the
    /// first of two. A reader that takes the other one goes by a density
    /// that nothing here has seen, so a file that holds one is not accepted.
    private static func png(_ file: UnsafeRawBufferPointer) -> Samples? {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard file.prefix(8).elementsEqual(signature) else { return nil }
        func number(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(file[at + $1]) } }
        var offset = 8
        var lines: [(count: Int, bytes: Int)]?
        var samples = Samples.gray
        var rows: [UnsafeRawBufferPointer] = []
        // Whether a chunk of another type has followed the image data.
        var closed = false
        // The kinds of chunk that state a density, and those that have come.
        let density = ["pHYs", "eXIf"]
        var stated: Set<String> = []
        while file.count - offset >= 12 {
            let length = Int(number(offset))
            guard length <= file.count - offset - 12 else { return nil }
            let end = offset + 8 + length
            let checked = UnsafeRawBufferPointer(rebasing: file[(offset + 4)..<end])
            let sum = crc32(0, checked.bindMemory(to: UInt8.self).baseAddress, uInt(checked.count))
            guard sum == uLong(number(end)) else { return nil }
            let data = UnsafeRawBufferPointer(rebasing: checked.dropFirst(4))
            if offset == 8 {
                guard checked.prefix(4).elementsEqual("IHDR".utf8), let described = scanlines(data) else {
                    return nil
                }
                lines = described
                samples = data[9] == 0 || data[9] == 4 ? .gray : .color
            } else if checked.prefix(4).elementsEqual("IDAT".utf8) {
                guard !closed else { return nil }
                rows.append(data)
            } else if checked.prefix(4).elementsEqual("IEND".utf8) {
                guard end + 4 == file.count, let lines, inflates(rows, to: lines) else { return nil }
                return samples
            } else {
                closed = !rows.isEmpty
                if let kind = density.first(where: { checked.prefix(4).elementsEqual($0.utf8) }) {
                    guard !closed, stated.insert(kind).inserted else { return nil }
                }
            }
            offset = end + 4
        }
        return nil
    }

    /// The scanlines that the rows of a PNG inflate to, from its header:
    /// width, height, bit depth, color type, two methods and the interlacing.
    /// Each scanline starts with a filter byte. An interlaced image is seven
    /// passes over a grid of 8 × 8 pixels, each with scanlines of its own.
    /// The result has, for each pass that holds any, how many there are and
    /// the bytes of one.
    private static func scanlines(_ header: UnsafeRawBufferPointer) -> [(count: Int, bytes: Int)]? {
        guard header.count == 13 else { return nil }
        func number(_ at: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(header[at + $1]) } }
        let (width, height, depth) = (number(0), number(4), Int(header[8]))
        let channels: [UInt8: Int] = [0: 1, 2: 3, 3: 1, 4: 2, 6: 4]
        guard side.contains(width), side.contains(height), [1, 2, 4, 8, 16].contains(depth),
            let samples = channels[header[9]], header[12] <= 1
        else { return nil }
        let passes =
            header[12] == 0
            ? [(0, 0, 1, 1)]
            : [
                (0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2),
                (0, 1, 1, 2),
            ]
        return passes.compactMap { x, y, dx, dy in
            let (columns, rows) = ((width - x + dx - 1) / dx, (height - y + dy - 1) / dy)
            return columns == 0 || rows == 0 ? nil : (rows, 1 + (columns * samples * depth + 7) / 8)
        }
    }

    /// Whether the chunks hold one zlib stream that ends with the last of
    /// them and inflates to the scanlines of `lines`. A stream that lost its
    /// last chunks does not end, and one that ends early lacks rows. A
    /// scanline starts with one of the five filters, numbered from 0. Image
    /// I/O reads the rows after any other number as black.
    private static func inflates(_ chunks: [UnsafeRawBufferPointer], to lines: [(count: Int, bytes: Int)])
        -> Bool
    {
        let size = lines.reduce(0) { $0 + $1.count * $1.bytes }
        // Where the next scanline starts in the inflated bytes, and which
        // one of which pass it is.
        var (next, pass, line) = (0, 0, 0)
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            return false
        }
        defer { inflateEnd(&stream) }
        var output = [UInt8](repeating: 0, count: 1 << 16)
        var status = Z_OK
        for chunk in chunks where !chunk.isEmpty {
            // Nothing follows the end of the stream.
            guard status == Z_OK else { return false }
            stream.next_in = UnsafeMutablePointer(mutating: chunk.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(chunk.count)
            repeat {
                let before = Int(stream.total_out)
                status = output.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                // The input was used up just as the buffer got full.
                if status == Z_BUF_ERROR, stream.avail_in == 0 { status = Z_OK }
                guard status == Z_OK || status == Z_STREAM_END, stream.total_out <= uLong(size) else {
                    return false
                }
                // The buffer holds the bytes from `before` on.
                while next < Int(stream.total_out) {
                    guard output[next - before] <= 4 else { return false }
                    next += lines[pass].bytes
                    line += 1
                    if line == lines[pass].count { (pass, line) = (pass + 1, 0) }
                }
            } while status == Z_OK && (stream.avail_in > 0 || stream.avail_out == 0)
            guard stream.avail_in == 0 else { return false }
        }
        return status == Z_STREAM_END && stream.total_out == uLong(size)
    }

    /// A TIFF directory names where its longer values and the strips or tiles
    /// of the image are. All of them have to lie within the file, and there
    /// have to be as many as the image has. A damaged directory can claim
    /// millions of values for any tag, so none are read before their number
    /// is one that the tag can have: one value, a depth for each sample, or
    /// two sampling factors. The places of the strips or tiles stay in the
    /// file, and only those of the image are read, which its size counts.
    /// The sides of a tile are multiples of 16 pixels, so the largest image
    /// has a known number of them. Image I/O reads no other tile. Rows that
    /// are not compressed have a known size, which each strip or tile has to
    /// hold. A luminance with two color differences can have fewer of those
    /// than pixels, and its strips are smaller by that much. A strip or tile
    /// of JPEG data is a JPEG of its own and is followed like one, through
    /// every block of its rows. Its samples have the eight bits that the
    /// directory gives them, and the sampling factors that go with what the
    /// directory says they stand for. A luminance with two color differences
    /// is those three samples and no other. No ticket asks for another
    /// compression, and nothing here tells how many rows such data holds, so
    /// none is accepted. The directory says what the samples of a pixel stand
    /// for: 0 and 1 are gray, and the other values colors. Image I/O decodes
    /// no TIFF that leaves that out. Each meaning has its number of samples:
    /// one of gray or for a table of colors, three colors, or four inks. A
    /// meaning that is not known here does not tell how many belong to it,
    /// and is not accepted. The gray of 0 counts down from white, which
    /// Image I/O follows only in rows that are not compressed, and only
    /// where that gray is the one sample of a pixel. A strip of JPEG data
    /// with that meaning is not accepted. A pixel can hold one sample more,
    /// which the directory has to name as a transparency: the value 1 where
    /// the colors are already multiplied by it, and 2 where they are not.
    /// Image I/O takes a further sample for a transparency whatever the
    /// directory says of it, also where it is named as data of no such
    /// meaning, the value 0, or not named at all. The page then comes out
    /// as blank paper wherever that sample is low. Of two further samples
    /// it takes the first, and multiplies the colors by it where the
    /// directory names both as other data. It does not read a transparency
    /// that lies in a plane of its own, and beside one it reads a gray that
    /// counts down from white as counting up from black. It calls each of
    /// these pages complete, so none of them is accepted.
    private static func tiff(_ file: UnsafeRawBufferPointer) -> Samples? {
        guard file.count >= 8, file[0] == file[1], file[0] == 0x49 || file[0] == 0x4D else { return nil }
        let order = file[0] == 0x49 ? [3, 2, 1, 0] : [0, 1, 2, 3]
        func number(_ at: Int, bytes: Int = 4) -> Int? {
            guard at >= 0, at <= file.count - bytes else { return nil }
            return order.filter { $0 < bytes }.reduce(0) { $0 << 8 | Int(file[at + $1]) }
        }
        guard number(2, bytes: 2) == 42, let directory = number(4),
            let count = number(directory, bytes: 2), directory + 6 + 12 * count <= file.count
        else { return nil }
        let sizes = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8]
        // The size of the image, of a sample and of a pixel, and the layout.
        let (width, height, bits, compression, samples, planar) = (256, 257, 258, 259, 277, 284)
        // What the samples of a pixel stand for, and how many samples of
        // luminance there are across and down for one of each color difference.
        let (photometric, subsampling) = (262, 530)
        // What each sample stands for that a pixel holds besides its gray or
        // its colors.
        let further = 338
        // Where each strip or tile starts, how many bytes it holds and its size.
        let strips = (offsets: 273, lengths: 279, rows: 278)
        let tiles = (offsets: 324, lengths: 325, width: 322, rows: 323)
        let layout = [
            width, height, bits, compression, samples, planar, photometric, subsampling, further,
            strips.offsets, strips.lengths, strips.rows, tiles.offsets, tiles.lengths, tiles.width,
            tiles.rows,
        ]
        var lists: [Int: [Int]] = [:]
        // Where the directory keeps the places of the strips or tiles, how
        // many it claims and the bytes of one.
        let placed = [strips.offsets, strips.lengths, tiles.offsets, tiles.lengths]
        var places: [Int: (start: Int, count: Int, size: Int)] = [:]
        // A JPEG without a frame, whose tables the strips or tiles share.
        let jpegTables = 347
        var tables: UnsafeRawBufferPointer?
        for entry in (0..<count).map({ directory + 2 + 12 * $0 }) {
            guard let tag = number(entry, bytes: 2), let type = number(entry + 2, bytes: 2),
                let values = number(entry + 4)
            else { return nil }
            guard let size = sizes[type] else { continue }
            // A value of more than four bytes is stored elsewhere in the file.
            var start = entry + 8
            if values * size > 4 {
                guard let pointer = number(start), values * size <= file.count - pointer else { return nil }
                start = pointer
            }
            if tag == jpegTables {
                guard type == 7 else { return nil }
                tables = UnsafeRawBufferPointer(rebasing: file[start..<(start + values)])
            }
            guard layout.contains(tag) else { continue }
            guard type == 3 || type == 4 else { return nil }
            if placed.contains(tag) {
                places[tag] = (start, values, size)
                continue
            }
            // Every other tag holds one number, but for the depths of the
            // samples, of which a pixel has sixteen at most, and the two
            // sampling factors. A directory that gives a tag another number
            // of values is damaged. Image I/O reads no image whose size,
            // compression or layout comes twice. More than one further
            // sample is not accepted, so no more than one is named either.
            let counts = tag == bits ? 1...16 : tag == subsampling ? 2...2 : 1...1
            guard counts.contains(values) else { return nil }
            lists[tag] = (0..<values).compactMap { number(start + size * $0, bytes: size) }
        }
        let tiled = places[strips.offsets] == nil
        guard let offsets = places[tiled ? tiles.offsets : strips.offsets],
            let lengths = places[tiled ? tiles.lengths : strips.lengths],
            offsets.count > 0, offsets.count == lengths.count
        else { return nil }

        // The number of samples is checked before anything gets that size.
        let channels = lists[samples]?.first ?? 1
        guard (1...16).contains(channels) else { return nil }
        var depths = lists[bits] ?? [1]
        if depths.count == 1 { depths = Array(repeating: depths[0], count: channels) }
        guard let columns = lists[width]?.first, let lines = lists[height]?.first,
            side.contains(columns), side.contains(lines),
            depths.count == channels, depths.allSatisfy((1...64).contains)
        else { return nil }
        // Separate planes hold one sample of each pixel, and each has its own
        // strips or tiles.
        let planes = lists[planar]?.first == 2 ? depths : [depths.reduce(0, +)]
        // The pixels across and down one strip or tile, and how many there
        // are in a plane. Only the last strip is shorter. A tile is padded.
        let across = tiled ? lists[tiles.width]?.first ?? 0 : columns
        let down = tiled ? lists[tiles.rows]?.first ?? 0 : min(lists[strips.rows]?.first ?? lines, lines)
        guard side.contains(across), side.contains(down), !tiled || (across % 16 == 0 && down % 16 == 0)
        else { return nil }
        let pieces = (tiled ? (columns + across - 1) / across : 1) * ((lines + down - 1) / down)
        guard lengths.count >= planes.count * pieces else { return nil }
        /// Where one strip or tile of the image starts and how many bytes it
        /// holds, as the directory has them, if those bytes lie within the
        /// file. What a directory lists beyond the image is not read.
        func place(_ index: Int) -> (offset: Int, length: Int)? {
            guard let offset = number(offsets.start + offsets.size * index, bytes: offsets.size),
                let length = number(lengths.start + lengths.size * index, bytes: lengths.size),
                offset <= file.count - length
            else { return nil }
            return (offset, length)
        }
        func rows(_ piece: Int) -> Int { tiled ? down : min(down, lines - piece * down) }
        // The samples that are the gray or the colors of a pixel, for what
        // the directory says they stand for: gray that counts down from
        // white or up from black, red, green and blue, the colors of a
        // table, four inks, a luminance with two color differences, and a
        // lightness with two colors in three notations.
        let colors = [0: 1, 1: 1, 2: 3, 3: 1, 5: 4, 6: 3, 8: 3, 9: 3, 10: 3]
        guard let meaning = lists[photometric]?.first, let own = colors[meaning] else { return nil }
        // Any other sample is one that the directory names, as a
        // transparency. Image I/O reads that one only beside the samples of
        // its pixel, and not beside a gray that counts down from white.
        let named = lists[further] ?? []
        guard channels - own == named.count, named.allSatisfy({ $0 == 1 || $0 == 2 }),
            named.isEmpty || (planes.count == 1 && meaning != 0)
        else { return nil }
        let whole: Bool
        let compressed = lists[compression]?.first ?? 1
        switch compressed {
        case 1:
            // The pixels across and down that share one sample of each
            // color difference. Every other kind of sample comes one for a
            // pixel, whatever the directory gives.
            var block = (across: 1, down: 1)
            if meaning == 6 {
                // A luminance with two color differences, the value 6, has
                // one of each difference for as many pixels as the directory
                // gives, and for two each way where it gives none. The data
                // comes in blocks: the luminance of those pixels, row by
                // row, then the two differences. Image I/O reads only some
                // of these files. It takes the rows of an image as if their
                // pixels were a multiple of four, so the rows of any other
                // width start in the wrong place, also where every pixel has
                // all three samples. It reads most sizes of tile as a blank
                // page. It reads neither a block of four pixels down and
                // fewer across nor, with a plane for each sample, any
                // differences that are fewer than the pixels. With four
                // pixels each way it loses the last block of an odd number
                // across, and an image that is lower than one block stays
                // blank. It calls each of these pages complete.
                let factors = lists[subsampling] ?? [2, 2]
                let read = [[1, 1], [2, 1], [1, 2], [2, 2], [4, 1], [4, 2], [4, 4]]
                guard !tiled, depths == [8, 8, 8], read.contains(factors), lines >= factors[1],
                    planes.count == 1 || factors == [1, 1], columns % (factors == [4, 4] ? 8 : 4) == 0
                else { return nil }
                block = (factors[0], factors[1])
            }
            // Besides the samples of one pixel, a block has the luminance of
            // its other pixels. Its last rows can lie below the strip.
            let extra = (block.across * block.down - 1) * depths[0]
            whole = planes.enumerated().allSatisfy { plane, depth in
                // The bytes of one row of blocks in this plane.
                let row = (across / block.across * (depth + extra) + 7) / 8
                return (0..<pieces).allSatisfy { piece in
                    guard let held = place(plane * pieces + piece) else { return false }
                    return held.length >= (rows(piece) + block.down - 1) / block.down * row
                }
            }
        case 7:
            // The JPEG of a strip or tile has its size and all of its samples.
            // One that is complete with fewer rows still leaves rows missing.
            // A plane for each sample is not read here. Image I/O decodes a
            // strip of deeper samples as black, also where the directory
            // gives the depth that the strip has. A luminance with two
            // color differences, the value 6, is three samples, as it is in
            // rows that are not compressed. Image I/O reads a strip that
            // holds a fourth one beside them as a page without any color,
            // transparent all over, which it calls complete. It decodes no
            // strip of fewer. A gray that counts down from white, the value
            // 0, is one that a JPEG cannot say of itself. Image I/O decodes
            // such a strip as it decodes any gray JPEG, counting up from
            // black, and the page comes out as its negative. Rows that are
            // not compressed it reads as the directory says, where that
            // gray is all that a pixel holds.
            guard planes.count == 1, depths.allSatisfy({ $0 == 8 }), meaning != 6 || channels == 3,
                meaning != 0
            else { return nil }
            // The directory also says how the samples are laid out, which
            // the frame of each JPEG repeats as its sampling factors. Only a
            // luminance with two color differences, the value 6, has more
            // samples than the other components: as many across and down as
            // the directory gives, and two each way where it gives none.
            // Every other kind of sample comes one for one. Image I/O reads a
            // strip whose frame has other factors as black.
            let sampling = meaning == 6 ? lists[subsampling] ?? [2, 2] : [1, 1]
            var shared = JPEGCodes()
            if let tables, shared.follow(tables) != .tables { return nil }
            whole = (0..<pieces).allSatisfy { piece in
                guard let held = place(piece) else { return false }
                let data = file[held.offset..<(held.offset + held.length)]
                // Tables that one JPEG defines for itself are not the next one's.
                var codes = shared
                guard
                    case .image(across, let tall, channels, 8, sampling) = codes.follow(.init(rebasing: data))
                else { return false }
                // Some writers make the last strip as tall as the others. Its
                // rows are all there, and Image I/O reads the ones it needs.
                return tall == rows(piece) || (!tiled && piece == pieces - 1 && tall > rows(piece))
            }
        default: whole = false
        }
        guard whole else { return nil }
        if compressed == 1, meaning == 6 { return .differences }
        return meaning > 1 ? .color : .gray
    }
}
