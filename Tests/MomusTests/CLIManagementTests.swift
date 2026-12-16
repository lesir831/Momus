// Tests/MomusTests/CLIManagementTests.swift
import Foundation
import XCTest
@testable import MomusManagement
@testable import MomusShared
@testable import MomusStorage

final class CLIManagementTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("momus-cli-mgmt-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - 1. AgentIdentity Tests

    func testAgentIdentityCanonicalAliasesAndSessionSuffixStripping() {
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "claude-code"), "Claude Code")
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "CLAUDE_CODE"), "Claude Code")
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "claude"), "Claude Code")
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "codex-cli-rs"), "Codex")
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "antigravity-agent"), "agy")
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "gemini_cli"), "Gemini CLI")
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "cursor-agent"), "Cursor")
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "roo-code"), "Cline")

        // Session suffix stripping with '/', ':', '@'
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "codex/thread-abc123"), "Codex")
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "claude-code:sess-99"), "Claude Code")
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "antigravity@conv-42"), "agy")
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "gemini cli/session-1"), "Gemini CLI")

        // Custom product names preserved
        XCTAssertEqual(AgentIdentity.canonicalDisplayName(for: "MyCustomAgent"), "MyCustomAgent")

        // Invalid values rejected
        XCTAssertNil(AgentIdentity.canonicalDisplayName(for: nil))
        XCTAssertNil(AgentIdentity.canonicalDisplayName(for: ""))
        XCTAssertNil(AgentIdentity.canonicalDisplayName(for: "   "))
        XCTAssertNil(AgentIdentity.canonicalDisplayName(for: "-"))
        XCTAssertNil(AgentIdentity.canonicalDisplayName(for: "agent\nnewline"))
        XCTAssertNil(AgentIdentity.canonicalDisplayName(for: "agent\u{0007}bell"))
        XCTAssertNil(AgentIdentity.canonicalDisplayName(for: "终端（PID 12345）"))
    }

    func testAgentIdentityEnvAndAncestorDetection() {
        // Environment detection
        XCTAssertEqual(
            AgentIdentity.resolveAgent(
                explicit: nil,
                environment: ["ANTIGRAVITY_CONVERSATION_ID": "conv-1"],
                parentPID: 1,
                ancestorDescriptions: { _ in [] }
            ),
            "agy"
        )
        XCTAssertEqual(
            AgentIdentity.resolveAgent(
                explicit: nil,
                environment: ["CLAUDE_CODE_SESSION_ID": "cc-1"],
                parentPID: 1,
                ancestorDescriptions: { _ in [] }
            ),
            "Claude Code"
        )
        XCTAssertEqual(
            AgentIdentity.resolveAgent(
                explicit: nil,
                environment: ["CODEX_THREAD_ID": "th-1"],
                parentPID: 1,
                ancestorDescriptions: { _ in [] }
            ),
            "Codex"
        )
        XCTAssertEqual(
            AgentIdentity.resolveAgent(
                explicit: nil,
                environment: ["GEMINI_SESSION_ID": "gem-1"],
                parentPID: 1,
                ancestorDescriptions: { _ in [] }
            ),
            "Gemini CLI"
        )

        // Multiple ambiguous env markers -> disambiguated via ancestor processes
        XCTAssertEqual(
            AgentIdentity.resolveAgent(
                explicit: nil,
                environment: ["CLAUDECODE": "1", "CODEX_THREAD_ID": "th-1"],
                parentPID: 42,
                ancestorDescriptions: { _ in ["/usr/local/lib/node_modules/@openai/codex/bin/codex.js"] }
            ),
            "Codex"
        )

        // Ancestor-only detection
        XCTAssertEqual(
            AgentIdentity.resolveAgent(
                explicit: nil,
                environment: [:],
                parentPID: 99,
                ancestorDescriptions: { _ in ["/Applications/Antigravity.app/Contents/MacOS/Antigravity"] }
            ),
            "agy"
        )

        // Explicit override beats everything
        XCTAssertEqual(
            AgentIdentity.resolveAgent(
                explicit: "claude-code",
                environment: ["CODEX_THREAD_ID": "th-1"],
                parentPID: 99,
                ancestorDescriptions: { _ in ["/usr/local/bin/codex"] }
            ),
            "Claude Code"
        )

        // SSH vs local terminal fallbacks
        XCTAssertEqual(
            AgentIdentity.resolveAgent(
                explicit: nil,
                environment: ["SSH_CONNECTION": "10.0.0.1 5555 10.0.0.2 22"],
                parentPID: 1,
                ancestorDescriptions: { _ in [] }
            ),
            "SSH 终端"
        )
        XCTAssertEqual(
            AgentIdentity.resolveAgent(
                explicit: nil,
                environment: [:],
                parentPID: 1,
                ancestorDescriptions: { _ in [] }
            ),
            "本地终端"
        )
    }

    func testResolveSessionIdPerAgentPriorityAndExplicitOverride() {
        let mixedEnv: [String: String] = [
            "ANTIGRAVITY_CONVERSATION_ID": "agy-conv-111",
            "CLAUDE_CODE_SESSION_ID": "claude-sess-222",
            "CODEX_THREAD_ID": "codex-thread-333",
            "GEMINI_SESSION_ID": "gemini-sess-444",
        ]

        // Agent-specific priority beats other agents' env vars
        XCTAssertEqual(
            AgentIdentity.resolveSessionId(explicit: nil, agentName: "agy", environment: mixedEnv),
            "agy-conv-111"
        )
        XCTAssertEqual(
            AgentIdentity.resolveSessionId(explicit: nil, agentName: "Claude Code", environment: mixedEnv),
            "claude-sess-222"
        )
        XCTAssertEqual(
            AgentIdentity.resolveSessionId(explicit: nil, agentName: "Codex", environment: mixedEnv),
            "codex-thread-333"
        )
        XCTAssertEqual(
            AgentIdentity.resolveSessionId(explicit: nil, agentName: "Gemini CLI", environment: mixedEnv),
            "gemini-sess-444"
        )

        // MOMUS_SESSION_ID overrides agent-specific vars
        var envWithOverride = mixedEnv
        envWithOverride["MOMUS_SESSION_ID"] = "momus-env-override"
        XCTAssertEqual(
            AgentIdentity.resolveSessionId(explicit: nil, agentName: "Codex", environment: envWithOverride),
            "momus-env-override"
        )

        // Explicit --session-id beats MOMUS_SESSION_ID and agent-specific vars
        XCTAssertEqual(
            AgentIdentity.resolveSessionId(explicit: "explicit-sess-999", agentName: "Codex", environment: envWithOverride),
            "explicit-sess-999"
        )

        // Fallback across known keys for generic agent
        XCTAssertEqual(
            AgentIdentity.resolveSessionId(explicit: nil, agentName: "本地终端", environment: ["OPENCODE_SESSION_ID": "oc-77"]),
            "oc-77"
        )

        // None found returns nil
        XCTAssertNil(AgentIdentity.resolveSessionId(explicit: nil, agentName: "Codex", environment: [:]))
        XCTAssertNil(AgentIdentity.resolveSessionId(explicit: "-", agentName: "Codex", environment: [:]))
    }

    func testResolveProjectGitRootAndCwd() throws {
        // Git repo with nested subdirectory -> resolves git root basename & path
        let repoRoot = tempRoot.appendingPathComponent("awesome-app", isDirectory: true)
        let nestedDir = repoRoot.appendingPathComponent("packages/frontend/src", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoRoot.appendingPathComponent(".git"), withIntermediateDirectories: true)

        let fromNested = AgentIdentity.resolveProject(explicitName: nil, cwd: nestedDir.path, environment: [:])
        XCTAssertEqual(fromNested?.name, "awesome-app")
        XCTAssertEqual(fromNested?.path, repoRoot.standardizedFileURL.path)

        // Explicit --project overrides name while preserving git root path
        let overridden = AgentIdentity.resolveProject(explicitName: "Checkout V2", cwd: nestedDir.path, environment: [:])
        XCTAssertEqual(overridden?.name, "Checkout V2")
        XCTAssertEqual(overridden?.path, repoRoot.standardizedFileURL.path)

        // MOMUS_PROJECT env override
        let fromEnv = AgentIdentity.resolveProject(explicitName: nil, cwd: nestedDir.path, environment: ["MOMUS_PROJECT": "EnvProj"])
        XCTAssertEqual(fromEnv?.name, "EnvProj")
        XCTAssertEqual(fromEnv?.path, repoRoot.standardizedFileURL.path)

        // Non-git directory -> falls back to cwd basename
        let plainDir = tempRoot.appendingPathComponent("standalone-demo", isDirectory: true)
        try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
        let fromPlain = AgentIdentity.resolveProject(explicitName: nil, cwd: plainDir.path, environment: [:])
        XCTAssertEqual(fromPlain?.name, "standalone-demo")
        XCTAssertEqual(fromPlain?.path, plainDir.standardizedFileURL.path)
    }

    func testNormalizeTaskDescription() {
        XCTAssertEqual(AgentIdentity.normalizeTaskDescription("  验证登录页暗色模式  "), "验证登录页暗色模式")
        XCTAssertNil(AgentIdentity.normalizeTaskDescription(nil))
        XCTAssertNil(AgentIdentity.normalizeTaskDescription(""))
        XCTAssertNil(AgentIdentity.normalizeTaskDescription("   "))
        XCTAssertNil(AgentIdentity.normalizeTaskDescription("-"))
        XCTAssertNil(AgentIdentity.normalizeTaskDescription("第一行\n第二行"))
        XCTAssertNil(AgentIdentity.normalizeTaskDescription("含控制字符\u{0000}"))

        let tooManyChars = String(repeating: "a", count: MomusConstants.maxTaskNameCharacters + 1)
        XCTAssertNil(AgentIdentity.normalizeTaskDescription(tooManyChars))

        let maxAllowedASCII = String(repeating: "a", count: MomusConstants.maxTaskNameCharacters)
        XCTAssertEqual(AgentIdentity.normalizeTaskDescription(maxAllowedASCII), maxAllowedASCII)

        // 90 Chinese chars = 270 UTF-8 bytes > 256 bytes cap
        let tooManyBytes = String(repeating: "验", count: 90)
        XCTAssertNil(AgentIdentity.normalizeTaskDescription(tooManyBytes))
    }

    // MARK: - 2. CLI Argument Parser & Server Discovery Tests

    func testCLIParseSubmitMissingTaskFails() {
        let env = ["CODEX_THREAD_ID": "thread-001"]
        XCTAssertThrowsError(try CLIArgumentParser.parse(
            arguments: ["momus", "submit", "--file", "./a.png"],
            currentDirectory: tempRoot.path,
            environment: env,
            homeDirectory: tempRoot,
            ancestorDescriptions: { _ in [] }
        )) { error in
            let cliErr = error as? CLIError
            XCTAssertEqual(cliErr?.exitCode, .usageError)
            XCTAssertTrue(cliErr?.message.contains("--task") == true)
        }
    }

    func testCLIParseSubmitMissingSessionIdFails() {
        XCTAssertThrowsError(try CLIArgumentParser.parse(
            arguments: ["momus", "submit", "--task", "验收主页", "--agent", "Codex", "--file", "./a.png"],
            currentDirectory: tempRoot.path,
            environment: [:],
            homeDirectory: tempRoot,
            ancestorDescriptions: { _ in [] }
        )) { error in
            let cliErr = error as? CLIError
            XCTAssertEqual(cliErr?.exitCode, .usageError)
            XCTAssertTrue(cliErr?.message.contains("--session-id") == true)
        }
    }

    func testCLIParseSubmitInvalidAgentFails() {
        let env = ["MOMUS_SESSION_ID": "sess-1"]
        for badAgent in ["-", "   ", "worker（PID 999）", "bad\nagent"] {
            XCTAssertThrowsError(try CLIArgumentParser.parse(
                arguments: ["momus", "submit", "--task", "验收主页", "--agent", badAgent],
                currentDirectory: tempRoot.path,
                environment: env,
                homeDirectory: tempRoot,
                ancestorDescriptions: { _ in [] }
            )) { error in
                let cliErr = error as? CLIError
                XCTAssertEqual(cliErr?.exitCode, .usageError)
                XCTAssertTrue(cliErr?.message.contains("--agent") == true)
            }
        }
    }

    func testCLIParseSubmitMultiArtifactMixAndGlobalFlags() throws {
        let projectDir = tempRoot.appendingPathComponent("demo-project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir.appendingPathComponent(".git"), withIntermediateDirectories: true)

        let env = [
            "CLAUDE_CODE_SESSION_ID": "claude-sess-xyz",
        ]
        let parsed = try CLIArgumentParser.parse(
            arguments: [
                "momus", "-format", "json", "--server", "http://192.168.1.50:7890/",
                "submit",
                "--task", "验收结算流与移动端适配",
                "--note", "首轮提测",
                "--file", "shots/desktop.png", "--title", "桌面截图",
                "--web", "dist", "--web-cmd", "npm run preview", "--web-port", "4173", "--title", "H5 预览",
                "--url", "http://127.0.0.1:5173/checkout",
                "--macos-app", "com.apple.Safari", "--window-title", "结算页", "--pid", "4321", "--window-id", "889",
                "--ios-sim", "booted", "--title", "iPhone 实机模拟",
                "--wait", "--timeout", "600",
            ],
            currentDirectory: projectDir.path,
            environment: env,
            homeDirectory: tempRoot,
            ancestorDescriptions: { _ in [] }
        )

        XCTAssertEqual(parsed.format, .json)
        XCTAssertEqual(parsed.serverURL, "http://192.168.1.50:7890")

        guard case .submitNew(let opts) = parsed.command else {
            return XCTFail("Expected .submitNew, got \(parsed.command)")
        }

        XCTAssertEqual(opts.taskName, "验收结算流与移动端适配")
        XCTAssertEqual(opts.agentName, "Claude Code")
        XCTAssertEqual(opts.sessionId, "claude-sess-xyz")
        XCTAssertEqual(opts.projectName, "demo-project")
        XCTAssertEqual(opts.projectPath, projectDir.standardizedFileURL.path)
        XCTAssertEqual(opts.note, "首轮提测")
        XCTAssertTrue(opts.wait)
        XCTAssertEqual(opts.timeoutSeconds, 600)
        XCTAssertEqual(opts.artifacts.count, 5)

        XCTAssertEqual(
            opts.artifacts[0],
            .file(path: projectDir.appendingPathComponent("shots/desktop.png").standardizedFileURL.path, title: "桌面截图")
        )
        XCTAssertEqual(
            opts.artifacts[1],
            .webSource(
                path: projectDir.appendingPathComponent("dist").standardizedFileURL.path,
                startCommand: "npm run preview",
                expectedPort: 4173,
                title: "H5 预览"
            )
        )
        XCTAssertEqual(opts.artifacts[2], .webUrl(url: "http://127.0.0.1:5173/checkout", title: nil))
        XCTAssertEqual(
            opts.artifacts[3],
            .macosApp(target: "com.apple.Safari", windowTitle: "结算页", pid: 4321, windowId: 889, title: nil)
        )
        XCTAssertEqual(opts.artifacts[4], .iosSimulator(query: "booted", title: "iPhone 实机模拟"))
    }

    func testCLIParsePrefixModifiersBeforeSingleArtifact() throws {
        let env = ["MOMUS_SESSION_ID": "sess-prefix", "MOMUS_TASK": "单交付物前置修饰测试"]
        let parsed = try CLIArgumentParser.parse(
            arguments: [
                "momus", "submit",
                "--title", "前端开发预览",
                "--web-cmd", "npm run dev",
                "--web-port", "5173",
                "--web", "./frontend",
            ],
            currentDirectory: tempRoot.path,
            environment: env,
            homeDirectory: tempRoot,
            ancestorDescriptions: { _ in [] }
        )
        guard case .submitNew(let opts) = parsed.command else {
            return XCTFail("Expected .submitNew")
        }
        XCTAssertEqual(opts.artifacts, [
            .webSource(
                path: tempRoot.appendingPathComponent("frontend").standardizedFileURL.path,
                startCommand: "npm run dev",
                expectedPort: 5173,
                title: "前端开发预览"
            )
        ])
    }

    func testCLIParseSubmitRoundModeDoesNotRequireTask() throws {
        let parsed = try CLIArgumentParser.parse(
            arguments: [
                "momus", "submit",
                "--task-id", "tsk_abc123456789",
                "--note", "修复按钮对齐",
                "--file", "./fixed.png",
                "--format=json",
            ],
            currentDirectory: tempRoot.path,
            environment: [:],
            homeDirectory: tempRoot,
            ancestorDescriptions: { _ in [] }
        )

        XCTAssertEqual(parsed.format, .json)
        guard case .submitRound(let opts) = parsed.command else {
            return XCTFail("Expected .submitRound, got \(parsed.command)")
        }
        XCTAssertEqual(opts.taskId, "tsk_abc123456789")
        XCTAssertEqual(opts.note, "修复按钮对齐")
        XCTAssertEqual(opts.artifacts.count, 1)
    }

    func testCLIParseRejectsDanglingArtifactModifiers() {
        let env = ["MOMUS_SESSION_ID": "s1", "MOMUS_TASK": "测试任务"]
        XCTAssertThrowsError(try CLIArgumentParser.parse(
            arguments: ["momus", "submit", "--web-port", "3000"],
            currentDirectory: tempRoot.path,
            environment: env,
            homeDirectory: tempRoot,
            ancestorDescriptions: { _ in [] }
        ))
        XCTAssertThrowsError(try CLIArgumentParser.parse(
            arguments: ["momus", "submit", "--window-title", "Home"],
            currentDirectory: tempRoot.path,
            environment: env,
            homeDirectory: tempRoot,
            ancestorDescriptions: { _ in [] }
        ))
        XCTAssertThrowsError(try CLIArgumentParser.parse(
            arguments: ["momus", "submit", "--title", "Orphan Title"],
            currentDirectory: tempRoot.path,
            environment: env,
            homeDirectory: tempRoot,
            ancestorDescriptions: { _ in [] }
        ))
    }

    func testCLIParseOtherSubcommandsAndServerAutoDiscovery() throws {
        // Server URL auto-discovery via runtime.json
        let dataDir = tempRoot.appendingPathComponent("momus-data", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let runtime = RuntimeState(
            pid: 100,
            host: "127.0.0.1",
            port: 8899,
            localUrl: "http://127.0.0.1:8899",
            lanUrls: ["http://192.168.1.9:8899"],
            startedAt: ISO8601Clock.now()
        )
        try JSONEncoder().encode(runtime).write(to: MomusConstants.runtimeStateURL(dataDirectory: dataDir))

        let resolvedFromRuntime = try ServerEndpointResolver.resolve(
            explicitServer: nil,
            dataDirectory: dataDir,
            environment: [:]
        )
        XCTAssertEqual(resolvedFromRuntime, "http://127.0.0.1:8899")

        let resolvedFromEnv = try ServerEndpointResolver.resolve(
            explicitServer: nil,
            dataDirectory: dataDir,
            environment: ["MOMUS_SERVER": "http://10.0.0.5:7777/"]
        )
        XCTAssertEqual(resolvedFromEnv, "http://10.0.0.5:7777")

        let resolvedFromFlag = try ServerEndpointResolver.resolve(
            explicitServer: "https://momus.local:9443/",
            dataDirectory: dataDir,
            environment: ["MOMUS_SERVER": "http://10.0.0.5:7777"]
        )
        XCTAssertEqual(resolvedFromFlag, "https://momus.local:9443")

        // Fallback when no runtime.json
        let emptyDir = tempRoot.appendingPathComponent("empty-data", isDirectory: true)
        let fallback = try ServerEndpointResolver.resolve(explicitServer: nil, dataDirectory: emptyDir, environment: [:])
        XCTAssertEqual(fallback, "http://127.0.0.1:7890")

        // Subcommand parsing checks
        let skillAll = try CLIArgumentParser.parse(
            arguments: ["momus", "skill", "install", "--target", "all"],
            homeDirectory: tempRoot
        )
        XCTAssertEqual(skillAll.command, .skill(.install(.all)))

        let serviceRestart = try CLIArgumentParser.parse(
            arguments: ["momus", "service", "restart"],
            homeDirectory: tempRoot
        )
        XCTAssertEqual(serviceRestart.command, .service(.restart))

        let feedbackLatest = try CLIArgumentParser.parse(
            arguments: ["momus", "feedback", "--task-id", "tsk_1", "--latest"],
            homeDirectory: tempRoot
        )
        XCTAssertEqual(feedbackLatest.command, .feedback(FeedbackOptions(taskId: "tsk_1", latestOnly: true)))

        let listFiltered = try CLIArgumentParser.parse(
            arguments: ["momus", "list", "--status", "changes_requested", "--project", "Momus", "--agent", "codex"],
            homeDirectory: tempRoot
        )
        XCTAssertEqual(
            listFiltered.command,
            .list(ListTasksOptions(status: .changesRequested, project: "Momus", agent: "Codex", query: nil))
        )

        let serveParsed = try CLIArgumentParser.parse(
            arguments: ["momus", "serve", "--host", "127.0.0.1", "--port", "9090", "--no-auto-dispatch"],
            homeDirectory: tempRoot
        )
        XCTAssertEqual(
            serveParsed.command,
            .serve(ServeCommandOptions(
                host: "127.0.0.1",
                port: 9090,
                webDirectory: nil,
                captureBinaryPath: nil,
                authToken: nil,
                autoDispatchFeedback: false
            ))
        )
    }

    // MARK: - 3. MomusStore CRUD, Streaming Copy & Feedback Prompt with 「我上传」

    func testMomusStoreCRUDStreamingCopyAndFeedbackPromptWithUserUploads() throws {
        let dataDir = tempRoot.appendingPathComponent("store-data", isDirectory: true)
        let store = try MomusStore(dataDirectory: dataDir)

        // Create task
        let task = try store.createTask(CreateTaskRequest(
            taskName: "验收商品详情页与动画效果",
            agentName: "codex/thread-888",
            sessionId: "thread-888",
            projectName: "ShopApp",
            projectPath: "/tmp/ShopApp",
            note: "第一轮提交"
        ))
        XCTAssertEqual(task.agentName, "Codex")
        XCTAssertEqual(task.currentRound, 1)
        XCTAssertEqual(task.status, .pendingReview)
        XCTAssertEqual(try store.taskCount(), 1)

        // Streaming copy local file (> 2x 64KB chunk size to test multi-chunk streaming loop)
        let sourceBytes = Data((0..<(MomusConstants.streamChunkSize * 3 + 1234)).map { UInt8($0 & 0xFF) })
        let sourceFile = tempRoot.appendingPathComponent("demo-capture.png")
        try sourceBytes.write(to: sourceFile)

        let artId = MomusStore.generateShortId(prefix: "art")
        let copied = try store.copyLocalFileToBlob(
            sourcePath: sourceFile.path,
            taskId: task.id,
            artifactId: artId,
            filename: "demo-capture.png"
        )
        XCTAssertEqual(copied.sizeBytes, Int64(sourceBytes.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copied.path)), sourceBytes)

        let agentArtifact = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .image,
                source: .agent,
                title: "详情页截图",
                filename: "demo-capture.png",
                mimeType: "image/png"
            ),
            storedPath: copied.path,
            sizeBytes: copied.sizeBytes,
            forcedId: artId
        )

        // Add user-uploaded attachment (「我上传」)
        let userFile = tempRoot.appendingPathComponent("design-ref.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: userFile)
        let userArtId = MomusStore.generateShortId(prefix: "art")
        let userCopied = try store.copyLocalFileToBlob(
            sourcePath: userFile.path,
            taskId: task.id,
            artifactId: userArtId,
            filename: "design-ref.png"
        )
        let userUpload = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .image,
                source: .user,
                title: "期望视觉参考图",
                filename: "design-ref.png",
                mimeType: "image/png"
            ),
            storedPath: userCopied.path,
            sizeBytes: userCopied.sizeBytes,
            forcedId: userArtId
        )

        // Verify task counts include userUploadCount
        let listed = try store.listTasks(status: .pendingReview, project: "ShopApp", agent: "Codex")
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].artifactCount, 2)
        XCTAssertEqual(listed[0].userUploadCount, 1)

        // Create feedback referencing agentArtifact + annotated image + userUpload
        let fbId = MomusStore.generateShortId(prefix: "fbk")
        let annPath = try store.allocateFeedbackFilePath(taskId: task.id, feedbackId: fbId, suffix: "annotated.png")
        try Data([1, 2, 3]).write(to: annPath)

        let feedback = try store.createFeedback(
            taskId: task.id,
            req: CreateFeedbackRequest(
                artifactId: agentArtifact.id,
                decision: .changesRequested,
                comment: "右上角价格标签间距太窄，请参考我上传的设计图调整。",
                annotations: [
                    AnnotationShape(type: "pin", color: "#ef4444", x: 0.75, y: 0.12, label: "留白不足", index: 1),
                ],
                attachedArtifactIds: [userUpload.id],
                contextNote: "路由 /product/42"
            ),
            annotatedImagePath: annPath.path,
            rawImagePath: nil,
            forcedId: fbId
        )
        XCTAssertEqual(feedback.decision, .changesRequested)

        // Status updated to changes_requested
        XCTAssertEqual(try store.getTask(id: task.id)?.status, .changesRequested)

        // Build feedback delivery payload and verify prompt summary includes 「我上传」 & annotated screenshot
        let payload = try XCTUnwrap(try store.buildFeedbackDeliveryPayload(feedbackId: feedback.id))
        XCTAssertEqual(payload.targetArtifact?.id, agentArtifact.id)
        XCTAssertEqual(payload.userUploads.map(\.id), [userUpload.id])
        XCTAssertTrue(payload.promptSummary.contains("我上传"))
        XCTAssertTrue(payload.promptSummary.contains("期望视觉参考图"))
        XCTAssertTrue(payload.promptSummary.contains(userCopied.path))
        XCTAssertTrue(payload.promptSummary.contains(annPath.path))
        XCTAssertTrue(payload.promptSummary.contains("momus submit --task-id \(task.id)"))

        // Advance round resets status to pending_review and increments currentRound
        let nextRoundTask = try XCTUnwrap(try store.advanceRound(taskId: task.id, note: "第 2 轮已调整间距"))
        XCTAssertEqual(nextRoundTask.currentRound, 2)
        XCTAssertEqual(nextRoundTask.status, .pendingReview)
        XCTAssertEqual(nextRoundTask.note, "第 2 轮已调整间距")

        // Memory hygiene call works cleanly
        store.releaseMemory()

        // Delete task cleans up SQLite rows and task blob directory
        let taskBlobDir = store.blobsDirectory.appendingPathComponent(task.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: taskBlobDir.path))
        XCTAssertTrue(try store.deleteTask(id: task.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: taskBlobDir.path))
        XCTAssertEqual(try store.taskCount(), 0)
    }

    // MARK: - 4. SkillStore Tests

    func testSkillStoreInstallDetectModifiedOutdatedSyncAndUninstall() throws {
        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let skillSource = tempRoot.appendingPathComponent("SkillBundle/momus-review", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: skillSource, withIntermediateDirectories: true)

        let v1Content = "---\nname: momus-review\ndescription: v1\n---\n# Momus v1\n"
        try v1Content.write(to: skillSource.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let store = SkillStore(home: fakeHome, source: skillSource)

        // Initially absent
        XCTAssertEqual(store.info(.codex).state, .absent)
        XCTAssertEqual(store.info(.claude).state, .absent)

        // Install to codex & claude
        let codexInstalled = try store.install(.codex)
        XCTAssertEqual(codexInstalled.state, .installed)
        _ = try store.install(.claude)

        // Idempotent re-install
        XCTAssertEqual(try store.install(.codex).state, .installed)

        // User modifies claude SKILL.md -> detected as .modified and protected from overwrite/uninstall!
        let claudeFile = store.location(.claude).appendingPathComponent("SKILL.md")
        try "custom user instructions".write(to: claudeFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.info(.claude).state, .modified)
        XCTAssertThrowsError(try store.install(.claude))
        XCTAssertThrowsError(try store.uninstall(.claude))

        // Ship v2 in source bundle -> unmodified codex becomes .outdated, claude stays .modified
        let v2Content = "---\nname: momus-review\ndescription: v2\n---\n# Momus v2\n"
        try v2Content.write(to: skillSource.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        XCTAssertEqual(store.info(.codex).state, .outdated)
        XCTAssertEqual(store.info(.claude).state, .modified)

        // Sync upgrades codex and skips modified claude cleanly!
        let syncResult = try store.sync()
        XCTAssertEqual(syncResult.updated.map(\.target), [.codex])
        XCTAssertEqual(syncResult.skippedModified.map(\.target), [.claude])
        XCTAssertEqual(store.info(.codex).state, .installed)
        XCTAssertEqual(
            try String(contentsOf: store.location(.codex).appendingPathComponent("SKILL.md"), encoding: .utf8),
            v2Content
        )
        XCTAssertEqual(try String(contentsOf: claudeFile, encoding: .utf8), "custom user instructions")

        // Custom extra file inside codex dir is preserved on uninstall (rmdir refuses non-empty)
        let extraNote = store.location(.codex).appendingPathComponent("MY_NOTES.md")
        try "keep me".write(to: extraNote, atomically: true, encoding: .utf8)
        try store.uninstall(.codex)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extraNote.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.location(.codex).appendingPathComponent("SKILL.md").path))

        // Install and clean uninstall on gemini removes empty directory completely
        _ = try store.install(.gemini)
        XCTAssertEqual(store.info(.gemini).state, .installed)
        try store.uninstall(.gemini)
        XCTAssertEqual(store.info(.gemini).state, .absent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.location(.gemini).path))
    }

    // MARK: - 5. ServiceManager Tests with Mock Runner

    func testServiceManagerLifecycleWithMockRunner() throws {
        let fakeHome = tempRoot.appendingPathComponent("svc-home", isDirectory: true)
        let resources = tempRoot.appendingPathComponent("Resources", isDirectory: true)
        let binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        // Create executable dummy MomusDaemon
        let daemonURL = binDir.appendingPathComponent("MomusDaemon")
        try "#!/bin/sh\nexit 0\n".write(to: daemonURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: daemonURL.path)

        // Create template LaunchAgent plist
        let templatePlist: [String: Any] = [
            "Label": MomusConstants.launchAgentLabel,
            "LimitLoadToSessionType": "Aqua",
            "KeepAlive": true,
            "RunAtLoad": true,
            "ProgramArguments": ["/Applications/Momus.app/Contents/MacOS/MomusDaemon"],
        ]
        let templateData = try PropertyListSerialization.data(fromPropertyList: templatePlist, format: .xml, options: 0)
        try templateData.write(to: resources.appendingPathComponent(MomusConstants.launchAgentPlistFileName))

        final class MockLaunchctl: @unchecked Sendable {
            var commands: [[String]] = []
            var loaded = false
            var bootstrapFailuresRemaining = 1 // Test transient EIO (5) retry

            func run(_ args: [String]) -> Int32 {
                commands.append(args)
                switch args.first {
                case "print":
                    return loaded ? 0 : 113
                case "bootstrap":
                    if bootstrapFailuresRemaining > 0 {
                        bootstrapFailuresRemaining -= 1
                        return 5
                    }
                    loaded = true
                    return 0
                case "kickstart":
                    return loaded ? 0 : 113
                case "bootout":
                    loaded = false
                    return 0
                default:
                    return 1
                }
            }
        }

        let mock = MockLaunchctl()
        let manager = ServiceManager(
            home: fakeHome,
            daemon: daemonURL,
            resources: resources,
            retryDelaysMicroseconds: [0, 0],
            runner: { mock.run($0) }
        )

        // Initial status: not installed, not loaded
        XCTAssertFalse(manager.status().installed)
        XCTAssertFalse(manager.status().loaded)

        // Register writes plist pointing to daemonURL
        try manager.register()
        XCTAssertEqual(manager.installedDaemon, daemonURL.path)
        XCTAssertTrue(manager.status().installed)

        // Idempotent re-register
        try manager.register()

        // Start triggers bootstrap + retries transient exit code 5 -> succeeds
        try manager.start()
        XCTAssertTrue(manager.isLoaded)
        XCTAssertEqual(mock.commands.filter { $0.first == "bootstrap" }.count, 2)

        // Start while already loaded uses kickstart
        try manager.start()
        XCTAssertEqual(mock.commands.last?.first, "kickstart")

        // Restart calls bootout then bootstrap
        try manager.restart()
        XCTAssertTrue(manager.isLoaded)
        XCTAssertTrue(mock.commands.contains { $0.first == "bootout" })

        // Unregister stops and deletes plist
        try manager.unregister()
        XCTAssertFalse(manager.isLoaded)
        XCTAssertNil(manager.installedDaemon)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.plist.path))
    }

    func testServiceManagerRefusesForeignPlist() throws {
        let fakeHome = tempRoot.appendingPathComponent("foreign-home", isDirectory: true)
        let agentsDir = fakeHome.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)

        let foreignPlist: [String: Any] = [
            "Label": "com.other.app",
            "ProgramArguments": ["/usr/bin/true"],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: foreignPlist, format: .xml, options: 0)
        try data.write(to: agentsDir.appendingPathComponent(MomusConstants.launchAgentPlistFileName))

        let manager = ServiceManager(
            home: fakeHome,
            daemon: tempRoot.appendingPathComponent("MomusDaemon"),
            resources: tempRoot,
            runner: { _ in 113 }
        )
        XCTAssertThrowsError(try manager.register())
        XCTAssertThrowsError(try manager.unregister())
    }

    // MARK: - 6. DoctorEvaluator Tests

    func testDoctorEvaluatorRecommendationsAndFootprintCalculation() {
        let health = HealthResponse(
            host: "0.0.0.0",
            port: 7890,
            localUrl: "http://127.0.0.1:7890",
            lanUrls: ["http://192.168.1.20:7890"],
            memory: ProcessMemoryStats(
                physicalFootprintBytes: 8 * 1024 * 1024,
                residentBytes: 12 * 1024 * 1024,
                pid: 4242
            ),
            activeCaptureWorkers: 0,
            activeWebPreviews: 0,
            activeSseClients: 1,
            taskCount: 3
        )
        let report = DoctorEvaluator.buildReport(
            serverUrl: "http://127.0.0.1:7890",
            dataDirectory: tempRoot,
            health: health,
            daemonError: nil,
            launchAgent: ServiceStatus(
                plistPath: "/Users/test/Library/LaunchAgents/net.lesir.momus.plist",
                daemonPath: "/Applications/Momus.app/Contents/MacOS/MomusDaemon",
                installed: true,
                loaded: true
            ),
            permissions: TCCPermissionStatus(screenRecording: .denied, accessibility: .granted),
            skills: [
                SkillInfo(target: .codex, path: "/tmp/codex", state: .outdated, linked: false),
                SkillInfo(target: .claude, path: "/tmp/claude", state: .installed, linked: false),
            ]
        )

        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.memoryFootprintMB, 8.0)
        XCTAssertEqual(report.memoryResidentMB, 12.0)
        XCTAssertFalse(report.liveControlReady)
        XCTAssertTrue(report.recommendations.contains { $0.contains("屏幕录制") })
        XCTAssertTrue(report.recommendations.contains { $0.contains("momus skill sync") })
    }
}
