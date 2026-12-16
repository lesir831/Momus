// Sources/MomusServer/MomusHTTPServer.swift
import Darwin
import Foundation
import MomusShared
import MomusStorage

// MARK: - API Response Envelopes

private struct TargetsResponse: Encodable {
    let ok = true
    let targets: [LiveTargetInfo]
}

private struct TaskListResponse: Encodable {
    let ok = true
    let tasks: [TaskRecord]
}

private struct TaskCreateResponse: Encodable {
    let ok = true
    let task: TaskRecord
    let reviewUrl: String
}

private struct TaskSingleResponse: Encodable {
    let ok = true
    let task: TaskRecord
}

private struct TaskDetailEnvelope: Encodable {
    let ok = true
    let task: TaskRecord
    let artifacts: [ArtifactRecord]
    let feedback: [FeedbackRecord]
    let reviewUrl: String?
}

private struct DeleteResponse: Encodable {
    let ok = true
    let deleted = true
}

private struct ArtifactSingleResponse: Encodable {
    let ok = true
    let artifact: ArtifactRecord
}

private struct PreviewSingleResponse: Encodable {
    let ok = true
    let preview: WebPreviewInfo
}

private struct FeedbackListResponse: Encodable {
    let ok = true
    let feedback: [FeedbackRecord]
    let latestPayload: FeedbackDeliveryPayload?
}

private struct FeedbackCreateResponse: Encodable {
    let ok = true
    let feedback: FeedbackRecord
    let payload: FeedbackDeliveryPayload
}

private struct PatchTaskRequest: Decodable {
    let status: TaskStatus
}

// SSE Event Payloads
private struct TaskEventPayload: Encodable {
    let task: TaskRecord
}

private struct TaskDeletedEventPayload: Encodable {
    let taskId: String
}

private struct ArtifactAddedEventPayload: Encodable {
    let taskId: String
    let artifact: ArtifactRecord
}

private struct ArtifactDeletedEventPayload: Encodable {
    let taskId: String
    let artifactId: String
}

private struct FeedbackEventPayload: Encodable {
    let taskId: String
    let feedback: FeedbackRecord
}

// MARK: - Core Ultra-Low-Memory HTTP / SSE / WebSocket Server

public final class MomusHTTPServer: MomusServerRunnerProtocol, @unchecked Sendable {
    public let options: MomusServerOptions
    public let store: MomusStore
    public private(set) var boundPort: UInt16

    public var actualPort: UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return boundPort
    }

    private let stateLock = NSLock()
    private var listeningFd: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var idleTrimTimer: DispatchSourceTimer?
    private var isRunning = false
    private var activeHTTPRequests = 0

    private let acceptQueue = DispatchQueue(label: "net.lesir.momus.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "net.lesir.momus.http.worker", qos: .userInitiated, attributes: .concurrent)
    private let longLivedQueue = DispatchQueue(label: "net.lesir.momus.http.longlived", qos: .userInitiated, attributes: .concurrent)
    private let workerConcurrencyLimit = DispatchSemaphore(value: 64)
    private let maintenanceQueue = DispatchQueue(label: "net.lesir.momus.maintenance", qos: .utility)

    private let eventHub: EventHub
    private let captureManager: CaptureSessionManager
    private let previewManager: WebPreviewManager
    private let feedbackDispatcher: FeedbackDispatcher
    private let resolvedWebDir: URL?

    public init(
        options: MomusServerOptions,
        store: MomusStore,
        feedbackCommandRunner: FeedbackCommandRunner? = nil
    ) {
        self.options = options
        self.store = store
        self.boundPort = options.port
        self.resolvedWebDir = Self.resolveWebDirectory(explicit: options.webDirectory)

        self.feedbackDispatcher = FeedbackDispatcher(store: store, commandRunner: feedbackCommandRunner)

        // Wire sub-managers with callbacks to release idle memory once all active streams/processes drain
        final class IdleCallbackBox: @unchecked Sendable {
            var handler: (@Sendable () -> Void)?
        }
        let trimBox = IdleCallbackBox()
        let idleCallback: @Sendable () -> Void = {
            trimBox.handler?()
        }

        self.eventHub = EventHub(onIdleChange: idleCallback)
        self.captureManager = CaptureSessionManager(
            explicitBinaryURL: options.captureBinaryURL,
            idleTimeoutProvider: { [store] in
                store.loadConfig().captureIdleTimeoutSeconds
            },
            onIdleChange: idleCallback
        )
        self.previewManager = WebPreviewManager(
            idleTimeoutProvider: { [store] in
                store.loadConfig().webPreviewIdleTimeoutSeconds
            },
            onIdleChange: idleCallback
        )

        trimBox.handler = { [weak self] in
            self?.trimMemoryIfIdle()
        }
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    public func start() throws {
        stateLock.lock()
        if isRunning {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        POSIXSocket.ignoreSigPipe()
        let (fd, actual) = try POSIXSocket.createListeningSocket(host: options.host, port: options.port)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        let trimTimer = DispatchSource.makeTimerSource(queue: maintenanceQueue)
        trimTimer.schedule(deadline: .now() + 15.0, repeating: 15.0, leeway: .seconds(2))
        trimTimer.setEventHandler { [weak self] in
            self?.trimMemoryIfIdle()
        }

        stateLock.lock()
        self.listeningFd = fd
        self.boundPort = actual
        self.acceptSource = source
        self.idleTrimTimer = trimTimer
        self.isRunning = true
        stateLock.unlock()

        source.resume()
        trimTimer.resume()

        // Publish runtime.json
        let localUrl = "http://127.0.0.1:\(actual)"
        let lanUrls = POSIXSocket.lanURLs(port: actual)
        let runtimeState = RuntimeState(
            pid: getpid(),
            host: options.host,
            port: actual,
            localUrl: localUrl,
            lanUrls: lanUrls,
            startedAt: ISO8601Clock.now(),
            version: MomusConstants.version
        )
        try? store.writeRuntimeState(runtimeState)
    }

    public func stop() {
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        isRunning = false
        let src = acceptSource
        acceptSource = nil
        let timer = idleTrimTimer
        idleTrimTimer = nil
        listeningFd = -1
        stateLock.unlock()

        timer?.cancel()
        src?.cancel()
        eventHub.stopAll()
        captureManager.stopAll()
        previewManager.stopAll()
        store.removeRuntimeState(expectedPID: getpid())
        store.releaseMemory()
        MomusConstants.releaseIdleMemory()
    }

    public func runUntilSignal() throws {
        try start()

        let stopSem = DispatchSemaphore(value: 0)
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: maintenanceQueue)
        let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: maintenanceQueue)

        sigIntSource.setEventHandler { stopSem.signal() }
        sigTermSource.setEventHandler { stopSem.signal() }
        sigIntSource.resume()
        sigTermSource.resume()

        stopSem.wait()

        sigIntSource.cancel()
        sigTermSource.cancel()
        stop()
    }

    // MARK: - Idle Memory Hygiene

    private func trimMemoryIfIdle() {
        stateLock.lock()
        let activeReq = activeHTTPRequests
        stateLock.unlock()
        guard activeReq == 0,
              eventHub.activeSseClientCount == 0,
              eventHub.activeWaiterCount == 0,
              captureManager.activeWorkerCount == 0,
              previewManager.activeProcessCount == 0 else {
            return
        }
        store.releaseMemory()
        MomusConstants.releaseIdleMemory()
    }

    // MARK: - Accept & Dispatch Loop

    private func acceptPendingConnections() {
        stateLock.lock()
        let lfd = listeningFd
        let running = isRunning
        stateLock.unlock()
        guard running, lfd >= 0 else { return }

        while true {
            guard let clientFd = POSIXSocket.acceptClient(listeningFd: lfd) else {
                break
            }
            workerQueue.async { [weak self] in
                guard let self else {
                    Darwin.close(clientFd)
                    return
                }
                self.workerConcurrencyLimit.wait()
                self.incrementActiveHTTP(1)
                var ownershipTransferred = false
                defer {
                    self.incrementActiveHTTP(-1)
                    self.workerConcurrencyLimit.signal()
                    if !ownershipTransferred {
                        Darwin.shutdown(clientFd, SHUT_RDWR)
                        Darwin.close(clientFd)
                    }
                }
                autoreleasepool {
                    ownershipTransferred = self.handleConnection(fd: clientFd)
                }
            }
        }
    }

    private func incrementActiveHTTP(_ delta: Int) {
        stateLock.lock()
        activeHTTPRequests = max(0, activeHTTPRequests + delta)
        stateLock.unlock()
    }

    /// Handles a single accepted client socket. Returns `true` if socket ownership was transferred
    /// to a long-lived SSE / wait / WebSocket handler (so the short-lived worker MUST NOT close `fd`).
    private func handleConnection(fd: Int32) -> Bool {
        POSIXSocket.setTimeouts(fd, readSeconds: 30, writeSeconds: 30)
        let reader = SocketReader(fd: fd)
        let writer = HTTPResponseWriter(fd: fd)

        let head: HTTPRequestHead
        do {
            let block = try reader.readHTTPHeaderBlock(maxBytes: 65_536)
            head = try HTTPRequestHead.parse(from: block)
        } catch SocketError.eof {
            return false
        } catch SocketError.headerTooLarge {
            _ = try? writer.sendError("HTTP 请求头过大", status: 431, code: "ERR_HEADER_TOO_LARGE")
            return false
        } catch {
            _ = try? writer.sendError("无效的 HTTP 请求：\(error.localizedDescription)", status: 400, code: "ERR_BAD_REQUEST")
            return false
        }

        // CORS preflight
        if head.method == "OPTIONS" {
            _ = try? writer.sendEmpty(
                status: 204,
                extraHeaders: [
                    ("Access-Control-Allow-Methods", "GET, POST, PATCH, PUT, DELETE, OPTIONS, HEAD"),
                    ("Access-Control-Allow-Headers", "Content-Type, Authorization, X-Momus-Filename, X-Momus-Source, X-Momus-Title, X-Momus-Kind, X-Momus-Round"),
                    ("Access-Control-Max-Age", "600"),
                ]
            )
            return false
        }

        // Optional auth check (when authToken is configured via options or config.json)
        if !checkAuthorization(head: head) {
            _ = try? writer.sendError("未授权访问，请提供有效的认证令牌", status: 401, code: "ERR_UNAUTHORIZED")
            return false
        }

        do {
            return try routeRequest(head: head, reader: reader, writer: writer)
        } catch let err as MomusStoreError {
            switch err {
            case .notFound(let msg):
                _ = try? writer.sendError(msg, status: 404, code: "ERR_NOT_FOUND")
            case .invalidInput(let msg):
                _ = try? writer.sendError(msg, status: 400, code: "ERR_INVALID_INPUT")
            default:
                _ = try? writer.sendError(err.localizedDescription, status: 500, code: "ERR_STORAGE")
            }
            return false
        } catch SocketError.bodyTooLarge {
            _ = try? writer.sendError("请求体超过允许大小限制", status: 413, code: "ERR_PAYLOAD_TOO_LARGE")
            return false
        } catch {
            _ = try? writer.sendError("服务器内部错误：\(error.localizedDescription)", status: 500, code: "ERR_INTERNAL")
            return false
        }
    }

    private func checkAuthorization(head: HTTPRequestHead) -> Bool {
        let configured = options.authToken ?? store.loadConfig().authToken
        guard let token = configured?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            return true
        }
        // Always allow health probe & UI static shell
        if head.path == "/api/health" || head.path == "/" || head.path.hasPrefix("/momus-ui/") || head.path.hasPrefix("/tasks/") || head.path == "/tasks" {
            return true
        }
        if !head.path.hasPrefix("/api/") && !head.path.hasPrefix("/ws/") {
            return true
        }
        if let auth = head.header("authorization"), auth == "Bearer \(token)" {
            return true
        }
        if head.queryItems["token"] == token {
            return true
        }
        if head.cookies["momus_token"] == token {
            return true
        }
        return false
    }

    // MARK: - Router

    private func routeRequest(
        head: HTTPRequestHead,
        reader: SocketReader,
        writer: HTTPResponseWriter
    ) throws -> Bool {
        let path = head.path
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let method = head.method

        // 1. Live WebSocket stream: GET /ws/live/:artifactId
        if segments.count == 3 && segments[0] == "ws" && segments[1] == "live" && method == "GET" {
            return try handleLiveWebSocket(artifactId: segments[2], head: head, reader: reader, writer: writer)
        }

        // 2. REST & SSE API: /api/*
        if segments.first == "api" {
            return try routeAPI(segments: segments, head: head, reader: reader, writer: writer)
        }

        // 3. Interactive Web Preview: ANY /p/:artifactId and /p/:artifactId/*
        if segments.count >= 2 && segments[0] == "p" {
            let artifactId = segments[1]
            guard let artifact = try store.getArtifact(id: artifactId) else {
                try writer.sendError("未找到预览产物：\(artifactId)", status: 404, code: "ERR_NOT_FOUND")
                return false
            }
            let prefix = "/p/\(artifactId)"
            let subpath: String
            if head.rawPath.hasPrefix(prefix) {
                let tail = String(head.rawPath.dropFirst(prefix.count))
                subpath = tail.isEmpty ? "/" : tail
            } else {
                subpath = "/"
            }
            if head.isWebSocketUpgrade {
                // Move long-lived proxied WS tunnel (HMR) off the bounded short-lived worker semaphore
                longLivedQueue.async { [weak self] in
                    defer {
                        Darwin.shutdown(reader.fd, SHUT_RDWR)
                        Darwin.close(reader.fd)
                    }
                    autoreleasepool {
                        _ = try? self?.previewManager.handleRequest(
                            artifact: artifact,
                            subpath: subpath,
                            head: head,
                            reader: reader,
                            writer: writer
                        )
                    }
                }
                return true
            }
            try previewManager.handleRequest(artifact: artifact, subpath: subpath, head: head, reader: reader, writer: writer)
            return false
        }

        // 4. Momus Web UI static files: GET/HEAD /momus-ui/*
        if segments.first == "momus-ui" && (method == "GET" || method == "HEAD") {
            let rel = segments.dropFirst().joined(separator: "/")
            try serveWebUIAsset(relativePath: rel, head: head, writer: writer)
            return false
        }

        // 5. Momus SPA entry: GET/HEAD `/`, `/tasks`, `/tasks/:id` (skip WS upgrade so root HMR WS falls through to preview proxy!)
        if !head.isWebSocketUpgrade
            && (method == "GET" || method == "HEAD")
            && (path == "/" || path == "/tasks" || (segments.count == 2 && segments[0] == "tasks")) {
            try serveWebUIIndex(head: head, writer: writer)
            return false
        }

        // 6. Referer / `momus_preview` cookie single-port fallback for root-relative web app assets
        // (e.g., `/assets/*`, `/src/*`, `/@vite/client`, `/_next/*`, HMR WebSocket upgrades)
        if let fallbackArtifactId = WebPreviewManager.resolveFallbackArtifactId(head: head),
           let artifact = try store.getArtifact(id: fallbackArtifactId),
           (artifact.kind == .webSource || artifact.kind == .webUrl) {
            if head.isWebSocketUpgrade {
                longLivedQueue.async { [weak self] in
                    defer {
                        Darwin.shutdown(reader.fd, SHUT_RDWR)
                        Darwin.close(reader.fd)
                    }
                    autoreleasepool {
                        _ = try? self?.previewManager.handleRequest(
                            artifact: artifact,
                            subpath: head.rawPath,
                            head: head,
                            reader: reader,
                            writer: writer
                        )
                    }
                }
                return true
            }
            try previewManager.handleRequest(
                artifact: artifact,
                subpath: head.rawPath,
                head: head,
                reader: reader,
                writer: writer
            )
            return false
        }

        try writer.sendError("未找到路由：\(method) \(path)", status: 404, code: "ERR_NOT_FOUND")
        return false
    }

    // MARK: - API Router (`/api/*`)

    private func routeAPI(
        segments: [String],
        head: HTTPRequestHead,
        reader: SocketReader,
        writer: HTTPResponseWriter
    ) throws -> Bool {
        let method = head.method

        // GET /api/health
        if segments == ["api", "health"] && method == "GET" {
            let port = actualPort
            let resp = HealthResponse(
                ok: true,
                version: MomusConstants.version,
                bundleId: MomusConstants.bundleIdentifier,
                host: options.host,
                port: port,
                localUrl: "http://127.0.0.1:\(port)",
                lanUrls: POSIXSocket.lanURLs(port: port),
                memory: MomusConstants.currentMemoryStats(),
                activeCaptureWorkers: captureManager.activeWorkerCount,
                activeWebPreviews: previewManager.activeProcessCount,
                activeSseClients: eventHub.activeSseClientCount,
                taskCount: (try? store.taskCount()) ?? 0
            )
            try writer.sendJSON(resp, status: 200)
            return false
        }

        // GET /api/targets
        if segments == ["api", "targets"] && method == "GET" {
            do {
                let targets = try captureManager.listTargets()
                try writer.sendJSON(TargetsResponse(targets: targets), status: 200)
            } catch let err as CaptureManagerError {
                let status: Int
                switch err {
                case .binaryNotFound: status = 503
                case .timeout: status = 504
                default: status = 500
                }
                try writer.sendError(err.localizedDescription, status: status, code: "ERR_CAPTURE_TARGETS")
            }
            return false
        }

        // GET /api/events (SSE)
        if segments == ["api", "events"] && method == "GET" {
            eventHub.attachSSEClient(fd: reader.fd)
            return true // Ownership transferred to EventHub
        }

        // /api/tasks
        if segments == ["api", "tasks"] {
            if method == "GET" {
                let status = head.queryItems["status"].flatMap { $0.isEmpty ? nil : TaskStatus(rawValue: $0) }
                let project = head.queryItems["project"]
                let agent = head.queryItems["agent"]
                let query = head.queryItems["q"]
                let tasks = try store.listTasks(status: status, project: project, agent: agent, query: query)
                try writer.sendJSON(TaskListResponse(tasks: tasks), status: 200)
                return false
            }
            if method == "POST" {
                let body = try HTTPBodyStream(reader: reader, head: head, maxBytes: 2 * 1024 * 1024).readAllToData()
                let req: CreateTaskRequest
                do {
                    req = try JSONDecoder().decode(CreateTaskRequest.self, from: body)
                } catch {
                    try writer.sendError("无效的创建任务 JSON：\(error.localizedDescription)", status: 400, code: "ERR_INVALID_JSON")
                    return false
                }
                let task = try store.createTask(req)
                let reviewUrl = "\(reviewBaseURL(from: head))/tasks/\(task.id)"
                eventHub.broadcast(event: "task_created", payload: TaskEventPayload(task: task))
                try writer.sendJSON(TaskCreateResponse(task: task, reviewUrl: reviewUrl), status: 201)
                return false
            }
            try writer.sendError("方法不允许", status: 405, code: "ERR_METHOD_NOT_ALLOWED")
            return false
        }

        // /api/tasks/:taskId
        if segments.count == 3 && segments[1] == "tasks" {
            let taskId = segments[2]
            if method == "GET" {
                guard let detail = try store.getTaskDetail(id: taskId, reviewBaseUrl: reviewBaseURL(from: head)) else {
                    try writer.sendError("任务不存在：\(taskId)", status: 404, code: "ERR_NOT_FOUND")
                    return false
                }
                let env = TaskDetailEnvelope(
                    task: detail.task,
                    artifacts: detail.artifacts,
                    feedback: detail.feedback,
                    reviewUrl: detail.reviewUrl
                )
                try writer.sendJSON(env, status: 200)
                return false
            }
            if method == "PATCH" {
                let body = try HTTPBodyStream(reader: reader, head: head, maxBytes: 512 * 1024).readAllToData()
                let patch: PatchTaskRequest
                do {
                    patch = try JSONDecoder().decode(PatchTaskRequest.self, from: body)
                } catch {
                    try writer.sendError("无效的任务更新 JSON：\(error.localizedDescription)", status: 400, code: "ERR_INVALID_JSON")
                    return false
                }
                guard let updated = try store.updateTaskStatus(id: taskId, status: patch.status) else {
                    try writer.sendError("任务不存在：\(taskId)", status: 404, code: "ERR_NOT_FOUND")
                    return false
                }
                eventHub.broadcast(event: "task_updated", payload: TaskEventPayload(task: updated))
                try writer.sendJSON(TaskSingleResponse(task: updated), status: 200)
                return false
            }
            if method == "DELETE" {
                if let artifacts = try? store.listArtifacts(taskId: taskId, round: nil) {
                    for art in artifacts {
                        captureManager.stopSession(artifactId: art.id)
                        _ = previewManager.stop(artifactId: art.id)
                    }
                }
                let deleted = try store.deleteTask(id: taskId)
                guard deleted else {
                    try writer.sendError("任务不存在：\(taskId)", status: 404, code: "ERR_NOT_FOUND")
                    return false
                }
                eventHub.broadcast(event: "task_deleted", payload: TaskDeletedEventPayload(taskId: taskId))
                try writer.sendJSON(DeleteResponse(), status: 200)
                return false
            }
            try writer.sendError("方法不允许", status: 405, code: "ERR_METHOD_NOT_ALLOWED")
            return false
        }

        // /api/tasks/:taskId/<subresource>
        if segments.count == 4 && segments[1] == "tasks" {
            let taskId = segments[2]
            let sub = segments[3]

            // POST /api/tasks/:taskId/rounds
            if sub == "rounds" && method == "POST" {
                let body = try HTTPBodyStream(reader: reader, head: head, maxBytes: 512 * 1024).readAllToData()
                let req: NewRoundRequest
                if body.isEmpty {
                    req = NewRoundRequest()
                } else {
                    do {
                        req = try JSONDecoder().decode(NewRoundRequest.self, from: body)
                    } catch {
                        try writer.sendError("无效的新轮次 JSON：\(error.localizedDescription)", status: 400, code: "ERR_INVALID_JSON")
                        return false
                    }
                }
                guard let updated = try store.advanceRound(
                    taskId: taskId,
                    note: req.note,
                    sessionId: req.sessionId,
                    agentName: req.agentName
                ) else {
                    try writer.sendError("任务不存在：\(taskId)", status: 404, code: "ERR_NOT_FOUND")
                    return false
                }
                eventHub.broadcast(event: "task_updated", payload: TaskEventPayload(task: updated))
                try writer.sendJSON(TaskSingleResponse(task: updated), status: 200)
                return false
            }

            // POST /api/tasks/:taskId/artifacts
            if sub == "artifacts" && method == "POST" {
                try handleCreateArtifactJSON(taskId: taskId, head: head, reader: reader, writer: writer)
                return false
            }

            // POST /api/tasks/:taskId/upload
            if sub == "upload" && method == "POST" {
                try handleStreamingUpload(taskId: taskId, head: head, reader: reader, writer: writer)
                return false
            }

            // GET / POST /api/tasks/:taskId/feedback
            if sub == "feedback" {
                if method == "GET" {
                    guard try store.getTask(id: taskId) != nil else {
                        try writer.sendError("任务不存在：\(taskId)", status: 404, code: "ERR_NOT_FOUND")
                        return false
                    }
                    let items = try store.listFeedback(taskId: taskId)
                    let latestPayload = items.first.flatMap { try? store.buildFeedbackDeliveryPayload(feedbackId: $0.id) }
                    try writer.sendJSON(FeedbackListResponse(feedback: items, latestPayload: latestPayload), status: 200)
                    return false
                }
                if method == "POST" {
                    try handleCreateFeedback(taskId: taskId, head: head, reader: reader, writer: writer)
                    return false
                }
                try writer.sendError("方法不允许", status: 405, code: "ERR_METHOD_NOT_ALLOWED")
                return false
            }

            // GET /api/tasks/:taskId/wait
            if sub == "wait" && method == "GET" {
                return try handleTaskWait(taskId: taskId, head: head, reader: reader, writer: writer)
            }
        }

        // DELETE /api/artifacts/:artifactId
        if segments.count == 3 && segments[1] == "artifacts" && method == "DELETE" {
            let artifactId = segments[2]
            guard let existing = try store.getArtifact(id: artifactId) else {
                try writer.sendError("产物不存在：\(artifactId)", status: 404, code: "ERR_NOT_FOUND")
                return false
            }
            captureManager.stopSession(artifactId: artifactId)
            _ = previewManager.stop(artifactId: artifactId)
            _ = try store.deleteArtifact(id: artifactId)
            eventHub.broadcast(
                event: "artifact_deleted",
                payload: ArtifactDeletedEventPayload(taskId: existing.taskId, artifactId: artifactId)
            )
            try writer.sendJSON(DeleteResponse(), status: 200)
            return false
        }

        // GET/HEAD /api/artifacts/:artifactId/content
        if segments.count == 4 && segments[1] == "artifacts" && segments[3] == "content" && (method == "GET" || method == "HEAD") {
            let artifactId = segments[2]
            guard let artifact = try store.getArtifact(id: artifactId) else {
                try writer.sendError("产物不存在：\(artifactId)", status: 404, code: "ERR_NOT_FOUND")
                return false
            }
            guard let path = artifact.storagePath ?? artifact.metadata.originalPath,
                  FileManager.default.fileExists(atPath: path) else {
                try writer.sendError("产物文件不存在或不支持直接下载", status: 404, code: "ERR_NOT_FOUND")
                return false
            }
            let wantsDownload = (head.queryItems["download"] == "1" || head.queryItems["download"]?.lowercased() == "true")
            let dlName = wantsDownload ? (artifact.filename ?? URL(fileURLWithPath: path).lastPathComponent) : nil
            try writer.streamFile(
                atPath: path,
                contentType: artifact.mimeType ?? MomusConstants.mimeType(forPath: path),
                rangeHeader: head.header("range"),
                downloadFilename: dlName,
                headOnly: method == "HEAD"
            )
            return false
        }

        // /api/previews/:artifactId/<status|start|stop>
        if segments.count == 4 && segments[1] == "previews" {
            let artifactId = segments[2]
            let action = segments[3]
            guard let artifact = try store.getArtifact(id: artifactId) else {
                try writer.sendError("产物不存在：\(artifactId)", status: 404, code: "ERR_NOT_FOUND")
                return false
            }
            if action == "status" && method == "GET" {
                try writer.sendJSON(PreviewSingleResponse(preview: previewManager.status(for: artifact)), status: 200)
                return false
            }
            if action == "start" && method == "POST" {
                try writer.sendJSON(PreviewSingleResponse(preview: previewManager.start(for: artifact)), status: 200)
                return false
            }
            if action == "stop" && method == "POST" {
                try writer.sendJSON(PreviewSingleResponse(preview: previewManager.stop(artifactId: artifactId)), status: 200)
                return false
            }
        }

        // /api/feedback/:feedbackId/<image|dispatch>
        if segments.count == 4 && segments[1] == "feedback" {
            let feedbackId = segments[2]
            let action = segments[3]
            guard let feedback = try store.getFeedback(id: feedbackId) else {
                try writer.sendError("反馈不存在：\(feedbackId)", status: 404, code: "ERR_NOT_FOUND")
                return false
            }

            if action == "image" && (method == "GET" || method == "HEAD") {
                let wantsRaw = (head.queryItems["raw"] == "1" || head.queryItems["raw"]?.lowercased() == "true")
                let path = wantsRaw ? (feedback.rawImagePath ?? feedback.annotatedImagePath) : (feedback.annotatedImagePath ?? feedback.rawImagePath)
                guard let path, FileManager.default.fileExists(atPath: path) else {
                    try writer.sendError("该反馈没有对应的截图文件", status: 404, code: "ERR_NOT_FOUND")
                    return false
                }
                let wantsDownload = (head.queryItems["download"] == "1")
                let dlName = wantsDownload ? URL(fileURLWithPath: path).lastPathComponent : nil
                try writer.streamFile(
                    atPath: path,
                    contentType: "image/png",
                    rangeHeader: head.header("range"),
                    downloadFilename: dlName,
                    headOnly: method == "HEAD"
                )
                return false
            }

            if action == "dispatch" && method == "POST" {
                let updated = feedbackDispatcher.dispatchSynchronously(
                    feedbackId: feedbackId,
                    config: store.loadConfig(),
                    onUpdated: { [weak self] rec in
                        self?.eventHub.broadcast(
                            event: "feedback_updated",
                            payload: FeedbackEventPayload(taskId: rec.taskId, feedback: rec)
                        )
                    }
                ) ?? feedback
                guard let payload = try store.buildFeedbackDeliveryPayload(feedbackId: feedbackId) else {
                    try writer.sendError("无法构建反馈回传载荷", status: 500, code: "ERR_INTERNAL")
                    return false
                }
                try writer.sendJSON(FeedbackCreateResponse(feedback: updated, payload: payload), status: 200)
                return false
            }
        }

        // GET /api/live/:artifactId/snapshot.png
        if segments.count == 4 && segments[1] == "live" && segments[3] == "snapshot.png" && method == "GET" {
            let artifactId = segments[2]
            guard let artifact = try store.getArtifact(id: artifactId) else {
                try writer.sendError("产物不存在：\(artifactId)", status: 404, code: "ERR_NOT_FOUND")
                return false
            }
            do {
                let png = try captureManager.captureSnapshotPNG(for: artifact)
                try writer.sendBytes(
                    png,
                    status: 200,
                    contentType: "image/png",
                    extraHeaders: [("Cache-Control", "no-store")]
                )
            } catch let err as CaptureManagerError {
                let status: Int
                switch err {
                case .binaryNotFound: status = 503
                case .unsupportedArtifactKind: status = 400
                case .timeout: status = 504
                case .processFailed: status = 500
                }
                try writer.sendError(err.localizedDescription, status: status, code: "ERR_LIVE_SNAPSHOT")
            }
            return false
        }

        try writer.sendError("未找到 API 接口：\(method) \(head.path)", status: 404, code: "ERR_NOT_FOUND")
        return false
    }

    // MARK: - Artifact JSON Creation

    private func handleCreateArtifactJSON(
        taskId: String,
        head: HTTPRequestHead,
        reader: SocketReader,
        writer: HTTPResponseWriter
    ) throws {
        guard try store.getTask(id: taskId) != nil else {
            try writer.sendError("任务不存在：\(taskId)", status: 404, code: "ERR_NOT_FOUND")
            return
        }
        let body = try HTTPBodyStream(reader: reader, head: head, maxBytes: 4 * 1024 * 1024).readAllToData()
        var req: CreateArtifactRequest
        do {
            req = try JSONDecoder().decode(CreateArtifactRequest.self, from: body)
        } catch {
            try writer.sendError("无效的产物 JSON：\(error.localizedDescription)", status: 400, code: "ERR_INVALID_JSON")
            return
        }

        var meta = req.metadata ?? ArtifactMetadata()
        var storedPath: String?
        var sizeBytes: Int64 = 0
        let forcedId = MomusStore.generateShortId(prefix: "art")

        if let localPath = req.localPath?.trimmingCharacters(in: .whitespacesAndNewlines), !localPath.isEmpty {
            let expanded = (localPath as NSString).expandingTildeInPath
            let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir) else {
                try writer.sendError("本地路径不存在：\(standardized)", status: 400, code: "ERR_FILE_NOT_FOUND")
                return
            }
            if meta.originalPath == nil {
                meta.originalPath = standardized
            }

            if req.kind == .webSource {
                if isDir.boolValue {
                    if meta.sourceDir == nil { meta.sourceDir = standardized }
                } else {
                    let fileURL = URL(fileURLWithPath: standardized)
                    if meta.sourceDir == nil { meta.sourceDir = fileURL.deletingLastPathComponent().path }
                    if meta.entryFile == nil { meta.entryFile = fileURL.lastPathComponent }
                    if req.filename == nil { req.filename = fileURL.lastPathComponent }
                }
            } else if !isDir.boolValue {
                let filename = req.filename ?? URL(fileURLWithPath: standardized).lastPathComponent
                req.filename = filename
                if req.mimeType == nil {
                    req.mimeType = MomusConstants.mimeType(forPath: filename)
                }
                let copied = try store.copyLocalFileToBlob(
                    sourcePath: standardized,
                    taskId: taskId,
                    artifactId: forcedId,
                    filename: filename
                )
                storedPath = copied.path
                sizeBytes = copied.sizeBytes
            }
        }
        req.metadata = meta

        let artifact = try store.createArtifact(
            taskId: taskId,
            req: req,
            storedPath: storedPath,
            sizeBytes: sizeBytes,
            forcedId: forcedId
        )
        eventHub.broadcast(
            event: "artifact_added",
            payload: ArtifactAddedEventPayload(taskId: taskId, artifact: artifact)
        )
        try writer.sendJSON(ArtifactSingleResponse(artifact: artifact), status: 201)
    }

    // MARK: - Streaming Uploads (`POST /api/tasks/:taskId/upload`)

    private func handleStreamingUpload(
        taskId: String,
        head: HTTPRequestHead,
        reader: SocketReader,
        writer: HTTPResponseWriter
    ) throws {
        guard let task = try store.getTask(id: taskId) else {
            try writer.sendError("任务不存在：\(taskId)", status: 404, code: "ERR_NOT_FOUND")
            return
        }

        let artifactId = MomusStore.generateShortId(prefix: "art")
        let bodyStream = HTTPBodyStream(reader: reader, head: head, maxBytes: MomusConstants.maxUploadSizeBytes)
        let incomingContentType = head.header("content-type") ?? ""

        let finalFilename: String
        let finalSource: ArtifactSource
        let finalTitle: String
        let finalKind: ArtifactKind
        let finalRound: Int
        let finalMimeType: String
        let storedURL: URL
        let totalBytes: Int64

        if incomingContentType.lowercased().hasPrefix("multipart/form-data"),
           let boundary = MultipartStreamParser.extractBoundary(from: incomingContentType) {
            var allocatedURL: URL?
            do {
                let mp = try MultipartStreamParser.parse(bodyStream: bodyStream, boundary: boundary) { partName, _ in
                    let preferredName = Self.firstNonEmpty(
                        head.queryItems["filename"],
                        head.header("x-momus-filename")?.removingPercentEncoding,
                        partName
                    ) ?? "upload.bin"
                    let dest = try store.allocateBlobPath(taskId: taskId, artifactId: artifactId, filename: preferredName)
                    let fd = Darwin.open(dest.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                    guard fd >= 0 else {
                        throw MomusStoreError.ioError("无法创建上传文件：\(String(cString: strerror(errno)))")
                    }
                    allocatedURL = dest
                    return (dest, fd)
                }

                guard let destURL = mp.uploadedFileURL else {
                    try writer.sendError("multipart 上传中未包含文件字段", status: 400, code: "ERR_MISSING_FILE")
                    return
                }
                let rawName = Self.firstNonEmpty(
                    head.queryItems["filename"],
                    head.header("x-momus-filename")?.removingPercentEncoding,
                    mp.fields["filename"],
                    mp.uploadedFilename
                ) ?? "upload.bin"
                finalFilename = rawName

                let rawSource = Self.firstNonEmpty(
                    head.queryItems["source"],
                    head.header("x-momus-source"),
                    mp.fields["source"]
                )
                finalSource = rawSource.flatMap(ArtifactSource.init(rawValue:)) ?? .user

                finalTitle = Self.firstNonEmpty(
                    head.queryItems["title"],
                    head.header("x-momus-title")?.removingPercentEncoding,
                    mp.fields["title"],
                    finalFilename
                ) ?? finalFilename

                let partMime = mp.uploadedContentType?.split(separator: ";").first.map(String.init)
                let inferredMime = MomusConstants.mimeType(forPath: finalFilename)
                if let partMime, !partMime.isEmpty, partMime.lowercased() != "application/octet-stream" {
                    finalMimeType = partMime
                } else {
                    finalMimeType = inferredMime
                }

                let rawKind = Self.firstNonEmpty(
                    head.queryItems["kind"],
                    head.header("x-momus-kind"),
                    mp.fields["kind"]
                )
                finalKind = rawKind.flatMap(ArtifactKind.init(rawValue:))
                    ?? MomusConstants.inferArtifactKind(forPath: finalFilename, mimeType: finalMimeType)

                let rawRound = Self.firstNonEmpty(
                    head.queryItems["round"],
                    head.header("x-momus-round"),
                    mp.fields["round"]
                )
                finalRound = rawRound.flatMap(Int.init) ?? task.currentRound
                storedURL = destURL
                totalBytes = mp.uploadedSizeBytes
            } catch {
                if let allocatedURL {
                    try? FileManager.default.removeItem(at: allocatedURL)
                }
                throw error
            }
        } else {
            // Raw binary streaming upload (preferred, zero multipart overhead)
            finalFilename = Self.firstNonEmpty(
                head.queryItems["filename"],
                head.header("x-momus-filename")?.removingPercentEncoding,
                head.header("x-momus-filename")
            ) ?? "upload.bin"

            let rawSource = Self.firstNonEmpty(
                head.queryItems["source"],
                head.header("x-momus-source")
            )
            finalSource = rawSource.flatMap(ArtifactSource.init(rawValue:)) ?? .user

            finalTitle = Self.firstNonEmpty(
                head.queryItems["title"],
                head.header("x-momus-title")?.removingPercentEncoding,
                finalFilename
            ) ?? finalFilename

            let baseIncomingMime = incomingContentType.split(separator: ";").first.map {
                String($0).trimmingCharacters(in: .whitespaces)
            }
            let inferredMime = MomusConstants.mimeType(forPath: finalFilename)
            if let baseIncomingMime,
               !baseIncomingMime.isEmpty,
               baseIncomingMime.lowercased() != "application/octet-stream" {
                finalMimeType = baseIncomingMime
            } else {
                finalMimeType = inferredMime
            }

            let rawKind = Self.firstNonEmpty(
                head.queryItems["kind"],
                head.header("x-momus-kind")
            )
            finalKind = rawKind.flatMap(ArtifactKind.init(rawValue:))
                ?? MomusConstants.inferArtifactKind(forPath: finalFilename, mimeType: finalMimeType)

            let rawRound = Self.firstNonEmpty(
                head.queryItems["round"],
                head.header("x-momus-round")
            )
            finalRound = rawRound.flatMap(Int.init) ?? task.currentRound

            let dest = try store.allocateBlobPath(taskId: taskId, artifactId: artifactId, filename: finalFilename)
            let outFd = Darwin.open(dest.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard outFd >= 0 else {
                throw MomusStoreError.ioError("无法创建上传文件：\(String(cString: strerror(errno)))")
            }

            do {
                let written = try bodyStream.streamAllToFile(fd: outFd)
                Darwin.close(outFd)
                storedURL = dest
                totalBytes = written
            } catch {
                Darwin.close(outFd)
                try? FileManager.default.removeItem(at: dest)
                throw error
            }
        }

        let req = CreateArtifactRequest(
            round: finalRound,
            kind: finalKind,
            source: finalSource,
            title: finalTitle,
            filename: finalFilename,
            mimeType: finalMimeType,
            localPath: nil,
            metadata: ArtifactMetadata(originalPath: storedURL.path)
        )
        let artifact = try store.createArtifact(
            taskId: taskId,
            req: req,
            storedPath: storedURL.path,
            sizeBytes: totalBytes,
            forcedId: artifactId
        )
        eventHub.broadcast(
            event: "artifact_added",
            payload: ArtifactAddedEventPayload(taskId: taskId, artifact: artifact)
        )
        try writer.sendJSON(ArtifactSingleResponse(artifact: artifact), status: 201)
    }

    // MARK: - Feedback Creation, Wait Wakeup & Reverse Dispatch

    private func handleCreateFeedback(
        taskId: String,
        head: HTTPRequestHead,
        reader: SocketReader,
        writer: HTTPResponseWriter
    ) throws {
        guard try store.getTask(id: taskId) != nil else {
            try writer.sendError("任务不存在：\(taskId)", status: 404, code: "ERR_NOT_FOUND")
            return
        }

        let body = try HTTPBodyStream(reader: reader, head: head, maxBytes: 48 * 1024 * 1024).readAllToData()
        let req: CreateFeedbackRequest
        do {
            req = try JSONDecoder().decode(CreateFeedbackRequest.self, from: body)
        } catch {
            try writer.sendError("无效的反馈 JSON：\(error.localizedDescription)", status: 400, code: "ERR_INVALID_JSON")
            return
        }

        let feedbackId = MomusStore.generateShortId(prefix: "fbk")
        var annotatedPath: String?
        var rawPath: String?

        if let b64 = req.annotatedImageBase64, !b64.isEmpty {
            guard let pngData = Self.decodeBase64Image(b64) else {
                try writer.sendError("annotatedImageBase64 不是有效的 Base64 图像数据", status: 400, code: "ERR_INVALID_IMAGE")
                return
            }
            let url = try store.allocateFeedbackFilePath(taskId: taskId, feedbackId: feedbackId, suffix: "annotated.png")
            try pngData.write(to: url, options: .atomic)
            annotatedPath = url.path
        }

        if let b64 = req.rawImageBase64, !b64.isEmpty {
            guard let pngData = Self.decodeBase64Image(b64) else {
                try writer.sendError("rawImageBase64 不是有效的 Base64 图像数据", status: 400, code: "ERR_INVALID_IMAGE")
                return
            }
            let url = try store.allocateFeedbackFilePath(taskId: taskId, feedbackId: feedbackId, suffix: "raw.png")
            try pngData.write(to: url, options: .atomic)
            rawPath = url.path
        }

        var feedback = try store.createFeedback(
            taskId: taskId,
            req: req,
            annotatedImagePath: annotatedPath,
            rawImagePath: rawPath,
            forcedId: feedbackId
        )

        guard var payload = try store.buildFeedbackDeliveryPayload(feedbackId: feedbackId) else {
            try writer.sendError("构建反馈载荷失败", status: 500, code: "ERR_INTERNAL")
            return
        }

        // Persist human+agent readable prompt.md & feedback.json
        _ = feedbackDispatcher.writeFeedbackFiles(payload: payload)

        // 1. Check if any `momus wait` subscriber is actively waiting for this task
        let hasWaiter = eventHub.hasActiveWaiter(taskId: taskId, round: feedback.round)
        if hasWaiter {
            if let marked = try store.updateFeedbackDelivery(
                id: feedbackId,
                state: .deliveredWait,
                detail: "已实时送达等待中的 momus wait 客户端"
            ) {
                feedback = marked
                if let refreshed = try store.buildFeedbackDeliveryPayload(feedbackId: feedbackId) {
                    payload = refreshed
                }
            }
            _ = eventHub.notifyFeedback(taskId: taskId, payload: payload)
        } else {
            // 2. Otherwise trigger asynchronous reverse dispatch to the original coding agent session
            let cfg = store.loadConfig()
            let shouldAutoDispatch = options.autoDispatchFeedback && cfg.autoDispatchFeedback && (req.dispatchToAgent != false)
            if shouldAutoDispatch {
                feedbackDispatcher.dispatchAsync(feedbackId: feedbackId, config: cfg) { [weak self] updated in
                    self?.eventHub.broadcast(
                        event: "feedback_updated",
                        payload: FeedbackEventPayload(taskId: updated.taskId, feedback: updated)
                    )
                }
            }
        }

        eventHub.broadcast(
            event: "feedback_created",
            payload: FeedbackEventPayload(taskId: taskId, feedback: feedback)
        )
        if let updatedTask = try? store.getTask(id: taskId) {
            eventHub.broadcast(event: "task_updated", payload: TaskEventPayload(task: updatedTask))
        }

        try writer.sendJSON(FeedbackCreateResponse(feedback: feedback, payload: payload), status: 201)
    }

    // MARK: - Task Wait Endpoint (`GET /api/tasks/:taskId/wait`)

    private func handleTaskWait(
        taskId: String,
        head: HTTPRequestHead,
        reader: SocketReader,
        writer: HTTPResponseWriter
    ) throws -> Bool {
        guard let task = try store.getTask(id: taskId) else {
            try writer.sendError("任务不存在：\(taskId)", status: 404, code: "ERR_NOT_FOUND")
            return false
        }

        let afterRound = head.queryItems["afterRound"].flatMap(Int.init)
        let afterFeedbackId = head.queryItems["afterFeedbackId"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeoutSec = min(max(Double(head.queryItems["timeout"] ?? "") ?? 3600.0, 1.0), 86_400.0)

        // Register waiter BEFORE checking existing feedback to eliminate any race window
        let sub = eventHub.registerWaiter(taskId: taskId, afterRound: afterRound)
        var handedOffToAsync = false
        defer {
            if !handedOffToAsync {
                eventHub.unregisterWaiter(sub)
            }
        }

        let existingFeedback = try store.listFeedback(taskId: taskId) // newest first
        var immediateMatch: FeedbackRecord?

        if let afterId = afterFeedbackId, !afterId.isEmpty {
            if let newest = existingFeedback.first, newest.id != afterId {
                if let afterRound {
                    if newest.round >= afterRound { immediateMatch = newest }
                } else {
                    immediateMatch = newest
                }
            }
        } else if let newest = existingFeedback.first {
            let minRound = afterRound ?? task.currentRound
            if newest.round >= minRound && newest.deliveryState == .pending {
                immediateMatch = newest
            }
        }

        let sseHeaders =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/event-stream; charset=utf-8\r\n" +
            "Cache-Control: no-cache, no-transform\r\n" +
            "Connection: close\r\n" +
            "X-Accel-Buffering: no\r\n" +
            "Access-Control-Allow-Origin: *\r\n\r\n"

        if let matched = immediateMatch {
            if matched.deliveryState == .pending,
               let updated = try? store.updateFeedbackDelivery(
                   id: matched.id,
                   state: .deliveredWait,
                   detail: "已由 momus wait 立即拉取送达"
               ) {
                eventHub.broadcast(
                    event: "feedback_updated",
                    payload: FeedbackEventPayload(taskId: taskId, feedback: updated)
                )
            }
            if let payload = try store.buildFeedbackDeliveryPayload(feedbackId: matched.id),
               let jsonData = try? JSONEncoder().encode(payload) {
                let jsonStr = String(decoding: jsonData, as: UTF8.self)
                try POSIXSocket.writeAll(fd: writer.fd, string: sseHeaders + "event: feedback\ndata: \(jsonStr)\n\n")
            }
            return false
        }

        // Move blocking wait off the short-lived worker concurrency pool
        let fd = reader.fd
        handedOffToAsync = true

        longLivedQueue.async { [weak self] in
            guard let self else {
                Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
                return
            }

            // Detect peer disconnect promptly
            let disconnectSrc = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.maintenanceQueue)
            disconnectSrc.setEventHandler {
                var probe: UInt8 = 0
                let n = Darwin.recv(fd, &probe, 1, MSG_PEEK | MSG_DONTWAIT)
                if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    sub.cancel()
                }
            }
            disconnectSrc.setCancelHandler {
                Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
            }
            disconnectSrc.resume()

            defer {
                self.eventHub.unregisterWaiter(sub)
                disconnectSrc.cancel()
            }

            POSIXSocket.setTimeouts(fd, readSeconds: 0, writeSeconds: 10)
            do {
                try POSIXSocket.writeAll(fd: fd, string: sseHeaders + ": waiting\n\n")
            } catch {
                return
            }

            let deadline = Date().addingTimeInterval(timeoutSec)
            while true {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    _ = try? POSIXSocket.writeAll(fd: fd, string: "event: timeout\ndata: {\"ok\":false,\"timeout\":true}\n\n")
                    break
                }
                let step = min(15.0, remaining)
                let outcome = sub.wait(intervalSeconds: step)
                if let payload = outcome.payload {
                    if let jsonData = try? JSONEncoder().encode(payload) {
                        let jsonStr = String(decoding: jsonData, as: UTF8.self)
                        _ = try? POSIXSocket.writeAll(fd: fd, string: "event: feedback\ndata: \(jsonStr)\n\n")
                    }
                    break
                }
                if outcome.cancelled {
                    break
                }
                // Keepalive comment; exit immediately if peer closed
                if (try? POSIXSocket.writeAll(fd: fd, string: ": keepalive\n\n")) == nil {
                    break
                }
            }
        }
        return true // Ownership transferred to longLivedQueue + disconnectSrc
    }

    // MARK: - Live Capture WebSocket (`GET /ws/live/:artifactId`)

    private func handleLiveWebSocket(
        artifactId: String,
        head: HTTPRequestHead,
        reader: SocketReader,
        writer: HTTPResponseWriter
    ) throws -> Bool {
        guard head.isWebSocketUpgrade else {
            try writer.sendError("需要 WebSocket Upgrade 请求", status: 400, code: "ERR_WS_REQUIRED")
            return false
        }
        guard let artifact = try store.getArtifact(id: artifactId) else {
            try writer.sendError("产物不存在：\(artifactId)", status: 404, code: "ERR_NOT_FOUND")
            return false
        }
        let ws = try WebSocketConnection.performHandshake(head: head, reader: reader)
        longLivedQueue.async { [weak self] in
            autoreleasepool {
                self?.captureManager.handleWebSocketViewer(artifact: artifact, ws: ws)
            }
        }
        return true // Ownership transferred to WebSocketConnection
    }

    // MARK: - Web UI Static Serving (`/momus-ui/*`, `/`, `/tasks/:id`)

    private func serveWebUIIndex(head: HTTPRequestHead, writer: HTTPResponseWriter) throws {
        if let dir = resolvedWebDir {
            let indexURL = dir.appendingPathComponent("index.html", isDirectory: false)
            if FileManager.default.fileExists(atPath: indexURL.path) {
                try writer.streamFile(
                    atPath: indexURL.path,
                    contentType: "text/html; charset=utf-8",
                    rangeHeader: head.header("range"),
                    extraHeaders: [("Cache-Control", "no-cache")],
                    headOnly: head.method == "HEAD"
                )
                return
            }
        }
        let fallback = """
        <!doctype html>
        <html lang="zh-CN">
        <head><meta charset="utf-8"><title>Momus Review Daemon</title></head>
        <body style="font-family:-apple-system,sans-serif;background:#0f1117;color:#e5e7eb;padding:32px;">
        <h2>Momus Daemon \(MomusConstants.version)</h2>
        <p>服务运行正常。未检测到 Web UI 静态目录，请通过 <code>--web-dir</code> 指定 <code>Resources/web</code>。</p>
        <p><a href="/api/health" style="color:#60a5fa;">查看 /api/health</a></p>
        </body>
        </html>
        """
        try writer.sendHTML(fallback, status: 200, headOnly: head.method == "HEAD")
    }

    private func serveWebUIAsset(relativePath: String, head: HTTPRequestHead, writer: HTTPResponseWriter) throws {
        guard let dir = resolvedWebDir else {
            try writer.sendError("未找到 Web UI 静态资源目录", status: 404, code: "ERR_WEB_UI_NOT_FOUND")
            return
        }
        let canonicalRoot = dir.standardizedFileURL.path
        let targetURL = dir.appendingPathComponent(relativePath).standardizedFileURL
        guard targetURL.path == canonicalRoot || targetURL.path.hasPrefix(canonicalRoot + "/") else {
            try writer.sendError("非法路径", status: 403, code: "ERR_FORBIDDEN")
            return
        }
        try writer.streamFile(
            atPath: targetURL.path,
            contentType: MomusConstants.mimeType(forPath: targetURL.path),
            rangeHeader: head.header("range"),
            extraHeaders: [("Cache-Control", "no-cache")],
            headOnly: head.method == "HEAD"
        )
    }

    static func resolveWebDirectory(explicit: URL?) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let explicit {
            candidates.append(explicit)
        }
        if let envDir = ProcessInfo.processInfo.environment["MOMUS_WEB_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: (envDir as NSString).expandingTildeInPath, isDirectory: true))
        }
        if let execPath = Bundle.main.executablePath ?? CommandLine.arguments.first {
            let execDir = URL(fileURLWithPath: execPath).standardizedFileURL.deletingLastPathComponent()
            // Momus.app/Contents/MacOS/MomusDaemon -> Momus.app/Contents/Resources/web
            candidates.append(execDir.deletingLastPathComponent().appendingPathComponent("Resources/web", isDirectory: true))
        }
        candidates.append(URL(fileURLWithPath: "/Applications/Momus.app/Contents/Resources/web", isDirectory: true))
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent("Resources/web", isDirectory: true))

        for dir in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
                return dir.standardizedFileURL
            }
        }
        return nil
    }

    // MARK: - Helpers

    private func reviewBaseURL(from head: HTTPRequestHead) -> String {
        if let host = head.header("host")?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            return "http://\(host)"
        }
        return "http://127.0.0.1:\(actualPort)"
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        for v in values {
            guard let v else { continue }
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private static func decodeBase64Image(_ raw: String) -> Data? {
        var payload = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let comma = payload.firstIndex(of: ","), payload.hasPrefix("data:") {
            payload = String(payload[payload.index(after: comma)...])
        }
        return Data(base64Encoded: payload, options: [.ignoreUnknownCharacters])
    }
}
