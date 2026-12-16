// Sources/MomusManagement/CLIParser.swift
import Darwin
import Foundation
import MomusShared

// MARK: - Exit Codes, Output Format & Errors

public enum CLIExitCode: Int32, Sendable {
    case success = 0
    case runtimeError = 1
    case usageError = 2
}

public enum CLIOutputFormat: String, Sendable, Codable {
    case text
    case json
}

public struct CLIError: LocalizedError, Sendable, Equatable {
    public let code: String
    public let message: String
    public let exitCode: CLIExitCode

    public var errorDescription: String? { message }

    public init(code: String = "ERR_CLI", message: String, exitCode: CLIExitCode = .runtimeError) {
        self.code = code
        self.message = message
        self.exitCode = exitCode
    }

    public static func usage(_ message: String) -> CLIError {
        CLIError(code: "ERR_USAGE", message: message, exitCode: .usageError)
    }
}

// MARK: - Artifact Specifications

public enum ArtifactSpec: Sendable, Equatable {
    case file(path: String, title: String?)
    case webSource(path: String, startCommand: String?, expectedPort: UInt16?, title: String?)
    case webUrl(url: String, title: String?)
    case macosApp(
        target: String,
        windowTitle: String?,
        pid: Int32?,
        windowId: UInt32?,
        title: String?
    )
    case iosSimulator(query: String, title: String?)

    public var title: String? {
        get {
            switch self {
            case .file(_, let t),
                 .webSource(_, _, _, let t),
                 .webUrl(_, let t),
                 .macosApp(_, _, _, _, let t),
                 .iosSimulator(_, let t):
                return t
            }
        }
        set {
            switch self {
            case .file(let path, _):
                self = .file(path: path, title: newValue)
            case .webSource(let path, let cmd, let port, _):
                self = .webSource(path: path, startCommand: cmd, expectedPort: port, title: newValue)
            case .webUrl(let url, _):
                self = .webUrl(url: url, title: newValue)
            case .macosApp(let target, let wt, let pid, let wid, _):
                self = .macosApp(target: target, windowTitle: wt, pid: pid, windowId: wid, title: newValue)
            case .iosSimulator(let query, _):
                self = .iosSimulator(query: query, title: newValue)
            }
        }
    }

    /// Heuristic to classify `--macos-app` values like `com.apple.Safari` vs `Safari` / `Safari.app`.
    public static func splitMacOSAppTarget(_ raw: String) -> (appName: String?, bundleId: String?, defaultTitle: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasSuffix(".app") {
            let stripped = String(trimmed.dropLast(4))
            return (stripped, nil, stripped)
        }
        if isLikelyBundleIdentifier(trimmed) {
            return (nil, trimmed, trimmed)
        }
        return (trimmed, nil, trimmed)
    }

    public static func isLikelyBundleIdentifier(_ raw: String) -> Bool {
        guard !raw.contains(" "), !raw.contains("/"), raw.contains(".") else { return false }
        let segments = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return segments.allSatisfy { seg in
            !seg.isEmpty && seg.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
    }
}

// MARK: - Parsed Command Payloads

public struct SubmitNewTaskOptions: Sendable, Equatable {
    public var taskName: String
    public var agentName: String
    public var sessionId: String
    public var projectName: String
    public var projectPath: String
    public var note: String?
    public var artifacts: [ArtifactSpec]
    public var wait: Bool
    public var timeoutSeconds: Int?
}

public struct SubmitRoundOptions: Sendable, Equatable {
    public var taskId: String
    public var agentName: String?
    public var sessionId: String?
    public var note: String?
    public var artifacts: [ArtifactSpec]
    public var wait: Bool
    public var timeoutSeconds: Int?
}

public struct AddArtifactsOptions: Sendable, Equatable {
    public var taskId: String
    public var round: Int?
    public var artifacts: [ArtifactSpec]
}

public struct WaitOptions: Sendable, Equatable {
    public var taskId: String
    public var afterRound: Int?
    public var timeoutSeconds: Int?
}

public struct FeedbackOptions: Sendable, Equatable {
    public var taskId: String
    public var latestOnly: Bool
}

public struct ListTasksOptions: Sendable, Equatable {
    public var status: TaskStatus?
    public var project: String?
    public var agent: String?
    public var query: String?
}

public struct ServeCommandOptions: Sendable, Equatable {
    public var host: String
    public var port: UInt16
    public var webDirectory: String?
    public var captureBinaryPath: String?
    public var authToken: String?
    public var autoDispatchFeedback: Bool
}

public enum ServiceSubcommand: String, Sendable, Equatable {
    case install
    case start
    case stop
    case restart
    case status
    case uninstall
}

public enum SkillTargetSelector: Sendable, Equatable {
    case single(SkillTarget)
    case all

    public var targets: [SkillTarget] {
        switch self {
        case .single(let target): return [target]
        case .all: return SkillTarget.allCases
        }
    }
}

public enum SkillSubcommand: Sendable, Equatable {
    case list
    case sync
    case install(SkillTargetSelector)
    case uninstall(SkillTargetSelector)
}

public enum CLICommand: Sendable, Equatable {
    case help(topic: String?)
    case version
    case submitNew(SubmitNewTaskOptions)
    case submitRound(SubmitRoundOptions)
    case add(AddArtifactsOptions)
    case wait(WaitOptions)
    case feedback(FeedbackOptions)
    case list(ListTasksOptions)
    case show(taskId: String)
    case targets
    case serve(ServeCommandOptions)
    case service(ServiceSubcommand)
    case skill(SkillSubcommand)
    case doctor
    case install
    case uninstall(forceYes: Bool)
}

public struct ParsedCLIInvocation: Sendable, Equatable {
    public var format: CLIOutputFormat
    public var serverURL: String
    public var explicitServerURL: String?
    public var dataDirectory: URL
    public var command: CLICommand

    public init(
        format: CLIOutputFormat,
        serverURL: String,
        explicitServerURL: String?,
        dataDirectory: URL,
        command: CLICommand
    ) {
        self.format = format
        self.serverURL = serverURL
        self.explicitServerURL = explicitServerURL
        self.dataDirectory = dataDirectory
        self.command = command
    }
}

// MARK: - Server Endpoint Resolution

public enum ServerEndpointResolver {
    /// Priority: `--server` > `MOMUS_SERVER` > `runtime.json` (`localUrl`) > `http://127.0.0.1:7890`.
    public static func resolve(
        explicitServer: String?,
        dataDirectory: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        if let explicitServer {
            return try normalizeServerURL(explicitServer, source: "--server")
        }
        if let envServer = environment["MOMUS_SERVER"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envServer.isEmpty {
            return try normalizeServerURL(envServer, source: "MOMUS_SERVER")
        }
        let runtimeURL = MomusConstants.runtimeStateURL(dataDirectory: dataDirectory)
        if let data = try? Data(contentsOf: runtimeURL),
           let state = try? JSONDecoder().decode(RuntimeState.self, from: data),
           let normalized = try? normalizeServerURL(state.localUrl, source: "runtime.json") {
            return normalized
        }
        return "http://127.0.0.1:\(MomusConstants.defaultPort)"
    }

    public static func normalizeServerURL(_ raw: String, source: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIError.usage("\(source) 不能为空，请提供有效的服务地址（例如 http://127.0.0.1:7890）。")
        }
        let withScheme: String
        if trimmed.contains("://") {
            withScheme = trimmed
        } else {
            withScheme = "http://" + trimmed
        }
        guard let url = URL(string: withScheme),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw CLIError.usage("\(source) 地址无效：「\(raw)」，须为 http:// 或 https:// URL。")
        }
        var result = withScheme
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

// MARK: - CLI Argument Parser

public enum CLIArgumentParser {
    private struct RawOption {
        let name: String
        let inlineValue: String?
    }

    /// Pre-scans format flag so even parsing errors can render as JSON when `-format json` or `--format json` was requested.
    public static func extractFormat(arguments: [String]) -> CLIOutputFormat {
        var format: CLIOutputFormat = .text
        var i = 1
        while i < arguments.count {
            let token = arguments[i]
            if let opt = splitOption(token), opt.name == "--format" || opt.name == "-format" {
                let value: String?
                if let inline = opt.inlineValue {
                    value = inline
                    i += 1
                } else if i + 1 < arguments.count {
                    value = arguments[i + 1]
                    i += 2
                } else {
                    value = nil
                    i += 1
                }
                if let value, let parsed = CLIOutputFormat(rawValue: value.lowercased()) {
                    format = parsed
                }
            } else {
                i += 1
            }
        }
        return format
    }

    public static func parse(
        arguments: [String],
        parentPID: Int32 = Darwin.getppid(),
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        ancestorDescriptions: ((Int32) -> [String])? = nil
    ) throws -> ParsedCLIInvocation {
        if arguments.count <= 1 {
            let dataDir = MomusConstants.defaultDataDirectory(environment: environment, homeDirectory: homeDirectory)
            let server = (try? ServerEndpointResolver.resolve(explicitServer: nil, dataDirectory: dataDir, environment: environment))
                ?? "http://127.0.0.1:\(MomusConstants.defaultPort)"
            return ParsedCLIInvocation(
                format: .text,
                serverURL: server,
                explicitServerURL: nil,
                dataDirectory: dataDir,
                command: .help(topic: nil)
            )
        }

        // First pass: extract global options (--format / -format, --server, --data-dir) while preserving subcommand & remaining args.
        var format: CLIOutputFormat = .text
        var serverOverride: String?
        var dataDirOverride: String?
        var rest: [String] = []
        var sawHelp = false
        var sawVersion = false

        var i = 1
        while i < arguments.count {
            let token = arguments[i]
            if token == "-h" || token == "--help" {
                sawHelp = true
                i += 1
                continue
            }
            if rest.isEmpty && (token == "-v" || token == "--version") {
                sawVersion = true
                i += 1
                continue
            }
            if let opt = splitOption(token) {
                switch opt.name {
                case "--format", "-format":
                    let val = try consumeValue(opt, args: arguments, index: &i).lowercased()
                    guard let parsed = CLIOutputFormat(rawValue: val) else {
                        throw CLIError.usage("输出格式应为 text 或 json，收到「\(val)」。")
                    }
                    format = parsed
                    continue
                case "--server":
                    serverOverride = try consumeNonEmptyValue(opt, args: arguments, index: &i)
                    continue
                case "--data-dir":
                    dataDirOverride = try consumeNonEmptyValue(opt, args: arguments, index: &i)
                    continue
                default:
                    break
                }
            }
            rest.append(token)
            i += 1
        }

        let dataDir: URL
        if let dataDirOverride {
            let expanded = resolvePath(dataDirOverride, currentDirectory: currentDirectory)
            dataDir = URL(fileURLWithPath: expanded, isDirectory: true)
        } else {
            dataDir = MomusConstants.defaultDataDirectory(environment: environment, homeDirectory: homeDirectory)
        }

        let serverURL = try ServerEndpointResolver.resolve(
            explicitServer: serverOverride,
            dataDirectory: dataDir,
            environment: environment
        )

        if sawVersion && rest.isEmpty {
            return ParsedCLIInvocation(
                format: format,
                serverURL: serverURL,
                explicitServerURL: serverOverride,
                dataDirectory: dataDir,
                command: .version
            )
        }

        if sawHelp {
            let topic = rest.first.flatMap { $0.hasPrefix("-") ? nil : $0 }
            return ParsedCLIInvocation(
                format: format,
                serverURL: serverURL,
                explicitServerURL: serverOverride,
                dataDirectory: dataDir,
                command: .help(topic: topic)
            )
        }

        guard let subcommand = rest.first else {
            return ParsedCLIInvocation(
                format: format,
                serverURL: serverURL,
                explicitServerURL: serverOverride,
                dataDirectory: dataDir,
                command: .help(topic: nil)
            )
        }

        let subArgs = Array(rest.dropFirst())
        let command: CLICommand

        switch subcommand {
        case "help":
            command = .help(topic: subArgs.first)
        case "version":
            command = .version
        case "submit":
            command = try parseSubmit(
                args: subArgs,
                parentPID: parentPID,
                currentDirectory: currentDirectory,
                environment: environment,
                ancestorDescriptions: ancestorDescriptions
            )
        case "add":
            command = try parseAdd(args: subArgs, currentDirectory: currentDirectory)
        case "wait":
            command = try parseWait(args: subArgs)
        case "feedback":
            command = try parseFeedback(args: subArgs)
        case "list":
            command = try parseList(args: subArgs)
        case "show":
            command = try parseShow(args: subArgs)
        case "targets":
            guard subArgs.isEmpty else {
                throw CLIError.usage("`momus targets` 不接受额外参数，请运行 `momus --help` 查看用法。")
            }
            command = .targets
        case "serve":
            command = try parseServe(args: subArgs, currentDirectory: currentDirectory)
        case "service":
            command = try parseService(args: subArgs)
        case "skill":
            command = try parseSkill(args: subArgs)
        case "doctor":
            guard subArgs.isEmpty else {
                throw CLIError.usage("`momus doctor` 不接受额外参数。")
            }
            command = .doctor
        case "install":
            guard subArgs.isEmpty else {
                throw CLIError.usage("`momus install` 不接受额外参数。")
            }
            command = .install
        case "uninstall":
            command = try parseUninstall(args: subArgs)
        default:
            throw CLIError.usage("无法识别命令「\(subcommand)」。运行 `momus --help` 查看可用命令。")
        }

        return ParsedCLIInvocation(
            format: format,
            serverURL: serverURL,
            explicitServerURL: serverOverride,
            dataDirectory: dataDir,
            command: command
        )
    }

    // MARK: - Subcommand Parsers

    private struct ArtifactAccumulator {
        var items: [ArtifactSpec] = []
        var lastArtifactIndex: Int?
        var lastWebIndex: Int?
        var lastMacOSAppIndex: Int?

        var pendingTitle: String?
        var pendingWebCmd: String?
        var pendingWebPort: UInt16?
        var pendingWindowTitle: String?
        var pendingPID: Int32?
        var pendingWindowID: UInt32?

        mutating func addFile(path: String) {
            let title = consumePendingTitle()
            items.append(.file(path: path, title: title))
            lastArtifactIndex = items.count - 1
        }

        mutating func addWeb(path: String) {
            let title = consumePendingTitle()
            let cmd = pendingWebCmd
            let port = pendingWebPort
            pendingWebCmd = nil
            pendingWebPort = nil
            items.append(.webSource(path: path, startCommand: cmd, expectedPort: port, title: title))
            lastArtifactIndex = items.count - 1
            lastWebIndex = items.count - 1
        }

        mutating func addURL(url: String) {
            let title = consumePendingTitle()
            items.append(.webUrl(url: url, title: title))
            lastArtifactIndex = items.count - 1
        }

        mutating func addMacOSApp(target: String) {
            let title = consumePendingTitle()
            let wt = pendingWindowTitle
            let pid = pendingPID
            let wid = pendingWindowID
            pendingWindowTitle = nil
            pendingPID = nil
            pendingWindowID = nil
            items.append(.macosApp(target: target, windowTitle: wt, pid: pid, windowId: wid, title: title))
            lastArtifactIndex = items.count - 1
            lastMacOSAppIndex = items.count - 1
        }

        mutating func addIOSSimulator(query: String) {
            let title = consumePendingTitle()
            items.append(.iosSimulator(query: query, title: title))
            lastArtifactIndex = items.count - 1
        }

        mutating func applyTitle(_ title: String) {
            if let idx = lastArtifactIndex, items[idx].title == nil {
                items[idx].title = title
            } else {
                pendingTitle = title
            }
        }

        mutating func applyWebCommand(_ cmd: String) {
            if let idx = lastWebIndex, case .webSource(let path, nil, let port, let title) = items[idx] {
                items[idx] = .webSource(path: path, startCommand: cmd, expectedPort: port, title: title)
            } else {
                pendingWebCmd = cmd
            }
        }

        mutating func applyWebPort(_ port: UInt16) {
            if let idx = lastWebIndex, case .webSource(let path, let cmd, nil, let title) = items[idx] {
                items[idx] = .webSource(path: path, startCommand: cmd, expectedPort: port, title: title)
            } else {
                pendingWebPort = port
            }
        }

        mutating func applyWindowTitle(_ wt: String) {
            if let idx = lastMacOSAppIndex, case .macosApp(let target, nil, let pid, let wid, let title) = items[idx] {
                items[idx] = .macosApp(target: target, windowTitle: wt, pid: pid, windowId: wid, title: title)
            } else {
                pendingWindowTitle = wt
            }
        }

        mutating func applyPID(_ pid: Int32) {
            if let idx = lastMacOSAppIndex, case .macosApp(let target, let wt, nil, let wid, let title) = items[idx] {
                items[idx] = .macosApp(target: target, windowTitle: wt, pid: pid, windowId: wid, title: title)
            } else {
                pendingPID = pid
            }
        }

        mutating func applyWindowID(_ wid: UInt32) {
            if let idx = lastMacOSAppIndex, case .macosApp(let target, let wt, let pid, nil, let title) = items[idx] {
                items[idx] = .macosApp(target: target, windowTitle: wt, pid: pid, windowId: wid, title: title)
            } else {
                pendingWindowID = wid
            }
        }

        private mutating func consumePendingTitle() -> String? {
            let t = pendingTitle
            pendingTitle = nil
            return t
        }

        func validatePendingModifiers() throws {
            if pendingWebCmd != nil || pendingWebPort != nil {
                throw CLIError.usage("选项 `--web-cmd` / `--web-port` 必须配合 `--web <目录或HTML>` 使用。")
            }
            if pendingWindowTitle != nil || pendingPID != nil || pendingWindowID != nil {
                throw CLIError.usage("选项 `--window-title` / `--pid` / `--window-id` 必须配合 `--macos-app <应用名或BundleID>` 使用。")
            }
            if pendingTitle != nil {
                throw CLIError.usage("选项 `--title` 需要绑定到具体的交付物选项（如 `--file`、`--web`、`--url`、`--macos-app` 或 `--ios-sim`）。")
            }
        }
    }

    private static func consumeArtifactOption(
        _ opt: RawOption,
        args: [String],
        index: inout Int,
        currentDirectory: String,
        accumulator: inout ArtifactAccumulator
    ) throws -> Bool {
        switch opt.name {
        case "--file":
            let raw = try consumeNonEmptyValue(opt, args: args, index: &index)
            accumulator.addFile(path: resolvePath(raw, currentDirectory: currentDirectory))
            return true
        case "--web":
            let raw = try consumeNonEmptyValue(opt, args: args, index: &index)
            accumulator.addWeb(path: resolvePath(raw, currentDirectory: currentDirectory))
            return true
        case "--web-cmd":
            let cmd = try consumeNonEmptyValue(opt, args: args, index: &index)
            accumulator.applyWebCommand(cmd)
            return true
        case "--web-port":
            let raw = try consumeNonEmptyValue(opt, args: args, index: &index)
            guard let port = UInt16(raw), port > 0 else {
                throw CLIError.usage("`--web-port` 须为 1–65535 之间的有效端口号，收到「\(raw)」。")
            }
            accumulator.applyWebPort(port)
            return true
        case "--url":
            let raw = try consumeNonEmptyValue(opt, args: args, index: &index)
            let normalized = try validateHTTPURL(raw, option: "--url")
            accumulator.addURL(url: normalized)
            return true
        case "--macos-app":
            let raw = try consumeNonEmptyValue(opt, args: args, index: &index)
            accumulator.addMacOSApp(target: raw.trimmingCharacters(in: .whitespacesAndNewlines))
            return true
        case "--window-title":
            let raw = try consumeNonEmptyValue(opt, args: args, index: &index)
            accumulator.applyWindowTitle(raw)
            return true
        case "--pid":
            let raw = try consumeNonEmptyValue(opt, args: args, index: &index)
            guard let pid = Int32(raw), pid > 0 else {
                throw CLIError.usage("`--pid` 须为正整数进程号，收到「\(raw)」。")
            }
            accumulator.applyPID(pid)
            return true
        case "--window-id":
            let raw = try consumeNonEmptyValue(opt, args: args, index: &index)
            guard let wid = UInt32(raw), wid > 0 else {
                throw CLIError.usage("`--window-id` 须为正整数窗口 ID，收到「\(raw)」。")
            }
            accumulator.applyWindowID(wid)
            return true
        case "--ios-sim":
            let raw = try consumeNonEmptyValue(opt, args: args, index: &index)
            accumulator.addIOSSimulator(query: raw.trimmingCharacters(in: .whitespacesAndNewlines))
            return true
        case "--title":
            let raw = try consumeNonEmptyValue(opt, args: args, index: &index)
            accumulator.applyTitle(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            return true
        default:
            return false
        }
    }

    private static func parseSubmit(
        args: [String],
        parentPID: Int32,
        currentDirectory: String,
        environment: [String: String],
        ancestorDescriptions: ((Int32) -> [String])?
    ) throws -> CLICommand {
        var taskId: String?
        var explicitTask: String?
        var explicitAgent: String?
        var explicitSessionId: String?
        var explicitProject: String?
        var explicitCwd: String?
        var note: String?
        var wait = false
        var timeoutSeconds: Int?
        var artifacts = ArtifactAccumulator()

        var i = 0
        while i < args.count {
            let token = args[i]
            guard let opt = splitOption(token) else {
                throw CLIError.usage("`momus submit` 不接受未命名位置参数「\(token)」，请使用 `--file`、`--web` 等具名选项。")
            }
            if try consumeArtifactOption(opt, args: args, index: &i, currentDirectory: currentDirectory, accumulator: &artifacts) {
                continue
            }
            switch opt.name {
            case "--task-id":
                taskId = try consumeNonEmptyValue(opt, args: args, index: &i)
            case "--task":
                explicitTask = try consumeValue(opt, args: args, index: &i)
            case "--agent":
                explicitAgent = try consumeValue(opt, args: args, index: &i)
            case "--session-id":
                explicitSessionId = try consumeValue(opt, args: args, index: &i)
            case "--project":
                explicitProject = try consumeValue(opt, args: args, index: &i)
            case "--cwd":
                explicitCwd = try consumeNonEmptyValue(opt, args: args, index: &i)
            case "--note":
                note = try consumeNonEmptyValue(opt, args: args, index: &i)
            case "--wait":
                try rejectInlineValue(opt)
                wait = true
                i += 1
            case "--timeout":
                let raw = try consumeNonEmptyValue(opt, args: args, index: &i)
                guard let sec = Int(raw), sec > 0 else {
                    throw CLIError.usage("`--timeout` 须为正整数秒数，收到「\(raw)」。")
                }
                timeoutSeconds = sec
            default:
                throw CLIError.usage("`momus submit` 不支持选项「\(opt.name)」。运行 `momus help submit` 查看用法。")
            }
        }

        try artifacts.validatePendingModifiers()

        // Validate explicit --agent whenever supplied
        if let explicitAgent {
            guard AgentIdentity.canonicalDisplayName(for: explicitAgent) != nil else {
                throw CLIError.usage("智能体名称（--agent）无效：须为 1–256 字节的单行有效产品名，不能为「-」、空值、控制字符或 PID 占位符。")
            }
        }
        // Validate explicit --session-id whenever supplied
        if let explicitSessionId {
            guard AgentIdentity.normalizeSessionId(explicitSessionId) != nil else {
                throw CLIError.usage("智能体 Session ID（--session-id）无效：须为 1–\(MomusConstants.maxSessionIdUTF8Bytes) 字节的单行非空文本，不能为「-」或包含换行/控制字符。")
            }
        }

        // Follow-up round mode (`--task-id <id>`)
        if let taskId {
            let trimmedId = taskId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedId.isEmpty else {
                throw CLIError.usage("`--task-id` 不能为空。")
            }
            let resolvedAgent = AgentIdentity.resolveAgent(
                explicit: explicitAgent,
                environment: environment,
                parentPID: parentPID,
                ancestorDescriptions: ancestorDescriptions
            )
            let resolvedSession = AgentIdentity.resolveSessionId(
                explicit: explicitSessionId,
                agentName: resolvedAgent,
                environment: environment
            )
            return .submitRound(
                SubmitRoundOptions(
                    taskId: trimmedId,
                    agentName: explicitAgent != nil ? AgentIdentity.canonicalDisplayName(for: explicitAgent) : resolvedAgent,
                    sessionId: resolvedSession,
                    note: note,
                    artifacts: artifacts.items,
                    wait: wait,
                    timeoutSeconds: timeoutSeconds
                )
            )
        }

        // New task mode — strictly enforce all 4 metadata fields!
        // 1. Agent Identity
        let agentName = AgentIdentity.resolveAgent(
            explicit: explicitAgent,
            environment: environment,
            parentPID: parentPID,
            ancestorDescriptions: ancestorDescriptions
        )
        guard let canonicalAgent = AgentIdentity.canonicalDisplayName(for: agentName) else {
            throw CLIError.usage("无法确定有效的智能体身份，请通过 `--agent <名称>` 显式指定（如 `Claude Code`、`Codex`、`agy`）。")
        }

        // 2. Task Name (REQUIRED)
        let rawTask = explicitTask ?? environment["MOMUS_TASK"]
        guard let rawTask, !rawTask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError.usage("提交新验收任务必须提供 `--task <简短任务描述>`（或设置环境变量 `MOMUS_TASK`），例如：`--task \"验收登录页暗色模式布局\"`。")
        }
        guard let taskName = AgentIdentity.normalizeTaskDescription(rawTask) else {
            throw CLIError.usage("任务名称（--task）无效：须为 1–\(AgentIdentity.maxTaskCharacters) 字（\(MomusConstants.maxTaskNameUTF8Bytes) 字节以内）的单行文本，且不能为「-」或包含换行/控制字符。")
        }

        // 3. Agent Session ID (auto-detected or explicitly required!)
        guard let sessionId = AgentIdentity.resolveSessionId(
            explicit: explicitSessionId,
            agentName: canonicalAgent,
            environment: environment
        ) else {
            throw CLIError.usage("未能自动识别当前智能体的 Session ID（已检查 MOMUS_SESSION_ID 及常见智能体会话环境变量）。为确保验收反馈能反向关联并回传至当前会话，请显式传入 `--session-id <会话ID>`（或设置 `MOMUS_SESSION_ID`）。")
        }

        // 4. Project Name + Path
        if let explicitProject, AgentIdentity.normalizeProjectName(explicitProject) == nil {
            throw CLIError.usage("项目名称（--project）无效：须为 1–\(MomusConstants.maxProjectNameCharacters) 字的单行非空文本，且不能为「-」或「/」。")
        }
        let resolvedCwd = explicitCwd.map { resolvePath($0, currentDirectory: currentDirectory) }
            ?? resolvePath(currentDirectory, currentDirectory: currentDirectory)
        guard let project = AgentIdentity.resolveProject(
            explicitName: explicitProject,
            cwd: resolvedCwd,
            environment: environment
        ) else {
            throw CLIError.usage("无法从当前目录（\(resolvedCwd)）自动推断项目名称，请通过 `--project <项目名>` 或 `--cwd <项目目录>` 显式指定。")
        }

        return .submitNew(
            SubmitNewTaskOptions(
                taskName: taskName,
                agentName: canonicalAgent,
                sessionId: sessionId,
                projectName: project.name,
                projectPath: project.path,
                note: note,
                artifacts: artifacts.items,
                wait: wait,
                timeoutSeconds: timeoutSeconds
            )
        )
    }

    private static func parseAdd(args: [String], currentDirectory: String) throws -> CLICommand {
        var taskId: String?
        var round: Int?
        var artifacts = ArtifactAccumulator()

        var i = 0
        while i < args.count {
            let token = args[i]
            guard let opt = splitOption(token) else {
                if taskId == nil {
                    taskId = token
                    i += 1
                    continue
                }
                throw CLIError.usage("`momus add` 不接受多余的位置参数「\(token)」。")
            }
            if try consumeArtifactOption(opt, args: args, index: &i, currentDirectory: currentDirectory, accumulator: &artifacts) {
                continue
            }
            switch opt.name {
            case "--task-id":
                taskId = try consumeNonEmptyValue(opt, args: args, index: &i)
            case "--round":
                let raw = try consumeNonEmptyValue(opt, args: args, index: &i)
                guard let value = Int(raw), value > 0 else {
                    throw CLIError.usage("`--round` 须为正整数，收到「\(raw)」。")
                }
                round = value
            default:
                throw CLIError.usage("`momus add` 不支持选项「\(opt.name)」。")
            }
        }

        try artifacts.validatePendingModifiers()
        guard let taskId, !taskId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError.usage("`momus add` 需要指定 `--task-id <任务ID>`。")
        }
        guard !artifacts.items.isEmpty else {
            throw CLIError.usage("`momus add` 至少需要指定一个交付物（`--file`、`--web`、`--url`、`--macos-app` 或 `--ios-sim`）。")
        }

        return .add(AddArtifactsOptions(taskId: taskId, round: round, artifacts: artifacts.items))
    }

    private static func parseWait(args: [String]) throws -> CLICommand {
        var taskId: String?
        var afterRound: Int?
        var timeoutSeconds: Int?

        var i = 0
        while i < args.count {
            let token = args[i]
            guard let opt = splitOption(token) else {
                if taskId == nil {
                    taskId = token
                    i += 1
                    continue
                }
                throw CLIError.usage("`momus wait` 不接受多余的位置参数「\(token)」。")
            }
            switch opt.name {
            case "--task-id":
                taskId = try consumeNonEmptyValue(opt, args: args, index: &i)
            case "--after-round":
                let raw = try consumeNonEmptyValue(opt, args: args, index: &i)
                guard let val = Int(raw), val >= 0 else {
                    throw CLIError.usage("`--after-round` 须为非负整数。")
                }
                afterRound = val
            case "--timeout":
                let raw = try consumeNonEmptyValue(opt, args: args, index: &i)
                guard let val = Int(raw), val > 0 else {
                    throw CLIError.usage("`--timeout` 须为正整数秒数。")
                }
                timeoutSeconds = val
            default:
                throw CLIError.usage("`momus wait` 不支持选项「\(opt.name)」。")
            }
        }

        guard let taskId, !taskId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError.usage("`momus wait` 需要指定 `--task-id <任务ID>`。")
        }
        return .wait(WaitOptions(taskId: taskId, afterRound: afterRound, timeoutSeconds: timeoutSeconds))
    }

    private static func parseFeedback(args: [String]) throws -> CLICommand {
        var taskId: String?
        var latestOnly = false

        var i = 0
        while i < args.count {
            let token = args[i]
            guard let opt = splitOption(token) else {
                if taskId == nil {
                    taskId = token
                    i += 1
                    continue
                }
                throw CLIError.usage("`momus feedback` 不接受多余的位置参数「\(token)」。")
            }
            switch opt.name {
            case "--task-id":
                taskId = try consumeNonEmptyValue(opt, args: args, index: &i)
            case "--latest":
                try rejectInlineValue(opt)
                latestOnly = true
                i += 1
            default:
                throw CLIError.usage("`momus feedback` 不支持选项「\(opt.name)」。")
            }
        }

        guard let taskId, !taskId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError.usage("`momus feedback` 需要指定 `--task-id <任务ID>`。")
        }
        return .feedback(FeedbackOptions(taskId: taskId, latestOnly: latestOnly))
    }

    private static func parseList(args: [String]) throws -> CLICommand {
        var status: TaskStatus?
        var project: String?
        var agent: String?
        var query: String?

        var i = 0
        while i < args.count {
            let token = args[i]
            guard let opt = splitOption(token) else {
                throw CLIError.usage("`momus list` 不接受位置参数「\(token)」。")
            }
            switch opt.name {
            case "--status":
                let raw = try consumeNonEmptyValue(opt, args: args, index: &i)
                guard let parsed = TaskStatus(rawValue: raw) else {
                    let allowed = TaskStatus.allCases.map(\.rawValue).joined(separator: ", ")
                    throw CLIError.usage("无效状态「\(raw)」，可选值：\(allowed)。")
                }
                status = parsed
            case "--project":
                project = try consumeNonEmptyValue(opt, args: args, index: &i)
            case "--agent":
                let raw = try consumeNonEmptyValue(opt, args: args, index: &i)
                agent = AgentIdentity.canonicalDisplayName(for: raw) ?? raw
            case "--query", "-q":
                query = try consumeNonEmptyValue(opt, args: args, index: &i)
            default:
                throw CLIError.usage("`momus list` 不支持选项「\(opt.name)」。")
            }
        }

        return .list(ListTasksOptions(status: status, project: project, agent: agent, query: query))
    }

    private static func parseShow(args: [String]) throws -> CLICommand {
        var taskId: String?
        var i = 0
        while i < args.count {
            let token = args[i]
            guard let opt = splitOption(token) else {
                if taskId == nil {
                    taskId = token
                    i += 1
                    continue
                }
                throw CLIError.usage("`momus show` 不接受多余的位置参数「\(token)」。")
            }
            switch opt.name {
            case "--task-id":
                taskId = try consumeNonEmptyValue(opt, args: args, index: &i)
            default:
                throw CLIError.usage("`momus show` 不支持选项「\(opt.name)」。")
            }
        }
        guard let taskId, !taskId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError.usage("`momus show` 需要指定 `--task-id <任务ID>`。")
        }
        return .show(taskId: taskId)
    }

    private static func parseServe(args: [String], currentDirectory: String) throws -> CLICommand {
        var host = MomusConstants.defaultHost
        var port = MomusConstants.defaultPort
        var webDir: String?
        var captureBin: String?
        var authToken: String?
        var autoDispatch = true

        var i = 0
        while i < args.count {
            let token = args[i]
            guard let opt = splitOption(token) else {
                throw CLIError.usage("`momus serve` 不接受位置参数「\(token)」。")
            }
            switch opt.name {
            case "--host":
                host = try consumeNonEmptyValue(opt, args: args, index: &i)
            case "--port":
                let raw = try consumeNonEmptyValue(opt, args: args, index: &i)
                guard let parsed = UInt16(raw) else {
                    throw CLIError.usage("`--port` 须为 0–65535 之间的整数，收到「\(raw)」。")
                }
                port = parsed
            case "--web-dir":
                webDir = resolvePath(try consumeNonEmptyValue(opt, args: args, index: &i), currentDirectory: currentDirectory)
            case "--capture-bin":
                captureBin = resolvePath(try consumeNonEmptyValue(opt, args: args, index: &i), currentDirectory: currentDirectory)
            case "--auth-token":
                authToken = try consumeNonEmptyValue(opt, args: args, index: &i)
            case "--no-auto-dispatch":
                try rejectInlineValue(opt)
                autoDispatch = false
                i += 1
            default:
                throw CLIError.usage("`momus serve` 不支持选项「\(opt.name)」。")
            }
        }

        return .serve(
            ServeCommandOptions(
                host: host,
                port: port,
                webDirectory: webDir,
                captureBinaryPath: captureBin,
                authToken: authToken,
                autoDispatchFeedback: autoDispatch
            )
        )
    }

    private static func parseService(args: [String]) throws -> CLICommand {
        if args.isEmpty {
            return .service(.status)
        }
        guard args.count == 1, let action = ServiceSubcommand(rawValue: args[0].lowercased()) else {
            throw CLIError.usage("用法：`momus service <install|start|stop|restart|status|uninstall>`")
        }
        return .service(action)
    }

    private static func parseSkill(args: [String]) throws -> CLICommand {
        if args.isEmpty {
            return .skill(.list)
        }
        let action = args[0].lowercased()
        let rest = Array(args.dropFirst())
        switch action {
        case "list":
            guard rest.isEmpty else {
                throw CLIError.usage("`momus skill list` 不接受额外参数。")
            }
            return .skill(.list)
        case "sync":
            guard rest.isEmpty else {
                throw CLIError.usage("`momus skill sync` 不接受额外参数。")
            }
            return .skill(.sync)
        case "install", "add", "uninstall", "remove":
            let isUninstall = (action == "uninstall" || action == "remove")
            var targetSelector: SkillTargetSelector?
            var i = 0
            while i < rest.count {
                let token = rest[i]
                guard let opt = splitOption(token), opt.name == "--target" else {
                    throw CLIError.usage("用法：`momus skill \(isUninstall ? "uninstall" : "install") --target <gemini|codex|claude|agents|all>`")
                }
                let raw = try consumeNonEmptyValue(opt, args: rest, index: &i).lowercased()
                if raw == "all" {
                    targetSelector = .all
                } else if let target = SkillTarget(rawValue: raw) {
                    targetSelector = .single(target)
                } else {
                    throw CLIError.usage("无效的 `--target` 值「\(raw)」，请选择 gemini、codex、claude、agents 或 all。")
                }
            }
            guard let targetSelector else {
                throw CLIError.usage("请指定 `--target <gemini|codex|claude|agents|all>`。")
            }
            return .skill(isUninstall ? .uninstall(targetSelector) : .install(targetSelector))
        default:
            throw CLIError.usage("用法：`momus skill <list|install|sync|uninstall> [--target gemini|codex|claude|agents|all]`")
        }
    }

    private static func parseUninstall(args: [String]) throws -> CLICommand {
        var forceYes = false
        for token in args {
            if token == "--yes" || token == "-y" {
                forceYes = true
            } else {
                throw CLIError.usage("`momus uninstall` 不支持参数「\(token)」（可用 `--yes` 跳过确认）。")
            }
        }
        return .uninstall(forceYes: forceYes)
    }

    // MARK: - Option Primitives

    private static func splitOption(_ token: String) -> RawOption? {
        guard token.hasPrefix("--") || token == "-format" || token.hasPrefix("-format=") || token == "-q" else {
            return nil
        }
        if let eq = token.firstIndex(of: "=") {
            return RawOption(
                name: String(token[..<eq]),
                inlineValue: String(token[token.index(after: eq)...])
            )
        }
        return RawOption(name: token, inlineValue: nil)
    }

    private static func consumeValue(_ opt: RawOption, args: [String], index: inout Int) throws -> String {
        if let inline = opt.inlineValue {
            index += 1
            return inline
        }
        let next = index + 1
        guard next < args.count else {
            throw CLIError.usage("选项「\(opt.name)」缺少参数值。运行 `momus --help` 查看用法。")
        }
        // Allow values like "-" so validators can explicitly report why "-" is rejected.
        if splitOption(args[next]) != nil || args[next] == "-h" {
            throw CLIError.usage("选项「\(opt.name)」缺少参数值。运行 `momus --help` 查看用法。")
        }
        let value = args[next]
        index += 2
        return value
    }

    private static func consumeNonEmptyValue(_ opt: RawOption, args: [String], index: inout Int) throws -> String {
        let value = try consumeValue(opt, args: args, index: &index)
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError.usage("选项「\(opt.name)」不能为空。")
        }
        return value
    }

    private static func rejectInlineValue(_ opt: RawOption) throws {
        if opt.inlineValue != nil {
            throw CLIError.usage("开关选项「\(opt.name)」不接受参数值，请直接写 `\(opt.name)`。")
        }
    }

    private static func validateHTTPURL(_ raw: String, option: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw CLIError.usage("选项 `\(option)` 需要有效的 http:// 或 https:// 网址，收到「\(raw)」。")
        }
        return trimmed
    }

    public static func resolvePath(_ raw: String, currentDirectory: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        let base = URL(fileURLWithPath: currentDirectory, isDirectory: true)
        return URL(fileURLWithPath: expanded, relativeTo: base).standardizedFileURL.path
    }
}
