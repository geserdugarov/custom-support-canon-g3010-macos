#if IMAGE_CAPTURE_TEST
    import ImageCaptureCore
    import XCTest
    @testable import G3010Kit

    /// Opt-in integration with Apple's device browser in a logged-in Aqua session.
    /// Match only the newly generated synthetic service, never a physical scanner.
    final class ImageCaptureTests: XCTestCase {
        func testImageCapturePreviewsAndScansACrop() throws {
            let uuid = UUID()
            let name = "G3010 Test \(uuid.uuidString.prefix(12))"
            let stop = Cancellation()
            let service = ScanService(uuid: uuid) { settings, _ in
                let units = settings.region.unitsPerInch
                let data = try ScanFixtures.sample(
                    width: settings.region.width * settings.dpi / units,
                    height: settings.region.height * settings.dpi / units)
                if settings.dpi == 300 {
                    XCTAssertEqual(settings.region, ScanRegion(x: 150, y: 150, width: 600, height: 300))
                } else {
                    XCTAssertEqual(settings.dpi, 150)
                    XCTAssertEqual(settings.region.height * 300 / units, 3508)
                }
                return try ScanImage.convert(data, settings: settings)
            }
            let server = try LoopbackServer(
                port: 0, hostname: Publication.hostname(uuid), handle: service.handle)
            let publication = try Publication(uuid: uuid, port: server.port, name: name)
            let result = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                defer { result.signal() }
                do { try server.run(until: stop) } catch { XCTFail("Loopback listener failed: \(error)") }
            }
            defer {
                stop.cancel()
                XCTAssertEqual(result.wait(timeout: .now() + 5), .success)
                withExtendedLifetime(publication) {}
            }
            let browser = ICDeviceBrowser()
            let probe = Probe(name: name)
            browser.delegate = probe
            browser.browsedDeviceTypeMask = try XCTUnwrap(
                ICDeviceTypeMask(
                    rawValue:
                        ICDeviceTypeMask.scanner.rawValue | ICDeviceLocationTypeMask.bonjour.rawValue))
            browser.start()
            defer {
                probe.device?.requestCloseSession()
                browser.stop()
            }
            let deadline = Date().addingTimeInterval(15)
            while !probe.finished && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
                if probe.ready, let scanner = probe.device {
                    probe.ready = false
                    let unit = scanner.selectedFunctionalUnit
                    XCTAssertTrue(unit.canPerformOverviewScan)
                    unit.overviewResolution = 150
                    scanner.requestOverviewScan()
                } else if probe.overviewDone, let scanner = probe.device {
                    probe.overviewDone = false
                    let unit = scanner.selectedFunctionalUnit
                    XCTAssertNotNil(unit.overviewImage)
                    scanner.transferMode = .memoryBased
                    unit.measurementUnit = .inches
                    unit.resolution = 300
                    unit.scanArea = CGRect(x: 0.5, y: 0.5, width: 2, height: 1)
                    scanner.requestScan()
                }
            }
            XCTAssertNotNil(probe.device, "Synthetic scanner not discovered by Image Capture.")
            XCTAssertTrue(probe.finished)
        }
    }

    private final class Probe: NSObject, ICDeviceBrowserDelegate, ICScannerDeviceDelegate {
        let name: String
        var device: ICScannerDevice?
        var finished = false
        var ready = false
        var overviewDone = false
        var receivedData = false
        init(name: String) { self.name = name }
        func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
            guard let scanner = device as? ICScannerDevice, scanner.name == name else { return }
            self.device = scanner
            scanner.delegate = self
            scanner.requestOpenSession()
        }
        func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {}
        func didRemove(_ device: ICDevice) {}
        func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}
        func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
            if let error {
                XCTFail("Opening mock scanner failed: \(error)")
                finished = true
            }
        }
        func deviceDidBecomeReady(_ device: ICDevice) {
            guard let scanner = device as? ICScannerDevice, scanner === self.device else { return }
            XCTAssertEqual(Array(scanner.selectedFunctionalUnit.supportedResolutions), [150, 300, 600])
            ready = true
        }
        func scannerDevice(_ scanner: ICScannerDevice, didCompleteOverviewScanWithError error: Error?) {
            XCTAssertNil(error)
            overviewDone = true
        }
        func scannerDevice(_ scanner: ICScannerDevice, didScanTo data: ICScannerBandData) {
            XCTAssertFalse(data.dataBuffer?.isEmpty ?? true)
            XCTAssertEqual(data.fullImageWidth, 600)
            XCTAssertEqual(data.fullImageHeight, 300)
            receivedData = true
        }
        func scannerDevice(_ scanner: ICScannerDevice, didCompleteScanWithError error: Error?) {
            XCTAssertNil(error)
            XCTAssertTrue(receivedData)
            finished = true
        }
    }
#endif
