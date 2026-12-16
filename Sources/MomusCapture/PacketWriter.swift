// Sources/MomusCapture/PacketWriter.swift
import Darwin
import Foundation
import MomusShared

// MARK: - Status & Error JSON Payloads

struct CaptureStatusPayload: Codable, Sendable {
    var type: String = "status"
    var state: String // "connecting", "streaming", "retargeting", "stopped"
    var captureMode: String? // "sck", "simctl", "cgwindow"
    var message: String?
    var windowId: UInt32?
    var windowTitle: String?
    var appName: String?
    var bundleId: String?
    var pid: Int32?
    var simulatorUdid: String?
    var simulatorName: String?
    var width: Int?
    var height: Int?
    var fps: Int?
    var maxWidth: Int?
    var jpegQuality: Double?
    var accessibilityTrusted: Bool?
    var screenRecordingGranted: Bool?
    var timestampMs: Int64

    init(
        state: String,
        captureMode: String? = nil,
        message: String? = nil,
        windowId: UInt32? = nil,
        windowTitle: String? = nil,
        appName: String? = nil,
        bundleId: String? = nil,
        pid: Int32? = nil,
        simulatorUdid: String? = nil,
        simulatorName: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        fps: Int? = nil,
        maxWidth: Int? = nil,
        jpegQuality: Double? = nil,
        accessibilityTrusted: Bool? = nil,
        screenRecordingGranted: Bool? = nil,
        timestampMs: Int64 = PacketWriter.nowMs()
    ) {
        self.state = state
        self.captureMode = captureMode
        self.message = message
        self.windowId = windowId
        self.windowTitle = windowTitle
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.simulatorUdid = simulatorUdid
        self.simulatorName = simulatorName
        self.width = width
        self.height = height
        self.fps = fps
        self.maxWidth = maxWidth
        self.jpegQuality = jpegQuality
        self.accessibilityTrusted = accessibilityTrusted
        self.screenRecordingGranted = screenRecordingGranted
        self.timestampMs = timestampMs
    }
}

struct CaptureErrorPayload: Codable, Sendable {
    var type: String = "error"
    var code: String
    var message: String
    var hint: String?
    var recoverable: Bool
    var requestId: String?
    var timestampMs: Int64

    init(
        code: String,
        message: String,
        hint: String? = nil,
        recoverable: Bool = true,
        requestId: String? = nil,
        timestampMs: Int64 = PacketWriter.nowMs()
    ) {
        self.code = code
        self.message = message
        self.hint = hint
        self.recoverable = recoverable
        self.requestId = requestId
        self.timestampMs = timestampMs
    }
}

// MARK: - MMF1 Binary Framing Codec

enum MMF1Codec {
    static let magic: [UInt8] = [0x4D, 0x4D, 0x46, 0x31] // "MMF1"
    static let headerSize = 13

    /// Wire layout:
    /// [magic "MMF1": 4B][packetType: 1B][metaLen: UInt32 BE][payloadLen: UInt32 BE][metaUTF8][payloadBytes]
    static func encodeHeader(
        packetType: CapturePacketType,
        metaLength: Int,
        payloadLength: Int
    ) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: headerSize)
        header[0] = magic[0]
        header[1] = magic[1]
        header[2] = magic[2]
        header[3] = magic[3]
        header[4] = packetType.rawValue

        var metaBE = UInt32(metaLength).bigEndian
        withUnsafeBytes(of: &metaBE) { bytes in
            header[5] = bytes[0]
            header[6] = bytes[1]
            header[7] = bytes[2]
            header[8] = bytes[3]
        }

        var payloadBE = UInt32(payloadLength).bigEndian
        withUnsafeBytes(of: &payloadBE) { bytes in
            header[9] = bytes[0]
            header[10] = bytes[1]
            header[11] = bytes[2]
            header[12] = bytes[3]
        }
        return header
    }

    static func encodePacket(
        packetType: CapturePacketType,
        metaData: Data,
        payloadData: Data = Data()
    ) -> Data {
        let header = encodeHeader(
            packetType: packetType,
            metaLength: metaData.count,
            payloadLength: payloadData.count
        )
        var out = Data(capacity: headerSize + metaData.count + payloadData.count)
        out.append(contentsOf: header)
        out.append(metaData)
        if !payloadData.isEmpty {
            out.append(payloadData)
        }
        return out
    }
}

// MARK: - Serialized Stdout Packet Writer

final class PacketWriter: @unchecked Sendable {
    private let fd: Int32
    private let queue = DispatchQueue(label: "net.lesir.momus.capture.stdout", qos: .userInteractive)
    private let encoder: JSONEncoder
    private let stateLock = NSLock()
    private var brokenPipe = false
    private var onBrokenPipe: (@Sendable () -> Void)?

    init(fileDescriptor: Int32 = STDOUT_FILENO, onBrokenPipe: (@Sendable () -> Void)? = nil) {
        self.fd = fileDescriptor
        self.onBrokenPipe = onBrokenPipe
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc
    }

    func setBrokenPipeHandler(_ handler: @escaping @Sendable () -> Void) {
        stateLock.lock()
        onBrokenPipe = handler
        stateLock.unlock()
    }

    var isBrokenPipe: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return brokenPipe
    }

    static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    func sendJPEGFrame(meta: CaptureFrameMeta, jpegData: Data) {
        guard let metaData = encodeJSON(meta) else { return }
        enqueuePacket(type: .jpegFrame, metaData: metaData, payloadData: jpegData)
    }

    func sendPNGSnapshot(meta: CaptureFrameMeta, pngData: Data) {
        guard let metaData = encodeJSON(meta) else { return }
        enqueuePacket(type: .pngSnapshot, metaData: metaData, payloadData: pngData)
    }

    func sendStatus(_ status: CaptureStatusPayload) {
        guard let metaData = encodeJSON(status) else { return }
        enqueuePacket(type: .statusJson, metaData: metaData, payloadData: Data())
    }

    func sendError(_ error: CaptureErrorPayload) {
        guard let metaData = encodeJSON(error) else { return }
        enqueuePacket(type: .errorJson, metaData: metaData, payloadData: Data())
    }

    /// Blocks briefly until all previously enqueued packets have been flushed to stdout.
    func flush() {
        queue.sync {}
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> Data? {
        do {
            return try encoder.encode(value)
        } catch {
            CaptureLog.error("Failed to encode packet metadata JSON: \(error)")
            return nil
        }
    }

    private func enqueuePacket(type: CapturePacketType, metaData: Data, payloadData: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.isBrokenPipe { return }

            let header = MMF1Codec.encodeHeader(
                packetType: type,
                metaLength: metaData.count,
                payloadLength: payloadData.count
            )

            let ok1 = header.withUnsafeBytes { self.writeAll($0) }
            guard ok1 else { return }
            if !metaData.isEmpty {
                let ok2 = metaData.withUnsafeBytes { self.writeAll($0) }
                guard ok2 else { return }
            }
            if !payloadData.isEmpty {
                let ok3 = payloadData.withUnsafeBytes { self.writeAll($0) }
                guard ok3 else { return }
            }
        }
    }

    private func writeAll(_ buffer: UnsafeRawBufferPointer) -> Bool {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return true }
        var remaining = buffer.count
        var offset = 0
        while remaining > 0 {
            let written = Darwin.write(fd, base.advanced(by: offset), remaining)
            if written > 0 {
                offset += written
                remaining -= written
            } else if written < 0 {
                if errno == EINTR {
                    continue
                }
                if errno == EPIPE || errno == EBADF {
                    markBrokenPipe()
                } else {
                    CaptureLog.error("Stdout write error errno=\(errno)")
                    markBrokenPipe()
                }
                return false
            } else {
                markBrokenPipe()
                return false
            }
        }
        return true
    }

    private func markBrokenPipe() {
        var callback: (@Sendable () -> Void)?
        stateLock.lock()
        if !brokenPipe {
            brokenPipe = true
            callback = onBrokenPipe
        }
        stateLock.unlock()
        callback?()
    }
}
