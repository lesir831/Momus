// Sources/MomusServer/POSIXSocket.swift
import Darwin
import Foundation
import MomusShared

enum SocketError: LocalizedError, Sendable {
    case createFailed(Int32)
    case bindFailed(String, UInt16, Int32)
    case listenFailed(Int32)
    case connectFailed(String, UInt16, Int32)
    case readFailed(Int32)
    case writeFailed(Int32)
    case eof
    case headerTooLarge
    case bodyTooLarge
    case malformedHTTP(String)
    case timeout

    var errorDescription: String? {
        switch self {
        case .createFailed(let e): return "socket() failed: \(String(cString: strerror(e)))"
        case .bindFailed(let host, let port, let e): return "bind(\(host):\(port)) failed: \(String(cString: strerror(e)))"
        case .listenFailed(let e): return "listen() failed: \(String(cString: strerror(e)))"
        case .connectFailed(let host, let port, let e): return "connect(\(host):\(port)) failed: \(String(cString: strerror(e)))"
        case .readFailed(let e): return "read() failed: \(String(cString: strerror(e)))"
        case .writeFailed(let e): return "write() failed: \(String(cString: strerror(e)))"
        case .eof: return "Unexpected EOF"
        case .headerTooLarge: return "HTTP header exceeds limit"
        case .bodyTooLarge: return "Request body exceeds limit"
        case .malformedHTTP(let msg): return "Malformed HTTP: \(msg)"
        case .timeout: return "Socket timed out"
        }
    }
}

enum POSIXSocket {
    static func ignoreSigPipe() {
        signal(SIGPIPE, SIG_IGN)
    }

    static func configureNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func configureNoDelay(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setBlocking(_ fd: Int32, blocking: Bool) {
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else { return }
        if blocking {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        } else {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    static func setTimeouts(_ fd: Int32, readSeconds: Int32?, writeSeconds: Int32?) {
        if let readSeconds {
            var tv = timeval(tv_sec: Int(readSeconds), tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        if let writeSeconds {
            var tv = timeval(tv_sec: Int(writeSeconds), tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    static func createListeningSocket(host: String, port: UInt16, backlog: Int32 = 128) throws -> (fd: Int32, boundPort: UInt16) {
        ignoreSigPipe()
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SocketError.createFailed(errno)
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        configureNoSigPipe(fd)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian

        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "0.0.0.0" || trimmed == "*" {
            addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
        } else if trimmed.lowercased() == "localhost" {
            addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        } else {
            var parsed = in_addr()
            if inet_pton(AF_INET, trimmed, &parsed) == 1 {
                addr.sin_addr = parsed
            } else {
                Darwin.close(fd)
                throw SocketError.bindFailed(host, port, EINVAL)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw SocketError.bindFailed(host, port, err)
        }

        guard Darwin.listen(fd, backlog) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw SocketError.listenFailed(err)
        }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &actualAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &actualLen)
            }
        }
        let actualPort: UInt16 = (nameRC == 0) ? UInt16(bigEndian: actualAddr.sin_port) : port
        setBlocking(fd, blocking: false)
        return (fd, actualPort)
    }

    static func acceptClient(listeningFd: Int32) -> Int32? {
        var clientAddr = sockaddr_storage()
        var addrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.accept(listeningFd, sockPtr, &addrLen)
            }
        }
        guard clientFd >= 0 else { return nil }
        setBlocking(clientFd, blocking: true)
        configureNoSigPipe(clientFd)
        configureNoDelay(clientFd)
        return clientFd
    }

    static func connectTCP(host: String, port: UInt16, timeoutSeconds: Double = 5.0) throws -> Int32 {
        ignoreSigPipe()
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var resultPtr: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let gaiRC = getaddrinfo(host, portStr, &hints, &resultPtr)
        guard gaiRC == 0, let first = resultPtr else {
            throw SocketError.connectFailed(host, port, EHOSTUNREACH)
        }
        defer { freeaddrinfo(first) }

        var lastErrno: Int32 = ECONNREFUSED
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let ai = current {
            let fd = Darwin.socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
            if fd >= 0 {
                configureNoSigPipe(fd)
                configureNoDelay(fd)
                setBlocking(fd, blocking: false)
                let rc = Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen)
                if rc == 0 {
                    setBlocking(fd, blocking: true)
                    return fd
                }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let timeoutMs = Int32(max(100, timeoutSeconds * 1000.0))
                    let prc = Darwin.poll(&pfd, 1, timeoutMs)
                    if prc > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                        var soErr: Int32 = 0
                        var soLen = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 && soErr == 0 {
                            setBlocking(fd, blocking: true)
                            return fd
                        }
                        lastErrno = soErr != 0 ? soErr : ECONNREFUSED
                    } else if prc == 0 {
                        lastErrno = ETIMEDOUT
                    } else {
                        lastErrno = errno
                    }
                } else {
                    lastErrno = errno
                }
                Darwin.close(fd)
            } else {
                lastErrno = errno
            }
            current = ai.pointee.ai_next
        }
        throw SocketError.connectFailed(host, port, lastErrno)
    }

    static func writeAll(fd: Int32, pointer: UnsafeRawPointer, count: Int) throws {
        var offset = 0
        while offset < count {
            let written = Darwin.send(fd, pointer.advanced(by: offset), count - offset, 0)
            if written > 0 {
                offset += written
            } else if written < 0 {
                if errno == EINTR { continue }
                throw SocketError.writeFailed(errno)
            } else {
                throw SocketError.writeFailed(EPIPE)
            }
        }
    }

    static func writeAll(fd: Int32, data: Data) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            try writeAll(fd: fd, pointer: base, count: data.count)
        }
    }

    static func writeAll(fd: Int32, bytes: [UInt8]) throws {
        guard !bytes.isEmpty else { return }
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            try writeAll(fd: fd, pointer: base, count: bytes.count)
        }
    }

    static func writeAll(fd: Int32, string: String) throws {
        try writeAll(fd: fd, data: Data(string.utf8))
    }

    static func writeFileAll(fd: Int32, pointer: UnsafeRawPointer, count: Int) throws {
        var offset = 0
        while offset < count {
            let written = Darwin.write(fd, pointer.advanced(by: offset), count - offset)
            if written > 0 {
                offset += written
            } else if written < 0 {
                if errno == EINTR { continue }
                throw SocketError.writeFailed(errno)
            } else {
                throw SocketError.writeFailed(EIO)
            }
        }
    }

    static func streamFileToSocket(fileFd: Int32, offset: Int64, length: Int64, socketFd: Int32) throws {
        if offset > 0 {
            let sought = Darwin.lseek(fileFd, off_t(offset), SEEK_SET)
            guard sought >= 0 else {
                throw SocketError.readFailed(errno)
            }
        }
        var remaining = length
        var buffer = [UInt8](repeating: 0, count: MomusConstants.streamChunkSize)
        while remaining > 0 {
            let toRead = Int(min(Int64(buffer.count), remaining))
            let n = Darwin.read(fileFd, &buffer, toRead)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw SocketError.readFailed(errno)
            }
            try buffer.withUnsafeBytes { raw in
                try writeAll(fd: socketFd, pointer: raw.baseAddress!, count: n)
            }
            remaining -= Int64(n)
        }
    }

    static func pickEphemeralPort() throws -> UInt16 {
        let (fd, port) = try createListeningSocket(host: "127.0.0.1", port: 0, backlog: 1)
        Darwin.close(fd)
        return port
    }

    static func waitForTCPReady(host: String, port: UInt16, timeoutSeconds: Double, checkAlive: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !checkAlive() {
                return false
            }
            if let fd = try? connectTCP(host: host, port: port, timeoutSeconds: 0.25) {
                Darwin.close(fd)
                return true
            }
            usleep(60_000) // 60ms
        }
        return false
    }

    /// Discovers active non-loopback IPv4 LAN / Tailscale addresses via `getifaddrs`.
    static func lanIPv4Addresses() -> [String] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(first) }

        var scored: [(priority: Int, ip: String)] = []
        var seen: Set<String> = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && isRunning && !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == sa_family_t(AF_INET) {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let rc = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostBuf,
                    socklen_t(hostBuf.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if rc == 0 {
                    let nulIdx = hostBuf.firstIndex(of: 0) ?? hostBuf.count
                    let ip = String(decoding: hostBuf[0..<nulIdx].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if !ip.hasPrefix("169.254.")
                        && !ip.hasPrefix("127.")
                        && !ip.hasPrefix("198.18.")
                        && !ip.hasPrefix("198.19.")
                        && !seen.contains(ip) {
                        seen.insert(ip)
                        let name = String(cString: current.pointee.ifa_name)
                        let priority: Int
                        if name == "en0" {
                            priority = 0
                        } else if name.hasPrefix("en") {
                            priority = 1
                        } else if name.hasPrefix("utun") {
                            priority = 2
                        } else {
                            priority = 3
                        }
                        scored.append((priority, ip))
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return scored.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.ip < rhs.ip
        }.map(\.ip)
    }

    static func lanURLs(port: UInt16) -> [String] {
        lanIPv4Addresses().map { "http://\($0):\(port)" }
    }
}

/// Bounded streaming socket reader with a small leftover buffer for header/frame boundaries.
final class SocketReader: @unchecked Sendable {
    let fd: Int32
    private var buffer: [UInt8] = []
    private var offset: Int = 0

    init(fd: Int32) {
        self.fd = fd
    }

    var bufferedCount: Int {
        buffer.count - offset
    }

    func takeBufferedBytes() -> Data {
        guard offset < buffer.count else {
            buffer.removeAll(keepingCapacity: false)
            offset = 0
            return Data()
        }
        let data = Data(buffer[offset..<buffer.count])
        buffer.removeAll(keepingCapacity: false)
        offset = 0
        return data
    }

    private func compactIfNeeded() {
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: false)
            offset = 0
        } else if offset >= 16_384 {
            buffer.removeFirst(offset)
            offset = 0
        }
    }

    private func refill(maxBytes: Int = MomusConstants.streamChunkSize) throws -> Int {
        compactIfNeeded()
        var tmp = [UInt8](repeating: 0, count: maxBytes)
        while true {
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n > 0 {
                buffer.append(contentsOf: tmp[0..<n])
                return n
            } else if n == 0 {
                return 0
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw SocketError.timeout
                }
                throw SocketError.readFailed(errno)
            }
        }
    }

    /// Reads up to `maxBytes` into a Data chunk (returns empty Data on EOF).
    func readChunk(maxBytes: Int = MomusConstants.streamChunkSize) throws -> Data {
        if offset < buffer.count {
            let avail = min(maxBytes, buffer.count - offset)
            let data = Data(buffer[offset..<(offset + avail)])
            offset += avail
            compactIfNeeded()
            return data
        }
        var tmp = [UInt8](repeating: 0, count: maxBytes)
        while true {
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n > 0 {
                return Data(tmp[0..<n])
            } else if n == 0 {
                return Data()
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw SocketError.timeout
                }
                throw SocketError.readFailed(errno)
            }
        }
    }

    /// Reads exact number of bytes, throwing `.eof` if stream ends early.
    func readExact(count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        var out = [UInt8]()
        out.reserveCapacity(count)
        while out.count < count {
            if offset < buffer.count {
                let take = min(count - out.count, buffer.count - offset)
                out.append(contentsOf: buffer[offset..<(offset + take)])
                offset += take
                compactIfNeeded()
            } else {
                let n = try refill(maxBytes: min(MomusConstants.streamChunkSize, max(4096, count - out.count)))
                if n == 0 {
                    throw SocketError.eof
                }
            }
        }
        return out
    }

    /// Reads a line ending in `\r\n` (or `\n`), excluding the line terminator.
    func readLine(maxBytes: Int = 8192) throws -> String {
        while true {
            if let nlIndex = buffer[offset...].firstIndex(of: 0x0A) {
                var end = nlIndex
                if end > offset && buffer[end - 1] == 0x0D {
                    end -= 1
                }
                let line = String(decoding: buffer[offset..<end], as: UTF8.self)
                offset = nlIndex + 1
                compactIfNeeded()
                return line
            }
            if bufferedCount >= maxBytes {
                throw SocketError.headerTooLarge
            }
            let n = try refill(maxBytes: min(4096, maxBytes - bufferedCount))
            if n == 0 {
                throw SocketError.eof
            }
        }
    }

    /// Reads raw HTTP header block up to `\r\n\r\n` (or `\n\n`).
    func readHTTPHeaderBlock(maxBytes: Int = 65_536) throws -> Data {
        while true {
            let count = buffer.count
            if count - offset >= 4 {
                var i = offset
                while i + 3 < count {
                    if buffer[i] == 0x0D && buffer[i + 1] == 0x0A && buffer[i + 2] == 0x0D && buffer[i + 3] == 0x0A {
                        let block = Data(buffer[offset..<i])
                        offset = i + 4
                        compactIfNeeded()
                        return block
                    }
                    i += 1
                }
            }
            if count - offset >= 2 {
                var i = offset
                while i + 1 < count {
                    if buffer[i] == 0x0A && buffer[i + 1] == 0x0A {
                        let block = Data(buffer[offset..<i])
                        offset = i + 2
                        compactIfNeeded()
                        return block
                    }
                    i += 1
                }
            }
            if bufferedCount >= maxBytes {
                throw SocketError.headerTooLarge
            }
            let n = try refill(maxBytes: min(8192, maxBytes - bufferedCount))
            if n == 0 {
                throw SocketError.eof
            }
        }
    }
}
