import Foundation

/// Only parse the small XML control messages. The image stays binary.
struct Element {
    let name: String
    let namespace: String?
    let attributes: [String: String]
    fileprivate(set) var content = ""
    fileprivate(set) var children: [Element] = []

    var text: String { content.trimmingCharacters(in: .whitespacesAndNewlines) }

    func elements(_ named: String) -> [Element] { children.filter { $0.name == named } }

    subscript(_ name: String) -> Element? {
        children.first { $0.name == name }
    }

    func required(_ name: String) throws -> Element {
        let found = elements(name)
        guard found.count == 1, let value = found.first else {
            throw Problem("Expected one \(name) element.")
        }
        return value
    }

    /// An element that can be left out, but never repeated.
    func optional(_ name: String) throws -> Element? {
        self[name] == nil ? nil : try required(name)
    }

    static func parse(_ data: Data) throws -> Element {
        guard !data.isEmpty, data.count <= 1_048_576, !data.contains(0),
            let string = String(data: data, encoding: .utf8),
            !string.contains("<!DOCTYPE"), !string.contains("<!ENTITY")
        else { throw Problem("Expected a small UTF-8 XML document without a DTD.") }
        let reader = TreeReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        guard parser.parse(), parser.parserError == nil, let root = reader.root, reader.stack.isEmpty else {
            throw Problem("Malformed or excessively complex XML.")
        }
        return root
    }
}

private final class TreeReader: NSObject, XMLParserDelegate {
    var root: Element?
    var stack: [Element] = []
    private var count = 0

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
        qualifiedName: String?, attributes: [String: String]
    ) {
        count += 1
        guard count <= 4096, stack.count < 40, attributes.count <= 64, root == nil else {
            parser.abortParsing()
            return
        }
        stack.append(Element(name: name, namespace: namespaceURI, attributes: attributes))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if !stack.isEmpty { stack[stack.count - 1].content.append(string) }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    func parser(
        _ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?
    ) {
        guard let item = stack.popLast(), item.name == name else {
            parser.abortParsing()
            return
        }
        if stack.isEmpty {
            root = item
        } else {
            stack[stack.count - 1].children.append(item)
        }
    }
}

extension String {
    /// The text as the content of an element. Each scalar is looked at by
    /// itself. A search of the string for a character goes by whole
    /// characters, and a mark that combines with the one before it makes
    /// another character of an ampersand or an angle bracket, which such a
    /// search does not find. A parser still reads it as markup.
    var xmlText: String {
        var text = String.UnicodeScalarView()
        for scalar in unicodeScalars {
            switch scalar {
            case "&": text.append(contentsOf: "&amp;".unicodeScalars)
            case "<": text.append(contentsOf: "&lt;".unicodeScalars)
            case ">": text.append(contentsOf: "&gt;".unicodeScalars)
            case "\r": text.append(contentsOf: "&#13;".unicodeScalars)
            default: text.append(scalar)
            }
        }
        return String(text)
    }
}
