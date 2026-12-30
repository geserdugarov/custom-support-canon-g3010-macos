import Foundation

/// WS-Scan carries a SOAP envelope and one image in multipart/related.
/// Delimiters must start a line and the XOP reference must name the image.
struct MTOM {
    let envelope: Data
    let image: Data
    let contentID: String

    init(_ bytes: Data, type: String) throws {
        let parameters = type.split(separator: ";").dropFirst()
        let malformed = Problem("Malformed WS-Scan multipart response.")
        var boundary: String?
        var start: String?
        for part in parameters {
            let parts = part.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(
                in: CharacterSet(charactersIn: "\""))
            switch parts[0].trimmingCharacters(in: .whitespaces).lowercased() {
            case "boundary": boundary = value
            case "start": start = Self.identifier(value)
            default: break
            }
        }
        guard let boundary, (1...128).contains(boundary.utf8.count),
            boundary.utf8.allSatisfy({ (32...126).contains($0) })
        else { throw malformed }

        let separator = Data("--\(boundary)".utf8)
        let divider = Data("\r\n--\(boundary)".utf8)
        let endHeaders = Data("\r\n\r\n".utf8)
        let crlf = Data("\r\n".utf8)
        let final = Data("--".utf8)
        var remaining = bytes[...]
        if remaining.starts(with: crlf) { remaining = remaining.dropFirst(2) }
        guard remaining.starts(with: separator) else { throw malformed }
        remaining = remaining.dropFirst(separator.count)

        var parts: [(id: String, body: Data.SubSequence)] = []
        while !remaining.starts(with: final) {
            guard parts.count < 2, remaining.starts(with: crlf),
                let end = remaining.prefix(16_384).range(of: endHeaders),
                let header = String(data: remaining[..<end.lowerBound], encoding: .utf8)
            else { throw malformed }
            var id: String?
            for line in header.components(separatedBy: "\r\n") {
                let fields = line.split(separator: ":", maxSplits: 1)
                guard fields.count == 2 else { continue }
                let value = fields[1].trimmingCharacters(in: .whitespaces)
                switch fields[0].lowercased() {
                case "content-id": id = Self.identifier(value)
                case "content-transfer-encoding":
                    guard ["binary", "8bit"].contains(value.lowercased()) else { throw malformed }
                default: break
                }
            }
            guard let id, !id.isEmpty else { throw malformed }
            remaining = remaining[end.upperBound...]
            var search = remaining
            while true {
                guard let marker = search.range(of: divider) else { throw malformed }
                let tail = remaining[marker.upperBound...]
                if tail.starts(with: final) || tail.starts(with: crlf) {
                    let body = remaining[..<marker.lowerBound]
                    guard !body.isEmpty else { throw malformed }
                    parts.append((id, body))
                    remaining = tail
                    break
                }
                search = tail
            }
        }
        guard parts.count == 2, parts[0].id != parts[1].id else { throw malformed }
        if start == parts[1].id { parts.swapAt(0, 1) }
        guard start == nil || start == parts[0].id else { throw malformed }
        envelope = parts[0].body
        image = parts[1].body
        contentID = parts[1].id
    }

    func resolve(_ response: Element) throws -> Data {
        let include = try response.required("ScanData").required("Include")
        guard let href = include.attributes["href"], href.hasPrefix("cid:"),
            String(href.dropFirst(4)).removingPercentEncoding == contentID
        else {
            throw Problem("WS-Scan referenced a missing image.")
        }
        return image
    }

    private static func identifier(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t<>"))
    }
}
