import CambroCore
import Foundation

public enum UnixSocketControlError: LocalizedError, Sendable {
    case socketCreateFailed(Int32)
    case pathTooLong(String)
    case bindFailed(String, Int32)
    case listenFailed(Int32)
    case connectFailed(String, Int32)
    case invalidPayload
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .socketCreateFailed(let code):
            return "socket(AF_UNIX) failed with errno \(code)."
        case .pathTooLong(let path):
            return "Unix socket path exceeds sun_path capacity: \(path)"
        case .bindFailed(let path, let code):
            return "Failed to bind Unix socket at \(path) (errno \(code))."
        case .listenFailed(let code):
            return "listen() failed on Unix socket (errno \(code))."
        case .connectFailed(let path, let code):
            return "Could not connect to Cambro daemon at \(path) (errno \(code))."
        case .invalidPayload:
            return "Received malformed JSON control frame."
        case .ioFailed(let reason):
            return "Unix socket I/O error: \(reason)"
        }
    }
}

private func populateUnixSockAddr(path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let utf8 = Array(path.utf8CString)
    let maxCount = MemoryLayout.size(ofValue: addr.sun_path)
    guard utf8.count <= maxCount else {
        throw UnixSocketControlError.pathTooLong(path)
    }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
        for (idx, byte) in utf8.enumerated() {
            rawBuf[idx] = UInt8(bitPattern: byte)
        }
    }
    return addr
}

public enum UnixSocketControlClient {
    public static func isDaemonReachable(socketPath: String = CambroPaths.controlSocketPath) -> Bool {
        guard FileManager.default.fileExists(atPath: socketPath) else { return false }
        guard let resp = try? send(ControlRequest(action: .ping), socketPath: socketPath, timeoutSeconds: 1.0) else {
            return false
        }
        return resp.ok
    }

    public static func send(
        _ request: ControlRequest,
        socketPath: String = CambroPaths.controlSocketPath,
        timeoutSeconds: Double = 10.0
    ) throws -> ControlResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UnixSocketControlError.socketCreateFailed(errno)
        }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let wholeSecs = Int(max(1.0, timeoutSeconds))
        var tv = timeval(tv_sec: wholeSecs, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = try populateUnixSockAddr(path: socketPath)
        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRC == 0 else {
            throw UnixSocketControlError.connectFailed(socketPath, errno)
        }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        try writeAll(fd: fd, data: payload)

        let lineData = try readLine(fd: fd)
        guard !lineData.isEmpty else {
            throw UnixSocketControlError.invalidPayload
        }
        return try JSONDecoder().decode(ControlResponse.self, from: lineData)
    }

    fileprivate static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw UnixSocketControlError.ioFailed("write errno \(errno)")
                }
                offset += written
            }
        }
    }

    fileprivate static func readLine(fd: Int32, maxBytes: Int = 1_048_576) throws -> Data {
        var collected = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while collected.count < maxBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw UnixSocketControlError.ioFailed("read errno \(errno)")
            }
            if n == 0 {
                break
            }
            if let nlIndex = chunk[0..<n].firstIndex(of: 0x0A) {
                collected.append(contentsOf: chunk[0..<nlIndex])
                break
            }
            collected.append(contentsOf: chunk[0..<n])
        }
        return collected
    }
}

public final class UnixSocketControlServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (ControlRequest) async -> ControlResponse

    public let socketPath: String
    private let handler: RequestHandler
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var isRunning = false

    public init(
        socketPath: String = CambroPaths.controlSocketPath,
        handler: @escaping RequestHandler
    ) {
        self.socketPath = socketPath
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isRunning else { return }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UnixSocketControlError.socketCreateFailed(errno)
        }

        _ = Darwin.unlink(socketPath)
        var addr = try populateUnixSockAddr(path: socketPath)
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let code = errno
            Darwin.close(fd)
            throw UnixSocketControlError.bindFailed(socketPath, code)
        }

        _ = Darwin.chmod(socketPath, mode_t(0o600))

        guard Darwin.listen(fd, 16) == 0 else {
            let code = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw UnixSocketControlError.listenFailed(code)
        }

        self.listenFD = fd
        self.isRunning = true

        let capturedHandler = self.handler
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(serverFD: fd, handler: capturedHandler)
        }
    }

    public func stop() {
        lock.lock()
        let wasRunning = isRunning
        let fd = listenFD
        isRunning = false
        listenFD = -1
        lock.unlock()

        if wasRunning && fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
        }
    }

    private func acceptLoop(serverFD: Int32, handler: @escaping RequestHandler) {
        while true {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(serverFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }

            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            Task.detached(priority: .userInitiated) {
                defer { Darwin.close(clientFD) }
                let response: ControlResponse
                do {
                    let lineData = try UnixSocketControlClient.readLine(fd: clientFD)
                    let req = try JSONDecoder().decode(ControlRequest.self, from: lineData)
                    response = await handler(req)
                } catch {
                    response = ControlResponse(ok: false, error: error.localizedDescription)
                }
                if var encoded = try? JSONEncoder().encode(response) {
                    encoded.append(0x0A)
                    try? UnixSocketControlClient.writeAll(fd: clientFD, data: encoded)
                }
            }
        }
    }
}
