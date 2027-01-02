import Foundation

enum ESCL {
    static let scan = "http://schemas.hp.com/imaging/escl/2011/05/03"
    static let pwg = "http://www.pwg.org/schemas/2010/12/sm"
    static let namespaces = "xmlns:scan=\"\(scan)\" xmlns:pwg=\"\(pwg)\""
    static let invalid = Problem("Unsupported eSCL scan ticket.")

    static func settings(_ data: Data) throws -> ScanSettings {
        let root = try Element.parse(data)
        guard root.name == "ScanSettings", root.namespace == scan else { throw invalid }
        let source = try root.field("InputSource") ?? "Platen"
        let duplex = try root.field("Duplex") ?? "false"
        guard source == "Platen", ["false", "0"].contains(duplex.lowercased()) else { throw invalid }
        let x = try root.number("XResolution", fallback: 300)
        guard ScanSettings.resolutions.contains(x), try root.number("YResolution", fallback: x) == x else {
            throw invalid
        }
        let mode = try root.field("ColorMode") ?? "RGB24"
        let base = try root.field("DocumentFormat")?.lowercased()
        let ext = try root.field("DocumentFormatExt")?.lowercased()
        let mime = ext ?? base ?? "image/jpeg"
        guard base == nil || base == mime || base == "application/octet-stream",
            let color = ScanColor.allCases.first(where: { $0.protocolName == mode }),
            let format = ScanFormat.allCases.first(where: { $0.mime == mime })
        else { throw invalid }

        // The scanner takes one region, wrapped or direct. Both at once are
        // two selections, whichever of them would be scanned.
        guard root["ScanRegions"] == nil || root["ScanRegion"] == nil else { throw invalid }
        let region: ScanRegion
        if root["ScanRegions"] != nil {
            let area = try root.required("ScanRegions").required("ScanRegion")
            region = try rectangle(area, dpi: x)
        } else if root["ScanRegion"] != nil {
            region = try rectangle(root.required("ScanRegion"), dpi: x)
        } else {
            region = Paper.full.region
        }
        return try ScanSettings(dpi: x, color: color, format: format, region: region)
    }

    private static func rectangle(_ area: Element, dpi: Int) throws -> ScanRegion {
        // The units are a name that one prefix can precede, as in
        // `escl:Pixels`. A region that leaves them out is in pixels. Units
        // that are given are read whole. A value that only ends with a
        // name, or that holds none between its colons, is not taken for
        // that name or for no units. The rectangle would then be another
        // part of the bed at 150 and at 600 dpi. A prefix is a name of XML:
        // it starts with a letter or an underscore, and goes on with
        // letters, digits, hyphens, underscores and periods. What starts
        // with a digit, a hyphen or a period is no prefix.
        var scale = dpi
        if let stated = try area.field("ContentRegionUnits") {
            let parts = stated.split(separator: ":", omittingEmptySubsequences: false)
            let prefixed =
                parts.count == 2 && parts[0].first.map { $0.isASCII && ($0.isLetter || $0 == "_") } == true
                && parts[0].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
            guard parts.count == 1 || prefixed else { throw invalid }
            switch parts[parts.count - 1] {
            case "ThreeHundredthsOfInches": scale = 300
            // Image Capture also sends rectangles in pixels at the selected dpi.
            case "Pixels": break
            default: throw invalid
            }
        }
        // The rectangle keeps its own units, so each pixel edge reaches the
        // scanner as it was requested. At 600 dpi an odd edge lies between
        // units of 1/300 inch, and at 150 dpi the last pixel ends beyond the
        // bed's 2551 of them.
        func value(_ name: String, fallback: Int? = nil) throws -> Int {
            let number = try area.number(name, fallback: fallback)
            guard number <= 10_000 else { throw invalid }
            return number
        }
        return try ScanRegion(
            x: value("XOffset", fallback: 0), y: value("YOffset", fallback: 0), width: value("Width"),
            height: value("Height"), unitsPerInch: scale)
    }

    static func capabilities(uuid: UUID) -> String {
        let id = uuid.uuidString.lowercased()
        let bed = Paper.full.region
        let resolutions = ScanSettings.resolutions.map {
            "<scan:DiscreteResolution><scan:XResolution>\($0)</scan:XResolution><scan:YResolution>\($0)</scan:YResolution></scan:DiscreteResolution>"
        }.joined()
        let colors = ScanColor.allCases.map { "<scan:ColorMode>\($0.protocolName)</scan:ColorMode>" }.joined()
        let formats = ScanFormat.allCases.map { "<pwg:DocumentFormat>\($0.mime)</pwg:DocumentFormat>" }
            .joined()
        let intents = ["Preview", "TextAndGraphic", "Photo"].map {
            "<scan:SupportedIntent>\($0)</scan:SupportedIntent>"
        }.joined()
        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <scan:ScannerCapabilities \(namespaces)>
              <pwg:Version>2.0</pwg:Version>
              <pwg:MakeAndModel>\(Printer.model)</pwg:MakeAndModel>
              <pwg:SerialNumber>\(id)</pwg:SerialNumber><scan:UUID>\(id)</scan:UUID>
              <scan:Platen><scan:PlatenInputCaps>
                <scan:MinWidth>1</scan:MinWidth><scan:MinHeight>1</scan:MinHeight>
                <scan:MaxWidth>\(bed.width)</scan:MaxWidth><scan:MaxHeight>\(bed.height)</scan:MaxHeight>
                <scan:MaxPhysicalWidth>\(bed.width)</scan:MaxPhysicalWidth>
                <scan:MaxPhysicalHeight>\(bed.height)</scan:MaxPhysicalHeight>
                <scan:MaxScanRegions>1</scan:MaxScanRegions>
                <scan:SettingProfiles><scan:SettingProfile name="0">
                  <scan:ColorModes>\(colors)</scan:ColorModes>
                  <scan:ColorSpaces><scan:ColorSpace>RGB</scan:ColorSpace></scan:ColorSpaces>
                  <scan:SupportedResolutions><scan:DiscreteResolutions>
                    \(resolutions)
                  </scan:DiscreteResolutions></scan:SupportedResolutions>
                  <scan:DocumentFormats>\(formats)</scan:DocumentFormats>
                </scan:SettingProfile></scan:SettingProfiles>
                <scan:SupportedIntents>\(intents)</scan:SupportedIntents>
              </scan:PlatenInputCaps></scan:Platen>
            </scan:ScannerCapabilities>
            """
    }
}

extension Element {
    fileprivate func field(_ name: String) throws -> String? {
        guard self[name] != nil else { return nil }
        let value = try required(name)
        guard value.children.isEmpty, !value.text.isEmpty, [ESCL.scan, ESCL.pwg].contains(value.namespace)
        else {
            throw ESCL.invalid
        }
        return value.text
    }

    fileprivate func number(_ name: String, fallback: Int? = nil) throws -> Int {
        if self[name] == nil, let fallback { return fallback }
        guard let value = try field(name), value.utf8.allSatisfy({ (48...57).contains($0) }),
            let parsed = Int(value)
        else { throw ESCL.invalid }
        return parsed
    }
}
