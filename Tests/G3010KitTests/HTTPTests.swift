import XCTest

@testable import G3010Kit

final class HTTPTests: XCTestCase {
    private func parse(_ input: String, continued: @escaping () -> Void = {}) throws -> BridgeRequest {
        var iterator = input.utf8.makeIterator()
        var reader = HTTPReader(
            read: { iterator.next().map { Data([$0]) } ?? Data() }, sendContinue: continued)
        return try reader.request(port: 8090, hostname: "pixma.local")
    }

    private let post = "POST /eSCL/ScanJobs HTTP/1.1\r\nHost: pixma.local.:8090\r\n"

    func testFramingAcrossPacketBoundaries() throws {
        let request = try parse(
            post + "Content-Type: text/xml; charset=utf-8\r\nContent-Length: 6\r\n\r\n<job/>")
        XCTAssertEqual(request.body, Data("<job/>".utf8))
        var count = 0
        let chunked = try parse(
            post + "Expect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n"
                + "3\r\n<jo\r\n3\r\nb/>\r\n0\r\n\r\n"
        ) { count += 1 }
        XCTAssertEqual(chunked.body, request.body)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(
            try parse("GET /eSCL/ScannerStatus?test HTTP/1.1\r\nHost: 127.0.0.1:8090\r\n\r\n").path,
            "/eSCL/ScannerStatus")
    }

    func testLimitsMalformedInputAndBrowserOrigins() {
        let cases = [
            ("Content-Length: 131073", 413), ("Content-Length: -1", 400), ("Content-Length: 1", 400),
            ("Content-Length: 0\r\nContent-Length: 0", 400),
            ("Content-Length: 0\r\nTransfer-Encoding: chunked", 400),
            ("Content-Type: text/plain\r\nContent-Length: 0", 415), ("Host: other", 400),
            ("Origin: https://example.org\r\nContent-Length: 0", 403),
            ("Sec-Fetch-Site: cross-site\r\nContent-Length: 0", 403),
        ]
        for (fields, expected) in cases {
            XCTAssertThrowsError(try parse(post + fields + "\r\n\r\n")) {
                XCTAssertEqual(($0 as? BridgeReply)?.status, expected)
            }
        }
        XCTAssertThrowsError(try parse("GET / HTTP/1.1\r\nHost: other.example\r\n\r\n"))
    }
}
