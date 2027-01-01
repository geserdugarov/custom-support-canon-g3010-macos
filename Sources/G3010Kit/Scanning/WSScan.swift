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
        let multipart = reply.contentType.lowercased().hasPrefix("multipart/related")
        let parts = multipart ? try MTOM(reply.data, type: reply.contentType) : nil
        let message = parts?.envelope ?? reply.data
        let isSuccess = (200...299).contains(reply.status)
        if reply.status == 503 { throw ScannerBusy() }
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
        guard let value = try UInt32(response.required("JobId").text) else {
            throw Problem("Invalid WS-Scan job number.")
        }
        return value
    }

    static func cancellation(_ id: UInt32) -> String { "<w:JobId>\(id)</w:JobId>" }

    init(_ response: Element) throws {
        id = try Self.id(in: response)
        let token = try response.required("JobToken").content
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

struct WSTicket {
    let xml: String
    let regionInMils: ScanRegion
    let dpi: Int

    func validateResolution(in response: Element) throws {
        // MustHonor covers devices that omit the final parameters. If the
        // scanner reports its settings, verify both axes before retrieval.
        guard response["DocumentFinalParameters"] != nil else { return }
        let resolution = try response.required("DocumentFinalParameters")
            .required("MediaSides").required("MediaFront").required("Resolution")
        let width = try Int(resolution.required("Width").text)
        // WS-Scan defines an omitted Height as equal to Width.
        let height = try resolution["Height"] == nil ? width : Int(resolution.required("Height").text)
        guard width == dpi, height == dpi else {
            throw Problem("The scanner did not honor the requested \(dpi) dpi resolution.")
        }
    }
}

struct ScannerProfile: Equatable {
    static let query = """
        <w:RequestedElements><w:Name>w:ScannerConfiguration</w:Name></w:RequestedElements>
        """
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
        formats = ["jfif", "exif", "png", "tiff-single-uncompressed", "tiff-single-jpeg-tn2"]
            .filter(supported.contains)
        guard !resolutions.isEmpty, !colors.isEmpty, !formats.isEmpty else {
            throw Problem("The scanner offers no compatible flatbed settings.")
        }
    }

    func ticket(for settings: ScanSettings) throws -> WSTicket {
        guard resolutions.contains(settings.dpi), colors.contains(settings.color) else {
            throw Problem("The scanner does not offer the requested resolution or color mode.")
        }
        let r = try settings.region.wsd(on: platen)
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
              <w:Format>\(format)</w:Format><w:ImagesToTransfer>1</w:ImagesToTransfer>
              <w:InputSize><w:InputMediaSize>
                <w:Width>\(r.x + r.width)</w:Width><w:Height>\(r.y + r.height)</w:Height>
              </w:InputMediaSize></w:InputSize>
              <w:InputSource>Platen</w:InputSource>
              <w:MediaSides><w:MediaFront>
                <w:ColorProcessing>\(settings.color.protocolName)</w:ColorProcessing>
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
        return WSTicket(xml: xml, regionInMils: r, dpi: settings.dpi)
    }
}
