// Sources/MomusServer/WebPreviewManager.swift
import Darwin
import Foundation
import MomusShared

enum PreviewResolution {
    case staticSite(rootDir: URL, entryFile: String)
    case runnableProcess(rootDir: URL, command: String, expectedPort: UInt16?)
    case externalURL(URL)
    case invalid(String)
}

/// Manages static `web_source` hosting (0 child processes), lazy process-group-managed runnable web previews,
/// `web_url` reverse proxying, WebSocket (HMR) upgrade tunneling, and Referer/cookie single-port fallback.
final class WebPreviewManager: @unchecked Sendable {
    private final class RunningPreview: @unchecked Sendable {
        let artifactId: String
        let rootDir: URL
        let command: String
        let port: UInt16
        let pgid: pid_t
        let lock = NSLock()
        var state: String // "starting", "ready", "stopped", "error"
        var errorMessage: String?
        var recentLogs: [String] = []
        var lastAccess: Date = Date()
        var exited: Bool = false

        init(artifactId: String, rootDir: URL, command: String, port: UInt16, pgid: pid_t) {
            self.artifactId = artifactId
            self.rootDir = rootDir
            self.command = command
            self.port = port
            self.pgid = pgid
            self.state = "starting"
        }

        func touch() {
            lock.lock()
            lastAccess = Date()
            lock.unlock()
        }

        func appendLogLine(_ line: String) {
            lock.lock()
            recentLogs.append(line)
            if recentLogs.count > 100 {
                recentLogs.removeFirst(recentLogs.count - 100)
            }
            lock.unlock()
        }

        func snapshotInfo() -> WebPreviewInfo {
            lock.lock()
            defer { lock.unlock() }
            return WebPreviewInfo(
                artifactId: artifactId,
                mode: "process",
                state: state,
                previewPath: "/p/\(artifactId)/",
                upstreamUrl: "http://127.0.0.1:\(port)",
                recentLogs: recentLogs,
                errorMessage: errorMessage
            )
        }

        func isAlive() -> Bool {
            lock.lock()
            let done = exited
            lock.unlock()
            if done { return false }
            var status: Int32 = 0
            let w = waitpid(pgid, &status, WNOHANG)
            if w == pgid {
                lock.lock()
                exited = true
                lock.unlock()
                return false
            }
            return kill(pgid, 0) == 0
        }

        func terminateProcessGroup() {
            lock.lock()
            let alreadyExited = exited
            if state != "error" {
                state = "stopped"
            }
            lock.unlock()
            if alreadyExited { return }

            // Kill the entire process group cleanly
            _ = killpg(pgid, SIGTERM)
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                var st: Int32 = 0
                let w = waitpid(pgid, &st, WNOHANG)
                if w == pgid || (w < 0 && errno == ECHILD) {
                    lock.lock()
                    exited = true
                    lock.unlock()
                    return
                }
                usleep(50_000)
            }
            _ = killpg(pgid, SIGKILL)
            var st: Int32 = 0
            _ = waitpid(pgid, &st, WNOHANG)
            lock.lock()
            exited = true
            lock.unlock()
        }
    }

    private let idleTimeoutProvider: @Sendable () -> TimeInterval
    private let onIdleChange: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var running: [String: RunningPreview] = [:]
    private let reaperQueue = DispatchQueue(label: "net.lesir.momus.webpreview.reaper", qos: .utility)
    private var reaperTimer: DispatchSourceTimer?

    init(
        idleTimeoutProvider: @escaping @Sendable () -> TimeInterval,
        onIdleChange: (@Sendable () -> Void)? = nil
    ) {
        self.idleTimeoutProvider = idleTimeoutProvider
        self.onIdleChange = onIdleChange
        startIdleReaper()
    }

    deinit {
        stopAll()
    }

    var activeProcessCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return running.values.filter { $0.isAlive() }.count
    }

    // MARK: - Mode Resolution

    static func resolve(_ artifact: ArtifactRecord) -> PreviewResolution {
        switch artifact.kind {
        case .webUrl:
            guard let raw = artifact.metadata.targetUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  url.host != nil else {
                return .invalid("无效的目标网址 targetUrl")
            }
            return .externalURL(url)

        case .webSource:
            let fm = FileManager.default
            // Candidate file/dir paths
            let rawSource = artifact.metadata.sourceDir
                ?? artifact.storagePath
                ?? artifact.metadata.originalPath
            guard let rawSource, !rawSource.isEmpty else {
                return .invalid("缺少 web_source 源目录或 HTML 文件路径")
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: rawSource, isDirectory: &isDir) else {
                return .invalid("web_source 路径不存在：\(rawSource)")
            }

            if !isDir.boolValue {
                let fileURL = URL(fileURLWithPath: rawSource).standardizedFileURL
                return .staticSite(
                    rootDir: fileURL.deletingLastPathComponent(),
                    entryFile: fileURL.lastPathComponent
                )
            }

            let rootURL = URL(fileURLWithPath: rawSource, isDirectory: true).standardizedFileURL

            // Explicit startCommand takes priority
            if let cmd = artifact.metadata.startCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cmd.isEmpty {
                return .runnableProcess(rootDir: rootURL, command: cmd, expectedPort: artifact.metadata.expectedPort)
            }

            // Auto-detect runnable Node/Vite/Next project from package.json
            if let detectedCmd = detectPackageJSONCommand(in: rootURL) {
                return .runnableProcess(rootDir: rootURL, command: detectedCmd, expectedPort: artifact.metadata.expectedPort)
            }

            let entry = artifact.metadata.entryFile?.trimmingCharacters(in: .whitespacesAndNewlines)
            let entryFile = (entry?.isEmpty == false) ? entry! : "index.html"
            return .staticSite(rootDir: rootURL, entryFile: entryFile)

        default:
            return .invalid("产物类型 \(artifact.kind.rawValue) 不支持网页预览")
        }
    }

    private static func detectPackageJSONCommand(in rootDir: URL) -> String? {
        let pkgURL = rootDir.appendingPathComponent("package.json", isDirectory: false)
        guard let data = try? Data(contentsOf: pkgURL),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let scripts = obj["scripts"] as? [String: String] else {
            return nil
        }

        let chosenKey: String?
        if scripts["dev"] != nil {
            chosenKey = "dev"
        } else if scripts["preview"] != nil {
            chosenKey = "preview"
        } else if scripts["start"] != nil {
            chosenKey = "start"
        } else {
            chosenKey = nil
        }
        guard let scriptKey = chosenKey, let scriptBody = scripts[scriptKey] else {
            return nil
        }

        let fm = FileManager.default
        let pm: String
        if fm.fileExists(atPath: rootDir.appendingPathComponent("bun.lockb").path)
            || fm.fileExists(atPath: rootDir.appendingPathComponent("bun.lock").path) {
            pm = "bun"
        } else if fm.fileExists(atPath: rootDir.appendingPathComponent("pnpm-lock.yaml").path) {
            pm = "pnpm"
        } else if fm.fileExists(atPath: rootDir.appendingPathComponent("yarn.lock").path) {
            pm = "yarn"
        } else {
            pm = "npm"
        }

        let lowerBody = scriptBody.lowercased()
        let runPrefix = (pm == "yarn") ? "yarn \(scriptKey)" : "\(pm) run \(scriptKey)"
        let dashSep = (pm == "yarn") ? "" : " --"

        if lowerBody.contains("vite") || lowerBody.contains("astro") || lowerBody.contains("svelte-kit") {
            return "\(runPrefix)\(dashSep) --port $PORT --host 127.0.0.1"
        }
        if lowerBody.contains("next") {
            return "\(runPrefix)\(dashSep) -p $PORT -H 127.0.0.1"
        }
        return runPrefix
    }

    // MARK: - Status / Start / Stop API

    func status(for artifact: ArtifactRecord) -> WebPreviewInfo {
        switch Self.resolve(artifact) {
        case .staticSite:
            return WebPreviewInfo(
                artifactId: artifact.id,
                mode: "static",
                state: "ready",
                previewPath: "/p/\(artifact.id)/",
                upstreamUrl: nil,
                recentLogs: [],
                errorMessage: nil
            )
        case .externalURL(let url):
            return WebPreviewInfo(
                artifactId: artifact.id,
                mode: "external_url",
                state: "ready",
                previewPath: "/p/\(artifact.id)/",
                upstreamUrl: url.absoluteString,
                recentLogs: [],
                errorMessage: nil
            )
        case .runnableProcess:
            lock.lock()
            let existing = running[artifact.id]
            lock.unlock()
            if let existing {
                if !existing.isAlive() {
                    existing.lock.lock()
                    if existing.state == "ready" || existing.state == "starting" {
                        existing.state = "stopped"
                    }
                    existing.lock.unlock()
                }
                return existing.snapshotInfo()
            }
            return WebPreviewInfo(
                artifactId: artifact.id,
                mode: "process",
                state: "stopped",
                previewPath: "/p/\(artifact.id)/",
                upstreamUrl: nil,
                recentLogs: [],
                errorMessage: nil
            )
        case .invalid(let msg):
            return WebPreviewInfo(
                artifactId: artifact.id,
                mode: "static",
                state: "error",
                previewPath: "/p/\(artifact.id)/",
                upstreamUrl: nil,
                recentLogs: [],
                errorMessage: msg
            )
        }
    }

    func start(for artifact: ArtifactRecord) -> WebPreviewInfo {
        switch Self.resolve(artifact) {
        case .staticSite, .externalURL, .invalid:
            return status(for: artifact)
        case .runnableProcess(let rootDir, let command, let expectedPort):
            let proc = ensureRunningProcess(
                artifactId: artifact.id,
                rootDir: rootDir,
                command: command,
                expectedPort: expectedPort
            )
            return proc.snapshotInfo()
        }
    }

    func stop(artifactId: String) -> WebPreviewInfo {
        lock.lock()
        let existing = running.removeValue(forKey: artifactId)
        let nowEmpty = running.isEmpty
        lock.unlock()
        existing?.terminateProcessGroup()
        if nowEmpty {
            onIdleChange?()
        }
        return WebPreviewInfo(
            artifactId: artifactId,
            mode: "process",
            state: "stopped",
            previewPath: "/p/\(artifactId)/",
            upstreamUrl: nil,
            recentLogs: existing?.snapshotInfo().recentLogs ?? [],
            errorMessage: nil
        )
    }

    func stopAll() {
        lock.lock()
        let timer = reaperTimer
        reaperTimer = nil
        let all = Array(running.values)
        running.removeAll()
        lock.unlock()

        timer?.cancel()
        for item in all {
            item.terminateProcessGroup()
        }
    }

    // MARK: - Referer / Cookie Fallback Detection

    static func resolveFallbackArtifactId(head: HTTPRequestHead) -> String? {
        // 1. Check Referer header for `/p/<artifactId>`
        if let referer = head.header("referer"),
           let url = URL(string: referer) {
            let comps = url.path.split(separator: "/").map(String.init)
            if comps.count >= 2 && comps[0] == "p" && isSafeArtifactId(comps[1]) {
                return comps[1]
            }
        }
        // 2. Fallback to `momus_preview` cookie
        if let cookieId = head.cookies["momus_preview"], isSafeArtifactId(cookieId) {
            return cookieId
        }
        return nil
    }

    private static func isSafeArtifactId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 80 else { return false }
        return id.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
        }
    }

    // MARK: - Request Handling (`/p/:artifactId/*` and Fallback)

    func handleRequest(
        artifact: ArtifactRecord,
        subpath: String,
        head: HTTPRequestHead,
        reader: SocketReader,
        writer: HTTPResponseWriter
    ) throws {
        switch Self.resolve(artifact) {
        case .invalid(let msg):
            try writer.sendError(msg, status: 400, code: "ERR_PREVIEW_INVALID")

        case .staticSite(let rootDir, let entryFile):
            try serveStaticSite(
                artifactId: artifact.id,
                rootDir: rootDir,
                entryFile: entryFile,
                subpath: subpath,
                head: head,
                writer: writer
            )

        case .externalURL(let targetURL):
            try proxyToUpstream(
                artifactId: artifact.id,
                upstreamBaseURL: targetURL,
                subpath: subpath,
                head: head,
                reader: reader,
                writer: writer,
                onActivity: nil
            )

        case .runnableProcess(let rootDir, let command, let expectedPort):
            let proc = ensureRunningProcess(
                artifactId: artifact.id,
                rootDir: rootDir,
                command: command,
                expectedPort: expectedPort
            )
            let info = proc.snapshotInfo()
            guard info.state == "ready", let upstreamStr = info.upstreamUrl, let upstreamURL = URL(string: upstreamStr) else {
                let errText = info.errorMessage ?? "预览服务尚未就绪"
                let logs = info.recentLogs.suffix(20).joined(separator: "\n")
                let html = """
                <!doctype html>
                <meta charset="utf-8">
                <title>Momus 预览启动失败</title>
                <style>body{font-family:-apple-system,monospace;background:#111318;color:#e5e7eb;padding:24px;}pre{background:#1b1f27;padding:14px;border-radius:8px;overflow:auto;}</style>
                <h3>网页预览启动失败</h3>
                <p>\(Self.escapeHTML(errText))</p>
                <pre>\(Self.escapeHTML(logs))</pre>
                """
                try writer.sendHTML(html, status: 502)
                return
            }
            proc.touch()
            try proxyToUpstream(
                artifactId: artifact.id,
                upstreamBaseURL: upstreamURL,
                subpath: subpath,
                head: head,
                reader: reader,
                writer: writer,
                onActivity: { proc.touch() }
            )
        }
    }

    // MARK: - Static Web Source Hosting (0 Child Processes)

    private func serveStaticSite(
        artifactId: String,
        rootDir: URL,
        entryFile: String,
        subpath: String,
        head: HTTPRequestHead,
        writer: HTTPResponseWriter
    ) throws {
        let fm = FileManager.default
        let canonicalRoot = rootDir.standardizedFileURL.path
        let decodedSubpath = subpath.removingPercentEncoding ?? subpath
        let trimmedSub = decodedSubpath.hasPrefix("/") ? String(decodedSubpath.dropFirst()) : decodedSubpath

        var targetURL: URL
        if trimmedSub.isEmpty {
            targetURL = rootDir.appendingPathComponent(entryFile, isDirectory: false).standardizedFileURL
        } else {
            targetURL = rootDir.appendingPathComponent(trimmedSub).standardizedFileURL
        }

        // Prevent path traversal outside rootDir
        guard targetURL.path == canonicalRoot || targetURL.path.hasPrefix(canonicalRoot + "/") else {
            try writer.sendError("禁止访问源目录之外的路径", status: 403, code: "ERR_FORBIDDEN")
            return
        }

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: targetURL.path, isDirectory: &isDir) {
            if isDir.boolValue {
                targetURL = targetURL.appendingPathComponent(entryFile, isDirectory: false).standardizedFileURL
            }
        } else {
            // SPA fallback: if path has no file extension and root entryFile exists, serve entryFile
            if targetURL.pathExtension.isEmpty {
                let fallback = rootDir.appendingPathComponent(entryFile, isDirectory: false).standardizedFileURL
                if fm.fileExists(atPath: fallback.path) {
                    targetURL = fallback
                }
            }
        }

        guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir), !isDir.boolValue else {
            try writer.sendError("未找到静态资源：/\(trimmedSub)", status: 404, code: "ERR_NOT_FOUND")
            return
        }

        let cookieHeader = ("Set-Cookie", "momus_preview=\(artifactId); Path=/; SameSite=Lax")
        let ext = targetURL.pathExtension.lowercased()
        let headOnly = (head.method == "HEAD")

        if (ext == "html" || ext == "htm"),
           let attrs = try? fm.attributesOfItem(atPath: targetURL.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size <= 4 * 1024 * 1024,
           let rawData = try? Data(contentsOf: targetURL) {
            let html = String(decoding: rawData, as: UTF8.self)
            let rewritten = Self.rewriteStaticHTML(html, artifactId: artifactId)
            try writer.sendHTML(
                rewritten,
                status: 200,
                extraHeaders: [
                    cookieHeader,
                    ("Cache-Control", "no-cache"),
                ],
                headOnly: headOnly
            )
            return
        }

        try writer.streamFile(
            atPath: targetURL.path,
            contentType: MomusConstants.mimeType(forPath: targetURL.path),
            rangeHeader: head.header("range"),
            downloadFilename: nil,
            extraHeaders: [cookieHeader],
            headOnly: headOnly
        )
    }

    /// Injects `<base href="/p/:artifactId/">` when absent and rewrites simple root-relative paths
    /// (`src="/..."`, `href="/..."`, `action="/..."`) to `/p/:artifactId/...` cleanly.
    static func rewriteStaticHTML(_ html: String, artifactId: String) -> String {
        let basePrefix = "/p/\(artifactId)/"
        var out = html

        // 1. Rewrite simple root-relative attribute paths excluding //, /p/, /api/, /ws/, /momus-ui/
        let attrPattern = #"(?i)\b(src|href|action)\s*=\s*(["'])/(?!(/|p/|api/|ws/|momus-ui/))"#
        if let regex = try? NSRegularExpression(pattern: attrPattern) {
            let ns = out as NSString
            let range = NSRange(location: 0, length: ns.length)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "$1=$2\(basePrefix)")
        }

        // 2. Inject <base href="/p/:artifactId/"> if no <base ...> tag exists
        let hasBase = (try? NSRegularExpression(pattern: #"(?i)<base\b"#))
            .map { $0.firstMatch(in: out, range: NSRange(location: 0, length: (out as NSString).length)) != nil }
            ?? false
        if !hasBase {
            let baseTag = "<base href=\"\(basePrefix)\">"
            if let headRegex = try? NSRegularExpression(pattern: #"(?i)<head(\s[^>]*)?>"#),
               let match = headRegex.firstMatch(in: out, range: NSRange(location: 0, length: (out as NSString).length)),
               let swiftRange = Range(match.range, in: out) {
                out.insert(contentsOf: "\n  \(baseTag)", at: swiftRange.upperBound)
            } else {
                out = baseTag + "\n" + out
            }
        }
        return out
    }

    // MARK: - Runnable Process Management (Process-Group Isolated)

    private func ensureRunningProcess(
        artifactId: String,
        rootDir: URL,
        command: String,
        expectedPort: UInt16?
    ) -> RunningPreview {
        lock.lock()
        if let existing = running[artifactId] {
            if existing.isAlive() {
                let state = existing.snapshotInfo().state
                if state == "ready" || state == "starting" {
                    existing.touch()
                    lock.unlock()
                    return existing
                }
            }
            running.removeValue(forKey: artifactId)
            lock.unlock()
            existing.terminateProcessGroup()
        } else {
            lock.unlock()
        }

        let port: UInt16
        if let expectedPort, expectedPort > 0 {
            port = expectedPort
        } else {
            port = (try? POSIXSocket.pickEphemeralPort()) ?? 18_000
        }

        // Spawn in its own POSIX process group using posix_spawn + POSIX_SPAWN_SETPGROUP
        var pipeFds: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFds) == 0 else {
            let failed = RunningPreview(artifactId: artifactId, rootDir: rootDir, command: command, port: port, pgid: -1)
            failed.lock.lock()
            failed.state = "error"
            failed.exited = true
            failed.errorMessage = "创建日志管道失败：\(String(cString: strerror(errno)))"
            failed.lock.unlock()
            return failed
        }
        let readFd = pipeFds[0]
        let writeFd = pipeFds[1]

        let devNullFd = Darwin.open("/dev/null", O_RDONLY)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        if devNullFd >= 0 {
            posix_spawn_file_actions_adddup2(&fileActions, devNullFd, STDIN_FILENO)
            posix_spawn_file_actions_addclose(&fileActions, devNullFd)
        }
        posix_spawn_file_actions_adddup2(&fileActions, writeFd, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, writeFd, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, readFd)
        posix_spawn_file_actions_addclose(&fileActions, writeFd)

        var spawnAttrs: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttrs)
        defer { posix_spawnattr_destroy(&spawnAttrs) }
        posix_spawnattr_setflags(&spawnAttrs, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&spawnAttrs, 0) // New process group with PGID == child PID

        let quotedDir = Self.shellSingleQuote(rootDir.path)
        let shellCmd = "cd \(quotedDir) && \(command)"
        let argvStrings = ["/bin/sh", "-c", shellCmd]

        var envMap = ProcessInfo.processInfo.environment
        let extraPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.local/bin",
            "\(NSHomeDirectory())/.bun/bin",
            "\(NSHomeDirectory())/.volta/bin",
            "/usr/bin",
            "/bin",
        ]
        let existingPath = envMap["PATH"] ?? ""
        envMap["PATH"] = ([existingPath] + extraPaths).filter { !$0.isEmpty }.joined(separator: ":")
        envMap["PORT"] = String(port)
        envMap["HOST"] = "127.0.0.1"
        envMap["BROWSER"] = "none"
        envMap["CI"] = "true"
        let envStrings = envMap.map { "\($0.key)=\($0.value)" }

        let cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        let cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for p in cArgv where p != nil { free(p) }
            for p in cEnvp where p != nil { free(p) }
        }

        var childPid: pid_t = 0
        let spawnRC = posix_spawn(&childPid, "/bin/sh", &fileActions, &spawnAttrs, cArgv, cEnvp)

        Darwin.close(writeFd)
        if devNullFd >= 0 { Darwin.close(devNullFd) }

        guard spawnRC == 0, childPid > 0 else {
            Darwin.close(readFd)
            let failed = RunningPreview(artifactId: artifactId, rootDir: rootDir, command: command, port: port, pgid: -1)
            failed.lock.lock()
            failed.state = "error"
            failed.exited = true
            failed.errorMessage = "posix_spawn 启动失败：\(String(cString: strerror(spawnRC)))"
            failed.lock.unlock()
            return failed
        }

        let spawnedPid = childPid
        let preview = RunningPreview(artifactId: artifactId, rootDir: rootDir, command: command, port: port, pgid: spawnedPid)
        lock.lock()
        running[artifactId] = preview
        lock.unlock()

        // Background log reader (bounded 100-line ring buffer)
        DispatchQueue.global(qos: .utility).async { [weak preview] in
            defer { Darwin.close(readFd) }
            var buf = [UInt8](repeating: 0, count: 4096)
            var pending = Data()
            while true {
                let n = Darwin.read(readFd, &buf, buf.count)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                pending.append(contentsOf: buf[0..<n])
                while let nl = pending.firstIndex(of: 0x0A) {
                    let lineData = pending[..<nl]
                    let line = String(decoding: lineData, as: UTF8.self)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                    if !line.isEmpty {
                        preview?.appendLogLine(line)
                    }
                    pending.removeSubrange(...nl)
                }
                if pending.count > 8192 {
                    let line = String(decoding: pending, as: UTF8.self)
                    preview?.appendLogLine(line)
                    pending.removeAll(keepingCapacity: false)
                }
            }
            if !pending.isEmpty {
                let tail = String(decoding: pending, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    preview?.appendLogLine(tail)
                }
            }
            // Reap child exit status cleanly
            var st: Int32 = 0
            _ = waitpid(spawnedPid, &st, 0)
            preview?.lock.lock()
            preview?.exited = true
            if preview?.state == "starting" || preview?.state == "ready" {
                preview?.state = "stopped"
            }
            preview?.lock.unlock()
        }

        // Wait for TCP port ready (up to 15s)
        let ready = POSIXSocket.waitForTCPReady(host: "127.0.0.1", port: port, timeoutSeconds: 15.0) {
            preview.isAlive()
        }

        preview.lock.lock()
        if ready {
            preview.state = "ready"
            preview.errorMessage = nil
        } else {
            preview.state = "error"
            preview.errorMessage = preview.isAlive()
                ? "预览进程在 15s 内未监听端口 127.0.0.1:\(port)"
                : "预览进程已提前退出（命令：\(command)）"
        }
        preview.lock.unlock()

        if !ready {
            preview.terminateProcessGroup()
        }
        return preview
    }

    private func startIdleReaper() {
        let timer = DispatchSource.makeTimerSource(queue: reaperQueue)
        timer.schedule(deadline: .now() + 10.0, repeating: 10.0, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let timeout = max(5.0, self.idleTimeoutProvider())
            let now = Date()
            var toStop: [RunningPreview] = []

            self.lock.lock()
            for (id, proc) in self.running {
                proc.lock.lock()
                let idle = now.timeIntervalSince(proc.lastAccess)
                let isRunning = !proc.exited
                proc.lock.unlock()
                if !isRunning || idle >= timeout {
                    toStop.append(proc)
                    self.running.removeValue(forKey: id)
                }
            }
            let nowEmpty = self.running.isEmpty
            self.lock.unlock()

            for proc in toStop {
                proc.terminateProcessGroup()
            }
            if !toStop.isEmpty && nowEmpty {
                self.onIdleChange?()
            }
        }
        reaperTimer = timer
        timer.resume()
    }

    // MARK: - HTTP + WebSocket Reverse Proxy

    private func proxyToUpstream(
        artifactId: String,
        upstreamBaseURL: URL,
        subpath: String,
        head: HTTPRequestHead,
        reader: SocketReader,
        writer: HTTPResponseWriter,
        onActivity: (() -> Void)?
    ) throws {
        guard let scheme = upstreamBaseURL.scheme?.lowercased(),
              let upstreamHost = upstreamBaseURL.host else {
            try writer.sendError("无效的上游代理地址", status: 502, code: "ERR_BAD_GATEWAY")
            return
        }

        if scheme == "https" {
            try proxyHTTPSViaURLSession(
                artifactId: artifactId,
                upstreamBaseURL: upstreamBaseURL,
                subpath: subpath,
                head: head,
                reader: reader,
                writer: writer
            )
            return
        }

        let upstreamPort = UInt16(upstreamBaseURL.port ?? 80)
        let upstreamPath = Self.buildUpstreamTarget(baseURL: upstreamBaseURL, subpath: subpath, queryString: head.queryString)
        let hostHeader = (upstreamPort == 80) ? upstreamHost : "\(upstreamHost):\(upstreamPort)"

        let upstreamFd: Int32
        do {
            upstreamFd = try POSIXSocket.connectTCP(host: upstreamHost, port: upstreamPort, timeoutSeconds: 5.0)
        } catch {
            try writer.sendError("无法连接预览上游 \(upstreamHost):\(upstreamPort)：\(error.localizedDescription)", status: 502, code: "ERR_BAD_GATEWAY")
            return
        }
        defer { Darwin.close(upstreamFd) }

        if head.isWebSocketUpgrade {
            POSIXSocket.setTimeouts(upstreamFd, readSeconds: 10, writeSeconds: 10)
            var reqText = "\(head.method) \(upstreamPath) HTTP/1.1\r\n"
            reqText += "Host: \(hostHeader)\r\n"
            for (k, v) in head.rawHeaders {
                let lower = k.lowercased()
                if lower == "host" { continue }
                reqText += "\(k): \(v)\r\n"
            }
            reqText += "\r\n"
            try POSIXSocket.writeAll(fd: upstreamFd, string: reqText)

            let upstreamReader = SocketReader(fd: upstreamFd)
            let respBlock = try upstreamReader.readHTTPHeaderBlock()
            try POSIXSocket.writeAll(fd: writer.fd, data: respBlock)
            try POSIXSocket.writeAll(fd: writer.fd, string: "\r\n\r\n")

            let statusLine = String(decoding: respBlock, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
            if statusLine.contains(" 101 ") {
                BidirectionalTunnel.relay(
                    fdA: reader.fd,
                    fdB: upstreamFd,
                    initialAToB: reader.takeBufferedBytes(),
                    initialBToA: upstreamReader.takeBufferedBytes(),
                    onActivity: onActivity
                )
            }
            return
        }

        // Standard HTTP reverse proxy (64 KB streaming both ways)
        POSIXSocket.setTimeouts(upstreamFd, readSeconds: 30, writeSeconds: 30)
        let hopByHop: Set<String> = [
            "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
            "te", "trailers", "upgrade", "host",
        ]
        var reqText = "\(head.method) \(upstreamPath) HTTP/1.1\r\n"
        reqText += "Host: \(hostHeader)\r\n"
        reqText += "Connection: close\r\n"
        if let origHost = head.header("host") {
            reqText += "X-Forwarded-Host: \(origHost)\r\n"
        }
        reqText += "X-Forwarded-Proto: http\r\n"
        for (k, v) in head.rawHeaders {
            let lower = k.lowercased()
            if hopByHop.contains(lower) { continue }
            if lower == "transfer-encoding" { continue }
            reqText += "\(k): \(v)\r\n"
        }
        if head.isChunked {
            reqText += "Transfer-Encoding: chunked\r\n"
        }
        reqText += "\r\n"
        try POSIXSocket.writeAll(fd: upstreamFd, string: reqText)

        // Stream request body if present
        if head.isChunked || (head.contentLength ?? 0) > 0 {
            let bodyStream = HTTPBodyStream(reader: reader, head: head, maxBytes: MomusConstants.maxUploadSizeBytes)
            while true {
                let chunk = try bodyStream.nextChunk()
                if chunk.isEmpty { break }
                if head.isChunked {
                    let sizePrefix = String(format: "%x\r\n", chunk.count)
                    try POSIXSocket.writeAll(fd: upstreamFd, string: sizePrefix)
                    try POSIXSocket.writeAll(fd: upstreamFd, data: chunk)
                    try POSIXSocket.writeAll(fd: upstreamFd, string: "\r\n")
                } else {
                    try POSIXSocket.writeAll(fd: upstreamFd, data: chunk)
                }
            }
            if head.isChunked {
                try POSIXSocket.writeAll(fd: upstreamFd, string: "0\r\n\r\n")
            }
        }

        // Read upstream response headers
        let upstreamReader = SocketReader(fd: upstreamFd)
        let respBlock = try upstreamReader.readHTTPHeaderBlock()
        let respText = String(decoding: respBlock, as: UTF8.self)
        let lines = respText.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        guard let statusLine = lines.first, !statusLine.isEmpty else {
            try writer.sendError("上游返回空响应", status: 502, code: "ERR_BAD_GATEWAY")
            return
        }

        let statusCode = Int(statusLine.split(separator: " ").dropFirst().first ?? "200") ?? 200
        let upstreamOrigin = "\(scheme)://\(hostHeader)"

        var outRespHeaders = "\(statusLine)\r\n"
        var respContentLength: Int64?
        var respChunked = false

        for line in lines.dropFirst() {
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            var v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            let lower = k.lowercased()

            if lower == "connection" || lower == "keep-alive" || lower == "x-frame-options" {
                continue
            }
            if lower == "content-security-policy" {
                // Allow same-origin iframe embedding
                v = Self.stripFrameAncestors(v)
            }
            if lower == "location" {
                v = Self.rewriteLocationHeader(v, artifactId: artifactId, upstreamOrigin: upstreamOrigin)
            }
            if lower == "content-length" {
                respContentLength = Int64(v)
            }
            if lower == "transfer-encoding" && v.lowercased().contains("chunked") {
                respChunked = true
            }
            outRespHeaders += "\(k): \(v)\r\n"
        }
        outRespHeaders += "Set-Cookie: momus_preview=\(artifactId); Path=/; SameSite=Lax\r\n"
        outRespHeaders += "Connection: close\r\n\r\n"

        try POSIXSocket.writeAll(fd: writer.fd, string: outRespHeaders)

        // Skip body for HEAD or bodiless status codes
        if head.method == "HEAD" || statusCode == 204 || statusCode == 304 || (statusCode >= 100 && statusCode < 200) {
            return
        }

        if let length = respContentLength, !respChunked {
            var remaining = length
            while remaining > 0 {
                let chunk = try upstreamReader.readChunk(maxBytes: Int(min(Int64(MomusConstants.streamChunkSize), remaining)))
                if chunk.isEmpty { break }
                try POSIXSocket.writeAll(fd: writer.fd, data: chunk)
                remaining -= Int64(chunk.count)
            }
        } else {
            // Stream chunked or close-delimited body verbatim in 64 KB chunks
            while true {
                let chunk = try upstreamReader.readChunk(maxBytes: MomusConstants.streamChunkSize)
                if chunk.isEmpty { break }
                try POSIXSocket.writeAll(fd: writer.fd, data: chunk)
            }
        }
    }

    private func proxyHTTPSViaURLSession(
        artifactId: String,
        upstreamBaseURL: URL,
        subpath: String,
        head: HTTPRequestHead,
        reader: SocketReader,
        writer: HTTPResponseWriter
    ) throws {
        let targetPath = Self.buildUpstreamTarget(baseURL: upstreamBaseURL, subpath: subpath, queryString: head.queryString)
        guard var comps = URLComponents(url: upstreamBaseURL, resolvingAgainstBaseURL: false) else {
            try writer.sendError("无效的 HTTPS 目标地址", status: 502, code: "ERR_BAD_GATEWAY")
            return
        }
        if let qIdx = targetPath.firstIndex(of: "?") {
            comps.percentEncodedPath = String(targetPath[..<qIdx])
            comps.percentEncodedQuery = String(targetPath[targetPath.index(after: qIdx)...])
        } else {
            comps.percentEncodedPath = targetPath
            comps.percentEncodedQuery = nil
        }
        guard let finalURL = comps.url else {
            try writer.sendError("无法构造 HTTPS 代理地址", status: 502, code: "ERR_BAD_GATEWAY")
            return
        }

        var urlReq = URLRequest(url: finalURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        urlReq.httpMethod = head.method
        for (k, v) in head.rawHeaders {
            let lower = k.lowercased()
            if lower == "host" || lower == "connection" || lower == "content-length" || lower == "accept-encoding" {
                continue
            }
            urlReq.addValue(v, forHTTPHeaderField: k)
        }
        if head.isChunked || (head.contentLength ?? 0) > 0 {
            let bodyStream = HTTPBodyStream(reader: reader, head: head, maxBytes: 16 * 1024 * 1024)
            urlReq.httpBody = try bodyStream.readAllToData()
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        final class ResultBox: @unchecked Sendable {
            var data: Data?
            var response: URLResponse?
            var error: Error?
        }
        let box = ResultBox()
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: urlReq) { data, resp, err in
            box.data = data
            box.response = resp
            box.error = err
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 25.0)

        if let err = box.error {
            try writer.sendError("HTTPS 代理请求失败：\(err.localizedDescription)", status: 502, code: "ERR_BAD_GATEWAY")
            return
        }
        guard let httpResp = box.response as? HTTPURLResponse else {
            try writer.sendError("HTTPS 上游响应无效", status: 502, code: "ERR_BAD_GATEWAY")
            return
        }
        let body = box.data ?? Data()
        var headers: [(String, String)] = [
            ("Set-Cookie", "momus_preview=\(artifactId); Path=/; SameSite=Lax"),
        ]
        let upstreamOrigin: String = {
            if let host = upstreamBaseURL.host {
                if let port = upstreamBaseURL.port {
                    return "https://\(host):\(port)"
                }
                return "https://\(host)"
            }
            return ""
        }()
        for (rawKey, rawVal) in httpResp.allHeaderFields {
            let k = String(describing: rawKey)
            var v = String(describing: rawVal)
            let lower = k.lowercased()
            if lower == "content-length" || lower == "transfer-encoding" || lower == "connection"
                || lower == "content-encoding" || lower == "x-frame-options" || lower == "content-type" {
                continue
            }
            if lower == "content-security-policy" {
                v = Self.stripFrameAncestors(v)
                if v.isEmpty { continue }
            }
            if lower == "location" && !upstreamOrigin.isEmpty {
                v = Self.rewriteLocationHeader(v, artifactId: artifactId, upstreamOrigin: upstreamOrigin)
            }
            headers.append((k, v))
        }
        let mime = httpResp.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        try writer.sendBytes(body, status: httpResp.statusCode, contentType: mime, extraHeaders: headers, headOnly: head.method == "HEAD")
    }

    private static func buildUpstreamTarget(baseURL: URL, subpath: String, queryString: String) -> String {
        let basePath = baseURL.path
        let cleanBase = (basePath == "/" || basePath.isEmpty) ? "" : (basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath)
        let cleanSub = subpath.hasPrefix("/") ? subpath : "/" + subpath
        let joined: String
        if !cleanBase.isEmpty && !cleanSub.hasPrefix(cleanBase) {
            joined = cleanBase + cleanSub
        } else {
            joined = cleanSub
        }
        let finalPath = joined.isEmpty ? "/" : joined
        if queryString.isEmpty {
            return finalPath
        }
        return "\(finalPath)?\(queryString)"
    }

    private static func rewriteLocationHeader(_ location: String, artifactId: String, upstreamOrigin: String) -> String {
        let prefix = "/p/\(artifactId)"
        if location.hasPrefix(prefix + "/") || location == prefix {
            return location
        }
        if location.hasPrefix("/") && !location.hasPrefix("//") {
            return prefix + location
        }
        if location.hasPrefix(upstreamOrigin + "/") {
            return prefix + String(location.dropFirst(upstreamOrigin.count))
        }
        if location == upstreamOrigin {
            return prefix + "/"
        }
        return location
    }

    private static func stripFrameAncestors(_ csp: String) -> String {
        csp.split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.lowercased().hasPrefix("frame-ancestors") }
            .joined(separator: "; ")
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
