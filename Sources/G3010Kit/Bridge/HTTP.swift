import Foundation

/// One HTTP request per loopback connection. The reader can split a header
/// or a chunk at any byte. Only the eSCL verbs and origin-form paths are used.
struct HTTPReader {
    private static let maxBody = 128 * 1024
    private var buffer = Data()
    private let read: () throws -> Data
    private let sendContinue: () throws -> Void

    init(read: @escaping () throws -> Data, sendContinue: @escaping () throws -> Void) {
        self.read = read
        self.sendContinue = sendContinue
    }

    mutating func request(port: UInt16, hostname: String) throws -> BridgeRequest {
        let header = try through("\r\n\r\n", limit: 16_384)
        var lines = header.components(separatedBy: "\r\n").makeIterator()
        let first = lines.next()?.components(separatedBy: " ") ?? []
        guard first.count == 3, ["GET", "POST", "DELETE"].contains(first[0]),
            first[1].first == "/", ["HTTP/1.0", "HTTP/1.1"].contains(first[2])
        else { throw BridgeReply(400) }
        var fields: [String: String] = [:]
        while let line = lines.next() {
            guard let colon = line.firstIndex(of: ":") else { throw BridgeReply(400) }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, !name.contains(where: \.isWhitespace), fields[name] == nil
            else { throw BridgeReply(400) }
            fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        let hosts = ["127.0.0.1", "localhost", hostname, hostname + "."]
        guard let host = fields["host"]?.lowercased(),
            hosts.contains(where: { host == $0 || host == "\($0):\(port)" }),
            fields["origin"] == nil, fields["sec-fetch-site"] == nil, fields["referer"] == nil
        else { throw BridgeReply(403) }
        let path = String(first[1].prefix { $0 != "?" })
        let encoding = fields["transfer-encoding"]?.lowercased()
        let length = fields["content-length"]
        if first[0] != "POST" {
            guard encoding == nil, length == nil || length == "0" else { throw BridgeReply(400) }
            return BridgeRequest(method: first[0], path: path)
        }
        if let type = fields["content-type"]?.lowercased().prefix(while: { $0 != ";" }),
            !["application/xml", "text/xml", "application/soap+xml"].contains(
                type.trimmingCharacters(in: .whitespaces))
        {
            throw BridgeReply(415)
        }
        guard (encoding == nil) != (length == nil), encoding == nil || encoding == "chunked" else {
            throw BridgeReply(400)
        }
        if let expect = fields["expect"] {
            guard expect.lowercased() == "100-continue" else { throw BridgeReply(417) }
            try sendContinue()
        }
        let body: Data
        if let length {
            guard length.utf8.allSatisfy({ (48...57).contains($0) }), let count = Int(length)
            else { throw BridgeReply(400) }
            guard count <= Self.maxBody else { throw BridgeReply(413) }
            body = try take(count)
        } else {
            body = try chunks()
        }
        return BridgeRequest(method: first[0], path: path, body: body)
    }

    private mutating func more() throws {
        let bytes = try read()
        guard !bytes.isEmpty else { throw BridgeReply(400) }
        buffer.append(bytes)
    }

    private mutating func take(_ count: Int) throws -> Data {
        while buffer.count < count { try more() }
        defer { buffer = buffer.dropFirst(count) }
        return buffer.prefix(count)
    }

    private mutating func through(_ token: String, limit: Int) throws -> String {
        let delimiter = Data(token.utf8)
        while true {
            if let end = buffer.prefix(limit).range(of: delimiter) {
                let field = buffer[..<end.lowerBound]
                guard let text = String(data: field, encoding: .ascii), !field.contains(0) else {
                    throw BridgeReply(400)
                }
                buffer = buffer[end.upperBound...]
                return text
            }
            guard buffer.count < limit else { throw BridgeReply(413) }
            try more()
        }
    }

    private mutating func chunks() throws -> Data {
        var bytes = Data()
        for _ in 0..<1024 {
            let line = try through("\r\n", limit: 96)
            let hex = line.prefix { $0 != ";" }
            guard hex.allSatisfy(\.isHexDigit), let count = Int(hex, radix: 16) else {
                throw BridgeReply(400)
            }
            guard count <= Self.maxBody - bytes.count else { throw BridgeReply(413) }
            bytes += try take(count)
            guard try take(2) == Data("\r\n".utf8) else { throw BridgeReply(400) }
            if count == 0 { return bytes }
        }
        throw BridgeReply(413)
    }
}

extension BridgeReply {
    /// The field in which the login service names the user that it runs for.
    static let loginServiceField = "G3010-Login-Service"

    var headers: Data {
        let reason =
            [
                200: "OK", 201: "Created", 400: "Bad Request", 403: "Forbidden", 404: "Not Found",
                409: "Conflict", 413: "Payload Too Large", 415: "Unsupported Media Type",
                417: "Expectation Failed", 503: "Service Unavailable",
            ][status] ?? "Error"
        var lines = [
            "HTTP/1.1 \(status) \(reason)", "Connection: close", "Cache-Control: no-store",
            "X-Content-Type-Options: nosniff", "Content-Length: \(data.count)",
        ]
        if let location { lines.append("Location: \(location)") }
        if let contentType { lines.append("Content-Type: \(contentType)") }
        if let loginService { lines.append("\(Self.loginServiceField): \(loginService)") }
        if status == 503 { lines.append("Retry-After: 2") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }
}
