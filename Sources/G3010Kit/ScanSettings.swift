import Foundation

enum ScanColor: String, CaseIterable, Sendable {
    case color, gray
    var protocolName: String { self == .gray ? "Grayscale8" : "RGB24" }
}

enum ScanFormat: String, CaseIterable, Sendable {
    case jpeg, png, tiff, pdf

    init?(extension name: String) {
        switch name.lowercased() {
        case "jpg": self = .jpeg
        case "tif": self = .tiff
        default: self.init(rawValue: name.lowercased())
        }
    }

    var mime: String { self == .pdf ? "application/pdf" : "image/" + rawValue }
    var suffix: String { self == .jpeg ? "jpg" : rawValue }
}

enum Paper: String, CaseIterable, Sendable {
    case a4, letter, full

    var region: ScanRegion {
        switch self {
        case .a4: ScanRegion(width: 2480, height: 3508)
        case .letter: ScanRegion(width: 2550, height: 3300)
        case .full: ScanRegion(width: 2551, height: 3508)
        }
    }
}

/// eSCL coordinates are 1/300 inch, independent of the chosen output resolution.
/// A pixel selection keeps the units of its resolution, 1/150 or 1/600 inch.
struct ScanRegion: Equatable, Sendable {
    var x = 0
    var y = 0
    let width: Int
    let height: Int
    var unitsPerInch = 300

    /// The nominal bed in units of the given size. It ends in the middle of
    /// a unit of 1/150 inch, which is a pixel at 150 dpi. A client that rounds
    /// the bed to whole pixels selects that pixel too, and the scanner's own
    /// bed decides whether it is there. A whole pixel more is beyond the bed.
    static func bed(unitsPerInch: Int) -> (width: Int, height: Int) {
        let bed = Paper.full.region
        func units(_ length: Int) -> Int { (length * unitsPerInch + 150) / 300 }
        return (units(bed.width), units(bed.height))
    }

    func validate() throws {
        let (w, h) = Self.bed(unitsPerInch: unitsPerInch)
        guard (1...w).contains(width), (1...h).contains(height),
            (0...(w - width)).contains(x), (0...(h - height)).contains(y)
        else { throw Problem("The requested scan region is outside the flatbed.") }
    }

    /// The bed can end in a narrow strip that is never scanned. A selection
    /// can lose a quarter inch there, or an eighth of a shorter length.
    static func unscanned(of length: Int, unitsPerInch: Int) -> Int { min(unitsPerInch / 4, length / 8) }

    /// The shortest that a selection of `length` can come back as, of which
    /// the ticket asks for `kept`. The selection loses that strip once. What
    /// clipping to the bed took of it is lost already, so only the rest of
    /// the strip can still be missing. All that the ticket asks for is never
    /// too little, and a ticket that rounds to more is measured by itself.
    static func least(of length: Int, kept: Int, unitsPerInch: Int) -> Int {
        let whole = max(kept, length)
        return min(kept, whole - unscanned(of: whole, unitsPerInch: unitsPerInch))
    }

    /// WS-Scan uses thousandths of an inch. Round the edges once and clip
    /// nominal A4/Letter sizes to the device's actual imageable area. A scan
    /// at `dpi` has the pixel in which the nominal bed ends. A selection that
    /// reaches the end of the bed takes that pixel whole, whatever its units
    /// are, and the scanner's own bed decides whether it is there. Without
    /// `dpi` the units of the region are the pixels.
    func wsd(on bed: Platen, dpi: Int? = nil) throws -> ScanRegion {
        try validate()
        func mils(_ n: Int, per units: Int) -> Int { (n * 1000 + units / 2) / units }
        let pixels = dpi ?? unitsPerInch
        let (glass, last) = (Self.bed(unitsPerInch: unitsPerInch), Self.bed(unitsPerInch: pixels))
        func far(_ edge: Int, glass: Int, last: Int) -> Int {
            edge == glass ? mils(last, per: pixels) : mils(edge, per: unitsPerInch)
        }
        let left = mils(x, per: unitsPerInch)
        let top = mils(y, per: unitsPerInch)
        let right = far(x + width, glass: glass.width, last: last.width)
        let bottom = far(y + height, glass: glass.height, last: last.height)
        let w = min(right, bed.width) - left
        let h = min(bottom, bed.height) - top
        // Clipping takes no more of the selection than an unscanned strip
        // would, so most of a region near the edge cannot go missing. The
        // selection ends at the edge that was asked for. What the ticket
        // adds to reach the end of a pixel is not the selection's to lose.
        func kept(from near: Int, to edge: Int, on bed: Int) -> Bool {
            let length = mils(edge, per: unitsPerInch) - near
            return min(length, bed - near) >= length - Self.unscanned(of: length, unitsPerInch: 1000)
        }
        // The platen minimum is the smallest document. That is the input
        // media, which reaches the far edges of the selection.
        guard kept(from: left, to: x + width, on: bed.width), kept(from: top, to: y + height, on: bed.height),
            left + w >= bed.minWidth, top + h >= bed.minHeight
        else {
            throw Problem("The selected area is too small or outside the scanner's usable bed.")
        }
        return ScanRegion(x: left, y: top, width: w, height: h, unitsPerInch: 1000)
    }
}

struct Platen: Equatable, Sendable {
    let width: Int
    let height: Int
    var minWidth = 1
    var minHeight = 1
}

struct ScanSettings: Equatable, Sendable {
    static let resolutions = [150, 300, 600]
    let dpi: Int
    let color: ScanColor
    let format: ScanFormat
    let region: ScanRegion

    init(
        dpi: Int = 300, color: ScanColor = .color, format: ScanFormat = .jpeg,
        region: ScanRegion = Paper.a4.region
    ) throws {
        guard Self.resolutions.contains(dpi) else { throw Problem("Choose 150, 300 or 600 dpi.") }
        try region.validate()
        self.dpi = dpi
        self.color = color
        self.format = format
        self.region = region
    }
}
