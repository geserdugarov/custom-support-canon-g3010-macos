import Darwin
import Foundation

/// Bind before publishing Bonjour, with no wildcard or LAN listener.
final class LoopbackServer: Sendable {
    static let defaultPort: UInt16 = 8090
    let port: UInt16
    private let listener: Int32
    private let hostname: String
    private let handle: @Sendable (BridgeRequest) -> BridgeReply

    init(
        port: UInt16 = defaultPort, hostname: String,
        handle: @escaping @Sendable (BridgeRequest) -> BridgeReply
    ) throws {
        (listener, self.port) = try Self.openListener(port: port)
        self.hostname = hostname
        self.handle = handle
    }

    static func checkAvailable(port: UInt16 = defaultPort) throws {
        let (fd, _) = try openListener(port: port)
        close(fd)
    }

    private static func openListener(port: UInt16) throws -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Problem("Cannot open the loopback socket.") }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 16) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard ready, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw Problem("Cannot listen on 127.0.0.1:\(port). \(message)")
        }
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    deinit { close(listener) }

    func run(until stop: Cancellation, check: () throws -> Void = {}, shutdown: () -> Void = {}) throws {
        let workers = DispatchGroup()
        let slots = DispatchSemaphore(value: 12)
        defer {
            shutdown()
            _ = workers.wait(timeout: .now() + 25)
        }
        var socket = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        while !stop.cancelled {
            try check()
            let result = poll(&socket, 1, 500)
            if result == 0 || (result < 0 && errno == EINTR) { continue }
            guard result > 0, socket.revents & Int16(POLLIN) != 0 else {
                throw Problem("AirScan listener interrupted.")
            }
            let client = accept(listener, nil, nil)
            if client < 0 && [EINTR, EAGAIN, ECONNABORTED].contains(errno) { continue }
            guard client >= 0 else { throw Problem("Cannot accept AirScan connection.") }
            guard slots.wait(timeout: .now()) == .success else {
                close(client)
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async(group: workers) { [self] in
                defer {
                    close(client)
                    slots.signal()
                }
                let connection = Connection(client)
                do {
                    var reader = HTTPReader(read: connection.read) {
                        try connection.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                    }
                    let request = try reader.request(port: port, hostname: hostname)
                    try connection.send(handle(request))
                } catch let error as BridgeReply {
                    try? connection.send(error)
                } catch {
                    // A disconnected local client needs no further response.
                }
            }
        }
    }
}

private struct Connection {
    let fd: Int32
    let deadline = DispatchTime.now() + 12

    init(_ fd: Int32) {
        self.fd = fd
        var flag: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout.size(ofValue: flag)))
    }

    private func ready(_ events: Int32, by end: DispatchTime) throws {
        var socket = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let now = DispatchTime.now()
            guard now < end else { throw Problem("Connection deadline reached.") }
            let ms = (end.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
            let result = poll(&socket, 1, Int32(ms))
            if result < 0 && errno == EINTR { continue }
            guard result > 0, socket.revents & Int16(events) != 0 else { throw Problem("Connection closed.") }
            return
        }
    }

    func read() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            try ready(POLLIN, by: deadline)
            let count = recv(fd, &bytes, bytes.count, MSG_DONTWAIT)
            if count < 0 && [EAGAIN, EINTR].contains(errno) { continue }
            guard count > 0 else { throw Problem("Client disconnected.") }
            return Data(bytes.prefix(count))
        }
    }

    func write(_ data: Data) throws {
        let end = DispatchTime.now() + 20
        try data.withUnsafeBytes { raw in
            guard let pointer = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                try ready(POLLOUT, by: end)
                let count = Darwin.send(fd, pointer.advanced(by: offset), raw.count - offset, MSG_DONTWAIT)
                if count < 0 && [EAGAIN, EINTR].contains(errno) { continue }
                guard count > 0 else { throw Problem("Client disconnected.") }
                offset += count
            }
        }
    }

    func send(_ response: BridgeReply) throws {
        try write(response.headers)
        try write(response.data)
    }
}
