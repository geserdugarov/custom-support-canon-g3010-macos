import XCTest

@testable import G3010Kit

final class WSScanTests: XCTestCase {
    typealias Fixture = ScanFixtures

    func testRejectMalformedAndUnboundedXML() throws {
        for text in [
            "", "<a><b></a>", "<!DOCTYPE a><a/>", "<a/>\u{0}", "<a/><b/>",
            String(repeating: "<a>", count: 45) + String(repeating: "</a>", count: 45),
            "<a>" + String(repeating: "<b/>", count: 4100) + "</a>",
        ] {
            XCTAssertThrowsError(try Element.parse(Data(text.utf8)))
        }
        XCTAssertThrowsError(try Element.parse(Data(repeating: 32, count: 1_048_577)))
        let parsed = try Element.parse(Data("<q xmlns='urn:test'><a><![CDATA[text]]>&amp;</a></q>".utf8))
        XCTAssertEqual(parsed["a"]?.text, "text&")
    }

    func testBuildTicketFromScannerCapabilities() throws {
        let response = try WSOperation.query.response(Fixture.reply(.query, Fixture.configuration)).0
        let profile = try ScannerProfile(response)
        XCTAssertEqual(profile.resolutions, [150, 300])
        XCTAssertEqual(profile.colors, [.color, .gray])
        XCTAssertThrowsError(try profile.ticket(for: ScanSettings(dpi: 600)))
        let full = try ScanSettings(dpi: 150, color: .gray, format: .tiff, region: Paper.full.region)
        let ticket = try profile.ticket(for: full)
        let xml = WSOperation.create.envelope(to: Fixture.endpoint, body: ticket.xml)
        let root = try Element.parse(xml)
        XCTAssertEqual(root["Header"]?["To"]?.text, Fixture.endpoint.absoluteString)
        XCTAssertEqual(root["Header"]?["Action"]?.text, WSOperation.scan + "/CreateScanJob")
        let job = try root.required("Body").required("CreateScanJobRequest").required("ScanTicket")
        let document = try job.required("DocumentParameters")
        XCTAssertEqual(document["Format"]?.text, "png")
        // One page from the glass, which the scanner has to honor.
        XCTAssertEqual(document["InputSource"]?.text, "Platen")
        XCTAssertEqual(document["InputSource"]?.attributes["w:MustHonor"], "true")
        XCTAssertEqual(document["ImagesToTransfer"]?.text, "1")
        XCTAssertEqual(document["ImagesToTransfer"]?.attributes["w:MustHonor"], "true")
        let front = try document.required("MediaSides").required("MediaFront")
        XCTAssertEqual(front["ColorProcessing"]?.text, "Grayscale8")
        XCTAssertEqual(front["ColorProcessing"]?.attributes["w:MustHonor"], "true")
        // The page is asked for as it lies on the glass, at its own size.
        let scaling = try document.required("Scaling")
        XCTAssertEqual(scaling.attributes["w:MustHonor"], "true")
        XCTAssertEqual(scaling.children.map(\.name), ["ScalingWidth", "ScalingHeight"])
        XCTAssertEqual(scaling.children.map(\.text), ["100", "100"])
        XCTAssertEqual(document["Rotation"]?.text, "0")
        XCTAssertEqual(document["Rotation"]?.attributes["w:MustHonor"], "true")
        XCTAssertEqual(front["Resolution"]?.attributes["w:MustHonor"], "true")
        XCTAssertEqual(front["Resolution"]?["Width"]?.text, "150")
        XCTAssertEqual(front["ScanRegion"]?["ScanRegionHeight"]?.text, "11680")
        XCTAssertEqual(front["ScanRegion"]?["ScanRegionWidth"]?.text, "8500")
        XCTAssertThrowsError(try ScannerProfile(Element.parse(Data("<a/>".utf8))))
    }

    func testJobTokensRemainData() throws {
        let response = try WSOperation.create.response(Fixture.reply(.create, Fixture.job)).0
        let job = try WSJob(response)
        XCTAssertEqual(job.id, 17)
        let data = WSOperation.retrieve.envelope(to: Fixture.endpoint, body: job.retrieval)
        let xml = try Element.parse(data)
        XCTAssertEqual(xml["Body"]?["RetrieveImageRequest"]?["JobToken"]?.text, "token&tag<2")
        XCTAssertFalse(job.cancellation.contains("token"))
        XCTAssertThrowsError(try WSJob(Element.parse(Data("<a><JobId>5</JobId></a>".utf8))))
    }

    func testJobNumberRange() throws {
        func id(_ text: String) throws -> UInt32 {
            try WSJob.id(in: WSOperation.create.response(Fixture.reply(.create, "<JobId>\(text)</JobId>")).0)
        }
        XCTAssertEqual(try id("1"), 1)
        XCTAssertEqual(try id(" 2147483648\n"), 2_147_483_648)
        for text in ["0", "2147483649", "4294967295", "-1", "1.0", "0x11", "", "99999999999999999999"] {
            XCTAssertThrowsError(try id(text), text)
        }
    }

    func testOpaqueJobTokensPreserveDecodedWhitespaceAndSizeLimit() throws {
        func job(_ token: String) throws -> WSJob {
            let body = "<JobId>17</JobId><JobToken>\(token)</JobToken>"
            return try WSJob(WSOperation.create.response(Fixture.reply(.create, body)).0)
        }
        let spaced = try job(" \t<![CDATA[a1&<]]>&#13;\n ")
        let data = WSOperation.retrieve.envelope(to: Fixture.endpoint, body: spaced.retrieval)
        let xml = try Element.parse(data)
        XCTAssertEqual(xml["Body"]?["RetrieveImageRequest"]?["JobToken"]?.content, " \ta1&<\r\n ")
        XCTAssertNoThrow(try job("a" + String(repeating: " ", count: 4095)))
        XCTAssertThrowsError(try job("a" + String(repeating: " ", count: 4096)))
        XCTAssertThrowsError(try job(""))
    }

    func testJobTokensAreEscapedByScalar() throws {
        // A mark that combines with the character before it makes one
        // character of the two: an ampersand or an angle bracket with a
        // stroke through it, or a return with an accent. A search of the
        // text for the plain character does not find it there. A parser
        // reads the scalars, and takes the ampersand for the start of a
        // reference.
        let marked = "abc&\u{338}xyz<\u{338}>\u{301}\r\u{301}&<>\r"
        let escaped = "abc&amp;\u{338}xyz&lt;\u{338}&gt;\u{301}&#13;\u{301}&amp;&lt;&gt;&#13;"
        XCTAssertEqual(Array(marked.xmlText.unicodeScalars), Array(escaped.unicodeScalars))
        // The scanner sends the token with references for those scalars,
        // and gets the same scalars back.
        let sent = "abc&amp;&#x338;xyz&lt;&#x338;&gt;&#x301;&#13;&#x301;&amp;&lt;&gt;&#13;"
        let body = "<JobId>17</JobId><JobToken>\(sent)</JobToken>"
        let job = try WSJob(WSOperation.create.response(Fixture.reply(.create, body)).0)
        let data = WSOperation.retrieve.envelope(to: Fixture.endpoint, body: job.retrieval)
        let token = try XCTUnwrap(Element.parse(data)["Body"]?["RetrieveImageRequest"]?["JobToken"])
        XCTAssertEqual(Array(token.content.unicodeScalars), Array(marked.unicodeScalars))
        XCTAssertTrue(token.children.isEmpty)
    }

    func testBinaryMultipartWithBoundaryLikeBytes() throws {
        let binary = Data([255, 216, 0, 0]) + Data("\r\n--Example42-not-a-boundary".utf8) + Data([255, 217])
        let result = try WSOperation.retrieve.response(Fixture.multipart(binary))
        XCTAssertEqual(try result.1?.resolve(result.0), binary)
        let bad = try WSOperation.retrieve.response(Fixture.multipart(binary, reference: "wrong"))
        XCTAssertThrowsError(try bad.1?.resolve(bad.0))
        let complete = Fixture.multipart(binary)
        XCTAssertThrowsError(try MTOM(complete.data.dropLast(8), type: complete.contentType))
        XCTAssertThrowsError(try MTOM(complete.data, type: "multipart/related"))
    }

    func testPreambleAndPaddedDelimitersAreNoPartOfAPackage() throws {
        // A package can begin with text for readers that know no packages,
        // and a transport can add spaces and tabs to the line of a delimiter.
        // Neither is part of the reply. The image holds a line break and
        // bytes of the padding at both of its ends, which stay its own.
        let binary = Data([13, 10, 32, 255, 216, 0, 255, 217, 32, 9])
        let plain = Fixture.reply(.create, Fixture.job)
        let preambles = [
            "", "This is a multi-part message in MIME format.\r\n", "\r\n", "one\r\n\r\ntwo\r\n",
            // A boundary in a line that holds anything else is no delimiter.
            "--Example42-not\r\n", "--Example42 and more\r\n", "the boundary is --Example42\r\n",
            "\r\n--Example42--not\r\n", "--Example42\n\r\n",
        ]
        for preamble in preambles {
            for padding in ["", " ", "\t", " \t  "] {
                let note = "\(preamble.debugDescription) \(padding.debugDescription)"
                let created = try WSOperation.create.response(
                    Fixture.related(plain, preamble: preamble, padding: padding))
                XCTAssertEqual(try WSJob(created.0).id, 17, note)
                XCTAssertNil(created.1?.image, note)
                let page = try WSOperation.retrieve.response(
                    Fixture.multipart(binary, preamble: preamble, padding: padding))
                XCTAssertEqual(try page.1?.resolve(page.0), binary, note)
                // The package can end with its closing delimiter, and what
                // follows that line is not read either.
                let whole = Fixture.multipart(binary, preamble: preamble, padding: padding)
                for data in [whole.data.dropLast(2), whole.data + Data("epilogue\r\n--Example42\r\n".utf8)] {
                    let parts = try MTOM(data, type: whole.contentType)
                    XCTAssertEqual(parts.image, binary, note)
                }
            }
        }
        // A fault is read behind a preamble like any other reply.
        let busy = Fixture.related(
            Fixture.soap(Fixture.busy, status: 500), preamble: "text\r\n", padding: " ")
        XCTAssertThrowsError(try WSOperation.create.response(busy)) {
            XCTAssertTrue($0 is ScannerBusy, "\($0)")
        }

        // The first delimiter starts a line, and only padding follows a
        // boundary on it. Anything else leaves the package without one.
        let malformed = Problem("Malformed WS-Scan multipart response.")
        for preamble in ["text", "text\r", "text\n", " ", "--"] {
            let reply = Fixture.related(plain, preamble: preamble)
            XCTAssertThrowsError(try MTOM(reply.data, type: reply.contentType), preamble.debugDescription) {
                XCTAssertEqual($0 as? Problem, malformed)
            }
        }
        for padding in ["x", " x", "-", " --", "\r", "\n", "\u{0B}", "\u{A0}"] {
            for reply in [
                Fixture.related(plain, padding: padding), Fixture.multipart(binary, padding: padding),
            ] {
                XCTAssertThrowsError(try MTOM(reply.data, type: reply.contentType), padding.debugDescription)
                {
                    XCTAssertEqual($0 as? Problem, malformed)
                }
            }
        }
        // A preamble that closes the package leaves it without a part.
        let closed = Fixture.related(plain, preamble: "--Example42--\r\n")
        XCTAssertThrowsError(try MTOM(closed.data, type: closed.contentType))
        // A closing delimiter with more in its line is none, so the image
        // goes on behind it.
        let longer = binary + Data("\r\n--Example42--not the end".utf8) + binary
        let result = try WSOperation.retrieve.response(Fixture.multipart(longer, padding: " "))
        XCTAssertEqual(try result.1?.resolve(result.0), longer)
        // A padded delimiter within the image ends it like any other.
        let cut = Fixture.multipart(binary + Data("\r\n--Example42 \r\n\r\nmore".utf8))
        XCTAssertThrowsError(try MTOM(cut.data, type: cut.contentType))
    }

    func testFieldsOfAPartCanGoOnInTheNextLine() throws {
        // A field can be folded: its value goes on in a line that starts
        // with a space or a tab. The line break before that is not part of
        // the value, so such a field says what it says in one line.
        let plain = Fixture.reply(.create, Fixture.job)
        let binary = Data([255, 216, 0, 255, 217])
        for fold in ["\r\n ", "\r\n\t", "\r\n  \t ", " \r\n ", "\r\n \r\n "] {
            let note = fold.debugDescription
            for encoding in ["7bit", "8bit", "Binary"] {
                let created = try WSOperation.create.response(
                    Fixture.related(plain, encoding: fold + encoding))
                XCTAssertEqual(try WSJob(created.0).id, 17, "\(note) \(encoding)")
            }
            // The name of a part is the same on the next line.
            let named = Fixture.related(plain, id: fold + "<control>")
            XCTAssertEqual(try WSJob(WSOperation.create.response(named).0).id, 17, note)
            let page = try WSOperation.retrieve.response(
                Fixture.multipart(
                    binary, control: fold + "<control>", page: fold + "<page@device>", encoding: fold + "7bit"
                ))
            XCTAssertEqual(try page.1?.resolve(page.0), binary, note)
            // A folded field still has to say something that can be read.
            let malformed = Problem("Malformed WS-Scan multipart response.")
            for reply in [
                Fixture.related(plain, encoding: fold + "base64"), Fixture.related(plain, encoding: fold),
                Fixture.related(plain, id: fold), Fixture.related(plain, id: fold + "<>"),
                Fixture.related(plain, id: fold + "<other>"),
                Fixture.multipart(binary, page: fold + "<page@device>", encoding: fold + "quoted-printable"),
            ] {
                XCTAssertThrowsError(try MTOM(reply.data, type: reply.contentType), note) {
                    XCTAssertEqual($0 as? Problem, malformed)
                }
            }
        }
        // The next field starts its own line, and is none of the value.
        let next = Fixture.related(plain, encoding: "\r\n 7bit\r\nContent-Description: base64")
        XCTAssertEqual(try WSJob(WSOperation.create.response(next).0).id, 17)
        // A line break alone does not go on with a field. The line after it
        // is one of its own, and an empty line ends the fields.
        let broken = Fixture.related(plain, encoding: "\r\n7bit")
        XCTAssertThrowsError(try MTOM(broken.data, type: broken.contentType))
        let ended = Fixture.related(plain, encoding: "\r\n\r\n 7bit")
        XCTAssertThrowsError(try MTOM(ended.data, type: ended.contentType))
    }

    func testPartsThatDeclareTheirBytesAsTheyAreNeedNoDecoding() throws {
        // 7bit, 8bit and binary all say that the bytes of a part are the
        // content itself. 7bit is also what a part without the field has.
        let plain = Fixture.reply(.create, Fixture.job)
        for encoding in ["7bit", "7BIT", "8bit", "binary", "Binary"] {
            let created = try WSOperation.create.response(Fixture.related(plain, encoding: encoding))
            XCTAssertEqual(try WSJob(created.0).id, 17, encoding)
            // A fault in such a part is still read, and a busy scanner busy.
            let busy = Fixture.related(Fixture.soap(Fixture.busy, status: 500), encoding: encoding)
            XCTAssertThrowsError(try WSOperation.create.response(busy), encoding) {
                XCTAssertTrue($0 is ScannerBusy, "\($0)")
            }
        }
        // The SOAP part of a page can declare it as well.
        let binary = Data([255, 216, 0, 255, 217])
        let page = try WSOperation.retrieve.response(Fixture.multipart(binary, encoding: "7bit"))
        XCTAssertEqual(try page.1?.resolve(page.0), binary)
        // An encoding that changes the bytes would have to be undone.
        for encoding in ["base64", "quoted-printable", "x-uuencode", "7bit, binary", ""] {
            let encoded = Fixture.related(plain, encoding: encoding)
            XCTAssertThrowsError(try MTOM(encoded.data, type: encoded.contentType), encoding) {
                XCTAssertEqual($0 as? Problem, Problem("Malformed WS-Scan multipart response."))
            }
            let image = Fixture.multipart(binary, encoding: encoding)
            XCTAssertThrowsError(try MTOM(image.data, type: image.contentType), encoding)
        }
    }

    func testMultipartReplyOfTheEnvelopeAloneIsReadLikeAPlainOne() throws {
        // The settings of the scanner and a new job, neither with an image.
        let query = try WSOperation.query.response(
            Fixture.related(Fixture.reply(.query, Fixture.configuration)))
        XCTAssertEqual(try ScannerProfile(query.0).resolutions, [150, 300])
        XCTAssertNotNil(query.1)
        let created = try WSOperation.create.response(Fixture.related(Fixture.reply(.create, Fixture.job)))
        XCTAssertEqual(try WSJob(created.0).id, 17)
        XCTAssertNoThrow(try WSOperation.cancel.response(Fixture.related(Fixture.reply(.cancel, ""))))
        // A fault is still the fault that it names, and a busy scanner busy.
        for status in [200, 500, 503] {
            let busy = Fixture.related(Fixture.soap(Fixture.busy, status: status))
            XCTAssertThrowsError(try WSOperation.create.response(busy), "\(status)") {
                XCTAssertTrue($0 is ScannerBusy, "\($0)")
            }
        }
        let fault = Fixture.busy.replacingOccurrences(of: "ServerErrorNotAcceptingJobs", with: "OtherFault")
        XCTAssertThrowsError(
            try WSOperation.create.response(Fixture.related(Fixture.soap(fault, status: 500)))
        ) {
            XCTAssertEqual($0 as? Problem, Problem("WS-Scan CreateScanJob failed (OtherFault)."))
        }
        // Only the reply that returns a page needs its image.
        let include = """
            <ScanData><x:Include xmlns:x="http://www.w3.org/2004/08/xop/include" href="cid:page%40device"/></ScanData>
            """
        let (response, parts) = try WSOperation.retrieve.response(
            Fixture.related(Fixture.reply(.retrieve, include)))
        XCTAssertThrowsError(try XCTUnwrap(parts).resolve(response)) {
            XCTAssertEqual($0 as? Problem, Problem("Missing WS-Scan image attachment."))
        }
        // The one part is the envelope only where `start` names it, and a
        // package holds at least that part and at most one image.
        let plain = Fixture.reply(.create, Fixture.job)
        let other = Fixture.related(plain, start: "<page@device>")
        XCTAssertThrowsError(try MTOM(other.data, type: other.contentType))
        let whole = Fixture.related(plain)
        XCTAssertNoThrow(try MTOM(whole.data, type: "multipart/related; boundary=Example42"))
        XCTAssertThrowsError(try MTOM(Data("--Example42--\r\n".utf8), type: whole.contentType))
        XCTAssertThrowsError(try MTOM(whole.data.dropLast(4), type: whole.contentType))
        let image = Fixture.multipart(Data([255, 216, 255, 217]))
        // The closing delimiter without its last four bytes opens a third part.
        let third = Data("\r\nContent-ID: <more>\r\n\r\nmore\r\n--Example42--\r\n".utf8)
        XCTAssertNoThrow(try MTOM(image.data, type: image.contentType))
        XCTAssertThrowsError(try MTOM(image.data.dropLast(4) + third, type: image.contentType))
    }

    func testEnvelopeWithoutAContentIDIsTheFirstPartOfAPackageWithoutStart() throws {
        // Without `start` the first part is the SOAP part. Nothing refers to
        // it, so a device can send it without a Content-ID.
        let plain = Fixture.reply(.create, Fixture.job)
        let created = try WSOperation.create.response(Fixture.related(plain, start: nil, id: nil))
        XCTAssertEqual(try WSJob(created.0).id, 17)
        XCTAssertNil(created.1?.image)
        let busy = Fixture.related(Fixture.soap(Fixture.busy, status: 500), start: nil, id: nil)
        XCTAssertThrowsError(try WSOperation.create.response(busy)) { XCTAssertTrue($0 is ScannerBusy) }
        // The image after it is still found by its own Content-ID alone.
        let binary = Data([255, 216, 255, 217])
        let page = try WSOperation.retrieve.response(Fixture.multipart(binary, control: nil, start: nil))
        XCTAssertEqual(try page.1?.resolve(page.0), binary)
        let other = try WSOperation.retrieve.response(
            Fixture.multipart(binary, reference: "wrong", control: nil, start: nil))
        XCTAssertThrowsError(try other.1?.resolve(other.0)) {
            XCTAssertEqual($0 as? Problem, Problem("WS-Scan referenced a missing image."))
        }
        let unnamed: [HTTPReply] = [
            // `start` names a part by its Content-ID, which this one lacks.
            Fixture.related(plain, id: nil), Fixture.multipart(binary, control: nil),
            // It names the image, which leaves the other part without a name.
            Fixture.multipart(binary, control: nil, start: "<page@device>"),
            // The image needs its Content-ID with and without `start`.
            Fixture.multipart(binary, page: nil), Fixture.multipart(binary, start: nil, page: nil),
            Fixture.multipart(binary, control: nil, start: nil, page: nil),
            // A Content-ID that is there names its part.
            Fixture.related(plain, start: nil, id: "<>"), Fixture.related(plain, start: nil, id: ""),
            Fixture.multipart(binary, start: nil, page: "<>"),
        ]
        for (index, reply) in unnamed.enumerated() {
            XCTAssertThrowsError(try MTOM(reply.data, type: reply.contentType), "\(index)") {
                XCTAssertEqual($0 as? Problem, Problem("Malformed WS-Scan multipart response."))
            }
        }
        let bare = Data("--Example42\r\nContent-ID:\r\n\r\n<a/>\r\n--Example42--\r\n".utf8)
        XCTAssertThrowsError(try MTOM(bare, type: "multipart/related; boundary=Example42"))
        // A part with a name is the SOAP part of such a package all the same.
        XCTAssertNoThrow(try MTOM(Fixture.related(plain, start: nil).data, type: busy.contentType))
        XCTAssertNoThrow(
            try WSOperation.retrieve.response(Fixture.multipart(binary, start: nil)).1?.resolve(page.0))
    }

    func testPartWithMoreThanOneContentIDIsMalformed() throws {
        // The image claims the name of the SOAP part and its own. Which one
        // it goes by would depend on the order of the two fields.
        let plain = Fixture.reply(.create, Fixture.job)
        let binary = Data([255, 216, 255, 217])
        let again = "\r\nContent-ID: "
        let twice: [HTTPReply] = [
            Fixture.multipart(binary, page: "<control>" + again + "<page@device>"),
            Fixture.multipart(binary, page: "<page@device>" + again + "<control>"),
            Fixture.multipart(binary, page: "<page@device>" + again + "<other>"),
            // The same name twice is still two of them, in any spelling of
            // the field and on any line of it.
            Fixture.multipart(binary, page: "<page@device>" + again + "<page@device>"),
            Fixture.multipart(binary, page: "<page@device>\r\ncontent-id: <page@device>"),
            Fixture.multipart(binary, page: "<page@device>\r\nCONTENT-ID:\r\n <page@device>"),
            // The SOAP part has one name as well, with and without `start`.
            Fixture.multipart(binary, control: "<control>" + again + "<page@device>"),
            Fixture.multipart(binary, control: "<other>" + again + "<control>"),
            Fixture.multipart(binary, control: "<control>" + again + "<control>", start: nil),
            Fixture.related(plain, id: "<control>" + again + "<control>"),
            Fixture.related(plain, id: "<other>" + again + "<control>"),
            Fixture.related(plain, start: nil, id: "<control>" + again + "<other>"),
        ]
        for (index, reply) in twice.enumerated() {
            XCTAssertThrowsError(try MTOM(reply.data, type: reply.contentType), "\(index)") {
                XCTAssertEqual($0 as? Problem, Problem("Malformed WS-Scan multipart response."))
            }
        }
        // One name with other fields around it is the name of the part.
        let described = "<page@device>\r\nContent-Description: Content-ID: <control>"
        let page = try WSOperation.retrieve.response(Fixture.multipart(binary, page: described))
        XCTAssertEqual(try page.1?.resolve(page.0), binary)
    }

    func testReferenceToTheImageNamesItsSchemeInEitherCase() throws {
        // The scheme of a URI is the same in capitals. The identifier after
        // it is not, and is spelled as the part spells it.
        let binary = Data([255, 216, 255, 217])
        for scheme in ["cid", "CID", "Cid", "cId"] {
            let page = try WSOperation.retrieve.response(Fixture.multipart(binary, scheme: scheme))
            XCTAssertEqual(try page.1?.resolve(page.0), binary, scheme)
            let plain = try WSOperation.retrieve.response(
                Fixture.multipart(binary, reference: "page@device", scheme: scheme))
            XCTAssertEqual(try plain.1?.resolve(plain.0), binary, scheme)
            let capitals = try WSOperation.retrieve.response(
                Fixture.multipart(binary, reference: "PAGE%40DEVICE", scheme: scheme))
            XCTAssertThrowsError(try capitals.1?.resolve(capitals.0), scheme) {
                XCTAssertEqual($0 as? Problem, Problem("WS-Scan referenced a missing image."))
            }
        }
        let named = try WSOperation.retrieve.response(
            Fixture.multipart(binary, reference: "Page%40Device", scheme: "CID", page: "<Page@Device>"))
        XCTAssertEqual(try named.1?.resolve(named.0), binary)
        // Another scheme, or none, names no part of the package.
        for scheme in ["mid", "http", "ci", "cidx", " cid", "urn:cid", ""] {
            let other = try WSOperation.retrieve.response(Fixture.multipart(binary, scheme: scheme))
            XCTAssertThrowsError(try other.1?.resolve(other.0), scheme) {
                XCTAssertEqual($0 as? Problem, Problem("WS-Scan referenced a missing image."))
            }
        }
    }

    func testReferenceToTheImageIsAnIncludeOfXOPInTheScanDataOfWSScan() throws {
        // An element is the one of its vocabulary only in the namespace of
        // that vocabulary. The name alone can be that of anything.
        let binary = Data([255, 216, 255, 217])
        let (scan, xop) = (WSOperation.scan, MTOM.xop)
        XCTAssertEqual(xop, "http://www.w3.org/2004/08/xop/include")
        func page(_ data: String) throws -> Data {
            let reply = try WSOperation.retrieve.response(Fixture.multipart(binary, data: data))
            return try XCTUnwrap(reply.1).resolve(reply.0)
        }
        func include(_ namespace: String?, prefix: String = "x") -> String {
            let declared = namespace.map { " xmlns:\(prefix)=\"\($0)\"" } ?? ""
            let name = namespace == nil ? "Include" : "\(prefix):Include"
            return "<\(name)\(declared) href=\"cid:page%40device\"/>"
        }
        // The prefix is the document's to choose, and so is a default.
        XCTAssertEqual(try page("<ScanData>\(include(xop))</ScanData>"), binary)
        XCTAssertEqual(try page("<ScanData>\(include(xop, prefix: "xop"))</ScanData>"), binary)
        XCTAssertEqual(
            try page("<ScanData><Include xmlns=\"\(xop)\" href=\"cid:page%40device\"/></ScanData>"), binary)
        XCTAssertEqual(
            try page("<w:ScanData xmlns:w=\"\(scan)\">\(include(xop))</w:ScanData>"), binary)
        // An `Include` of another vocabulary, or of the response's own, is
        // no reference to an attachment.
        let others = [
            "urn:other", "http://www.w3.org/2004/08/xop/include/", "http://www.w3.org/2004/08/xop/Include",
            "http://www.w3.org/2001/XInclude", scan,
        ]
        for namespace in others {
            XCTAssertThrowsError(try page("<ScanData>\(include(namespace))</ScanData>"), namespace) {
                XCTAssertEqual($0 as? Problem, Problem("WS-Scan referenced a missing image."))
            }
        }
        XCTAssertThrowsError(try page("<ScanData>\(include(nil))</ScanData>")) {
            XCTAssertEqual($0 as? Problem, Problem("WS-Scan referenced a missing image."))
        }
        // Neither is the reference in a `ScanData` of another vocabulary.
        for namespace in ["urn:other", xop, ""] {
            let data = "<ScanData xmlns=\"\(namespace)\">\(include(xop))</ScanData>"
            XCTAssertThrowsError(try page(data), namespace) {
                XCTAssertEqual($0 as? Problem, Problem("WS-Scan referenced a missing image."))
            }
        }
        // The response still holds one element of each name.
        let twice = "<ScanData>\(include("urn:other", prefix: "o"))\(include(xop))</ScanData>"
        XCTAssertThrowsError(try page(twice)) {
            XCTAssertEqual($0 as? Problem, Problem("Expected one Include element."))
        }
    }

    func testReferenceToTheImageIsAllThatItsScanDataHolds() throws {
        // XOP puts the attachment in the place of the reference, as all
        // that the element around it holds. Data that the response holds
        // there as well, or another element, would be dropped for the
        // attachment without a word.
        let binary = Data([255, 216, 255, 217])
        func page(_ data: String) throws -> Data {
            let reply = try WSOperation.retrieve.response(Fixture.multipart(binary, data: data))
            return try XCTUnwrap(reply.1).resolve(reply.0)
        }
        let include = "<x:Include xmlns:x=\"\(MTOM.xop)\" href=\"cid:page%40device\"/>"
        // Spaces, tabs and line breaks lay a document out, also where a
        // reference stands for them, and a comment is no content.
        for layout in ["", " ", "\n  ", "\t", "\r\n", "&#32;&#9;&#10;&#13;", "<!-- the page -->"] {
            XCTAssertEqual(try page("<ScanData>\(layout)\(include)\(layout)</ScanData>"), binary, layout)
        }
        // Data in the response itself, before or after the reference or
        // marked as it stands, and text that is no such layout.
        let mixed = Problem("WS-Scan returned other content beside the reference to its image.")
        for text in [
            "/9j/2Q==", " /9j/2Q== ", "<![CDATA[/9j/2Q==]]>", "<![CDATA[ ]]>x", "&#160;", "\u{2003}", "0",
        ] {
            for data in ["\(text)\(include)", "\(include)\(text)", "\n\(include)\n\(text)\n"] {
                XCTAssertThrowsError(try page("<ScanData>\(data)</ScanData>"), data) {
                    XCTAssertEqual($0 as? Problem, mixed, data)
                }
            }
        }
        // Another element beside the reference, of this response or not.
        let others = ["<Other/>", "<o:Data xmlns:o=\"urn:other\">/9j/2Q==</o:Data>", "<ScanData/>"]
        for other in others {
            for data in ["\(other)\(include)", "\(include)\(other)"] {
                XCTAssertThrowsError(try page("<ScanData>\(data)</ScanData>"), data) {
                    XCTAssertEqual($0 as? Problem, mixed, data)
                }
            }
        }
    }

    func testFaultsAndUnexpectedReplies() throws {
        for status in [200, 500] {
            XCTAssertThrowsError(try WSOperation.create.response(Fixture.soap(Fixture.busy, status: status)))
            {
                XCTAssertTrue($0 is ScannerBusy)
            }
        }
        // A busy scanner can answer with its status and nothing else, also
        // under the type of a package, which then has no part to read.
        let package = "multipart/related; type=\"application/xop+xml\"; boundary=Example42"
        for type in [package, "multipart/related", "application/soap+xml", "text/html", ""] {
            for body in [Data(), Data("Service Unavailable".utf8), Data("--Example42".utf8)] {
                let busy = HTTPReply(status: 503, contentType: type, data: body)
                for operation in [WSOperation.query, .create, .retrieve, .cancel] {
                    XCTAssertThrowsError(try operation.response(busy), type) {
                        XCTAssertTrue($0 is ScannerBusy, "\($0)")
                    }
                }
            }
            // Any other status with such a body is no reply to go on with.
            for status in [200, 500, 502] {
                let empty = HTTPReply(status: status, contentType: type, data: Data())
                XCTAssertThrowsError(try WSOperation.create.response(empty), "\(status) \(type)") {
                    XCTAssertFalse($0 is ScannerBusy, "\($0)")
                }
            }
        }
        XCTAssertThrowsError(try WSOperation.query.response(Fixture.reply(.create, Fixture.job)))
        XCTAssertThrowsError(try WSOperation.query.response(Fixture.soap("<bad/>")))
    }
}
