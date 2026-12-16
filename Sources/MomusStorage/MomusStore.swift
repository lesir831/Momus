// Sources/MomusStorage/MomusStore.swift
import Darwin
import Foundation
import MomusShared
import SQLite3

public enum MomusStoreError: LocalizedError, Sendable {
    case openDatabaseFailed(String)
    case sqlError(String)
    case notFound(String)
    case ioError(String)
    case invalidInput(String)

    public var errorDescription: String? {
        switch self {
        case .openDatabaseFailed(let msg): return "无法打开数据库：\(msg)"
        case .sqlError(let msg): return "数据库操作失败：\(msg)"
        case .notFound(let msg): return "未找到资源：\(msg)"
        case .ioError(let msg): return "文件读写失败：\(msg)"
        case .invalidInput(let msg): return "参数无效：\(msg)"
        }
    }
}

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Ultra-low-memory SQLite3 + streaming blob store for Momus.
/// Caps SQLite page cache to 512 KB, disables mmap, uses WAL mode, and streams files in 64 KB chunks.
public final class MomusStore: @unchecked Sendable {
    public let dataDirectory: URL
    public let databaseURL: URL
    public let blobsDirectory: URL

    private let lock = NSLock()
    private var db: OpaquePointer?

    public init(dataDirectory: URL) throws {
        self.dataDirectory = dataDirectory
        self.databaseURL = MomusConstants.databaseURL(dataDirectory: dataDirectory)
        self.blobsDirectory = MomusConstants.blobsDirectory(dataDirectory: dataDirectory)

        let fm = FileManager.default
        try fm.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: blobsDirectory, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let err = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite rc=\(rc)"
            if let handle { sqlite3_close(handle) }
            throw MomusStoreError.openDatabaseFailed(err)
        }
        self.db = opened
        try configureAndMigrateLocked()
    }

    deinit {
        lock.lock()
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
        lock.unlock()
    }

    // MARK: - Memory Hygiene

    public func releaseMemory() {
        lock.lock()
        defer { lock.unlock() }
        if let db {
            sqlite3_db_release_memory(db)
        }
        sqlite3_release_memory(Int32.max)
    }

    // MARK: - Config & Runtime State

    public func loadConfig() -> MomusConfig {
        let url = MomusConstants.configURL(dataDirectory: dataDirectory)
        guard let data = try? Data(contentsOf: url),
              let cfg = try? JSONDecoder().decode(MomusConfig.self, from: data) else {
            return MomusConfig()
        }
        return cfg
    }

    public func saveConfig(_ config: MomusConfig) throws {
        let url = MomusConstants.configURL(dataDirectory: dataDirectory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
    }

    public func writeRuntimeState(_ state: RuntimeState) throws {
        let url = MomusConstants.runtimeStateURL(dataDirectory: dataDirectory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: url, options: .atomic)
    }

    public func removeRuntimeState(expectedPID: Int32? = nil) {
        let url = MomusConstants.runtimeStateURL(dataDirectory: dataDirectory)
        if let expectedPID,
           let data = try? Data(contentsOf: url),
           let existing = try? JSONDecoder().decode(RuntimeState.self, from: data),
           existing.pid != expectedPID {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    public static func readRuntimeState(dataDirectory: URL) -> RuntimeState? {
        let url = MomusConstants.runtimeStateURL(dataDirectory: dataDirectory)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RuntimeState.self, from: data)
    }

    // MARK: - Tasks

    public func createTask(_ req: CreateTaskRequest) throws -> TaskRecord {
        guard let taskName = AgentIdentity.normalizeTaskDescription(req.taskName) else {
            throw MomusStoreError.invalidInput("任务名称无效：须为 1–120 字的单行非空文本。")
        }
        guard let agentName = AgentIdentity.canonicalDisplayName(for: req.agentName) else {
            throw MomusStoreError.invalidInput("智能体名称无效。")
        }
        guard let sessionId = AgentIdentity.normalizeSessionId(req.sessionId) else {
            throw MomusStoreError.invalidInput("智能体 Session ID 不能为空。")
        }
        guard let projectName = AgentIdentity.normalizeProjectName(req.projectName) else {
            throw MomusStoreError.invalidInput("项目名称无效。")
        }

        let id = Self.generateShortId(prefix: "tsk")
        let now = ISO8601Clock.now()
        let task = TaskRecord(
            id: id,
            taskName: taskName,
            agentName: agentName,
            sessionId: sessionId,
            projectName: projectName,
            projectPath: req.projectPath,
            status: .pendingReview,
            currentRound: 1,
            note: req.note,
            createdAt: now,
            updatedAt: now,
            artifactCount: 0,
            userUploadCount: 0,
            feedbackCount: 0
        )

        return try withLock {
            let sql = """
            INSERT INTO tasks (
                id, task_name, agent_name, session_id, project_name, project_path,
                status, current_round, note, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, task.id)
            bindText(stmt, 2, task.taskName)
            bindText(stmt, 3, task.agentName)
            bindText(stmt, 4, task.sessionId)
            bindText(stmt, 5, task.projectName)
            bindText(stmt, 6, task.projectPath)
            bindText(stmt, 7, task.status.rawValue)
            sqlite3_bind_int(stmt, 8, Int32(task.currentRound))
            bindOptionalText(stmt, 9, task.note)
            bindText(stmt, 10, task.createdAt)
            bindText(stmt, 11, task.updatedAt)
            try stepDoneLocked(stmt)
            return task
        }
    }

    public func listTasks(
        status: TaskStatus? = nil,
        project: String? = nil,
        agent: String? = nil,
        query: String? = nil
    ) throws -> [TaskRecord] {
        try withLock {
            var clauses: [String] = []
            var bindings: [String] = []

            if let status {
                clauses.append("t.status = ?")
                bindings.append(status.rawValue)
            }
            if let project, !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                clauses.append("t.project_name = ?")
                bindings.append(project)
            }
            if let agent, !agent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                clauses.append("t.agent_name = ?")
                bindings.append(agent)
            }
            if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                clauses.append("(t.task_name LIKE ? OR t.project_name LIKE ? OR t.agent_name LIKE ? OR t.session_id LIKE ?)")
                let pattern = "%\(query)%"
                bindings.append(contentsOf: [pattern, pattern, pattern, pattern])
            }

            let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let sql = """
            SELECT t.id, t.task_name, t.agent_name, t.session_id, t.project_name, t.project_path,
                   t.status, t.current_round, t.note, t.created_at, t.updated_at,
                   (SELECT COUNT(*) FROM artifacts a WHERE a.task_id = t.id) AS artifact_count,
                   (SELECT COUNT(*) FROM artifacts a WHERE a.task_id = t.id AND a.source = 'user') AS user_upload_count,
                   (SELECT COUNT(*) FROM feedback f WHERE f.task_id = t.id) AS feedback_count
            FROM tasks t
            \(whereClause)
            ORDER BY t.updated_at DESC;
            """
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            for (idx, val) in bindings.enumerated() {
                bindText(stmt, Int32(idx + 1), val)
            }
            var items: [TaskRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                items.append(readTaskRow(stmt))
            }
            return items
        }
    }

    public func getTask(id: String) throws -> TaskRecord? {
        try withLock {
            try getTaskLocked(id: id)
        }
    }

    public func getTaskDetail(id: String, reviewBaseUrl: String? = nil) throws -> TaskDetailResponse? {
        try withLock {
            guard let task = try getTaskLocked(id: id) else { return nil }
            let artifacts = try listArtifactsLocked(taskId: id, round: nil)
            let feedback = try listFeedbackLocked(taskId: id)
            let reviewUrl = reviewBaseUrl.map { base in
                let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
                return "\(trimmed)/tasks/\(task.id)"
            }
            return TaskDetailResponse(task: task, artifacts: artifacts, feedback: feedback, reviewUrl: reviewUrl)
        }
    }

    public func updateTaskStatus(id: String, status: TaskStatus) throws -> TaskRecord? {
        try withLock {
            let now = ISO8601Clock.now()
            let stmt = try prepareLocked("UPDATE tasks SET status = ?, updated_at = ? WHERE id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, status.rawValue)
            bindText(stmt, 2, now)
            bindText(stmt, 3, id)
            try stepDoneLocked(stmt)
            guard sqlite3_changes(db) > 0 else { return nil }
            return try getTaskLocked(id: id)
        }
    }

    public func advanceRound(
        taskId: String,
        note: String? = nil,
        sessionId: String? = nil,
        agentName: String? = nil
    ) throws -> TaskRecord? {
        try withLock {
            guard let existing = try getTaskLocked(id: taskId) else { return nil }
            let nextRound = existing.currentRound + 1
            let now = ISO8601Clock.now()
            let updatedSession = sessionId.flatMap { AgentIdentity.normalizeSessionId($0) } ?? existing.sessionId
            let updatedAgent = agentName.flatMap { AgentIdentity.canonicalDisplayName(for: $0) } ?? existing.agentName
            let stmt = try prepareLocked("""
                UPDATE tasks
                SET current_round = ?, status = ?, note = COALESCE(?, note),
                    session_id = ?, agent_name = ?, updated_at = ?
                WHERE id = ?;
                """)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(nextRound))
            bindText(stmt, 2, TaskStatus.pendingReview.rawValue)
            bindOptionalText(stmt, 3, note)
            bindText(stmt, 4, updatedSession)
            bindText(stmt, 5, updatedAgent)
            bindText(stmt, 6, now)
            bindText(stmt, 7, taskId)
            try stepDoneLocked(stmt)
            return try getTaskLocked(id: taskId)
        }
    }

    public func deleteTask(id: String) throws -> Bool {
        let deleted: Bool = try withLock {
            let stmt = try prepareLocked("DELETE FROM tasks WHERE id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            try stepDoneLocked(stmt)
            return sqlite3_changes(db) > 0
        }
        if deleted {
            let taskBlobDir = blobsDirectory.appendingPathComponent(Self.sanitizePathComponent(id), isDirectory: true)
            try? FileManager.default.removeItem(at: taskBlobDir)
        }
        return deleted
    }

    public func taskCount() throws -> Int {
        try withLock {
            let stmt = try prepareLocked("SELECT COUNT(*) FROM tasks;")
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int64(stmt, 0))
        }
    }

    // MARK: - Artifacts & Manual User Uploads

    public func createArtifact(
        taskId: String,
        req: CreateArtifactRequest,
        storedPath: String? = nil,
        sizeBytes: Int64 = 0,
        forcedId: String? = nil
    ) throws -> ArtifactRecord {
        try withLock {
            guard let task = try getTaskLocked(id: taskId) else {
                throw MomusStoreError.notFound("任务 \(taskId) 不存在")
            }
            let id = forcedId ?? Self.generateShortId(prefix: "art")
            let round = req.round ?? task.currentRound
            let source = req.source ?? .agent
            let title = req.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (req.filename ?? req.kind.rawValue)
                : req.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let now = ISO8601Clock.now()
            let metadata = req.metadata ?? ArtifactMetadata()
            let metaData = try JSONEncoder().encode(metadata)
            let metaJson = String(decoding: metaData, as: UTF8.self)

            let sql = """
            INSERT INTO artifacts (
                id, task_id, round, kind, source, title, filename, mime_type,
                size_bytes, storage_path, metadata_json, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            bindText(stmt, 2, taskId)
            sqlite3_bind_int(stmt, 3, Int32(round))
            bindText(stmt, 4, req.kind.rawValue)
            bindText(stmt, 5, source.rawValue)
            bindText(stmt, 6, title)
            bindOptionalText(stmt, 7, req.filename)
            bindOptionalText(stmt, 8, req.mimeType)
            sqlite3_bind_int64(stmt, 9, sizeBytes)
            bindOptionalText(stmt, 10, storedPath)
            bindText(stmt, 11, metaJson)
            bindText(stmt, 12, now)
            try stepDoneLocked(stmt)

            try touchTaskLocked(id: taskId, timestamp: now)

            return ArtifactRecord(
                id: id,
                taskId: taskId,
                round: round,
                kind: req.kind,
                source: source,
                title: title,
                filename: req.filename,
                mimeType: req.mimeType,
                sizeBytes: sizeBytes,
                storagePath: storedPath,
                metadata: metadata,
                createdAt: now
            )
        }
    }

    public func listArtifacts(taskId: String, round: Int? = nil) throws -> [ArtifactRecord] {
        try withLock {
            try listArtifactsLocked(taskId: taskId, round: round)
        }
    }

    public func getArtifact(id: String) throws -> ArtifactRecord? {
        try withLock {
            let stmt = try prepareLocked("""
                SELECT id, task_id, round, kind, source, title, filename, mime_type,
                       size_bytes, storage_path, metadata_json, created_at
                FROM artifacts WHERE id = ?;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return readArtifactRow(stmt)
        }
    }

    public func deleteArtifact(id: String) throws -> Bool {
        let storagePathToRemove: String? = try withLock {
            let fetch = try prepareLocked("SELECT storage_path, task_id FROM artifacts WHERE id = ?;")
            defer { sqlite3_finalize(fetch) }
            bindText(fetch, 1, id)
            guard sqlite3_step(fetch) == SQLITE_ROW else { return nil }
            let path = columnOptionalText(fetch, 0)
            let taskId = columnText(fetch, 1)

            let del = try prepareLocked("DELETE FROM artifacts WHERE id = ?;")
            defer { sqlite3_finalize(del) }
            bindText(del, 1, id)
            try stepDoneLocked(del)
            try touchTaskLocked(id: taskId, timestamp: ISO8601Clock.now())
            return path ?? ""
        }
        guard let path = storagePathToRemove else { return false }
        if !path.isEmpty, path.hasPrefix(blobsDirectory.path) {
            try? FileManager.default.removeItem(atPath: path)
        }
        return true
    }

    // MARK: - Feedback

    public func createFeedback(
        taskId: String,
        req: CreateFeedbackRequest,
        annotatedImagePath: String? = nil,
        rawImagePath: String? = nil,
        forcedId: String? = nil
    ) throws -> FeedbackRecord {
        try withLock {
            guard let task = try getTaskLocked(id: taskId) else {
                throw MomusStoreError.notFound("任务 \(taskId) 不存在")
            }
            let id = forcedId ?? Self.generateShortId(prefix: "fbk")
            let round = req.round ?? task.currentRound
            let now = ISO8601Clock.now()
            let annotations = req.annotations ?? []
            let attachedIds = req.attachedArtifactIds ?? []
            let annJson = String(decoding: try JSONEncoder().encode(annotations), as: UTF8.self)
            let attachedJson = String(decoding: try JSONEncoder().encode(attachedIds), as: UTF8.self)

            let sql = """
            INSERT INTO feedback (
                id, task_id, round, artifact_id, decision, comment, annotations_json,
                annotated_image_path, raw_image_path, attached_artifact_ids_json,
                context_note, delivery_state, delivery_detail, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id)
            bindText(stmt, 2, taskId)
            sqlite3_bind_int(stmt, 3, Int32(round))
            bindOptionalText(stmt, 4, req.artifactId)
            bindText(stmt, 5, req.decision.rawValue)
            bindText(stmt, 6, req.comment)
            bindText(stmt, 7, annJson)
            bindOptionalText(stmt, 8, annotatedImagePath)
            bindOptionalText(stmt, 9, rawImagePath)
            bindText(stmt, 10, attachedJson)
            bindOptionalText(stmt, 11, req.contextNote)
            bindText(stmt, 12, DeliveryState.pending.rawValue)
            bindOptionalText(stmt, 13, nil)
            bindText(stmt, 14, now)
            try stepDoneLocked(stmt)

            // Update task status based on decision
            let nextStatus: TaskStatus
            switch req.decision {
            case .approved: nextStatus = .approved
            case .changesRequested: nextStatus = .changesRequested
            case .comment: nextStatus = task.status
            }
            let upd = try prepareLocked("UPDATE tasks SET status = ?, updated_at = ? WHERE id = ?;")
            defer { sqlite3_finalize(upd) }
            bindText(upd, 1, nextStatus.rawValue)
            bindText(upd, 2, now)
            bindText(upd, 3, taskId)
            try stepDoneLocked(upd)

            return FeedbackRecord(
                id: id,
                taskId: taskId,
                round: round,
                artifactId: req.artifactId,
                decision: req.decision,
                comment: req.comment,
                annotations: annotations,
                annotatedImagePath: annotatedImagePath,
                rawImagePath: rawImagePath,
                attachedArtifactIds: attachedIds,
                contextNote: req.contextNote,
                deliveryState: .pending,
                deliveryDetail: nil,
                createdAt: now
            )
        }
    }

    public func updateFeedbackDelivery(id: String, state: DeliveryState, detail: String?) throws -> FeedbackRecord? {
        try withLock {
            let stmt = try prepareLocked("UPDATE feedback SET delivery_state = ?, delivery_detail = ? WHERE id = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, state.rawValue)
            bindOptionalText(stmt, 2, detail)
            bindText(stmt, 3, id)
            try stepDoneLocked(stmt)
            guard sqlite3_changes(db) > 0 else { return nil }
            return try getFeedbackLocked(id: id)
        }
    }

    public func listFeedback(taskId: String) throws -> [FeedbackRecord] {
        try withLock {
            try listFeedbackLocked(taskId: taskId)
        }
    }

    public func getFeedback(id: String) throws -> FeedbackRecord? {
        try withLock {
            try getFeedbackLocked(id: id)
        }
    }

    public func buildFeedbackDeliveryPayload(feedbackId: String) throws -> FeedbackDeliveryPayload? {
        try withLock {
            guard let feedback = try getFeedbackLocked(id: feedbackId),
                  let task = try getTaskLocked(id: feedback.taskId) else {
                return nil
            }
            let allArtifacts = try listArtifactsLocked(taskId: task.id, round: nil)
            let targetArtifact = feedback.artifactId.flatMap { aid in
                allArtifacts.first { $0.id == aid }
            }
            let userUploads: [ArtifactRecord]
            if !feedback.attachedArtifactIds.isEmpty {
                let wanted = Set(feedback.attachedArtifactIds)
                userUploads = allArtifacts.filter { wanted.contains($0.id) || $0.source == .user }
            } else {
                userUploads = allArtifacts.filter { $0.source == .user }
            }

            let summary = Self.formatPromptSummary(
                task: task,
                feedback: feedback,
                targetArtifact: targetArtifact,
                userUploads: userUploads
            )
            return FeedbackDeliveryPayload(
                task: task,
                feedback: feedback,
                targetArtifact: targetArtifact,
                userUploads: userUploads,
                promptSummary: summary
            )
        }
    }

    // MARK: - Streaming Blob Helpers (64 KB chunks, zero whole-file RAM spike)

    public func allocateBlobPath(taskId: String, artifactId: String, filename: String) throws -> URL {
        let dir = blobsDirectory.appendingPathComponent(Self.sanitizePathComponent(taskId), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeFile = Self.sanitizePathComponent(filename)
        return dir.appendingPathComponent("\(Self.sanitizePathComponent(artifactId))-\(safeFile)", isDirectory: false)
    }

    public func allocateFeedbackFilePath(taskId: String, feedbackId: String, suffix: String) throws -> URL {
        let dir = blobsDirectory
            .appendingPathComponent(Self.sanitizePathComponent(taskId), isDirectory: true)
            .appendingPathComponent("feedback", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeSuffix = Self.sanitizePathComponent(suffix)
        return dir.appendingPathComponent("\(Self.sanitizePathComponent(feedbackId))-\(safeSuffix)", isDirectory: false)
    }

    public func copyLocalFileToBlob(
        sourcePath: String,
        taskId: String,
        artifactId: String,
        filename: String
    ) throws -> (path: String, sizeBytes: Int64) {
        let dest = try allocateBlobPath(taskId: taskId, artifactId: artifactId, filename: filename)
        let inFd = open(sourcePath, O_RDONLY)
        guard inFd >= 0 else {
            throw MomusStoreError.ioError("无法读取源文件 \(sourcePath)：\(String(cString: strerror(errno)))")
        }
        defer { close(inFd) }

        let outFd = open(dest.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard outFd >= 0 else {
            throw MomusStoreError.ioError("无法写入目标文件 \(dest.path)：\(String(cString: strerror(errno)))")
        }
        defer { close(outFd) }

        var buffer = [UInt8](repeating: 0, count: MomusConstants.streamChunkSize)
        var total: Int64 = 0
        while true {
            let n = read(inFd, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw MomusStoreError.ioError("读取文件失败：\(String(cString: strerror(errno)))")
            }
            var offset = 0
            while offset < n {
                let written = buffer.withUnsafeBytes { raw in
                    write(outFd, raw.baseAddress!.advanced(by: offset), n - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw MomusStoreError.ioError("写入文件失败：\(String(cString: strerror(errno)))")
                }
                offset += written
            }
            total += Int64(n)
        }
        return (dest.path, total)
    }

    public static func generateShortId(prefix: String) -> String {
        let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "\(prefix)_\(raw.prefix(12))"
    }

    public static func sanitizePathComponent(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let cleaned = base.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "file.bin"
        }
        return String(cleaned.prefix(120))
    }

    public static func formatPromptSummary(
        task: TaskRecord,
        feedback: FeedbackRecord,
        targetArtifact: ArtifactRecord?,
        userUploads: [ArtifactRecord]
    ) -> String {
        var lines: [String] = []
        let decisionLabel: String
        switch feedback.decision {
        case .changesRequested: decisionLabel = "需要修改 (changes_requested)"
        case .approved: decisionLabel = "验收通过 (approved)"
        case .comment: decisionLabel = "补充评论 (comment)"
        }
        lines.append("[Momus 验收反馈] 任务：\(task.taskName)（\(task.id)，第 \(feedback.round) 轮）")
        lines.append("- 项目：\(task.projectName)（\(task.projectPath)）")
        lines.append("- 智能体：\(task.agentName) | Session：\(task.sessionId)")
        lines.append("- 结论：\(decisionLabel)")
        if let targetArtifact {
            var info = "- 验收对象：\(targetArtifact.title)（\(targetArtifact.kind.rawValue)）"
            if let path = targetArtifact.storagePath ?? targetArtifact.metadata.originalPath ?? targetArtifact.metadata.sourceDir {
                info += "，路径：\(path)"
            }
            lines.append(info)
        }
        if let ctx = feedback.contextNote, !ctx.isEmpty {
            lines.append("- 上下文位置：\(ctx)")
        }
        lines.append("- 用户修改意见：\(feedback.comment)")
        if !feedback.annotations.isEmpty {
            lines.append("- 画面标注（共 \(feedback.annotations.count) 处）：")
            for (idx, ann) in feedback.annotations.enumerated() {
                let tag = ann.index.map { "#\($0)" } ?? "#\(idx + 1)"
                let note = ann.label.map { " — \($0)" } ?? ""
                let pos: String
                if let x = ann.x, let y = ann.y {
                    pos = String(format: " (x=%.0f%%, y=%.0f%%)", x * 100, y * 100)
                } else {
                    pos = ""
                }
                lines.append("  \(tag) [\(ann.type)]\(pos)\(note)")
            }
        }
        if let imgPath = feedback.annotatedImagePath {
            lines.append("- 带标记截图（请直接查看此图）：\(imgPath)")
        }
        if let rawPath = feedback.rawImagePath {
            lines.append("- 原始未标注截图：\(rawPath)")
        }
        if !userUploads.isEmpty {
            lines.append("- 用户手动上传的参考附件（「我上传」）：")
            for upload in userUploads {
                let path = upload.storagePath ?? "(无本地路径)"
                lines.append("  * \(upload.title) [\(upload.kind.rawValue)] -> \(path)")
            }
        }
        if feedback.decision == .changesRequested {
            lines.append("请根据以上带标记截图与修改意见完成优化，然后运行 `momus submit --task-id \(task.id) ...` 提交新一轮验收。")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Private SQLite Helpers

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try autoreleasepool {
            try body()
        }
    }

    private func configureAndMigrateLocked() throws {
        let pragmas = [
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = NORMAL;",
            "PRAGMA foreign_keys = ON;",
            "PRAGMA cache_size = -512;",
            "PRAGMA mmap_size = 0;",
            "PRAGMA temp_store = FILE;",
            "PRAGMA wal_autocheckpoint = 200;",
            "PRAGMA busy_timeout = 5000;",
        ]
        for sql in pragmas {
            try execLocked(sql)
        }

        let schema = """
        CREATE TABLE IF NOT EXISTS tasks (
            id TEXT PRIMARY KEY,
            task_name TEXT NOT NULL,
            agent_name TEXT NOT NULL,
            session_id TEXT NOT NULL,
            project_name TEXT NOT NULL,
            project_path TEXT NOT NULL,
            status TEXT NOT NULL,
            current_round INTEGER NOT NULL DEFAULT 1,
            note TEXT,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_tasks_updated ON tasks(updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_tasks_status ON tasks(status);

        CREATE TABLE IF NOT EXISTS artifacts (
            id TEXT PRIMARY KEY,
            task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
            round INTEGER NOT NULL DEFAULT 1,
            kind TEXT NOT NULL,
            source TEXT NOT NULL DEFAULT 'agent',
            title TEXT NOT NULL,
            filename TEXT,
            mime_type TEXT,
            size_bytes INTEGER NOT NULL DEFAULT 0,
            storage_path TEXT,
            metadata_json TEXT NOT NULL DEFAULT '{}',
            created_at TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_artifacts_task_round ON artifacts(task_id, round);

        CREATE TABLE IF NOT EXISTS feedback (
            id TEXT PRIMARY KEY,
            task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
            round INTEGER NOT NULL DEFAULT 1,
            artifact_id TEXT,
            decision TEXT NOT NULL,
            comment TEXT NOT NULL,
            annotations_json TEXT NOT NULL DEFAULT '[]',
            annotated_image_path TEXT,
            raw_image_path TEXT,
            attached_artifact_ids_json TEXT NOT NULL DEFAULT '[]',
            context_note TEXT,
            delivery_state TEXT NOT NULL DEFAULT 'pending',
            delivery_detail TEXT,
            created_at TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_feedback_task ON feedback(task_id, created_at DESC);
        """
        try execLocked(schema)
    }

    private func execLocked(_ sql: String) throws {
        guard let db else { throw MomusStoreError.sqlError("数据库未打开") }
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errPtr)
            throw MomusStoreError.sqlError(msg)
        }
    }

    private func prepareLocked(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw MomusStoreError.sqlError("数据库未打开") }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            throw MomusStoreError.sqlError(String(cString: sqlite3_errmsg(db)))
        }
        return prepared
    }

    private func stepDoneLocked(_ stmt: OpaquePointer) throws {
        guard let db else { throw MomusStoreError.sqlError("数据库未打开") }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw MomusStoreError.sqlError(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT_DESTRUCTOR)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cstr)
    }

    private func columnOptionalText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cstr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cstr)
    }

    private func touchTaskLocked(id: String, timestamp: String) throws {
        let stmt = try prepareLocked("UPDATE tasks SET updated_at = ? WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, timestamp)
        bindText(stmt, 2, id)
        try stepDoneLocked(stmt)
    }

    private func getTaskLocked(id: String) throws -> TaskRecord? {
        let sql = """
        SELECT t.id, t.task_name, t.agent_name, t.session_id, t.project_name, t.project_path,
               t.status, t.current_round, t.note, t.created_at, t.updated_at,
               (SELECT COUNT(*) FROM artifacts a WHERE a.task_id = t.id) AS artifact_count,
               (SELECT COUNT(*) FROM artifacts a WHERE a.task_id = t.id AND a.source = 'user') AS user_upload_count,
               (SELECT COUNT(*) FROM feedback f WHERE f.task_id = t.id) AS feedback_count
        FROM tasks t WHERE t.id = ?;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readTaskRow(stmt)
    }

    private func listArtifactsLocked(taskId: String, round: Int?) throws -> [ArtifactRecord] {
        let sql: String
        if round != nil {
            sql = """
            SELECT id, task_id, round, kind, source, title, filename, mime_type,
                   size_bytes, storage_path, metadata_json, created_at
            FROM artifacts WHERE task_id = ? AND round = ?
            ORDER BY created_at ASC;
            """
        } else {
            sql = """
            SELECT id, task_id, round, kind, source, title, filename, mime_type,
                   size_bytes, storage_path, metadata_json, created_at
            FROM artifacts WHERE task_id = ?
            ORDER BY round DESC, created_at ASC;
            """
        }
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, taskId)
        if let round {
            sqlite3_bind_int(stmt, 2, Int32(round))
        }
        var result: [ArtifactRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(readArtifactRow(stmt))
        }
        return result
    }

    private func listFeedbackLocked(taskId: String) throws -> [FeedbackRecord] {
        let sql = """
        SELECT id, task_id, round, artifact_id, decision, comment, annotations_json,
               annotated_image_path, raw_image_path, attached_artifact_ids_json,
               context_note, delivery_state, delivery_detail, created_at
        FROM feedback WHERE task_id = ?
        ORDER BY created_at DESC;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, taskId)
        var result: [FeedbackRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(readFeedbackRow(stmt))
        }
        return result
    }

    private func getFeedbackLocked(id: String) throws -> FeedbackRecord? {
        let sql = """
        SELECT id, task_id, round, artifact_id, decision, comment, annotations_json,
               annotated_image_path, raw_image_path, attached_artifact_ids_json,
               context_note, delivery_state, delivery_detail, created_at
        FROM feedback WHERE id = ?;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readFeedbackRow(stmt)
    }

    private func readTaskRow(_ stmt: OpaquePointer) -> TaskRecord {
        TaskRecord(
            id: columnText(stmt, 0),
            taskName: columnText(stmt, 1),
            agentName: columnText(stmt, 2),
            sessionId: columnText(stmt, 3),
            projectName: columnText(stmt, 4),
            projectPath: columnText(stmt, 5),
            status: TaskStatus(rawValue: columnText(stmt, 6)) ?? .pendingReview,
            currentRound: Int(sqlite3_column_int(stmt, 7)),
            note: columnOptionalText(stmt, 8),
            createdAt: columnText(stmt, 9),
            updatedAt: columnText(stmt, 10),
            artifactCount: Int(sqlite3_column_int(stmt, 11)),
            userUploadCount: Int(sqlite3_column_int(stmt, 12)),
            feedbackCount: Int(sqlite3_column_int(stmt, 13))
        )
    }

    private func readArtifactRow(_ stmt: OpaquePointer) -> ArtifactRecord {
        let metaJson = columnText(stmt, 10)
        let metadata = (try? JSONDecoder().decode(ArtifactMetadata.self, from: Data(metaJson.utf8))) ?? ArtifactMetadata()
        return ArtifactRecord(
            id: columnText(stmt, 0),
            taskId: columnText(stmt, 1),
            round: Int(sqlite3_column_int(stmt, 2)),
            kind: ArtifactKind(rawValue: columnText(stmt, 3)) ?? .file,
            source: ArtifactSource(rawValue: columnText(stmt, 4)) ?? .agent,
            title: columnText(stmt, 5),
            filename: columnOptionalText(stmt, 6),
            mimeType: columnOptionalText(stmt, 7),
            sizeBytes: sqlite3_column_int64(stmt, 8),
            storagePath: columnOptionalText(stmt, 9),
            metadata: metadata,
            createdAt: columnText(stmt, 11)
        )
    }

    private func readFeedbackRow(_ stmt: OpaquePointer) -> FeedbackRecord {
        let annJson = columnText(stmt, 6)
        let annotations = (try? JSONDecoder().decode([AnnotationShape].self, from: Data(annJson.utf8))) ?? []
        let attachedJson = columnText(stmt, 9)
        let attached = (try? JSONDecoder().decode([String].self, from: Data(attachedJson.utf8))) ?? []
        return FeedbackRecord(
            id: columnText(stmt, 0),
            taskId: columnText(stmt, 1),
            round: Int(sqlite3_column_int(stmt, 2)),
            artifactId: columnOptionalText(stmt, 3),
            decision: FeedbackDecision(rawValue: columnText(stmt, 4)) ?? .changesRequested,
            comment: columnText(stmt, 5),
            annotations: annotations,
            annotatedImagePath: columnOptionalText(stmt, 7),
            rawImagePath: columnOptionalText(stmt, 8),
            attachedArtifactIds: attached,
            contextNote: columnOptionalText(stmt, 10),
            deliveryState: DeliveryState(rawValue: columnText(stmt, 11)) ?? .pending,
            deliveryDetail: columnOptionalText(stmt, 12),
            createdAt: columnText(stmt, 13)
        )
    }
}
