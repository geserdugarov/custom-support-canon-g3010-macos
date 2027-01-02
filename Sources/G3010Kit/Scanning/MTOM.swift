import Foundation

/// WS-Scan carries a SOAP envelope in multipart/related, and the image of a
/// page with it. A reply without a page, like a job, a fault or the settings
/// of the scanner, can come as the envelope alone in the same packaging.
/// A delimiter is a line of its own, and the XOP reference must name the
/// image. Only spaces and tabs can follow the boundary on that line, which a
/// transport is free to add. What comes before the first delimiter is a
/// preamble for readers that know no packages, and is not read. A field of a
/// part can go on in further lines that start with a space or a tab.
/// The envelope is the part that the `start` parameter names. A package
/// without that parameter has it as the first part, which then needs no
/// Content-ID, because nothing refers to it. No part has more than one.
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

        /// What follows a boundary on its line, where that line is a
        /// delimiter: whether two hyphens close the package there, and the
        /// rest of the data from the end of the line on. Spaces and tabs
        /// before that end are padding. The closing delimiter can also be
        /// the last of the data.
        func ending(_ tail: Data.SubSequence) -> (closes: Bool, rest: Data.SubSequence)? {
            let closes = tail.starts(with: final)
            let rest = tail.dropFirst(closes ? 2 : 0).drop { $0 == 0x20 || $0 == 0x09 }
            return rest.starts(with: crlf) || (closes && rest.isEmpty) ? (closes, rest) : nil
        }
        /// The next delimiter in `data` and where the line break before it
        /// begins. A boundary in a line that holds anything else is none.
        /// The `first` delimiter of a package can also start the data.
        func delimiter(
            in data: Data.SubSequence, first: Bool = false
        ) -> (start: Data.Index, closes: Bool, rest: Data.SubSequence)? {
            if first, data.starts(with: separator), let found = ending(data.dropFirst(separator.count)) {
                return (data.startIndex, found.closes, found.rest)
            }
            var search = data
            while let marker = search.range(of: divider) {
                search = data[marker.upperBound...]
                if let found = ending(search) { return (marker.lowerBound, found.closes, found.rest) }
            }
            return nil
        }

        // Everything before the first delimiter is the preamble.
        guard var next = delimiter(in: bytes[...], first: true) else { throw malformed }
        var parts: [(id: String?, body: Data.SubSequence)] = []
        while !next.closes {
            // The fields of a part follow the line of its delimiter.
            let remaining = next.rest
            guard parts.count < 2,
                let end = remaining.prefix(16_384).range(of: endHeaders),
                let header = String(data: remaining[..<end.lowerBound], encoding: .utf8)
            else { throw malformed }
            // A line that starts with a space or a tab goes on with the
            // field before it. The line break between them is no part of
            // the value.
            let unfolded = header.replacingOccurrences(of: "\r\n ", with: " ")
                .replacingOccurrences(of: "\r\n\t", with: "\t")
            var id: String?
            for line in unfolded.components(separatedBy: "\r\n") {
                let fields = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard fields.count == 2 else { continue }
                let value = fields[1].trimmingCharacters(in: .whitespaces)
                switch fields[0].lowercased() {
                case "content-id":
                    // A part has one name. With two of them, the one that
                    // it goes by would depend on the order of its fields.
                    guard id == nil else { throw malformed }
                    id = Self.identifier(value)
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
            let content = remaining[end.upperBound...]
            guard let found = delimiter(in: content), found.start > content.startIndex else {
                throw malformed
            }
            parts.append((id, content[..<found.start]))
            next = found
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

    /// The namespace of the element that stands for an attachment.
    static let xop = "http://www.w3.org/2004/08/xop/include"

    /// Only the reply that returns a page needs the attachment. The place
    /// of the page in it is the `ScanData` of WS-Scan, and what stands for
    /// the attachment there is the `Include` of XOP. An element of either
    /// name from another vocabulary means something else, and refers to
    /// no image. A URI names its scheme in either case. The identifier
    /// after it is spelled as the part spells it. The reference stands for
    /// all that the `ScanData` holds, which XOP puts back in its place. It
    /// is therefore the only element there, and no text stands beside it
    /// but the spaces, tabs and line breaks that lay a document out. Data
    /// that the response holds in that place as well, or another element,
    /// would be dropped for the attachment, and such a reply is no page.
    func resolve(_ response: Element) throws -> Data {
        guard let image, let contentID else { throw Problem("Missing WS-Scan image attachment.") }
        let data = try response.required("ScanData")
        let include = try data.required("Include")
        guard data.children.count == 1,
            data.content.unicodeScalars.allSatisfy(" \t\r\n".unicodeScalars.contains)
        else { throw Problem("WS-Scan returned other content beside the reference to its image.") }
        guard data.namespace == WSOperation.scan, include.namespace == Self.xop,
            let href = include.attributes["href"], href.prefix(4).lowercased() == "cid:",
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
