// Sources/MomusServer/WebSocketConnection.swift
import CommonCrypto
import Darwin
import Foundation
import MomusShared

enum WSOpcode: UInt8, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA
}

struct WSMessage: Sendable {
    let opcode: WSOpcode
    let payload: Data
}

/// Lightweight POSIX RFC 6455 WebSocket connection (zero external networking frameworks).
final class WebSocketConnection: @unchecked Sendable {
    let id: String
    let fd: Int32
    private let reader: SocketReader
    private let writeLock = NSLock()
    private var closed = false
    private let frameBusyLock = NSLock()
    private var sendingFrame = false

    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    init(fd: Int32, reader: SocketReader) {
        self.id = UUID().uuidString
        self.fd = fd
        self.reader = reader
    }

    static func acceptKey(for clientKey: String) -> String {
        let combined = clientKey.trimmingCharacters(in: .whitespacesAndNewlines) + wsGUID
        let bytes = Array(combined.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        CC_SHA1(bytes, CC_LONG(bytes.count), &digest)
        return Data(digest).base64EncodedString()
    }

    /// Performs server-side RFC 6455 handshake on `reader.fd`.
    static func performHandshake(head: HTTPRequestHead, reader: SocketReader) throws -> WebSocketConnection {
        guard let key = head.header("sec-websocket-key"), !key.isEmpty else {
            throw SocketError.malformedHTTP("Missing Sec-WebSocket-Key")
        }
        let accept = acceptKey(for: key)
        let response =
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
        try POSIXSocket.writeAll(fd: reader.fd, string: response)
        // Clear read timeout so idle live WS connections stay open until client disconnects
        POSIXSocket.setTimeouts(reader.fd, readSeconds: 0, writeSeconds: 10)
        return WebSocketConnection(fd: reader.fd, reader: reader)
    }

    var isClosed: Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        return closed
    }

    func close(code: UInt16? = nil) {
        writeLock.lock()
        if closed {
            writeLock.unlock()
            return
        }
        closed = true
        if let code {
            var payload = Data(capacity: 2)
            payload.append(UInt8((code >> 8) & 0xFF))
            payload.append(UInt8(code & 0xFF))
            _ = try? sendFrameUnlocked(opcode: .close, payload: payload)
        }
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        writeLock.unlock()
    }

    func sendText(_ text: String) -> Bool {
        sendFrame(opcode: .text, payload: Data(text.utf8))
    }

    func sendTextData(_ data: Data) -> Bool {
        sendFrame(opcode: .text, payload: data)
    }

    func sendBinary(_ data: Data) -> Bool {
        sendFrame(opcode: .binary, payload: data)
    }

    /// Drops frame immediately if a previous frame send is still in flight for this viewer (prevents memory backlog).
    func trySendBinaryFrame(_ data: Data) -> Bool {
        frameBusyLock.lock()
        if sendingFrame {
            frameBusyLock.unlock()
            return true // Alive, simply dropped frame due to viewer backpressure
        }
        sendingFrame = true
        frameBusyLock.unlock()
        defer {
            frameBusyLock.lock()
            sendingFrame = false
            frameBusyLock.unlock()
        }
        return sendFrame(opcode: .binary, payload: data)
    }

    func sendPong(_ payload: Data = Data()) -> Bool {
        sendFrame(opcode: .pong, payload: payload)
    }

    func sendPing(_ payload: Data = Data()) -> Bool {
        sendFrame(opcode: .ping, payload: payload)
    }

    private func sendFrame(opcode: WSOpcode, payload: Data) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !closed else { return false }
        do {
            try sendFrameUnlocked(opcode: opcode, payload: payload)
            return true
        } catch {
            closed = true
            Darwin.shutdown(fd, SHUT_RDWR)
            return false
        }
    }

    private func sendFrameUnlocked(opcode: WSOpcode, payload: Data) throws {
        var header = [UInt8]()
        header.reserveCapacity(10)
        header.append(0x80 | opcode.rawValue) // FIN = 1, RSV = 0
        let count = payload.count
        if count < 126 {
            header.append(UInt8(count))
        } else if count <= Int(UInt16.max) {
            header.append(126)
            header.append(UInt8((count >> 8) & 0xFF))
            header.append(UInt8(count & 0xFF))
        } else {
            header.append(127)
            let len64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                header.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        try POSIXSocket.writeAll(fd: fd, bytes: header)
        if !payload.isEmpty {
            try POSIXSocket.writeAll(fd: fd, data: payload)
        }
    }

    /// Reads the next complete message (handling fragmented continuation frames & replying to ping automatically).
    func readMessage(maxMessageBytes: Int = 16 * 1024 * 1024) throws -> WSMessage? {
        var fragmentedOpcode: WSOpcode?
        var fragmentedBuffer = Data()

        while true {
            let headBytes: [UInt8]
            do {
                headBytes = try reader.readExact(count: 2)
            } catch SocketError.eof {
                return nil
            }
            let fin = (headBytes[0] & 0x80) != 0
            let rawOp = headBytes[0] & 0x0F
            let masked = (headBytes[1] & 0x80) != 0
            let len7 = UInt64(headBytes[1] & 0x7F)

            var payloadLen: UInt64 = len7
            if len7 == 126 {
                let ext = try reader.readExact(count: 2)
                payloadLen = (UInt64(ext[0]) << 8) | UInt64(ext[1])
            } else if len7 == 127 {
                let ext = try reader.readExact(count: 8)
                payloadLen = 0
                for b in ext {
                    payloadLen = (payloadLen << 8) | UInt64(b)
                }
            }
            guard payloadLen <= UInt64(maxMessageBytes) else {
                throw SocketError.bodyTooLarge
            }

            var maskKey: [UInt8] = []
            if masked {
                maskKey = try reader.readExact(count: 4)
            }
            var payload = try reader.readExact(count: Int(payloadLen))
            if masked && !payload.isEmpty {
                for i in 0..<payload.count {
                    payload[i] ^= maskKey[i & 3]
                }
            }

            guard let opcode = WSOpcode(rawValue: rawOp) else {
                continue
            }
            switch opcode {
            case .ping:
                _ = sendPong(Data(payload))
                continue
            case .pong:
                continue
            case .close:
                return nil
            case .text, .binary:
                if fin {
                    return WSMessage(opcode: opcode, payload: Data(payload))
                } else {
                    fragmentedOpcode = opcode
                    fragmentedBuffer = Data(payload)
                }
            case .continuation:
                if fragmentedOpcode != nil {
                    if fragmentedBuffer.count + payload.count > maxMessageBytes {
                        throw SocketError.bodyTooLarge
                    }
                    fragmentedBuffer.append(contentsOf: payload)
                    if fin, let op = fragmentedOpcode {
                        let out = fragmentedBuffer
                        fragmentedBuffer = Data()
                        fragmentedOpcode = nil
                        return WSMessage(opcode: op, payload: out)
                    }
                }
            }
        }
    }
}

/// Transparent bidirectional raw TCP byte tunnel for proxied WebSocket upgrades (e.g., Vite/Next HMR).
enum BidirectionalTunnel {
    static func relay(
        fdA: Int32,
        fdB: Int32,
        initialAToB: Data = Data(),
        initialBToA: Data = Data(),
        onActivity: (() -> Void)? = nil
    ) {
        POSIXSocket.setTimeouts(fdA, readSeconds: 0, writeSeconds: 15)
        POSIXSocket.setTimeouts(fdB, readSeconds: 0, writeSeconds: 15)

        if !initialAToB.isEmpty {
            if (try? POSIXSocket.writeAll(fd: fdB, data: initialAToB)) == nil {
                return
            }
        }
        if !initialBToA.isEmpty {
            if (try? POSIXSocket.writeAll(fd: fdA, data: initialBToA)) == nil {
                return
            }
        }

        var buf = [UInt8](repeating: 0, count: MomusConstants.streamChunkSize)
        var pfds = [
            pollfd(fd: fdA, events: Int16(POLLIN), revents: 0),
            pollfd(fd: fdB, events: Int16(POLLIN), revents: 0),
        ]

        while true {
            pfds[0].revents = 0
            pfds[1].revents = 0
            let rc = Darwin.poll(&pfds, 2, 30_000)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 {
                continue
            }

            if (pfds[0].revents & Int16(POLLIN)) != 0 {
                let n = Darwin.recv(fdA, &buf, buf.count, 0)
                if n <= 0 { break }
                onActivity?()
                do {
                    try buf.withUnsafeBytes { raw in
                        try POSIXSocket.writeAll(fd: fdB, pointer: raw.baseAddress!, count: n)
                    }
                } catch {
                    break
                }
            } else if (pfds[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                break
            }

            if (pfds[1].revents & Int16(POLLIN)) != 0 {
                let n = Darwin.recv(fdB, &buf, buf.count, 0)
                if n <= 0 { break }
                onActivity?()
                do {
                    try buf.withUnsafeBytes { raw in
                        try POSIXSocket.writeAll(fd: fdA, pointer: raw.baseAddress!, count: n)
                    }
                } catch {
                    break
                }
            } else if (pfds[1].revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                break
            }
        }
    }
}
