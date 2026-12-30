import ImageIO
import XCTest

@testable import G3010Kit

final class LoopbackTests: XCTestCase {
    typealias Fixture = ScanFixtures

    private func serve(_ handle: @escaping @Sendable (BridgeRequest) -> BridgeReply) throws -> URL {
        let server = try LoopbackServer(port: 0, hostname: "pixma.local", handle: handle)
        let stop = Cancellation()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { finished.signal() }
            do { try server.run(until: stop) } catch { XCTFail("Server error \(error)") }
        }
        addTeardownBlock {
            stop.cancel()
            XCTAssertEqual(finished.wait(timeout: .now() + 3), .success)
        }
        return try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
    }

    private func get(_ url: URL, limit: Int = 1_048_576) throws -> HTTPReply {
        try HTTPReceiver(limit: limit).load(URLRequest(url: url), timeout: 3, cancel: Cancellation())
    }

    func testRealHTTPFromESCLThroughWSScanAndBack() throws {
        let sample = try Fixture.sample()
        let device = try serve { request in
            XCTAssertEqual(request.path, "/wsd/scanservice.cgi")
            guard let op = try? Element.parse(request.body)["Body"]?.children.first else {
                return BridgeReply(400)
            }
            let reply: HTTPReply
            switch op.name {
            case "GetScannerElementsRequest": reply = Fixture.reply(.query, Fixture.configuration)
            case "CreateScanJobRequest":
                let params = op["ScanTicket"]?["DocumentParameters"]
                let front = params?["MediaSides"]?["MediaFront"]
                XCTAssertEqual(front?["ColorProcessing"]?.text, "Grayscale8")
                XCTAssertEqual(front?["Resolution"]?["Width"]?.text, "150")
                XCTAssertEqual(front?["ScanRegion"]?["ScanRegionXOffset"]?.text, "17")
                reply = Fixture.reply(.create, Fixture.job)
            case "RetrieveImageRequest":
                XCTAssertEqual(op["JobId"]?.text, "17")
                reply = Fixture.multipart(sample)
            default:
                XCTFail("Unexpected operation \(op.name)")
                return BridgeReply(400)
            }
            return BridgeReply(reply.status, type: reply.contentType, data: reply.data)
        }
        let endpoint = device.appendingPathComponent("wsd/scanservice.cgi")
        let service = ScanService(uuid: UUID()) { settings, cancel in
            let scanner = WSScanner(endpoint: endpoint, transport: LocalHTTP())
            let raw = try scanner.read(settings, cancel: cancel)
            return try ScanImage.convert(raw, settings: settings)
        }
        let bridge = try serve(service.handle)
        let create = bridge.appendingPathComponent("eSCL/ScanJobs")
        var post = URLRequest(url: create)
        post.httpMethod = "POST"
        post.setValue("text/xml", forHTTPHeaderField: "Content-Type")
        post.httpBody = Fixture.post.body
        let job = try HTTPReceiver(limit: 4096).load(post, timeout: 2, cancel: Cancellation())
        XCTAssertEqual(job.status, 201)
        let path = try XCTUnwrap(job.location)
        let page = bridge.appendingPathComponent(path).appendingPathComponent("NextDocument")
        let response = try get(page)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.contentType, "image/png")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(response.data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.colorSpace?.model, .monochrome)
        XCTAssertEqual(try get(page).status, 404)
    }

    func testTransportRejectsRedirectAndOversizedReply() throws {
        let server = try serve { request in
            if request.path == "/redirect" { return BridgeReply(302, location: "/unexpected") }
            if request.path == "/unexpected" { XCTFail("Followed a redirect") }
            return BridgeReply(200, data: Data(repeating: 0, count: 128))
        }
        XCTAssertEqual(try get(server.appendingPathComponent("redirect")).status, 302)
        XCTAssertThrowsError(try get(server, limit: 127))
        XCTAssertEqual(try get(server, limit: 128).data.count, 128)
    }
}
