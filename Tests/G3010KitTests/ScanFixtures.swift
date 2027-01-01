import Foundation

@testable import G3010Kit

/// A synthetic, smaller-than-A4 device with asymmetric resolution lists.
enum ScanFixtures {
    static let configuration = """
        <ScannerElements><ElementData><ScannerConfiguration>
        <DeviceSettings><FormatsSupported>
          <FormatValue>jfif</FormatValue><FormatValue>png</FormatValue>
        </FormatsSupported></DeviceSettings>
        <Platen>
          <PlatenMaximumSize><Width>8500</Width><Height>11680</Height></PlatenMaximumSize>
          <PlatenMinimumSize><Width>10</Width><Height>10</Height></PlatenMinimumSize>
          <PlatenResolutions>
            <Widths><Width>150</Width><Width>300</Width><Width>600</Width></Widths>
            <Heights><Height>150</Height><Height>300</Height></Heights>
          </PlatenResolutions>
          <PlatenColor><ColorEntry>RGB24</ColorEntry><ColorEntry>Grayscale8</ColorEntry></PlatenColor>
        </Platen>
        </ScannerConfiguration></ElementData></ScannerElements>
        """
    static let job = "<JobId>17</JobId><JobToken>token&amp;tag&lt;2</JobToken>"
    static let busy =
        "<s:Fault><s:Code><s:Subcode><s:Value>scan:ServerErrorNotAcceptingJobs</s:Value></s:Subcode></s:Code></s:Fault>"
    static let endpoint = URL(string: "http://192.168.3.19/wsd/scanservice.cgi")!

    static func soap(_ body: String, status: Int = 200) -> HTTPReply {
        let xml = """
            <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
              <s:Body>\(body)</s:Body>
            </s:Envelope>
            """
        return HTTPReply(status: status, contentType: "application/soap+xml", data: Data(xml.utf8))
    }

    static func reply(_ op: WSOperation, _ body: String) -> HTTPReply {
        let tag = op.rawValue + "Response"
        return soap(
            "<\(tag) xmlns=\"http://schemas.microsoft.com/windows/2006/08/wdp/scan\">\(body)</\(tag)>")
    }

    /// The reply as a multipart package of its SOAP part alone, which a
    /// device can send where no image follows.
    static func related(_ reply: HTTPReply, start: String = "<control>") -> HTTPReply {
        var data = Data(
            "--Example42\r\nContent-ID: <control>\r\nContent-Type: application/xop+xml\r\n\r\n".utf8)
        data += reply.data
        data += Data("\r\n--Example42--\r\n".utf8)
        return HTTPReply(
            status: reply.status,
            contentType:
                "multipart/related; type=\"application/xop+xml\"; start=\"\(start)\"; boundary=Example42",
            data: data)
    }

    static func multipart(_ image: Data, reference: String = "page%40device") -> HTTPReply {
        let include = """
            <ScanData><x:Include xmlns:x="http://www.w3.org/2004/08/xop/include" href="cid:\(reference)"/></ScanData>
            """
        var data = Data(
            "--Example42\r\nContent-ID: <control>\r\nContent-Type: application/xop+xml\r\n\r\n".utf8)
        data += reply(.retrieve, include).data
        data += Data(
            "\r\n--Example42\r\nContent-ID: <page@device>\r\nContent-Transfer-Encoding: binary\r\n\r\n".utf8)
        data += image
        data += Data("\r\n--Example42--\r\n".utf8)
        return HTTPReply(
            status: 200, contentType: "multipart/related; start=\"<control>\"; boundary=\"Example42\"",
            data: data)
    }
}
