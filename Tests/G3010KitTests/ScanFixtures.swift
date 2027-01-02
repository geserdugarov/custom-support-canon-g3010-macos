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

    /// The header of a part with the given Content-ID, or without one.
    private static func part(_ id: String?, _ field: String) -> Data {
        Data("--Example42\r\n\(id.map { "Content-ID: \($0)\r\n" } ?? "")\(field)\r\n\r\n".utf8)
    }

    /// The fields of a SOAP part, which can say how its bytes are encoded.
    private static func control(_ encoding: String?) -> String {
        "Content-Type: application/xop+xml" + (encoding.map { "\r\nContent-Transfer-Encoding: \($0)" } ?? "")
    }

    /// The `start` parameter of a package that names its SOAP part.
    private static func root(_ start: String?) -> String { start.map { " start=\"\($0)\";" } ?? "" }

    /// The reply as a multipart package of its SOAP part alone, which a
    /// device can send where no image follows. The part has the Content-ID
    /// `id`, and the package names `start` as its SOAP part.
    static func related(
        _ reply: HTTPReply, start: String? = "<control>", id: String? = "<control>", encoding: String? = nil
    ) -> HTTPReply {
        var data = part(id, control(encoding))
        data += reply.data
        data += Data("\r\n--Example42--\r\n".utf8)
        return HTTPReply(
            status: reply.status,
            contentType: "multipart/related; type=\"application/xop+xml\";\(root(start)) boundary=Example42",
            data: data)
    }

    /// A page with its image. The SOAP part has the Content-ID `control`
    /// and the image has `page`, and the package names `start`.
    static func multipart(
        _ image: Data, reference: String = "page%40device", control: String? = "<control>",
        start: String? = "<control>", page: String? = "<page@device>", encoding: String? = nil
    ) -> HTTPReply {
        let include = """
            <ScanData><x:Include xmlns:x="http://www.w3.org/2004/08/xop/include" href="cid:\(reference)"/></ScanData>
            """
        var data = part(control, Self.control(encoding))
        data += reply(.retrieve, include).data
        data += Data("\r\n".utf8) + part(page, "Content-Transfer-Encoding: binary")
        data += image
        data += Data("\r\n--Example42--\r\n".utf8)
        return HTTPReply(
            status: 200, contentType: "multipart/related;\(root(start)) boundary=\"Example42\"", data: data)
    }
}
