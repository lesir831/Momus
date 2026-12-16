// Sources/MomusCLI/CLICommands.swift
import Darwin
import Foundation
import MomusManagement
import MomusServer
import MomusShared
import MomusStorage

struct CLIEnvironmentPaths {
    let binary: URL
    let binDirectory: URL
    let isBundledApp: Bool
    let resourcesDirectory: URL
    let plistTemplateDirectory: URL
    let skillSourceDirectory: URL
    let defaultWebDirectory: URL?
    let defaultCaptureBinary: URL?
    let installScript: URL
    let homeDirectory: URL

    static func detect() -> CLIEnvironmentPaths {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let binary = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let binDir = binary.deletingLastPathComponent()
        let contentsDir = binDir.deletingLastPathComponent()
        let fm = FileManager.default

        let isBundled = contentsDir.lastPathComponent == "Contents"
        let resourcesDir: URL
        let plistTemplateDir: URL
        let skillSourceDir: URL
        let installScript: URL
        let webDirCandidate: URL

        if isBundled {
            resourcesDir = contentsDir.appendingPathComponent("Resources", isDirectory: true)
            plistTemplateDir = resourcesDir
            skillSourceDir = resourcesDir
                .appendingPathComponent("SkillBundle", isDirectory: true)
                .appendingPathComponent(SkillStore.identifier, isDirectory: true)
            installScript = resourcesDir.appendingPathComponent("install_local.sh")
            webDirCandidate = resourcesDir.appendingPathComponent("web", isDirectory: true)
        } else {
            // SwiftPM build fallback: resolve repo root relative to this source file
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // MomusCLI
                .deletingLastPathComponent() // Sources
                .deletingLastPathComponent() // repo root
            resourcesDir = repoRoot
            plistTemplateDir = repoRoot.appendingPathComponent("Resources", isDirectory: true)
            skillSourceDir = repoRoot
                .appendingPathComponent("SkillBundle", isDirectory: true)
                .appendingPathComponent(SkillStore.identifier, isDirectory: true)
            installScript = repoRoot.appendingPathComponent("scripts/install_local.sh")
            webDirCandidate = repoRoot.appendingPathComponent("Resources/web", isDirectory: true)
        }

        let defaultWeb = fm.fileExists(atPath: webDirCandidate.path) ? webDirCandidate : nil
        let captureCandidate = binDir.appendingPathComponent("MomusCapture")
        let defaultCapture = fm.isExecutableFile(atPath: captureCandidate.path) ? captureCandidate : nil

        return CLIEnvironmentPaths(
            binary: binary,
            binDirectory: binDir,
            isBundledApp: isBundled,
            resourcesDirectory: resourcesDir,
            plistTemplateDirectory: plistTemplateDir,
            skillSourceDirectory: skillSourceDir,
            defaultWebDirectory: defaultWeb,
            defaultCaptureBinary: defaultCapture,
            installScript: installScript,
            homeDirectory: home
        )
    }

    func makeServiceManager() -> ServiceManager {
        ServiceManager(
            home: homeDirectory,
            daemon: binDirectory.appendingPathComponent("MomusDaemon"),
            resources: plistTemplateDirectory
        )
    }

    func makeSkillStore() -> SkillStore {
        SkillStore(home: homeDirectory, source: skillSourceDirectory)
    }
}

final class CLIRunner {
    let invocation: ParsedCLIInvocation
    let paths: CLIEnvironmentPaths
    let client: MomusHTTPClient

    init(invocation: ParsedCLIInvocation) {
        self.invocation = invocation
        self.paths = CLIEnvironmentPaths.detect()

        let env = ProcessInfo.processInfo.environment
        var token = env["MOMUS_AUTH_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if token == nil || token?.isEmpty == true {
            let cfgURL = MomusConstants.configURL(dataDirectory: invocation.dataDirectory)
            if let data = try? Data(contentsOf: cfgURL),
               let cfg = try? JSONDecoder().decode(MomusConfig.self, from: data),
               let cfgToken = cfg.authToken, !cfgToken.isEmpty {
                token = cfgToken
            }
        }
        self.client = MomusHTTPClient(baseURL: invocation.serverURL, authToken: token)
    }

    func execute() async throws -> CLIExitCode {
        switch invocation.command {
        case .help(let topic):
            let text = CLIRenderer.renderHelp(topic: topic)
            if invocation.format == .json {
                CLIRenderer.printJSON(CLIHelpOutput(help: text))
            } else {
                print(text)
            }
            return .success

        case .version:
            if invocation.format == .json {
                CLIRenderer.printJSON(CLIVersionOutput(version: MomusConstants.version, bundleId: MomusConstants.bundleIdentifier))
            } else {
                print("momus \(MomusConstants.version) (\(MomusConstants.bundleIdentifier))")
            }
            return .success

        case .submitNew(let opts):
            return try await runSubmitNew(opts)

        case .submitRound(let opts):
            return try await runSubmitRound(opts)

        case .add(let opts):
            return try await runAdd(opts)

        case .wait(let opts):
            return try await runWait(opts)

        case .feedback(let opts):
            return try await runFeedback(opts)

        case .list(let opts):
            return try await runList(opts)

        case .show(let taskId):
            return try await runShow(taskId: taskId)

        case .targets:
            return try await runTargets()

        case .serve(let opts):
            return try runServe(opts)

        case .service(let sub):
            return try await runService(sub)

        case .skill(let sub):
            return try runSkill(sub)

        case .doctor:
            return await runDoctor()

        case .install:
            return try runInstall()

        case .uninstall(let forceYes):
            return try runUninstall(forceYes: forceYes)
        }
    }

    // MARK: - Task Commands

    private func runSubmitNew(_ opts: SubmitNewTaskOptions) async throws -> CLIExitCode {
        try validateArtifactInputsBeforeSending(opts.artifacts)

        let req = CreateTaskRequest(
            taskName: opts.taskName,
            agentName: opts.agentName,
            sessionId: opts.sessionId,
            projectName: opts.projectName,
            projectPath: opts.projectPath,
            note: opts.note
        )
        let created = try await client.createTask(req)
        let attached = try await attachArtifacts(taskId: created.task.id, round: created.task.currentRound, specs: opts.artifacts)
        let latestTask = (try? await client.getTaskDetail(taskId: created.task.id).task) ?? created.task

        let reviewUrl = created.reviewUrl ?? "\(invocation.serverURL)/tasks/\(created.task.id)"
        let lanUrls = await buildLANReviewURLs(taskId: created.task.id)

        let baseOutput = CLISubmitOutput(
            mode: "new_task",
            task: latestTask,
            reviewUrl: reviewUrl,
            lanReviewUrls: lanUrls,
            artifacts: attached,
            feedback: nil
        )

        if opts.wait {
            if invocation.format == .text {
                print(CLIRenderer.renderSubmit(baseOutput))
                print("\n正在等待用户验收反馈（按 Ctrl+C 可中断，稍后用 `momus feedback --task-id \(created.task.id)` 查询）…")
                fflush(stdout)
            } else {
                let hint = "正在等待任务 \(created.task.id) 验收反馈：\(reviewUrl)\n"
                FileHandle.standardError.write(Data(hint.utf8))
            }
            let feedback = try await client.waitForFeedback(
                taskId: created.task.id,
                afterRound: created.task.currentRound - 1,
                timeoutSeconds: opts.timeoutSeconds
            )
            if invocation.format == .json {
                var finalOutput = baseOutput
                finalOutput.feedback = feedback
                CLIRenderer.printJSON(finalOutput)
            } else {
                print("")
                print(CLIRenderer.renderFeedbackPayload(feedback))
            }
            return .success
        }

        if invocation.format == .json {
            CLIRenderer.printJSON(baseOutput)
        } else {
            print(CLIRenderer.renderSubmit(baseOutput))
        }
        return .success
    }

    private func runSubmitRound(_ opts: SubmitRoundOptions) async throws -> CLIExitCode {
        try validateArtifactInputsBeforeSending(opts.artifacts)

        let req = NewRoundRequest(
            note: opts.note,
            sessionId: opts.sessionId,
            agentName: opts.agentName
        )
        let updated = try await client.advanceRound(taskId: opts.taskId, payload: req)
        let attached = try await attachArtifacts(taskId: updated.task.id, round: updated.task.currentRound, specs: opts.artifacts)
        let latestTask = (try? await client.getTaskDetail(taskId: updated.task.id).task) ?? updated.task

        let reviewUrl = updated.reviewUrl ?? "\(invocation.serverURL)/tasks/\(updated.task.id)"
        let lanUrls = await buildLANReviewURLs(taskId: updated.task.id)

        let baseOutput = CLISubmitOutput(
            mode: "new_round",
            task: latestTask,
            reviewUrl: reviewUrl,
            lanReviewUrls: lanUrls,
            artifacts: attached,
            feedback: nil
        )

        if opts.wait {
            if invocation.format == .text {
                print(CLIRenderer.renderSubmit(baseOutput))
                print("\n正在等待新一轮验收反馈（按 Ctrl+C 可中断，稍后用 `momus feedback --task-id \(updated.task.id)` 查询）…")
                fflush(stdout)
            } else {
                let hint = "正在等待任务 \(updated.task.id) 第 \(updated.task.currentRound) 轮验收反馈：\(reviewUrl)\n"
                FileHandle.standardError.write(Data(hint.utf8))
            }
            let feedback = try await client.waitForFeedback(
                taskId: updated.task.id,
                afterRound: updated.task.currentRound - 1,
                timeoutSeconds: opts.timeoutSeconds
            )
            if invocation.format == .json {
                var finalOutput = baseOutput
                finalOutput.feedback = feedback
                CLIRenderer.printJSON(finalOutput)
            } else {
                print("")
                print(CLIRenderer.renderFeedbackPayload(feedback))
            }
            return .success
        }

        if invocation.format == .json {
            CLIRenderer.printJSON(baseOutput)
        } else {
            print(CLIRenderer.renderSubmit(baseOutput))
        }
        return .success
    }

    private func runAdd(_ opts: AddArtifactsOptions) async throws -> CLIExitCode {
        try validateArtifactInputsBeforeSending(opts.artifacts)
        let attached = try await attachArtifacts(taskId: opts.taskId, round: opts.round, specs: opts.artifacts)
        let output = CLIAddOutput(taskId: opts.taskId, artifacts: attached)
        if invocation.format == .json {
            CLIRenderer.printJSON(output)
        } else {
            print(CLIRenderer.renderAdd(output))
        }
        return .success
    }

    private func runWait(_ opts: WaitOptions) async throws -> CLIExitCode {
        let payload = try await client.waitForFeedback(
            taskId: opts.taskId,
            afterRound: opts.afterRound,
            timeoutSeconds: opts.timeoutSeconds
        )
        if invocation.format == .json {
            CLIRenderer.printJSON(CLIWaitOutput(payload: payload))
        } else {
            print(CLIRenderer.renderFeedbackPayload(payload))
        }
        return .success
    }

    private func runFeedback(_ opts: FeedbackOptions) async throws -> CLIExitCode {
        let resp = try await client.getFeedback(taskId: opts.taskId)
        let output = CLIFeedbackOutput(
            taskId: opts.taskId,
            feedback: opts.latestOnly ? Array(resp.feedback.prefix(1)) : resp.feedback,
            latestPayload: resp.latestPayload
        )
        if invocation.format == .json {
            CLIRenderer.printJSON(output)
        } else {
            print(CLIRenderer.renderFeedbackList(output, latestOnly: opts.latestOnly))
        }
        return .success
    }

    private func runList(_ opts: ListTasksOptions) async throws -> CLIExitCode {
        let tasks = try await client.listTasks(
            status: opts.status,
            project: opts.project,
            agent: opts.agent,
            query: opts.query
        )
        if invocation.format == .json {
            CLIRenderer.printJSON(CLIListOutput(tasks: tasks))
        } else {
            print(CLIRenderer.renderTaskList(tasks))
        }
        return .success
    }

    private func runShow(taskId: String) async throws -> CLIExitCode {
        let detail = try await client.getTaskDetail(taskId: taskId)
        if invocation.format == .json {
            CLIRenderer.printJSON(CLIShowOutput(
                task: detail.task,
                artifacts: detail.artifacts,
                feedback: detail.feedback,
                reviewUrl: detail.reviewUrl
            ))
        } else {
            print(CLIRenderer.renderTaskDetail(detail))
        }
        return .success
    }

    private func runTargets() async throws -> CLIExitCode {
        let targets = try await client.listTargets()
        if invocation.format == .json {
            CLIRenderer.printJSON(CLITargetsOutput(targets: targets))
        } else {
            print(CLIRenderer.renderTargets(targets))
        }
        return .success
    }

    // MARK: - Artifact Upload & Resolution

    private func validateArtifactInputsBeforeSending(_ specs: [ArtifactSpec]) throws {
        let fm = FileManager.default
        for spec in specs {
            switch spec {
            case .file(let path, _):
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: path, isDirectory: &isDir) else {
                    throw CLIError.usage("找不到待上传的文件：\(path)")
                }
                if isDir.boolValue {
                    throw CLIError.usage("`--file` 仅支持单个文件（\(path) 是目录）；如需提交 Web 目录预览，请使用 `--web \(path)`。")
                }
            case .webSource(let path, _, _, _):
                guard fm.fileExists(atPath: path) else {
                    throw CLIError.usage("找不到 `--web` 指定的路径：\(path)")
                }
            case .webUrl, .macosApp, .iosSimulator:
                break
            }
        }
    }

    private func attachArtifacts(taskId: String, round: Int?, specs: [ArtifactSpec]) async throws -> [ArtifactRecord] {
        guard !specs.isEmpty else { return [] }

        // Lazily fetch live targets only once if any --ios-sim or --macos-app artifact is present.
        let needsLiveTargets = specs.contains { spec in
            if case .iosSimulator = spec { return true }
            if case .macosApp = spec { return true }
            return false
        }
        let discoveredTargets: [LiveTargetInfo]? = needsLiveTargets ? (try? await client.listTargets()) : nil

        var created: [ArtifactRecord] = []
        let fm = FileManager.default

        for spec in specs {
            switch spec {
            case .file(let path, let title):
                let fileURL = URL(fileURLWithPath: path)
                let artifact = try await client.uploadFile(
                    taskId: taskId,
                    fileURL: fileURL,
                    title: title,
                    kind: nil,
                    round: round
                )
                created.append(artifact)

            case .webSource(let path, let startCmd, let expectedPort, let title):
                var isDir: ObjCBool = false
                _ = fm.fileExists(atPath: path, isDirectory: &isDir)
                let url = URL(fileURLWithPath: path).standardizedFileURL
                let sourceDir: String
                let entryFile: String?
                let defaultTitle: String
                if isDir.boolValue {
                    sourceDir = url.path
                    entryFile = nil
                    defaultTitle = url.lastPathComponent
                } else {
                    sourceDir = url.deletingLastPathComponent().path
                    entryFile = url.lastPathComponent
                    defaultTitle = url.lastPathComponent
                }
                let metadata = ArtifactMetadata(
                    sourceDir: sourceDir,
                    entryFile: entryFile,
                    startCommand: startCmd,
                    expectedPort: expectedPort,
                    originalPath: url.path
                )
                let req = CreateArtifactRequest(
                    round: round,
                    kind: .webSource,
                    source: .agent,
                    title: title ?? defaultTitle,
                    filename: entryFile,
                    mimeType: entryFile != nil ? MomusConstants.mimeType(forPath: url.path) : nil,
                    metadata: metadata
                )
                created.append(try await client.createArtifact(taskId: taskId, payload: req))

            case .webUrl(let targetUrl, let title):
                let defaultTitle = URL(string: targetUrl)?.host ?? targetUrl
                let req = CreateArtifactRequest(
                    round: round,
                    kind: .webUrl,
                    source: .agent,
                    title: title ?? defaultTitle,
                    metadata: ArtifactMetadata(targetUrl: targetUrl)
                )
                created.append(try await client.createArtifact(taskId: taskId, payload: req))

            case .macosApp(let target, let windowTitle, let pid, let windowId, let title):
                let split = ArtifactSpec.splitMacOSAppTarget(target)
                var meta = ArtifactMetadata(
                    appName: split.appName,
                    bundleId: split.bundleId,
                    windowTitle: windowTitle,
                    pid: pid,
                    windowId: windowId
                )
                if let live = matchMacOSTarget(query: target, windowTitle: windowTitle, pid: pid, windowId: windowId, in: discoveredTargets) {
                    meta.appName = meta.appName ?? live.appName
                    meta.bundleId = meta.bundleId ?? live.bundleId
                    meta.windowTitle = meta.windowTitle ?? live.title
                    meta.pid = meta.pid ?? live.pid
                    meta.windowId = meta.windowId ?? live.windowId
                    meta.width = live.width
                    meta.height = live.height
                }
                let computedTitle = title
                    ?? (windowTitle.map { "\(split.defaultTitle) — \($0)" } ?? meta.appName ?? split.defaultTitle)
                let req = CreateArtifactRequest(
                    round: round,
                    kind: .macosApp,
                    source: .agent,
                    title: computedTitle,
                    metadata: meta
                )
                created.append(try await client.createArtifact(taskId: taskId, payload: req))

            case .iosSimulator(let query, let title):
                let isUUID = UUID(uuidString: query) != nil
                let matched = matchSimulatorTarget(query: query, in: discoveredTargets)

                if matched == nil && query.lowercased() == "booted" {
                    throw CLIError(
                        code: "ERR_NO_BOOTED_SIMULATOR",
                        message: "当前未检测到已启动的 iOS 模拟器。请先启动模拟器，或通过 `--ios-sim <UDID>` 显式指定。"
                    )
                }

                let meta: ArtifactMetadata
                let defaultTitle: String
                if let matched {
                    meta = ArtifactMetadata(
                        appName: matched.appName,
                        bundleId: matched.bundleId,
                        windowTitle: matched.title,
                        pid: matched.pid,
                        windowId: matched.windowId,
                        simulatorUdid: matched.simulatorUdid,
                        simulatorName: matched.simulatorName,
                        simulatorRuntime: matched.simulatorRuntime,
                        width: matched.width,
                        height: matched.height
                    )
                    defaultTitle = matched.simulatorName ?? matched.title
                } else {
                    meta = ArtifactMetadata(
                        appName: "Simulator",
                        bundleId: "com.apple.iphonesimulator",
                        simulatorUdid: isUUID ? query : nil,
                        simulatorName: isUUID ? nil : query
                    )
                    defaultTitle = isUUID ? "iOS Simulator (\(query.prefix(8)))" : query
                }

                let req = CreateArtifactRequest(
                    round: round,
                    kind: .iosSimulator,
                    source: .agent,
                    title: title ?? defaultTitle,
                    metadata: meta
                )
                created.append(try await client.createArtifact(taskId: taskId, payload: req))
            }
        }

        return created
    }

    private func matchSimulatorTarget(query: String, in targets: [LiveTargetInfo]?) -> LiveTargetInfo? {
        guard let targets else { return nil }
        let sims = targets.filter { $0.kind == .iosSimulator }
        guard !sims.isEmpty else { return nil }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q == "booted" {
            return sims.first(where: { $0.windowId != nil }) ?? sims.first
        }
        if let exactUdid = sims.first(where: { $0.simulatorUdid?.lowercased() == q }) {
            return exactUdid
        }
        if let exactName = sims.first(where: { $0.simulatorName?.lowercased() == q }) {
            return exactName
        }
        return sims.first(where: {
            ($0.simulatorName?.lowercased().contains(q) == true)
                || $0.title.lowercased().contains(q)
                || ($0.simulatorUdid?.lowercased().hasPrefix(q) == true)
        })
    }

    private func matchMacOSTarget(
        query: String,
        windowTitle: String?,
        pid: Int32?,
        windowId: UInt32?,
        in targets: [LiveTargetInfo]?
    ) -> LiveTargetInfo? {
        guard let targets else { return nil }
        let apps = targets.filter { $0.kind == .macosApp }
        if let windowId, let exact = apps.first(where: { $0.windowId == windowId }) {
            return exact
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let candidates = apps.filter { item in
            if let pid, item.pid != pid { return false }
            let bundleMatch = item.bundleId?.lowercased() == q
            let appMatch = item.appName.lowercased() == q || (item.appName + ".app").lowercased() == q
            return bundleMatch || appMatch
        }
        if let windowTitle, !windowTitle.isEmpty {
            let wt = windowTitle.lowercased()
            if let matched = candidates.first(where: { $0.title.lowercased().contains(wt) }) {
                return matched
            }
        }
        return candidates.first
    }

    private func buildLANReviewURLs(taskId: String) async -> [String] {
        if let health = try? await client.health(timeoutSeconds: 2) {
            return health.lanUrls.map { base in
                let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
                return "\(trimmed)/tasks/\(taskId)"
            }
        }
        if let runtime = MomusStore.readRuntimeState(dataDirectory: invocation.dataDirectory) {
            return runtime.lanUrls.map { base in
                let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
                return "\(trimmed)/tasks/\(taskId)"
            }
        }
        return []
    }

    // MARK: - Daemon, Service, Skill, Doctor & Install Commands

    private func runServe(_ opts: ServeCommandOptions) throws -> CLIExitCode {
        let store = try MomusStore(dataDirectory: invocation.dataDirectory)
        let webDir = opts.webDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? paths.defaultWebDirectory
        let captureBin = opts.captureBinaryPath.map { URL(fileURLWithPath: $0) } ?? paths.defaultCaptureBinary
        let serverOptions = MomusServerOptions(
            host: opts.host,
            port: opts.port,
            dataDirectory: invocation.dataDirectory,
            webDirectory: webDir,
            captureBinaryURL: captureBin,
            authToken: opts.authToken,
            autoDispatchFeedback: opts.autoDispatchFeedback
        )
        let server = MomusHTTPServer(options: serverOptions, store: store)
        try server.runUntilSignal()
        return .success
    }

    private func runService(_ action: ServiceSubcommand) async throws -> CLIExitCode {
        let manager = paths.makeServiceManager()
        switch action {
        case .status:
            let status = manager.status()
            let health = try? await client.health(timeoutSeconds: 3)
            let online = health != nil
            let msg = online ? "后台服务运行中。" : (status.installed ? "已安装自启动，但当前未响应。" : "尚未安装后台服务。")
            let out = CLIServiceOutput(
                ok: online || !status.installed,
                action: action.rawValue,
                message: msg,
                service: status,
                daemonOnline: online,
                health: health
            )
            if invocation.format == .json {
                CLIRenderer.printJSON(out)
            } else {
                print(CLIRenderer.renderService(out))
            }
            return online ? .success : .runtimeError

        case .install:
            try manager.register()
            try manager.start()
            let health = await waitForDaemonHealth()
            let out = CLIServiceOutput(
                ok: health != nil,
                action: action.rawValue,
                message: health != nil ? "已注册登录自启并启动后台服务。" : "已注册并请求启动，但服务暂未响应，请运行 `momus doctor` 检查。",
                service: manager.status(),
                daemonOnline: health != nil,
                health: health
            )
            if invocation.format == .json { CLIRenderer.printJSON(out) } else { print(CLIRenderer.renderService(out)) }
            return health != nil ? .success : .runtimeError

        case .start:
            try manager.start()
            let health = await waitForDaemonHealth()
            let out = CLIServiceOutput(
                ok: health != nil,
                action: action.rawValue,
                message: health != nil ? "后台服务已启动且连接正常。" : "已请求启动，但服务暂未响应，请运行 `momus doctor` 检查。",
                service: manager.status(),
                daemonOnline: health != nil,
                health: health
            )
            if invocation.format == .json { CLIRenderer.printJSON(out) } else { print(CLIRenderer.renderService(out)) }
            return health != nil ? .success : .runtimeError

        case .stop:
            try manager.stop()
            let out = CLIServiceOutput(
                ok: true,
                action: action.rawValue,
                message: "后台服务已停止，登录自启配置已保留。",
                service: manager.status(),
                daemonOnline: false,
                health: nil
            )
            if invocation.format == .json { CLIRenderer.printJSON(out) } else { print(CLIRenderer.renderService(out)) }
            return .success

        case .restart:
            try manager.restart()
            let health = await waitForDaemonHealth()
            let out = CLIServiceOutput(
                ok: health != nil,
                action: action.rawValue,
                message: health != nil ? "后台服务已重启且连接正常。" : "已请求重启，但服务暂未响应。",
                service: manager.status(),
                daemonOnline: health != nil,
                health: health
            )
            if invocation.format == .json { CLIRenderer.printJSON(out) } else { print(CLIRenderer.renderService(out)) }
            return health != nil ? .success : .runtimeError

        case .uninstall:
            try manager.unregister()
            let out = CLIServiceOutput(
                ok: true,
                action: action.rawValue,
                message: "已停止服务并移除登录自启配置。",
                service: manager.status(),
                daemonOnline: false,
                health: nil
            )
            if invocation.format == .json { CLIRenderer.printJSON(out) } else { print(CLIRenderer.renderService(out)) }
            return .success
        }
    }

    private func waitForDaemonHealth() async -> HealthResponse? {
        for _ in 0..<30 {
            if let health = try? await client.health(timeoutSeconds: 1.5) {
                return health
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return nil
    }

    private func runSkill(_ sub: SkillSubcommand) throws -> CLIExitCode {
        let store = paths.makeSkillStore()
        switch sub {
        case .list:
            let entries = store.listAll()
            let installedCount = entries.filter { $0.state == .installed }.count
            let out = CLISkillOutput(
                action: "list",
                message: "已安装 \(installedCount) / \(entries.count)",
                skills: entries,
                sync: nil
            )
            if invocation.format == .json { CLIRenderer.printJSON(out) } else { print(CLIRenderer.renderSkill(out)) }
            return .success

        case .sync:
            let result = try store.sync()
            var summary = "已更新 \(result.updated.count) 份 Skill。"
            if !result.skippedModified.isEmpty {
                let names = result.skippedModified.map { $0.target.name }.joined(separator: "、")
                summary += "已跳过自定义修改目录：\(names)。"
            }
            let out = CLISkillOutput(
                action: "sync",
                message: summary,
                skills: store.listAll(),
                sync: result
            )
            if invocation.format == .json { CLIRenderer.printJSON(out) } else { print(CLIRenderer.renderSkill(out)) }
            return .success

        case .install(let selector):
            var installed: [SkillInfo] = []
            for target in selector.targets {
                installed.append(try store.install(target))
            }
            let names = installed.map { $0.target.name }.joined(separator: "、")
            let out = CLISkillOutput(
                action: "install",
                message: "已安装至 \(names)。",
                skills: installed,
                sync: nil
            )
            if invocation.format == .json { CLIRenderer.printJSON(out) } else { print(CLIRenderer.renderSkill(out)) }
            return .success

        case .uninstall(let selector):
            var results: [SkillInfo] = []
            for target in selector.targets {
                try store.uninstall(target)
                results.append(store.info(target))
            }
            let names = results.map { $0.target.name }.joined(separator: "、")
            let out = CLISkillOutput(
                action: "uninstall",
                message: "已移除 \(names) 的 Skill。",
                skills: results,
                sync: nil
            )
            if invocation.format == .json { CLIRenderer.printJSON(out) } else { print(CLIRenderer.renderSkill(out)) }
            return .success
        }
    }

    private func runDoctor() async -> CLIExitCode {
        var health: HealthResponse?
        var daemonError: String?
        do {
            health = try await client.health(timeoutSeconds: 3)
        } catch {
            daemonError = error.localizedDescription
        }

        let serviceStatus = paths.makeServiceManager().status()
        let permissions = TCCChecker.check()
        let skills = paths.makeSkillStore().listAll()

        let report = DoctorEvaluator.buildReport(
            serverUrl: invocation.serverURL,
            dataDirectory: invocation.dataDirectory,
            health: health,
            daemonError: daemonError,
            launchAgent: serviceStatus,
            permissions: permissions,
            skills: skills
        )

        if invocation.format == .json {
            CLIRenderer.printJSON(report)
        } else {
            print(CLIRenderer.renderDoctor(report))
        }
        return report.ok ? .success : .runtimeError
    }

    private func runInstall() throws -> CLIExitCode {
        let script = paths.installScript
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw ManagementError("找不到安装脚本（\(script.path)）。请先运行 `scripts/build_bundle.sh` 和 `scripts/install_local.sh`。")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        var env = ProcessInfo.processInfo.environment
        if paths.isBundledApp {
            let appBundle = paths.resourcesDirectory
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            env["APP_SRC"] = appBundle.path
        }
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let outputText = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw ManagementError(outputText.isEmpty ? "安装失败（退出码 \(process.terminationStatus)）。" : outputText)
        }
        if invocation.format == .json {
            CLIRenderer.printJSON(CLIMessageOutput(message: outputText.isEmpty ? "Momus 安装完成。" : outputText))
        } else {
            print(outputText.isEmpty ? "✓ Momus 安装完成。" : outputText)
        }
        return .success
    }

    private func runUninstall(forceYes: Bool) throws -> CLIExitCode {
        if !forceYes {
            guard invocation.format == .text, isatty(STDIN_FILENO) == 1 else {
                throw CLIError.usage("非交互模式卸载请传入 `--yes`（将卸载 LaunchAgent、/Applications/Momus.app 及 ~/.local/bin/momus 软链接，保留数据目录与 Skill）。")
            }
            print("确认卸载 Momus？（将移除 LaunchAgent、/Applications/Momus.app 和 ~/.local/bin/momus，保留数据与 Skill）[y/N] ", terminator: "")
            fflush(stdout)
            guard let answer = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  answer == "y" || answer == "yes" else {
                print("已取消卸载。")
                return .success
            }
        }

        let fm = FileManager.default
        let appURL = URL(fileURLWithPath: "/Applications/\(MomusConstants.appBundleName)", isDirectory: true)
        let expectedCLI = appURL.appendingPathComponent("Contents/MacOS/momus").path
        let linkURL = paths.homeDirectory.appendingPathComponent(".local/bin/momus")

        let manager = ServiceManager(
            home: paths.homeDirectory,
            daemon: appURL.appendingPathComponent("Contents/MacOS/MomusDaemon"),
            resources: paths.plistTemplateDirectory
        )
        if manager.installedDaemon != nil || manager.isLoaded {
            try manager.unregister()
        }

        if let linkTarget = try? fm.destinationOfSymbolicLink(atPath: linkURL.path),
           linkTarget == expectedCLI || linkTarget == paths.binary.path {
            try fm.removeItem(at: linkURL)
        }

        if fm.fileExists(atPath: appURL.path) {
            guard Bundle(url: appURL)?.bundleIdentifier == MomusConstants.bundleIdentifier else {
                throw ManagementError("检测到 \(appURL.path) 不是 Momus（\(MomusConstants.bundleIdentifier)），已停止移除。")
            }
            try fm.trashItem(at: appURL, resultingItemURL: nil)
        }

        let message = "已卸载 Momus 服务、命令软链接，并将应用移至废纸篓（保留了数据目录与已安装的 Skill）。"
        if invocation.format == .json {
            CLIRenderer.printJSON(CLIMessageOutput(message: message))
        } else {
            print("✓ \(message)")
        }
        return .success
    }
}
