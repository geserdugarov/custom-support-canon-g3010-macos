import ImageIO
import XCTest

@testable import G3010Kit

extension XCTestCase {
    func serve(_ handle: @escaping @Sendable (BridgeRequest) -> BridgeReply) throws -> URL {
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
}

final class LoopbackTests: XCTestCase {
    typealias Fixture = ScanFixtures

    private func get(_ url: URL, limit: Int = 1_048_576) throws -> HTTPReply {
        try HTTPReceiver(limit: limit).load(URLRequest(url: url), timeout: 3, cancel: Cancellation())
    }

    private func createScanReturning(_ sample: Data) throws -> URL {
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
                let media = params?["InputSize"]?["InputMediaSize"]
                XCTAssertEqual(media?["Width"]?.text, "4017")
                XCTAssertEqual(media?["Height"]?.text, "6023")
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
            return try scanner.read(settings, cancel: cancel).convert()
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
        return bridge.appendingPathComponent(path).appendingPathComponent("NextDocument")
    }

    func testRealHTTPFromESCLThroughWSScanAndBack() throws {
        // The posted crop is 4 × 6 inches at 150 dpi.
        let page = try createScanReturning(Fixture.sample(width: 600, height: 900))
        let response = try get(page)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.contentType, "image/png")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(response.data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.colorSpace?.model, .monochrome)
        XCTAssertEqual(image.width, 600)
        XCTAssertEqual(image.height, 900)
        XCTAssertEqual(try get(page).status, 404)
    }

    func testCompleteMultipartWithTruncatedJPEGAbortsTheJob() throws {
        let jpeg = try ScanImage.convert(Fixture.sample(width: 600, height: 600), settings: Fixture.square)
        let page = try createScanReturning(jpeg.prefix(jpeg.count / 2))
        let response = try get(page)
        XCTAssertEqual(response.status, 409)
        XCTAssertTrue(response.data.isEmpty)
        XCTAssertEqual(try get(page).status, 409)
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

extension LoopbackTests {
    func testCancelReachesDeviceWhileRetrievalIsBlocked() throws {
        let stop = Cancellation()
        let cancelled = DispatchSemaphore(value: 0)
        let retrievalStopped = DispatchSemaphore(value: 0)
        let device = try serve { request in
            guard let op = try? Element.parse(request.body)["Body"]?.children.first else {
                return BridgeReply(400)
            }
            let reply: HTTPReply
            switch op.name {
            case "GetScannerElementsRequest": reply = Fixture.reply(.query, Fixture.configuration)
            case "CreateScanJobRequest": reply = Fixture.reply(.create, Fixture.job)
            case "RetrieveImageRequest":
                stop.cancel()
                XCTAssertEqual(cancelled.wait(timeout: .now() + 4), .success)
                retrievalStopped.signal()
                return BridgeReply(409)
            case "CancelJobRequest":
                XCTAssertEqual(op["JobId"]?.text, "17")
                cancelled.signal()
                reply = Fixture.reply(.cancel, "")
            default:
                XCTFail("Unexpected operation \(op.name)")
                return BridgeReply(400)
            }
            return BridgeReply(reply.status, type: reply.contentType, data: reply.data)
        }
        let scanner = WSScanner(
            endpoint: device.appendingPathComponent("wsd/scanservice.cgi"), transport: LocalHTTP())
        XCTAssertThrowsError(try scanner.read(ScanSettings(), cancel: stop))
        XCTAssertEqual(retrievalStopped.wait(timeout: .now() + 2), .success)
    }

    func testCorruptTransferNeverPublishesAPartialImage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = ScanOutput(url: directory.appendingPathComponent("page.jpeg"))
        let settings = try Fixture.square
        let jpeg = try ScanImage.convert(Fixture.sample(width: 600, height: 600), settings: settings)
        XCTAssertThrowsError(
            try output.write {
                let corrupt = Fixture.multipart(jpeg.prefix(jpeg.count / 2))
                let (response, parts) = try WSOperation.retrieve.response(corrupt)
                let bytes = try XCTUnwrap(parts?.resolve(response))
                return try ScanImage.convert(bytes, settings: settings)
            })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }
}
