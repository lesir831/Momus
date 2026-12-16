// Sources/MomusServer/FeedbackDispatcher.swift
import Darwin
import Foundation
import MomusShared
import MomusStorage

public struct DispatchCommandSpec: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    public var workingDirectory: String
    public var environment: [String: String]

    public init(
        executable: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String] = [:]
    ) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
    }
}

public struct DispatchCommandResult: Sendable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String

    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public typealias FeedbackCommandRunner = @Sendable (DispatchCommandSpec) -> DispatchCommandResult

/// Writes structured feedback prompt & JSON artifacts and dispatches reverse feedback
/// back to the originating coding agent session (`Codex`, `Claude Code`, `agy`, `Gemini CLI`, or custom command).
public final class FeedbackDispatcher: @unchecked Sendable {
    private let store: MomusStore
    private let runner: FeedbackCommandRunner
    private let queue = DispatchQueue(label: "net.lesir.momus.feedback-dispatcher", qos: .utility, attributes: .concurrent)

    public init(store: MomusStore, commandRunner: FeedbackCommandRunner? = nil) {
        self.store = store
        self.runner = commandRunner ?? Self.defaultProcessRunner
    }

    @discardableResult
    public func writeFeedbackFiles(payload: FeedbackDeliveryPayload) -> (promptURL: URL?, jsonURL: URL?) {
        let taskId = payload.task.id
        let feedbackId = payload.feedback.id

        var promptURL: URL?
        var jsonURL: URL?

        if let url = try? store.allocateFeedbackFilePath(taskId: taskId, feedbackId: feedbackId, suffix: "prompt.md") {
            do {
                try Data(payload.promptSummary.utf8).write(to: url, options: .atomic)
                promptURL = url
            } catch {}
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let jsonData = try? encoder.encode(payload) {
            if let perIdUrl = try? store.allocateFeedbackFilePath(taskId: taskId, feedbackId: feedbackId, suffix: "feedback.json") {
                try? jsonData.write(to: perIdUrl, options: .atomic)
                jsonURL = perIdUrl
                let latestUrl = perIdUrl.deletingLastPathComponent().appendingPathComponent("feedback.json", isDirectory: false)
                try? jsonData.write(to: latestUrl, options: .atomic)
            }
        }
        return (promptURL, jsonURL)
    }

    /// Builds ordered candidate commands to dispatch feedback back into the agent's original session.
    public func buildCommandSpecs(
        payload: FeedbackDeliveryPayload,
        promptFilePath: String,
        config: MomusConfig
    ) -> [DispatchCommandSpec] {
        let task = payload.task
        let feedback = payload.feedback
        let prompt = payload.promptSummary
        let cwd = FileManager.default.fileExists(atPath: task.projectPath)
            ? task.projectPath
            : FileManager.default.currentDirectoryPath

        var baseEnv: [String: String] = [
            "MOMUS_TASK_ID": task.id,
            "MOMUS_FEEDBACK_ID": feedback.id,
            "MOMUS_SESSION_ID": task.sessionId,
            "MOMUS_AGENT": task.agentName,
            "MOMUS_PROMPT_FILE": promptFilePath,
            "MOMUS_IMAGE_PATH": feedback.annotatedImagePath ?? "",
        ]
        if let rawImg = feedback.rawImagePath {
            baseEnv["MOMUS_RAW_IMAGE_PATH"] = rawImg
        }

        if let custom = config.customDispatchCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return [
                DispatchCommandSpec(
                    executable: "/bin/sh",
                    arguments: ["-c", custom],
                    workingDirectory: cwd,
                    environment: baseEnv
                )
            ]
        }

        let canonicalAgent = AgentIdentity.canonicalDisplayName(for: task.agentName) ?? task.agentName
        switch canonicalAgent {
        case "Codex":
            var specs: [DispatchCommandSpec] = [
                DispatchCommandSpec(
                    executable: "codex",
                    arguments: [
                        "queue",
                        "--thread", task.sessionId,
                        "--resume",
                        "--cd", cwd,
                        "--message", prompt,
                    ],
                    workingDirectory: cwd,
                    environment: baseEnv
                )
            ]
            var fallbackArgs = ["exec", "resume", task.sessionId]
            if let img = feedback.annotatedImagePath, !img.isEmpty {
                fallbackArgs.append(contentsOf: ["-i", img])
            }
            fallbackArgs.append(prompt)
            specs.append(
                DispatchCommandSpec(
                    executable: "codex",
                    arguments: fallbackArgs,
                    workingDirectory: cwd,
                    environment: baseEnv
                )
            )
            return specs

        case "Claude Code", "Claude":
            return [
                DispatchCommandSpec(
                    executable: "claude",
                    arguments: ["--resume", task.sessionId, "-p", prompt],
                    workingDirectory: cwd,
                    environment: baseEnv
                )
            ]

        case "agy":
            return [
                DispatchCommandSpec(
                    executable: "agy",
                    arguments: ["--conversation", task.sessionId, "--print", prompt],
                    workingDirectory: cwd,
                    environment: baseEnv
                )
            ]

        case "Gemini CLI":
            return [
                DispatchCommandSpec(
                    executable: "gemini",
                    arguments: ["--resume", task.sessionId, "-p", prompt],
                    workingDirectory: cwd,
                    environment: baseEnv
                )
            ]

        default:
            return []
        }
    }

    /// Runs reverse session dispatch synchronously, persists delivery status in `MomusStore`, and returns the updated record.
    @discardableResult
    public func dispatchSynchronously(
        feedbackId: String,
        config: MomusConfig? = nil,
        onUpdated: (@Sendable (FeedbackRecord) -> Void)? = nil
    ) -> FeedbackRecord? {
        guard let payload = try? store.buildFeedbackDeliveryPayload(feedbackId: feedbackId) else {
            return nil
        }
        let files = writeFeedbackFiles(payload: payload)
        let effectiveConfig = config ?? store.loadConfig()
        let promptPath = files.promptURL?.path ?? ""
        let specs = buildCommandSpecs(payload: payload, promptFilePath: promptPath, config: effectiveConfig)

        let state: DeliveryState
        let detail: String

        if specs.isEmpty {
            state = .dispatchFailed
            detail = "智能体 \(payload.task.agentName) 暂不支持自动回传原会话，请在终端使用 `momus wait --task-id \(payload.task.id)` 或在页面点击「复制反馈给 Agent」。"
        } else {
            var succeeded = false
            var lastDetail = ""
            for (index, spec) in specs.enumerated() {
                let result = runner(spec)
                if result.exitCode == 0 {
                    succeeded = true
                    let suffix = index > 0 ? "（回退命令成功）" : ""
                    let snippet = Self.compactOutput(result.stdout)
                    lastDetail = snippet.isEmpty
                        ? "已通过 \(spec.executable) 回传至 \(payload.task.agentName) 会话 \(payload.task.sessionId)\(suffix)"
                        : "已通过 \(spec.executable) 回传\(suffix)：\(snippet)"
                    break
                } else {
                    let errMsg = Self.compactOutput(result.stderr.isEmpty ? result.stdout : result.stderr)
                    lastDetail = "\(spec.executable) 退出码 \(result.exitCode)\(errMsg.isEmpty ? "" : "：\(errMsg)")"
                }
            }
            state = succeeded ? .dispatchedSession : .dispatchFailed
            detail = lastDetail
        }

        if let updated = try? store.updateFeedbackDelivery(id: feedbackId, state: state, detail: detail) {
            onUpdated?(updated)
            return updated
        }
        return nil
    }

    public func dispatchAsync(
        feedbackId: String,
        config: MomusConfig? = nil,
        onUpdated: (@Sendable (FeedbackRecord) -> Void)? = nil
    ) {
        queue.async { [weak self] in
            autoreleasepool {
                _ = self?.dispatchSynchronously(feedbackId: feedbackId, config: config, onUpdated: onUpdated)
            }
        }
    }

    private static func compactOutput(_ raw: String) -> String {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        if cleaned.count <= 240 {
            return cleaned
        }
        return String(cleaned.prefix(240)) + "…"
    }

    // MARK: - Default Process Runner

    public static let defaultProcessRunner: FeedbackCommandRunner = { spec in
        guard let resolvedPath = resolveExecutable(spec.executable) else {
            return DispatchCommandResult(exitCode: 127, stdout: "", stderr: "未找到可执行文件：\(spec.executable)")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolvedPath)
        process.arguments = spec.arguments
        if FileManager.default.fileExists(atPath: spec.workingDirectory) {
            process.currentDirectoryURL = URL(fileURLWithPath: spec.workingDirectory, isDirectory: true)
        }
        var env = ProcessInfo.processInfo.environment
        let extraPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.local/bin",
            "\(NSHomeDirectory())/.npm-global/bin",
            "/usr/bin",
            "/bin",
        ]
        let existingPath = env["PATH"] ?? ""
        let mergedPath = ([existingPath] + extraPaths).filter { !$0.isEmpty }.joined(separator: ":")
        env["PATH"] = mergedPath
        for (k, v) in spec.environment {
            env[k] = v
        }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return DispatchCommandResult(exitCode: 126, stdout: "", stderr: error.localizedDescription)
        }

        // Read bounded output in parallel to avoid pipe deadlock
        final class BoundedCollector: @unchecked Sendable {
            var data = Data()
        }
        let outBox = BoundedCollector()
        let errBox = BoundedCollector()
        let group = DispatchGroup()
        let cap = 16_384

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let fh = stdoutPipe.fileHandleForReading
            while true {
                let chunk = fh.availableData
                if chunk.isEmpty { break }
                if outBox.data.count < cap {
                    outBox.data.append(chunk.prefix(cap - outBox.data.count))
                }
            }
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let fh = stderrPipe.fileHandleForReading
            while true {
                let chunk = fh.availableData
                if chunk.isEmpty { break }
                if errBox.data.count < cap {
                    errBox.data.append(chunk.prefix(cap - errBox.data.count))
                }
            }
            group.leave()
        }

        // 60s timeout guard
        let finishedSem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            finishedSem.signal()
        }
        if finishedSem.wait(timeout: .now() + 60.0) == .timedOut {
            process.terminate()
            _ = finishedSem.wait(timeout: .now() + 2.0)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            _ = group.wait(timeout: .now() + 2.0)
            return DispatchCommandResult(
                exitCode: 124,
                stdout: String(decoding: outBox.data, as: UTF8.self),
                stderr: "回传命令执行超时（60s）"
            )
        }

        _ = group.wait(timeout: .now() + 2.0)
        return DispatchCommandResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outBox.data, as: UTF8.self),
            stderr: String(decoding: errBox.data, as: UTF8.self)
        )
    }

    private static func resolveExecutable(_ name: String) -> String? {
        let fm = FileManager.default
        if name.contains("/") {
            return fm.isExecutableFile(atPath: name) ? name : nil
        }
        var searchDirs: [String] = []
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            searchDirs.append(contentsOf: envPath.split(separator: ":").map(String.init))
        }
        searchDirs.append(contentsOf: [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.local/bin",
            "\(NSHomeDirectory())/.npm-global/bin",
            "/usr/bin",
            "/bin",
        ])
        var seen: Set<String> = []
        for dir in searchDirs where !dir.isEmpty && !seen.contains(dir) {
            seen.insert(dir)
            let candidate = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(name).path
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}
