import Foundation
import UniformTypeIdentifiers
import zlib

/// Image I/O can report a complete image for a file that was cut short, and
/// decode the missing part as black. Each raster type says where it ends.
enum RasterFile {
    static func isWhole(_ bytes: Data, as type: UTType) -> Bool {
        bytes.withUnsafeBytes { file in
            switch type {
            case .jpeg: file.suffix(2).elementsEqual([0xFF, 0xD9])
            case .png: png(file)
            case .tiff: tiff(file)
            default: false
            }
        }
    }

    /// A PNG is its signature and whole chunks through IEND. A chunk holds
    /// its length, type, data and a checksum of the type and data.
    private static func png(_ file: UnsafeRawBufferPointer) -> Bool {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard file.prefix(8).elementsEqual(signature) else { return false }
        func number(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(file[at + $1]) } }
        var offset = 8
        while file.count - offset >= 12 {
            let length = Int(number(offset))
            guard length <= file.count - offset - 12 else { return false }
            let end = offset + 8 + length
            let checked = UnsafeRawBufferPointer(rebasing: file[(offset + 4)..<end])
            let sum = crc32(0, checked.bindMemory(to: UInt8.self).baseAddress, uInt(checked.count))
            guard sum == uLong(number(end)) else { return false }
            if checked.prefix(4).elementsEqual("IEND".utf8) { return end + 4 == file.count }
            offset = end + 4
        }
        return false
    }

    /// A TIFF directory names where its longer values and the strips or tiles
    /// of the image are. All of them have to lie within the file.
    private static func tiff(_ file: UnsafeRawBufferPointer) -> Bool {
        guard file.count >= 8, file[0] == file[1], file[0] == 0x49 || file[0] == 0x4D else { return false }
        let order = file[0] == 0x49 ? [3, 2, 1, 0] : [0, 1, 2, 3]
        func number(_ at: Int, bytes: Int = 4) -> Int? {
            guard at >= 0, at <= file.count - bytes else { return nil }
            return order.filter { $0 < bytes }.reduce(0) { $0 << 8 | Int(file[at + $1]) }
        }
        guard number(2, bytes: 2) == 42, let directory = number(4),
            let count = number(directory, bytes: 2), directory + 6 + 12 * count <= file.count
        else { return false }
        let sizes = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8]
        // Where each strip or tile starts, and how many bytes it holds.
        let strips = (offsets: 273, lengths: 279)
        let tiles = (offsets: 324, lengths: 325)
        var lists: [Int: [Int]] = [:]
        for entry in (0..<count).map({ directory + 2 + 12 * $0 }) {
            guard let tag = number(entry, bytes: 2), let type = number(entry + 2, bytes: 2),
                let values = number(entry + 4)
            else { return false }
            guard let size = sizes[type] else { continue }
            // A value of more than four bytes is stored elsewhere in the file.
            var start = entry + 8
            if values * size > 4 {
                guard let pointer = number(start), values * size <= file.count - pointer else { return false }
                start = pointer
            }
            guard [strips.offsets, strips.lengths, tiles.offsets, tiles.lengths].contains(tag) else {
                continue
            }
            guard type == 3 || type == 4 else { return false }
            lists[tag] = (0..<values).compactMap { number(start + size * $0, bytes: size) }
        }
        let data = lists[strips.offsets] == nil ? tiles : strips
        guard let offsets = lists[data.offsets], let lengths = lists[data.lengths],
            !offsets.isEmpty, offsets.count == lengths.count
        else { return false }
        return zip(offsets, lengths).allSatisfy { $0 <= file.count - $1 }
    }
}
