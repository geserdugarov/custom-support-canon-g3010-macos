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
        let units = try area.field("ContentRegionUnits")?.split(separator: ":").last
        let scale: Int
        switch units {
        case "ThreeHundredthsOfInches": scale = 300
        // Image Capture also sends rectangles in pixels at the selected dpi.
        case "Pixels", nil: scale = dpi
        default: throw invalid
        }
        // A pixel is a whole number of 1/300 inch units except at 600 dpi.
        // Keep those pixels, so an odd edge is only rounded for the printer.
        let unit = max(300, scale)
        func value(_ name: String, fallback: Int? = nil) throws -> Int {
            let number = try area.number(name, fallback: fallback)
            guard number <= 10_000 else { throw invalid }
            return number * unit / scale
        }
        // At 150 dpi the bed ends in the middle of a pixel. A client that
        // rounds the bed to whole pixels, as the converter does, selects that
        // pixel too. Clip its outer half. Any more is beyond the bed.
        func length(_ name: String, from offset: Int, bed: Int) throws -> Int {
            let size = try value(name)
            let excess = offset + size - bed * unit / 300
            return excess > 0 && 2 * excess * scale <= unit ? size - excess : size
        }
        let (x, y) = (try value("XOffset", fallback: 0), try value("YOffset", fallback: 0))
        let bed = Paper.full.region
        return try ScanRegion(
            x: x, y: y, width: length("Width", from: x, bed: bed.width),
            height: length("Height", from: y, bed: bed.height), unitsPerInch: unit)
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
