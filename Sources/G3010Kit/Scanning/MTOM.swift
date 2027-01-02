import Foundation

/// WS-Scan carries a SOAP envelope in multipart/related, and the image of a
/// page with it. A reply without a page, like a job, a fault or the settings
/// of the scanner, can come as the envelope alone in the same packaging.
/// Delimiters must start a line and the XOP reference must name the image.
/// The envelope is the part that the `start` parameter names. A package
/// without that parameter has it as the first part, which then needs no
/// Content-ID, because nothing refers to it.
struct MTOM {
    let envelope: Data
    /// The attachment and its Content-ID, where the reply has one.
    let image: Data?
    let contentID: String?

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

        var parts: [(id: String?, body: Data.SubSequence)] = []
        while !remaining.starts(with: final) {
            guard parts.count < 2, remaining.starts(with: crlf),
                let end = remaining.prefix(16_384).range(of: endHeaders),
                let header = String(data: remaining[..<end.lowerBound], encoding: .utf8)
            else { throw malformed }
            var id: String?
            for line in header.components(separatedBy: "\r\n") {
                let fields = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard fields.count == 2 else { continue }
                let value = fields[1].trimmingCharacters(in: .whitespaces)
                switch fields[0].lowercased() {
                case "content-id": id = Self.identifier(value)
                case "content-transfer-encoding":
                    // These three leave the bytes of a part as they are, and
                    // 7bit is what a part without the field has. Any other
                    // encoding would have to be undone, which nothing does.
                    guard ["7bit", "8bit", "binary"].contains(value.lowercased()) else { throw malformed }
                default: break
                }
            }
            // A part can do without a Content-ID, but not with an empty one.
            guard id != "" else { throw malformed }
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
        // The envelope is the part that `start` names, and the first one
        // without it. The other part, where there is one, is the image.
        guard let first = parts.first, parts.count == 1 || first.id != parts[1].id else { throw malformed }
        if let start {
            if parts.count == 2, start == parts[1].id { parts.swapAt(0, 1) }
            guard start == parts[0].id else { throw malformed }
        }
        envelope = parts[0].body
        guard parts.count == 2 else {
            image = nil
            contentID = nil
            return
        }
        // The envelope refers to the image by its Content-ID.
        guard let id = parts[1].id else { throw malformed }
        image = parts[1].body
        contentID = id
    }

    /// Only the reply that returns a page needs the attachment.
    func resolve(_ response: Element) throws -> Data {
        guard let image, let contentID else { throw Problem("Missing WS-Scan image attachment.") }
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
