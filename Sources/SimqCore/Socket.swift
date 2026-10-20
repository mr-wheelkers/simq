import Darwin
import Foundation

public enum SocketError: Error, CustomStringConvertible {
    case pathTooLong(String)
    case sys(String, Int32)
    case closed

    public var description: String {
        switch self {
        case .pathTooLong(let p): return "socket path too long (max 103 bytes): \(p); set SIMQ_SOCKET"
        case .sys(let what, let err): return "\(what): \(String(cString: strerror(err)))"
        case .closed: return "connection closed"
        }
    }
}

private func makeAddress(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count < capacity else { throw SocketError.pathTooLong(path) }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    return addr
}

private func writeAll(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                throw SocketError.sys("write", errno)
            }
            offset += n
        }
    }
}

private func readLine(_ fd: Int32, limit: Int = 64 << 20) throws -> Data {
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = Darwin.read(fd, &chunk, chunk.count)
        if n < 0 {
            if errno == EINTR { continue }
            throw SocketError.sys("read", errno)
        }
        if n == 0 { if buffer.isEmpty { throw SocketError.closed }; return buffer }
        if let nl = chunk[0..<n].firstIndex(of: 10) {
            buffer.append(contentsOf: chunk[0..<nl])
            return buffer
        }
        buffer.append(contentsOf: chunk[0..<n])
        if buffer.count > limit { throw SocketError.sys("read (message too large)", EMSGSIZE) }
    }
}

private func setTimeout(_ fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

/// Listens on a Unix socket and answers each connection's single request on a concurrent queue.
public final class SocketServer {
    public let path: String
    private var fd: Int32 = -1
    private var stopped = false
    private let handler: (BrokerRequest) -> BrokerResponse
    private let queue = DispatchQueue(label: "simq.server", attributes: .concurrent)

    public init(path: String, handler: @escaping (BrokerRequest) -> BrokerResponse) {
        self.path = path
        self.handler = handler
    }

    public func start() throws {
        var addr = try makeAddress(path)
        // A stale socket file from a crashed broker: remove it only if nobody answers on it.
        if FileManager.default.fileExists(atPath: path) {
            if (try? BrokerClient(socketPath: path, timeout: 2).send(BrokerRequest(op: .ping))) != nil {
                throw SocketError.sys("another broker is listening on \(path)", EADDRINUSE)
            }
            unlink(path)
        }
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.sys("socket", errno) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else { throw SocketError.sys("bind \(path)", errno) }
        chmod(path, 0o600)
        guard listen(fd, 64) == 0 else { throw SocketError.sys("listen", errno) }
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    private func acceptLoop() {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                if stopped { return }
                Log.error("accept: \(String(cString: strerror(errno)))")
                usleep(100_000)
                continue
            }
            queue.async { [self] in serve(client) }
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setTimeout(client, seconds: 30)
        let response: BrokerResponse
        do {
            let line = try readLine(client)
            let req = try JSON.decoder.decode(BrokerRequest.self, from: line)
            response = handler(req)
        } catch SocketError.closed {
            return
        } catch {
            response = .failure("bad request: \(error)")
        }
        if var data = try? JSON.lineEncoder.encode(response) {
            data.append(10)
            try? writeAll(client, data)
        }
    }

    public func stop() {
        stopped = true
        if fd >= 0 { close(fd); fd = -1 }
        unlink(path)
    }
}

public final class BrokerClient {
    public let socketPath: String
    public let timeout: Int

    public init(socketPath: String, timeout: Int = 30) {
        self.socketPath = socketPath
        self.timeout = timeout
    }

    public convenience init(paths: SimqPaths, timeout: Int = 30) {
        self.init(socketPath: paths.socket.path, timeout: timeout)
    }

    public func send(_ request: BrokerRequest) throws -> BrokerResponse {
        var addr = try makeAddress(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.sys("socket", errno) }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setTimeout(fd, seconds: timeout)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else { throw SocketError.sys("connect \(socketPath) (is the broker running? `simq doctor`)", errno) }
        var data = try JSON.lineEncoder.encode(request)
        data.append(10)
        try writeAll(fd, data)
        let line = try readLine(fd)
        return try JSON.decoder.decode(BrokerResponse.self, from: line)
    }
}
