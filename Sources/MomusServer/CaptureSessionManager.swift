// Sources/MomusServer/CaptureSessionManager.swift
import Darwin
import Foundation
import MomusShared

enum CaptureManagerError: LocalizedError, Sendable {
    case binaryNotFound(String)
    case processFailed(String)
    case unsupportedArtifactKind(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .binaryNotFound(let msg): return msg
        case .processFailed(let msg): return msg
        case .unsupportedArtifactKind(let msg): return msg
        case .timeout(let msg): return msg
        }
    }
}

/// Manages on-demand `MomusCapture` subprocesses for `/api/targets`, `/api/live/:id/snapshot.png`,
/// and shared live streaming sessions over `/ws/live/:artifactId` with automatic idle reaping.
final class CaptureSessionManager: @unchecked Sendable {
    private let explicitBinaryURL: URL?
    private let idleTimeoutProvider: @Sendable () -> TimeInterval
    private let onIdleChange: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var sessions: [String: LiveCaptureSession] = [:]

    init(
        explicitBinaryURL: URL?,
        idleTimeoutProvider: @escaping @Sendable () -> TimeInterval,
        onIdleChange: (@Sendable () -> Void)? = nil
    ) {
        self.explicitBinaryURL = explicitBinaryURL
        self.idleTimeoutProvider = idleTimeoutProvider
        self.onIdleChange = onIdleChange
    }

    deinit {
        stopAll()
    }

    var activeWorkerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.values.filter { $0.isRunning }.count
    }

    func resolveCaptureBinaryURL() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let explicitBinaryURL {
            candidates.append(explicitBinaryURL)
        }
        if let envBin = ProcessInfo.processInfo.environment["MOMUS_CAPTURE_BIN"], !envBin.isEmpty {
            candidates.append(URL(fileURLWithPath: envBin))
        }
        if let execPath = Bundle.main.executablePath ?? CommandLine.arguments.first {
            let execDir = URL(fileURLWithPath: execPath).standardizedFileURL.deletingLastPathComponent()
            candidates.append(execDir.appendingPathComponent("MomusCapture"))
        }
        candidates.append(URL(fileURLWithPath: "/Applications/Momus.app/Contents/MacOS/MomusCapture"))
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent(".build/release/MomusCapture"))
        candidates.append(cwd.appendingPathComponent(".build/debug/MomusCapture"))

        for url in candidates {
            if fm.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    func listTargets() throws -> [LiveTargetInfo] {
        guard let binURL = resolveCaptureBinaryURL() else {
            throw CaptureManagerError.binaryNotFound("未找到 MomusCapture 可执行文件，请先构建或通过 --capture-bin 指定路径。")
        }
        let result = try runOneShot(binaryURL: binURL, arguments: ["--list-targets"], timeoutSeconds: 12.0, maxOutputBytes: 4 * 1024 * 1024)
        guard result.exitCode == 0 else {
            let errText = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CaptureManagerError.processFailed("MomusCapture --list-targets 失败（退出码 \(result.exitCode)）\(errText.isEmpty ? "" : "：\(errText)")")
        }
        guard !result.stdout.isEmpty else { return [] }
        do {
            return try JSONDecoder().decode([LiveTargetInfo].self, from: result.stdout)
        } catch {
            throw CaptureManagerError.processFailed("解析 MomusCapture 目标列表 JSON 失败：\(error.localizedDescription)")
        }
    }

    func captureSnapshotPNG(for artifact: ArtifactRecord) throws -> Data {
        guard artifact.kind == .iosSimulator || artifact.kind == .macosApp else {
            throw CaptureManagerError.unsupportedArtifactKind("当前产物类型 \(artifact.kind.rawValue) 不支持实时截图。")
        }

        // Fast path: reuse running live session if one is active for this artifact
        lock.lock()
        let existing = sessions[artifact.id]
        lock.unlock()
        if let existing, existing.isRunning {
            if let png = existing.requestSnapshotFromActiveStream(timeoutSeconds: 4.0), !png.isEmpty {
                return png
            }
        }

        guard let binURL = resolveCaptureBinaryURL() else {
            throw CaptureManagerError.binaryNotFound("未找到 MomusCapture 可执行文件，无法截取实时画面。")
        }

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("momus-snap-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        var args = ["--snapshot"]
        args.append(contentsOf: Self.targetArguments(for: artifact))
        args.append(contentsOf: ["--out", tmpURL.path])

        let result = try runOneShot(binaryURL: binURL, arguments: args, timeoutSeconds: 12.0, maxOutputBytes: 32 * 1024 * 1024)
        guard result.exitCode == 0 else {
            let errText = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CaptureManagerError.processFailed("实时截图失败（退出码 \(result.exitCode)）\(errText.isEmpty ? "" : "：\(errText)")")
        }

        if FileManager.default.fileExists(atPath: tmpURL.path),
           let data = try? Data(contentsOf: tmpURL),
           !data.isEmpty {
            return data
        }
        if !result.stdout.isEmpty {
            return result.stdout
        }
        throw CaptureManagerError.processFailed("MomusCapture 未返回有效 PNG 图像数据。")
    }

    /// Attaches a browser WebSocket viewer to a shared `LiveCaptureSession` (starting `MomusCapture --stream` on demand)
    /// and blocks on the WS read loop forwarding `CaptureInputCommand` JSON lines until the viewer disconnects.
    func handleWebSocketViewer(artifact: ArtifactRecord, ws: WebSocketConnection) {
        guard artifact.kind == .iosSimulator || artifact.kind == .macosApp else {
            let errPayload = #"{"type":"error","message":"该产物类型不支持实时画面流"}"#
            _ = ws.sendText(errPayload)
            ws.close(code: 1003)
            return
        }

        guard let binURL = resolveCaptureBinaryURL() else {
            let errPayload = #"{"type":"error","message":"未找到 MomusCapture 可执行文件，请检查安装或 --capture-bin 参数。"}"#
            _ = ws.sendText(errPayload)
            ws.close(code: 1011)
            return
        }

        let session: LiveCaptureSession
        lock.lock()
        if let existing = sessions[artifact.id], existing.isAliveOrStarting {
            session = existing
        } else {
            let created = LiveCaptureSession(
                artifact: artifact,
                binaryURL: binURL,
                idleTimeout: idleTimeoutProvider(),
                onTerminated: { [weak self] artifactId in
                    self?.sessionDidTerminate(artifactId: artifactId)
                }
            )
            sessions[artifact.id] = created
            session = created
        }
        lock.unlock()

        session.addViewer(ws)
        defer {
            session.removeViewer(ws.id)
            ws.close()
        }

        // Read incoming browser WebSocket commands and forward NDJSON lines to MomusCapture stdin
        while !ws.isClosed {
            do {
                guard let msg = try ws.readMessage() else {
                    break
                }
                if msg.opcode == .text {
                    session.sendInputCommandJSON(msg.payload)
                }
            } catch {
                break
            }
        }
    }

    func stopSession(artifactId: String) {
        lock.lock()
        let session = sessions.removeValue(forKey: artifactId)
        lock.unlock()
        session?.stop()
        if activeWorkerCount == 0 {
            onIdleChange?()
        }
    }

    func stopAll() {
        lock.lock()
        let all = Array(sessions.values)
        sessions.removeAll()
        lock.unlock()
        for session in all {
            session.stop()
        }
    }

    private func sessionDidTerminate(artifactId: String) {
        lock.lock()
        if let current = sessions[artifactId], !current.isAliveOrStarting {
            sessions.removeValue(forKey: artifactId)
        }
        let empty = sessions.isEmpty
        lock.unlock()
        if empty {
            onIdleChange?()
        }
    }

    static func targetArguments(for artifact: ArtifactRecord) -> [String] {
        var args = ["--kind", artifact.kind.rawValue]
        let m = artifact.metadata
        if let appName = m.appName, !appName.isEmpty {
            args.append(contentsOf: ["--app", appName])
        }
        if let bundleId = m.bundleId, !bundleId.isEmpty {
            args.append(contentsOf: ["--bundle-id", bundleId])
        }
        if let windowTitle = m.windowTitle, !windowTitle.isEmpty {
            args.append(contentsOf: ["--window-title", windowTitle])
        }
        if let windowId = m.windowId {
            args.append(contentsOf: ["--window-id", String(windowId)])
        }
        if let pid = m.pid {
            args.append(contentsOf: ["--pid", String(pid)])
        }
        if let udid = m.simulatorUdid, !udid.isEmpty {
            args.append(contentsOf: ["--sim-udid", udid])
        }
        return args
    }

    private func runOneShot(
        binaryURL: URL,
        arguments: [String],
        timeoutSeconds: Double,
        maxOutputBytes: Int
    ) throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = arguments
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            throw CaptureManagerError.processFailed("启动 MomusCapture 失败：\(error.localizedDescription)")
        }

        final class Box: @unchecked Sendable {
            var data = Data()
        }
        let outBox = Box()
        let errBox = Box()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = outPipe.fileHandleForReading.fileDescriptor
            var buf = [UInt8](repeating: 0, count: MomusConstants.streamChunkSize)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                if outBox.data.count < maxOutputBytes {
                    let take = min(n, maxOutputBytes - outBox.data.count)
                    outBox.data.append(contentsOf: buf[0..<take])
                }
            }
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let fd = errPipe.fileHandleForReading.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                if errBox.data.count < 32_768 {
                    let take = min(n, 32_768 - errBox.data.count)
                    errBox.data.append(contentsOf: buf[0..<take])
                }
            }
            group.leave()
        }

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }
        if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            proc.terminate()
            _ = sem.wait(timeout: .now() + 1.5)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            _ = group.wait(timeout: .now() + 1.0)
            throw CaptureManagerError.timeout("MomusCapture 执行超时")
        }
        _ = group.wait(timeout: .now() + 2.0)
        return (proc.terminationStatus, outBox.data, errBox.data)
    }
}

// MARK: - Shared Per-Artifact Live Capture Worker Session

private final class LiveCaptureSession: @unchecked Sendable {
    let artifact: ArtifactRecord
    private let binaryURL: URL
    private let idleTimeout: TimeInterval
    private let onTerminated: @Sendable (String) -> Void

    private let lock = NSLock()
    private var viewers: [String: WebSocketConnection] = [:]
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var started = false
    private var stopped = false
    private var idleTimer: DispatchSourceTimer?
    private var lastStatusJSON: Data?
    private var lastStderrTail: String = ""

    private final class SnapshotWaiter: @unchecked Sendable {
        let sem = DispatchSemaphore(value: 0)
        var pngData: Data?
    }
    private var snapshotWaiters: [String: SnapshotWaiter] = [:]

    private let stdinQueue = DispatchQueue(label: "net.lesir.momus.capture.stdin", qos: .userInteractive)
    private let timerQueue = DispatchQueue(label: "net.lesir.momus.capture.timer", qos: .utility)

    init(
        artifact: ArtifactRecord,
        binaryURL: URL,
        idleTimeout: TimeInterval,
        onTerminated: @escaping @Sendable (String) -> Void
    ) {
        self.artifact = artifact
        self.binaryURL = binaryURL
        self.idleTimeout = max(1.0, idleTimeout)
        self.onTerminated = onTerminated
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !stopped && (process?.isRunning ?? false)
    }

    var isAliveOrStarting: Bool {
        lock.lock()
        defer { lock.unlock() }
        if stopped { return false }
        if !started { return true }
        return process?.isRunning ?? false
    }

    func addViewer(_ ws: WebSocketConnection) {
        var shouldStart = false
        var cachedStatus: Data?
        lock.lock()
        if stopped {
            lock.unlock()
            _ = ws.sendText(#"{"type":"error","message":"采集会话已结束，请重新连接"}"#)
            return
        }
        viewers[ws.id] = ws
        idleTimer?.cancel()
        idleTimer = nil
        cachedStatus = lastStatusJSON
        if !started {
            started = true
            shouldStart = true
        }
        lock.unlock()

        if let cachedStatus {
            _ = ws.sendTextData(cachedStatus)
        }
        if shouldStart {
            startWorkerProcess()
        }
    }

    func removeViewer(_ viewerId: String) {
        lock.lock()
        viewers.removeValue(forKey: viewerId)
        let remaining = viewers.count
        if remaining == 0 && !stopped {
            idleTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: timerQueue)
            timer.schedule(deadline: .now() + idleTimeout)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stillEmpty = self.viewers.isEmpty
                self.lock.unlock()
                if stillEmpty {
                    self.stop()
                }
            }
            idleTimer = timer
            timer.resume()
        }
        lock.unlock()
    }

    func sendInputCommandJSON(_ rawPayload: Data) {
        // Normalize to single-line NDJSON
        let text = String(decoding: rawPayload, as: UTF8.self)
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        let lineData = Data((text + "\n").utf8)

        stdinQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let fd = self.stdinPipe?.fileHandleForWriting.fileDescriptor ?? -1
            let isStopped = self.stopped
            self.lock.unlock()
            guard !isStopped, fd >= 0 else { return }
            _ = try? lineData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                try POSIXSocket.writeFileAll(fd: fd, pointer: base, count: lineData.count)
            }
        }
    }

    func requestSnapshotFromActiveStream(timeoutSeconds: Double) -> Data? {
        let reqId = UUID().uuidString
        let waiter = SnapshotWaiter()
        lock.lock()
        guard !stopped, process?.isRunning == true else {
            lock.unlock()
            return nil
        }
        snapshotWaiters[reqId] = waiter
        lock.unlock()

        let cmd = CaptureInputCommand(type: "snapshot", requestId: reqId)
        if let data = try? JSONEncoder().encode(cmd) {
            sendInputCommandJSON(data)
        }

        _ = waiter.sem.wait(timeout: .now() + timeoutSeconds)
        lock.lock()
        snapshotWaiters.removeValue(forKey: reqId)
        lock.unlock()
        return waiter.pngData
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let timer = idleTimer
        idleTimer = nil
        let proc = process
        let inPipe = stdinPipe
        let currentViewers = Array(viewers.values)
        viewers.removeAll()
        let pendingSnaps = Array(snapshotWaiters.values)
        snapshotWaiters.removeAll()
        lock.unlock()

        timer?.cancel()
        for snap in pendingSnaps {
            snap.sem.signal()
        }

        if let inPipe {
            try? inPipe.fileHandleForWriting.close()
        }
        if let proc, proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                if proc.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
        for v in currentViewers {
            v.close(code: 1000)
        }
        onTerminated(artifact.id)
    }

    private func startWorkerProcess() {
        let proc = Process()
        proc.executableURL = binaryURL
        var args = ["--stream"]
        args.append(contentsOf: CaptureSessionManager.targetArguments(for: artifact))
        args.append(contentsOf: ["--fps", "15", "--max-width", "1280", "--quality", "0.78"])
        proc.arguments = args

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        lock.lock()
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        lock.unlock()

        do {
            try proc.run()
        } catch {
            broadcastError("启动 MomusCapture 失败：\(error.localizedDescription)")
            stop()
            return
        }

        // Drain stderr into small tail string
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fd = errPipe.fileHandleForReading.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 4096)
            var collected = Data()
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                collected.append(contentsOf: buf[0..<n])
                if collected.count > 4096 {
                    collected.removeFirst(collected.count - 4096)
                }
            }
            if let self, !collected.isEmpty {
                let tail = String(decoding: collected, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                self.lock.lock()
                self.lastStderrTail = tail
                self.lock.unlock()
            }
        }

        // Read MMF1 framed binary stream from stdout
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.readMMF1StreamLoop(fd: outPipe.fileHandleForReading.fileDescriptor)
        }
    }

    private func readMMF1StreamLoop(fd: Int32) {
        let magic: [UInt8] = [0x4D, 0x4D, 0x46, 0x31] // "MMF1"
        var buf: [UInt8] = []
        var readChunk = [UInt8](repeating: 0, count: MomusConstants.streamChunkSize)

        func fillBuffer() -> Bool {
            while true {
                let n = Darwin.read(fd, &readChunk, readChunk.count)
                if n > 0 {
                    buf.append(contentsOf: readChunk[0..<n])
                    return true
                } else if n == 0 {
                    return false
                } else {
                    if errno == EINTR { continue }
                    return false
                }
            }
        }

        while true {
            // Ensure at least 13-byte header
            while buf.count < 13 {
                if !fillBuffer() {
                    handleStreamEnded()
                    return
                }
            }

            // Resync magic if needed
            if !(buf[0] == magic[0] && buf[1] == magic[1] && buf[2] == magic[2] && buf[3] == magic[3]) {
                if let idx = findMagic(magic, in: buf) {
                    buf.removeFirst(idx)
                } else {
                    if buf.count > 3 {
                        buf.removeFirst(buf.count - 3)
                    }
                    if !fillBuffer() {
                        handleStreamEnded()
                        return
                    }
                }
                continue
            }

            let rawType = buf[4]
            let metaLen = (UInt32(buf[5]) << 24) | (UInt32(buf[6]) << 16) | (UInt32(buf[7]) << 8) | UInt32(buf[8])
            let payloadLen = (UInt32(buf[9]) << 24) | (UInt32(buf[10]) << 16) | (UInt32(buf[11]) << 8) | UInt32(buf[12])

            // Guard against corrupted lengths
            if metaLen > 1_048_576 || payloadLen > 33_554_432 {
                buf.removeFirst(4)
                continue
            }

            let totalNeeded = 13 + Int(metaLen) + Int(payloadLen)
            while buf.count < totalNeeded {
                if !fillBuffer() {
                    handleStreamEnded()
                    return
                }
            }

            autoreleasepool {
                let metaStart = 13
                let metaEnd = metaStart + Int(metaLen)
                let payloadEnd = metaEnd + Int(payloadLen)
                let metaData = Data(buf[metaStart..<metaEnd])
                let payloadData = Data(buf[metaEnd..<payloadEnd])
                buf.removeFirst(totalNeeded)
                if buf.isEmpty && buf.capacity > 512 * 1024 {
                    buf.removeAll(keepingCapacity: false)
                }

                guard let packetType = CapturePacketType(rawValue: rawType) else { return }
                handlePacket(type: packetType, metaData: metaData, payloadData: payloadData)
            }
        }
    }

    private func findMagic(_ magic: [UInt8], in buf: [UInt8]) -> Int? {
        guard buf.count >= 4 else { return nil }
        for i in 0...(buf.count - 4) {
            if buf[i] == magic[0] && buf[i + 1] == magic[1] && buf[i + 2] == magic[2] && buf[i + 3] == magic[3] {
                return i
            }
        }
        return nil
    }

    private func handlePacket(type: CapturePacketType, metaData: Data, payloadData: Data) {
        switch type {
        case .jpegFrame:
            // WS binary frame layout: [metaLen: UInt32 BE][metaJSON][JPEG bytes]
            var wsPayload = Data(capacity: 4 + metaData.count + payloadData.count)
            let lenBE = UInt32(metaData.count).bigEndian
            withUnsafeBytes(of: lenBE) { wsPayload.append(contentsOf: $0) }
            wsPayload.append(metaData)
            wsPayload.append(payloadData)

            let targets = activeViewersSnapshot()
            for viewer in targets {
                _ = viewer.trySendBinaryFrame(wsPayload)
            }

        case .pngSnapshot:
            // Extract requestId & dimensions from metaJSON if present
            let metaObj = (try? JSONSerialization.jsonObject(with: metaData)) as? [String: Any] ?? [:]
            let reqId = metaObj["requestId"] as? String

            if let reqId {
                lock.lock()
                let waiter = snapshotWaiters.removeValue(forKey: reqId)
                lock.unlock()
                if let waiter {
                    waiter.pngData = payloadData
                    waiter.sem.signal()
                }
            }

            // Broadcast snapshot JSON to WS viewers
            var msgObj = metaObj
            msgObj["type"] = "snapshot"
            msgObj["mimeType"] = "image/png"
            msgObj["dataBase64"] = payloadData.base64EncodedString()
            if let textData = try? JSONSerialization.data(withJSONObject: msgObj) {
                for viewer in activeViewersSnapshot() {
                    _ = viewer.sendTextData(textData)
                }
            }

        case .statusJson:
            let textData = normalizeTypedJSON(metaData, forcedType: "status")
            lock.lock()
            lastStatusJSON = textData
            lock.unlock()
            for viewer in activeViewersSnapshot() {
                _ = viewer.sendTextData(textData)
            }

        case .errorJson:
            let textData = normalizeTypedJSON(metaData, forcedType: "error")
            for viewer in activeViewersSnapshot() {
                _ = viewer.sendTextData(textData)
            }
        }
    }

    private func normalizeTypedJSON(_ metaData: Data, forcedType: String) -> Data {
        if var obj = (try? JSONSerialization.jsonObject(with: metaData)) as? [String: Any] {
            if obj["type"] == nil {
                obj["type"] = forcedType
            }
            if let encoded = try? JSONSerialization.data(withJSONObject: obj) {
                return encoded
            }
        }
        let fallbackText = String(decoding: metaData, as: UTF8.self)
        let wrapped: [String: Any] = ["type": forcedType, "message": fallbackText]
        return (try? JSONSerialization.data(withJSONObject: wrapped)) ?? Data("{\"type\":\"\(forcedType)\"}".utf8)
    }

    private func handleStreamEnded() {
        lock.lock()
        let wasStopped = stopped
        let stderrTail = lastStderrTail
        lock.unlock()

        if !wasStopped {
            let msg = stderrTail.isEmpty ? "MomusCapture 采集流已断开" : "MomusCapture 已退出：\(stderrTail)"
            broadcastError(msg)
        }
        stop()
    }

    private func broadcastError(_ message: String) {
        let obj: [String: Any] = ["type": "error", "message": message]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        for viewer in activeViewersSnapshot() {
            _ = viewer.sendTextData(data)
        }
    }

    private func activeViewersSnapshot() -> [WebSocketConnection] {
        lock.lock()
        defer { lock.unlock() }
        return Array(viewers.values)
    }
}
