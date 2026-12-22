// Sources/MomusCLI/CLIRenderer.swift
import Darwin
import Foundation
import MomusManagement
import MomusShared

// MARK: - JSON Envelopes for CLI Commands

struct CLISubmitOutput: Encodable, Sendable {
    var ok: Bool = true
    var mode: String // "new_task" | "new_round"
    var task: TaskRecord
    var reviewUrl: String
    var lanReviewUrls: [String]
    var artifacts: [ArtifactRecord]
    var feedback: FeedbackDeliveryPayload?
}

struct CLIAddOutput: Encodable, Sendable {
    var ok: Bool = true
    var taskId: String
    var artifacts: [ArtifactRecord]
}

struct CLIListOutput: Encodable, Sendable {
    var ok: Bool = true
    var tasks: [TaskRecord]
}

struct CLIShowOutput: Encodable, Sendable {
    var ok: Bool = true
    var task: TaskRecord
    var artifacts: [ArtifactRecord]
    var feedback: [FeedbackRecord]
    var reviewUrl: String?
}

struct CLITargetsOutput: Encodable, Sendable {
    var ok: Bool = true
    var targets: [LiveTargetInfo]
}

struct CLIFeedbackOutput: Encodable, Sendable {
    var ok: Bool = true
    var taskId: String
    var feedback: [FeedbackRecord]
    var latestPayload: FeedbackDeliveryPayload?
}

struct CLIWaitOutput: Encodable, Sendable {
    var ok: Bool = true
    var payload: FeedbackDeliveryPayload
}

struct CLIServiceOutput: Encodable, Sendable {
    var ok: Bool = true
    var action: String
    var message: String
    var service: ServiceStatus
    var daemonOnline: Bool?
    var health: HealthResponse?
}

struct CLISkillOutput: Encodable, Sendable {
    var ok: Bool = true
    var action: String
    var message: String
    var skills: [SkillInfo]
    var sync: SkillSyncResult?
}

struct CLIMessageOutput: Encodable, Sendable {
    var ok: Bool = true
    var message: String
}

struct CLIVersionOutput: Encodable, Sendable {
    var ok: Bool = true
    var version: String
    var bundleId: String
}

struct CLIHelpOutput: Encodable, Sendable {
    var ok: Bool = true
    var help: String
}

struct CLIErrorOutput: Encodable, Sendable {
    var ok: Bool = false
    var code: String
    var error: String
}

// MARK: - Renderer

enum CLIRenderer {
    static func encodeJSON<T: Encodable>(_ value: T, pretty: Bool = true) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else {
            return "{\"ok\":false,\"code\":\"ERR_ENCODE\",\"error\":\"JSON 序列化失败\"}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func printJSON<T: Encodable>(_ value: T) {
        print(encodeJSON(value, pretty: true))
    }

    static func printError(_ error: CLIError, format: CLIOutputFormat) {
        if format == .json {
            printJSON(CLIErrorOutput(code: error.code, error: error.message))
        } else {
            let line = "错误 [\(error.code)]：\(error.message)\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    // MARK: - Text Views

    static func renderSubmit(_ out: CLISubmitOutput) -> String {
        var lines: [String] = []
        let heading = out.mode == "new_round"
            ? "✓ 已提交新一轮验收（第 \(out.task.currentRound) 轮）"
            : "✓ 已创建验收任务"
        lines.append(heading)
        lines.append("  任务 ID   : \(out.task.id)")
        lines.append("  任务名称  : \(out.task.taskName)")
        lines.append("  智能体    : \(out.task.agentName)")
        lines.append("  Session   : \(out.task.sessionId)")
        lines.append("  所属项目  : \(out.task.projectName)（\(out.task.projectPath)）")
        lines.append("  当前状态  : \(statusLabel(out.task.status)) · 第 \(out.task.currentRound) 轮")
        if let note = out.task.note, !note.isEmpty {
            lines.append("  本轮备注  : \(note)")
        }
        lines.append("  验收链接  : \(out.reviewUrl)")
        for lan in out.lanReviewUrls {
            lines.append("  局域网链接: \(lan)")
        }
        if !out.artifacts.isEmpty {
            lines.append("  已附交付物（\(out.artifacts.count) 项）：")
            for art in out.artifacts {
                lines.append("    - [\(kindLabel(art.kind))] \(art.title) (\(art.id)\(formatBytesSuffix(art.sizeBytes)))")
            }
        }
        if let fb = out.feedback {
            lines.append("")
            lines.append(renderFeedbackPayload(fb))
        }
        return lines.joined(separator: "\n")
    }

    static func renderAdd(_ out: CLIAddOutput) -> String {
        var lines = ["✓ 已向任务 \(out.taskId) 添加 \(out.artifacts.count) 项交付物："]
        for art in out.artifacts {
            lines.append("  - [\(kindLabel(art.kind))] \(art.title) (\(art.id)\(formatBytesSuffix(art.sizeBytes)))")
        }
        return lines.joined(separator: "\n")
    }

    static func renderFeedbackPayload(_ payload: FeedbackDeliveryPayload) -> String {
        var lines: [String] = []
        lines.append("=== Momus 验收反馈 ===")
        lines.append(payload.promptSummary)
        return lines.joined(separator: "\n")
    }

    static func renderFeedbackList(_ out: CLIFeedbackOutput, latestOnly: Bool) -> String {
        if latestOnly {
            if let latest = out.latestPayload {
                return renderFeedbackPayload(latest)
            }
            return "任务 \(out.taskId) 暂无验收反馈。"
        }
        if out.feedback.isEmpty {
            return "任务 \(out.taskId) 暂无验收反馈。"
        }
        var lines: [String] = ["任务 \(out.taskId) 的验收反馈（共 \(out.feedback.count) 条）："]
        for item in out.feedback {
            lines.append("")
            lines.append("• [\(decisionLabel(item.decision))] 第 \(item.round) 轮 · \(item.id) · \(item.createdAt)")
            lines.append("  意见: \(item.comment)")
            if let mode = annotationModeLabel(item.annotationMode) {
                lines.append("  方式: \(mode)")
            }
            if let ctx = item.contextNote, !ctx.isEmpty {
                lines.append("  位置: \(ctx)")
            }
            if !item.annotations.isEmpty {
                lines.append("  标注: \(item.annotations.count) 处（\(summarizeAnnotationTypes(item.annotations))）")
            }
            if let img = item.annotatedImagePath {
                lines.append("  截图: \(img)")
            }
            lines.append("  回传: \(deliveryLabel(item.deliveryState))\(item.deliveryDetail.map { "（\($0)）" } ?? "")")
        }
        if let latest = out.latestPayload, !latest.userUploads.isEmpty {
            lines.append("")
            lines.append("用户上传附件（「我上传」，共 \(latest.userUploads.count) 项）：")
            for u in latest.userUploads {
                lines.append("  * \(u.title) [\(kindLabel(u.kind))] -> \(u.storagePath ?? "(无本地路径)")")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func renderTaskList(_ tasks: [TaskRecord]) -> String {
        if tasks.isEmpty {
            return "当前没有符合条件的验收任务。"
        }
        var lines: [String] = ["验收任务列表（共 \(tasks.count) 项）："]
        for t in tasks {
            let shortSession = t.sessionId.count > 16 ? String(t.sessionId.prefix(16)) + "…" : t.sessionId
            let uploadHint = (t.userUploadCount ?? 0) > 0 ? " · 我上传 \(t.userUploadCount!)" : ""
            lines.append("  \(t.id)  [\(statusLabel(t.status)) · R\(t.currentRound)]  \(t.taskName)")
            lines.append("      \(t.agentName) | session:\(shortSession) | 项目:\(t.projectName) | 交付物:\(t.artifactCount ?? 0)\(uploadHint) | 反馈:\(t.feedbackCount ?? 0)")
        }
        return lines.joined(separator: "\n")
    }

    static func renderTaskDetail(_ detail: TaskDetailResponse) -> String {
        let t = detail.task
        var lines: [String] = [
            "任务详情：\(t.taskName)（\(t.id)）",
            "  状态     : \(statusLabel(t.status)) · 第 \(t.currentRound) 轮",
            "  智能体   : \(t.agentName)",
            "  Session  : \(t.sessionId)",
            "  项目     : \(t.projectName)（\(t.projectPath)）",
            "  创建时间 : \(t.createdAt)",
            "  更新时间 : \(t.updatedAt)",
        ]
        if let note = t.note, !note.isEmpty {
            lines.append("  备注     : \(note)")
        }
        if let url = detail.reviewUrl {
            lines.append("  验收链接 : \(url)")
        }
        lines.append("")
        lines.append("交付物（\(detail.artifacts.count) 项）：")
        if detail.artifacts.isEmpty {
            lines.append("  （暂无）")
        } else {
            for a in detail.artifacts {
                let src = a.source == .user ? "我上传" : "Agent"
                lines.append("  - [R\(a.round) · \(src) · \(kindLabel(a.kind))] \(a.title) (\(a.id)\(formatBytesSuffix(a.sizeBytes)))")
            }
        }
        lines.append("")
        lines.append("验收反馈（\(detail.feedback.count) 条）：")
        if detail.feedback.isEmpty {
            lines.append("  （暂无）")
        } else {
            for f in detail.feedback {
                lines.append("  - [R\(f.round) · \(decisionLabel(f.decision))] \(f.comment) (\(deliveryLabel(f.deliveryState)))")
                if let img = f.annotatedImagePath {
                    lines.append("    带标注截图: \(img)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func renderTargets(_ targets: [LiveTargetInfo]) -> String {
        if targets.isEmpty {
            return "未检测到可实时预览的 iOS 模拟器或 macOS 应用窗口。"
        }
        var lines: [String] = ["可实时交互验收的目标（共 \(targets.count) 项）："]
        let sims = targets.filter { $0.kind == .iosSimulator }
        let apps = targets.filter { $0.kind == .macosApp }
        if !sims.isEmpty {
            lines.append("")
            lines.append("iOS 模拟器：")
            for s in sims {
                let udid = s.simulatorUdid ?? "-"
                let runtime = s.simulatorRuntime.map { " · \($0)" } ?? ""
                let win = s.windowId.map { " · winId:\($0)" } ?? ""
                lines.append("  • \(s.simulatorName ?? s.title) [\(s.state ?? "Booted")\(runtime)]")
                lines.append("    UDID: \(udid)\(win)")
            }
        }
        if !apps.isEmpty {
            lines.append("")
            lines.append("macOS 应用窗口：")
            for a in apps {
                let bundle = a.bundleId.map { " (\($0))" } ?? ""
                let size = (a.width != nil && a.height != nil) ? " \(a.width!)×\(a.height!)" : ""
                let wid = a.windowId.map { " winId:\($0)" } ?? ""
                let pid = a.pid.map { " pid:\($0)" } ?? ""
                lines.append("  • \(a.appName)\(bundle) — \(a.title)\(size)\(wid)\(pid)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func renderDoctor(_ report: DoctorReport) -> String {
        var lines: [String] = []
        lines.append("Momus 环境诊断（v\(report.version) · \(report.bundleId)）")
        lines.append("  后台服务  : \(report.daemonOnline ? "● 在线" : "× 离线")（\(report.serverUrl)）")
        if let err = report.daemonError, !report.daemonOnline {
            lines.append("  连接详情  : \(err)")
        }
        if let h = report.health {
            let fp = report.memoryFootprintMB.map { String(format: "%.2f MB", $0) } ?? "-"
            let rss = report.memoryResidentMB.map { String(format: "%.2f MB", $0) } ?? "-"
            lines.append("  内存占用  : 物理足迹 \(fp) / 常驻 RSS \(rss)（PID \(h.memory.pid)）")
            lines.append("  活跃资源  : 捕获进程 \(h.activeCaptureWorkers) · 网页预览 \(h.activeWebPreviews) · SSE 连接 \(h.activeSseClients) · 任务数 \(h.taskCount)")
            if !h.lanUrls.isEmpty {
                lines.append("  局域网地址: \(h.lanUrls.joined(separator: ", "))")
            }
        }
        let laText = (report.launchAgent.installed ? "已安装" : "未安装") + " · " + (report.launchAgent.loaded ? "已加载" : "未加载")
        lines.append("  登录自启  : \(laText)（\(report.launchAgent.label)）")
        lines.append("  数据目录  : \(report.dataDirectory)")
        lines.append("")
        lines.append("系统权限（实时画面与远程操控）：")
        lines.append("  屏幕录制  : \(report.permissions.screenRecording.label)")
        lines.append("  辅助功能  : \(report.permissions.accessibility.label)")
        for note in report.permissions.notes {
            lines.append("  说明      : \(note)")
        }
        lines.append("")
        lines.append("智能体 Skill（\(SkillStore.identifier)）：")
        for s in report.skills {
            let linkTag = s.linked ? " · 软链接" : ""
            lines.append("  - \(s.target.name): \(s.state.label)\(linkTag)（\(abbreviateHome(s.path))）")
        }
        if !report.recommendations.isEmpty {
            lines.append("")
            lines.append("建议操作：")
            for rec in report.recommendations {
                lines.append("  • \(rec)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func renderService(_ out: CLIServiceOutput) -> String {
        var lines: [String] = [
            "Momus 服务（\(out.service.label)）：\(out.message)",
            "  配置状态 : \(out.service.installed ? "已安装" : "未安装") · \(out.service.loaded ? "已加载" : "未加载")",
            "  配置文件 : \(abbreviateHome(out.service.plistPath))",
        ]
        if let daemon = out.service.daemonPath {
            lines.append("  服务程序 : \(daemon)")
        }
        if let online = out.daemonOnline {
            lines.append("  健康检查 : \(online ? "● 在线" : "× 离线")")
        }
        if let h = out.health {
            let fp = Double(h.memory.physicalFootprintBytes) / (1024.0 * 1024.0)
            lines.append(String(format: "  内存足迹 : %.2f MB（PID %d）", fp, h.memory.pid))
            lines.append("  本地地址 : \(h.localUrl)")
        }
        return lines.joined(separator: "\n")
    }

    static func renderSkill(_ out: CLISkillOutput) -> String {
        var lines: [String] = ["智能体 Skill（\(SkillStore.identifier)）：\(out.message)"]
        for info in out.skills {
            let mark: String
            switch info.state {
            case .installed: mark = "✓"
            case .absent: mark = "○"
            case .outdated, .modified: mark = "!"
            }
            let linkTag = info.linked ? " · 链接" : ""
            lines.append("  \(mark) \(info.target.name) — \(info.state.label)\(linkTag)")
            lines.append("    \(abbreviateHome(info.path))")
        }
        return lines.joined(separator: "\n")
    }

    static func renderHelp(topic: String?) -> String {
        if let topic = topic?.lowercased() {
            switch topic {
            case "submit":
                return """
                用法：momus submit [选项]

                创建新的验收任务（或通过 --task-id 提交新一轮修改验收），并附加任意数量的交付物。

                新任务必填与自动识别元信息：
                  --task <单行描述>       任务名称（新任务必填，也可设 MOMUS_TASK，1–120 字）
                  --agent <名称>          智能体名称（自动识别 Claude Code/Codex/agy/Gemini CLI 等）
                  --session-id <ID>       智能体会话 ID（自动识别环境变量；未识别到时必须显式传入）
                  --project <名称>        项目名称（默认从 git 根目录或当前目录推断，也可设 MOMUS_PROJECT）
                  --cwd <目录>            指定项目工作目录（默认当前目录）
                  --note <说明>           本轮提交说明

                新一轮迭代模式：
                  --task-id <任务ID>      为已有任务递增轮次并重置状态为待验收，附加新交付物

                交付物选项（可重复、可混搭）：
                  --file <路径>           上传文件（自动推断图片/视频/Markdown/HTML/通用文件）
                  --web <目录或HTML>      提交静态或可运行的 Web 源码目录（自动反代预览）
                    --web-cmd <命令>      可选：自定义开发服务器启动命令
                    --web-port <端口>     可选：预期监听端口
                  --url <http://...>      提交已在运行的网页 URL
                  --macos-app <应用或ID>  提交 macOS 应用实时远程预览与交互
                    --window-title <标题> 可选：匹配窗口标题
                    --pid <进程号>        可选：指定进程 PID
                    --window-id <窗口ID>  可选：指定 CGWindowID
                  --ios-sim <目标>        提交 iOS 模拟器（支持 booted、设备名或 UDID）
                  --title <标题>          可选：覆盖前一个交付物（或置于首个交付物前时覆盖首个）的展示标题

                等待验收反馈：
                  --wait                  提交后立即阻塞等待用户验收反馈
                  --timeout <秒>          配合 --wait 指定最长等待秒数
                """
            case "service":
                return """
                用法：momus service <install|start|stop|restart|status|uninstall>

                管理当前用户的 macOS LaunchAgent 后台服务（net.lesir.momus）。
                """
            case "skill":
                return """
                用法：momus skill <list|install|sync|uninstall> [--target gemini|codex|claude|agents|all]

                管理编码智能体 Skill（momus-review），使用 SHA-256 校验保护用户自定义目录不被覆盖。
                """
            default:
                break
            }
        }

        return """
        Momus CLI v\(MomusConstants.version) — 面向编码智能体与开发者的轻量级成果可视化验收平台

        用法：
          momus [全局选项] <命令> [命令选项]

        全局选项：
          --format, -format <text|json>  输出格式（默认 text）
          --server <url>                 指定 Momus 服务地址（默认自动读取 runtime.json 或 http://127.0.0.1:7890）
          --data-dir <path>              指定数据目录（默认 ~/Library/Application Support/Momus）
          -h, --help                     查看帮助信息
          -v, --version                  查看版本号

        验收任务命令：
          submit     创建新验收任务或提交新一轮迭代（--task-id），附加多种交付物
          add        向已有任务追加交付物（--task-id）
          wait       等待指定任务的验收反馈流（SSE）
          feedback   查询任务的验收反馈（支持 --latest）
          list       列出验收任务（支持 --status / --project / --agent / --query）
          show       查看任务详情、交付物与历史反馈（--task-id）
          targets    列出当前可实时捕获的 iOS 模拟器与 macOS 应用窗口

        服务与管理命令：
          serve      在前台运行 Momus HTTP/WS/SSE 服务（--host / --port / --data-dir / --web-dir）
          service    管理 LaunchAgent（install|start|stop|restart|status|uninstall）
          skill      管理智能体 Skill（list|install|sync|uninstall --target gemini|codex|claude|agents|all）
          doctor     诊断后台服务状态、内存足迹、LaunchAgent、系统权限与 Skill
          install    安装本地构建的 Momus.app、CLI 软链接并启动后台服务
          uninstall  停止并卸载 LaunchAgent、应用包与 CLI 软链接

        运行 `momus help submit` 查看提交任务与交付物的完整参数说明。
        """
    }

    // MARK: - Formatting Helpers

    private static func statusLabel(_ status: TaskStatus) -> String {
        switch status {
        case .pendingReview: return "待验收"
        case .changesRequested: return "需修改"
        case .approved: return "已通过"
        case .archived: return "已归档"
        }
    }

    private static func kindLabel(_ kind: ArtifactKind) -> String {
        switch kind {
        case .iosSimulator: return "iOS 模拟器"
        case .macosApp: return "macOS 应用"
        case .webSource: return "Web 源码预览"
        case .webUrl: return "网页链接"
        case .image: return "图片"
        case .video: return "视频"
        case .markdown: return "Markdown"
        case .file: return "文件"
        }
    }

    private static func annotationModeLabel(_ mode: String?) -> String? {
        switch mode {
        case "web_dom": return "网页元素 / 划词批注"
        case "text_highlight": return "文本划线批注"
        case "code_line": return "代码 / 行级批注"
        case "video_timeline": return "视频时间轴批注"
        case "pdf_page": return "PDF 页码引文批注"
        case "image_pin": return "图片钉标批注"
        case "screenshot": return "截图画布批注"
        default: return nil
        }
    }

    private static func summarizeAnnotationTypes(_ annotations: [AnnotationShape]) -> String {
        var counts: [(String, Int)] = []
        var indices: [String: Int] = [:]
        for ann in annotations {
            let name: String
            switch ann.type {
            case "web_element": name = "网页元素"
            case "web_elements": name = "多元素"
            case "web_text": name = "网页划词"
            case "web_area": name = "网页区域"
            case "text_highlight": name = "文本划线"
            case "code_line": name = "代码行"
            case "video_timestamp": name = "视频时间轴"
            case "pdf_page": name = "PDF页码"
            case "circle": name = "圈选"
            case "rect": name = "矩形"
            case "arrow": name = "箭头"
            case "pen": name = "画笔"
            case "pin": name = "序号"
            case "text": name = "文字"
            default: name = ann.type
            }
            if let i = indices[name] {
                counts[i].1 += 1
            } else {
                indices[name] = counts.count
                counts.append((name, 1))
            }
        }
        return counts.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }

    private static func decisionLabel(_ decision: FeedbackDecision) -> String {
        switch decision {
        case .changesRequested: return "需修改"
        case .approved: return "验收通过"
        case .comment: return "评论"
        }
    }

    private static func deliveryLabel(_ state: DeliveryState) -> String {
        switch state {
        case .pending: return "Agent 未读"
        case .deliveredWait, .deliveredPull, .dispatchedSession: return "Agent 已读"
        case .dispatchFailed: return "Agent 未读"
        case .manualCopy: return "Agent 未读"
        }
    }

    private static func formatBytesSuffix(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        if bytes < 1024 { return ", \(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: ", %.1f KB", Double(bytes) / 1024.0) }
        return String(format: ", %.2f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    private static func abbreviateHome(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}
