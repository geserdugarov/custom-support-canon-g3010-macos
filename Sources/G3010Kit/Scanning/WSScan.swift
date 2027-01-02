import Foundation

/// WS-Scan 1.0 and the WS-Addressing dialect used by the Canon LAN service.
enum WSOperation: String {
    case query = "GetScannerElements"
    case create = "CreateScanJob"
    case retrieve = "RetrieveImage"
    case cancel = "CancelJob"

    static let soap = "http://www.w3.org/2003/05/soap-envelope"
    static let addressing = "http://schemas.xmlsoap.org/ws/2004/08/addressing"
    static let scan = "http://schemas.microsoft.com/windows/2006/08/wdp/scan"

    func envelope(to endpoint: URL, body: String) -> Data {
        let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <s:Envelope xmlns:s="\(Self.soap)" xmlns:a="\(Self.addressing)" xmlns:w="\(Self.scan)">
            <s:Header>
              <a:MessageID>urn:uuid:\(UUID().uuidString.lowercased())</a:MessageID>
              <a:To>\(endpoint.absoluteString.xmlText)</a:To>
              <a:ReplyTo><a:Address>\(Self.addressing)/role/anonymous</a:Address></a:ReplyTo>
              <a:Action>\(Self.scan)/\(rawValue)</a:Action>
            </s:Header>
            <s:Body><w:\(rawValue)Request>\(body)</w:\(rawValue)Request></s:Body>
            </s:Envelope>
            """
        return Data(xml.utf8)
    }

    func response(_ reply: HTTPReply) throws -> (Element, MTOM?) {
        // A busy scanner says so with its status alone. What it sends with
        // that can be empty, also where it is announced as a package.
        if reply.status == 503 { throw ScannerBusy() }
        let multipart = reply.contentType.lowercased().hasPrefix("multipart/related")
        let parts = multipart ? try MTOM(reply.data, type: reply.contentType) : nil
        let message = parts?.envelope ?? reply.data
        let isSuccess = (200...299).contains(reply.status)
        guard let root = try? Element.parse(message), root.name == "Envelope",
            root.namespace == Self.soap, let body = try? root.required("Body")
        else {
            throw Problem(
                "\(rawValue) expected a WS-Scan envelope (HTTP \(reply.status)). Check the host and WSD setting."
            )
        }
        if let fault = body["Fault"] {
            let value = fault["Code"]?["Subcode"]?["Value"]?.text ?? "Fault"
            let code = String(value.split(separator: ":").last ?? "Fault")
            if code == "ServerErrorNotAcceptingJobs" || code == "ServerErrorDeviceBusy" {
                throw ScannerBusy()
            }
            let safeCode = code.prefix(80).filter { $0.isASCII && $0.isLetter }
            throw Problem("WS-Scan \(rawValue) failed (\(safeCode)).")
        }
        guard isSuccess else { throw Problem("WS-Scan \(rawValue) returned HTTP \(reply.status).") }
        let response = try body.required(rawValue + "Response")
        guard response.namespace == Self.scan else { throw Problem("Unexpected WS-Scan namespace.") }
        return (response, parts)
    }
}

struct HTTPReply: Sendable {
    let status: Int
    let contentType: String
    let data: Data
    var location: String?
    /// The user whose login service answered, where a bridge names one.
    var loginService: String?
}

struct ScannerBusy: Error, CustomStringConvertible {
    let description = "The scanner is busy. Let the current job finish and try again."
}

struct WSJob: Equatable {
    let id: UInt32
    private let token: String

    /// CancelJob needs only the job number. Read it on its own, so that a
    /// reply with an unusable token still names the job the scanner holds.
    static func id(in response: Element) throws -> UInt32 {
        // WS-Scan numbers its jobs from 1 through 2^31.
        guard let value = try? response.number("JobId"), (1...2_147_483_648).contains(value) else {
            throw Problem("Invalid WS-Scan job number.")
        }
        return UInt32(value)
    }

    static func cancellation(_ id: UInt32) -> String { "<w:JobId>\(id)</w:JobId>" }

    init(_ response: Element) throws {
        id = try Self.id(in: response)
        let token = try response.scalar("JobToken").content
        guard (1...4096).contains(token.utf8.count) else { throw Problem("Invalid WS-Scan job token.") }
        self.token = token
    }

    var cancellation: String { Self.cancellation(id) }

    var retrieval: String {
        """
        <w:DocumentDescription><w:DocumentName>Page</w:DocumentName></w:DocumentDescription>
        \(cancellation)<w:JobToken>\(token.xmlText)</w:JobToken>
        """
    }
}

/// The exact size of the image that the scanner announced with a job.
struct PixelSize: Equatable {
    let width: Int
    let height: Int

    /// WS-Scan asks for the size of the front side in every creation response.
    /// A reply without any image information announces no size to compare.
    /// The converter takes no image that is larger than a page of the bed,
    /// so a job that announces one is not scanned and sent to find that out.
    static func announced(in response: Element) throws -> PixelSize? {
        guard let information = try response.optional("ImageInformation") else { return nil }
        let front = try information.required("MediaFrontImageInfo")
        let size = PixelSize(
            width: try front.number("PixelsPerLine"), height: try front.number("NumberOfLines"))
        guard size.width > 0, size.height > 0 else { throw Problem("Invalid WS-Scan image size.") }
        guard size.width <= ScanImage.widestSide, size.height <= ScanImage.longestSide else {
            throw Problem(
                "The scanner announced an image of \(size.width) × \(size.height) pixels, "
                    + "which is larger than a page of the flatbed.")
        }
        return size
    }
}

struct WSTicket {
    let xml: String
    /// The selection as it was asked for, in its own units.
    let selection: ScanRegion
    /// What the ticket asks for of it, which the device's bed has clipped.
    let regionInMils: ScanRegion
    let bed: Platen
    let dpi: Int
    let color: ScanColor

    /// Verify the settings that the scanner reports before retrieval. The
    /// result is the frame it announced, where the area it reports names
    /// only one. That area is its region, or its input media without one.
    /// The result has the area as well: as the input media where it can be
    /// that, and as the selection where it can be that. The scanner's pixel
    /// grid can move the near edges of either a pixel from where the ticket
    /// has them, and the image starts where they are.
    func validateFinalParameters(in response: Element) throws -> (
        frame: ScanFrame?, media: ScanRegion?, selection: ScanRegion?
    ) {
        // MustHonor covers devices that omit the final parameters.
        guard let final = try response.optional("DocumentFinalParameters") else { return (nil, nil, nil) }
        // The ticket does not insist on its format, so the scanner can choose
        // another. The converter reads the rasters that a ticket asks for,
        // and a page in any other format would be scanned for nothing.
        if final["Format"] != nil, try !ScannerProfile.rasters.contains(final.scalar("Format").text) {
            throw Problem("The scanner chose a file format that is unsupported.")
        }
        // The converter has no geometry for a resized or turned page.
        if let scaling = try final.optional("Scaling") {
            guard try scaling.number("ScalingWidth") == 100, try scaling.number("ScalingHeight") == 100
            else { throw Problem("The scanner scaled the page, which is unsupported.") }
        }
        guard try final.number("Rotation", fallback: 0) == 0 else {
            throw Problem("The scanner rotated the page, which is unsupported.")
        }
        // The ticket asks for one page from the glass, and one image is all
        // that is retrieved. A feeder would draw in pages that nobody asked
        // for. Zero stands for every page of the source, which is one on the
        // glass. Any other number than one is more than one page.
        if final["InputSource"] != nil, try final.scalar("InputSource").text != "Platen" {
            throw Problem("The scanner did not honor the flatbed as the source of the page.")
        }
        guard try final.number("ImagesToTransfer", fallback: 1) <= 1 else {
            throw Problem("The scanner did not honor the request for a single page.")
        }
        let front = try final.required("MediaSides").required("MediaFront")
        let resolution = try front.required("Resolution")
        let width = try resolution.number("Width")
        // WS-Scan defines an omitted Height as equal to Width.
        guard width == dpi, try resolution.number("Height", fallback: width) == dpi else {
            throw Problem("The scanner did not honor the requested \(dpi) dpi resolution.")
        }
        // Gray is made from color after the scan. Nothing restores color.
        let mode = front["ColorProcessing"] == nil ? nil : try front.scalar("ColorProcessing").text
        let usable = color == .gray ? ScanColor.allCases : [color]
        guard mode == nil || usable.contains(where: { $0.protocolName == mode }) else {
            throw Problem("The scanner did not honor the requested \(color.rawValue) mode.")
        }
        // A scanner that cannot fulfill a region reports the one it will use.
        // WS-Scan defines a region that is left out as the whole input media
        // from its origin, so the size of that media is then the area. Media
        // whose size the scanner detects, or leaves out too, names none.
        let used: ScanRegion
        if let area = try front.optional("ScanRegion") {
            used = try ScanRegion(
                x: area.number("ScanRegionXOffset", fallback: 0),
                y: area.number("ScanRegionYOffset", fallback: 0),
                width: area.number("ScanRegionWidth"), height: area.number("ScanRegionHeight"),
                unitsPerInch: 1000)
        } else if let input = try final.optional("InputSize")?.optional("InputMediaSize") {
            used = try ScanRegion(
                width: input.number("Width"), height: input.number("Height"), unitsPerInch: 1000)
        } else {
            return (nil, nil, nil)
        }
        // An area without a width or a height holds no page. The pixel that
        // an edge can move by would otherwise allow it for a selection that
        // is itself no wider than that.
        guard used.width > 0, used.height > 0 else {
            throw Problem("The scanner changed the requested scan area.")
        }
        // The scanner's own pixel grid can move an edge by one pixel.
        let pixel = 1000 / dpi
        func spans(_ offset: Int, _ length: Int, from origin: Int, _ size: Int, short: Int = 0) -> Bool {
            abs(offset - origin) <= pixel && ((size - short - pixel)...(size + pixel)).contains(length)
        }
        // The reply is the selection, which like its image can end before an
        // unscanned strip, or the whole input media around it, which the
        // converter crops. Any other area is another part of the page. The
        // strip is allowed once, for the length that was asked for. What
        // clipping to the bed took of that counts as lost already.
        let r = regionInMils
        func strip(_ size: Int, of asked: Int) -> Int {
            let length = (asked * 1000 + selection.unitsPerInch / 2) / selection.unitsPerInch
            return size - ScanRegion.least(of: length, kept: size, unitsPerInch: r.unitsPerInch)
        }
        let kept =
            spans(used.x, used.width, from: r.x, r.width, short: strip(r.width, of: selection.width))
            && spans(used.y, used.height, from: r.y, r.height, short: strip(r.height, of: selection.height))
        let media =
            spans(used.x, used.width, from: 0, r.x + r.width)
            && spans(used.y, used.height, from: 0, r.y + r.height)
        guard kept || media else { throw Problem("The scanner changed the requested scan area.") }
        // A selection within a pixel of the bed's origin is both. The size
        // of the image then has to tell them apart.
        return (kept == media ? nil : kept ? .selection : .media, media ? used : nil, kept ? used : nil)
    }
}

extension Element {
    /// One WS-Scan element that holds a single value and no markup.
    fileprivate func scalar(_ name: String) throws -> Element {
        let item = try required(name)
        guard item.namespace == WSOperation.scan, item.children.isEmpty else {
            throw Problem("Unexpected WS-Scan \(name) element.")
        }
        return item
    }

    fileprivate func number(_ name: String, fallback: Int? = nil) throws -> Int {
        if self[name] == nil, let fallback { return fallback }
        let text = try scalar(name).text
        guard text.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(text) else {
            throw Problem("Invalid WS-Scan \(name) value.")
        }
        return value
    }
}

struct ScannerProfile: Equatable {
    static let query = """
        <w:RequestedElements><w:Name>w:ScannerConfiguration</w:Name></w:RequestedElements>
        """
    /// The WS-Scan formats of one page that the converter reads, in the
    /// order in which a ticket prefers them.
    static let rasters = ["jfif", "exif", "png", "tiff-single-uncompressed", "tiff-single-jpeg-tn2"]
    let platen: Platen
    let resolutions: [Int]
    let colors: [ScanColor]
    let formats: [String]

    init(_ response: Element) throws {
        let elements = try response.required("ScannerElements")
        guard let config = elements.elements("ElementData").compactMap({ $0["ScannerConfiguration"] }).first
        else { throw Problem("Scanner configuration unavailable.") }
        let glass = try config.required("Platen")
        let max = try glass.required("PlatenMaximumSize")
        let min = glass["PlatenMinimumSize"]
        func measurement(_ node: Element?, _ axis: String, fallback: Int = 0) throws -> Int {
            let value = node?[axis].flatMap { Int($0.text) } ?? fallback
            guard (1...20_000).contains(value) else { throw Problem("Invalid flatbed dimensions.") }
            return value
        }
        platen = try Platen(
            width: measurement(max, "Width"), height: measurement(max, "Height"),
            minWidth: measurement(min, "Width", fallback: 1),
            minHeight: measurement(min, "Height", fallback: 1))
        guard platen.minWidth <= platen.width, platen.minHeight <= platen.height else {
            throw Problem("Inconsistent flatbed limits.")
        }
        let dpi = try glass.required("PlatenResolutions")
        let xs = try dpi.required("Widths").elements("Width").compactMap { Int($0.text) }
        let ys = try dpi.required("Heights").elements("Height").compactMap { Int($0.text) }
        resolutions = ScanSettings.resolutions.filter { xs.contains($0) && ys.contains($0) }
        let modes = try glass.required("PlatenColor").elements("ColorEntry").map(\.text)
        colors = ScanColor.allCases.filter { modes.contains($0.protocolName) }
        let supported = try config.required("DeviceSettings").required("FormatsSupported")
            .elements("FormatValue").map(\.text)
        formats = Self.rasters.filter(supported.contains)
        guard !resolutions.isEmpty, !colors.isEmpty, !formats.isEmpty else {
            throw Problem("The scanner offers no compatible flatbed settings.")
        }
    }

    func ticket(for settings: ScanSettings) throws -> WSTicket {
        guard resolutions.contains(settings.dpi), colors.contains(settings.color) else {
            throw Problem("The scanner does not offer the requested resolution or color mode.")
        }
        let r = try settings.region.wsd(on: platen, dpi: settings.dpi)
        // WS-Scan requires the input media to cover the far edges of a
        // nonzero crop, even though only the selected rectangle is returned.
        let lossless = formats.first { $0 == "png" || $0 == "tiff-single-uncompressed" }
        let format = settings.format == .jpeg ? formats[0] : lossless ?? formats[0]
        let xml = """
            <w:ScanTicket>
            <w:JobDescription>
              <w:JobName>Flatbed</w:JobName>
              <w:JobOriginatingUserName>G3010</w:JobOriginatingUserName>
              <w:JobInformation>Single page</w:JobInformation>
            </w:JobDescription>
            <w:DocumentParameters>
              <w:Format>\(format)</w:Format>
              <w:ImagesToTransfer w:MustHonor="true">1</w:ImagesToTransfer>
              <w:InputSize><w:InputMediaSize>
                <w:Width>\(r.x + r.width)</w:Width><w:Height>\(r.y + r.height)</w:Height>
              </w:InputMediaSize></w:InputSize>
              <w:InputSource w:MustHonor="true">Platen</w:InputSource>
              <w:Scaling w:MustHonor="true">
                <w:ScalingWidth>100</w:ScalingWidth><w:ScalingHeight>100</w:ScalingHeight>
              </w:Scaling>
              <w:Rotation w:MustHonor="true">0</w:Rotation>
              <w:MediaSides><w:MediaFront>
                <w:ColorProcessing w:MustHonor="true">\(settings.color.protocolName)</w:ColorProcessing>
                <w:Resolution w:MustHonor="true">
                  <w:Width>\(settings.dpi)</w:Width><w:Height>\(settings.dpi)</w:Height>
                </w:Resolution>
                <w:ScanRegion>
                  <w:ScanRegionXOffset>\(r.x)</w:ScanRegionXOffset>
                  <w:ScanRegionYOffset>\(r.y)</w:ScanRegionYOffset>
                  <w:ScanRegionWidth>\(r.width)</w:ScanRegionWidth>
                  <w:ScanRegionHeight>\(r.height)</w:ScanRegionHeight>
                </w:ScanRegion>
              </w:MediaFront></w:MediaSides>
            </w:DocumentParameters>
            </w:ScanTicket>
            """
        return WSTicket(
            xml: xml, selection: settings.region, regionInMils: r, bed: platen, dpi: settings.dpi,
            color: settings.color)
    }
}
