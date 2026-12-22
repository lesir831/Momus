// Tests/MomusTests/ServerTests.swift
import Darwin
import Foundation
import XCTest
@testable import MomusServer
@testable import MomusShared
@testable import MomusStorage

final class ServerTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(prefix: String = "momus-server-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func startTestServer(
        webDir: URL? = nil,
        captureBinaryURL: URL? = nil
    ) throws -> (server: MomusHTTPServer, store: MomusStore, dataDir: URL, baseURL: URL) {
        let dataDir = try makeTempDir(prefix: "momus-data")
        let store = try MomusStore(dataDirectory: dataDir)
        let options = MomusServerOptions(
            host: "127.0.0.1",
            port: 0,
            dataDirectory: dataDir,
            webDirectory: webDir,
            captureBinaryURL: captureBinaryURL,
            authToken: nil
        )
        let server = MomusHTTPServer(options: options, store: store)
        try server.start()
        XCTAssertGreaterThan(server.actualPort, 0)
        let baseURL = URL(string: "http://127.0.0.1:\(server.actualPort)")!
        return (server, store, dataDir, baseURL)
    }

    private func httpRequest(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil
    ) throws -> (status: Int, headers: [String: String], body: Data) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        final class Box: @unchecked Sendable {
            var data: Data?
            var response: URLResponse?
            var error: Error?
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { data, response, error in
            box.data = data
            box.response = response
            box.error = error
            sem.signal()
        }.resume()
        guard sem.wait(timeout: .now() + 20) == .success else {
            throw NSError(domain: "ServerTests", code: -1, userInfo: [NSLocalizedDescriptionKey: "HTTP request timed out"])
        }
        if let err = box.error {
            throw err
        }
        guard let http = box.response as? HTTPURLResponse else {
            throw NSError(domain: "ServerTests", code: -2, userInfo: [NSLocalizedDescriptionKey: "Not an HTTP response"])
        }
        var lowered: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            lowered[String(describing: k).lowercased()] = String(describing: v)
        }
        return (http.statusCode, lowered, box.data ?? Data())
    }

    // Minimal valid 1x1 PNG
    private static let samplePNGData: Data = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    )!

    // MARK: - 1. Health, Memory Stats, Web UI Static & Runtime Lifecycle

    func testHealthMemoryStatsAndRuntimeLifecycle() throws {
        let webDir = try makeTempDir(prefix: "momus-web")
        try "<!doctype html><html><body>Momus Test UI</body></html>".write(
            to: webDir.appendingPathComponent("index.html"),
            atomically: true,
            encoding: .utf8
        )
        try "console.log('momus-ui');".write(
            to: webDir.appendingPathComponent("app.js"),
            atomically: true,
            encoding: .utf8
        )

        let (server, _, dataDir, baseURL) = try startTestServer(webDir: webDir)

        // runtime.json written on start
        let runtime = MomusStore.readRuntimeState(dataDirectory: dataDir)
        XCTAssertNotNil(runtime)
        XCTAssertEqual(runtime?.port, server.actualPort)
        XCTAssertEqual(runtime?.pid, getpid())

        // GET /api/health
        let healthResp = try httpRequest(baseURL.appendingPathComponent("api/health"))
        XCTAssertEqual(healthResp.status, 200)
        let health = try JSONDecoder().decode(HealthResponse.self, from: healthResp.body)
        XCTAssertTrue(health.ok)
        XCTAssertEqual(health.bundleId, "net.lesir.momus")
        XCTAssertEqual(health.port, server.actualPort)
        XCTAssertGreaterThan(health.memory.physicalFootprintBytes, 0)
        XCTAssertEqual(health.activeCaptureWorkers, 0)
        XCTAssertEqual(health.activeWebPreviews, 0)
        XCTAssertEqual(health.activeSseClients, 0)
        XCTAssertEqual(health.taskCount, 0)

        // Web UI static serving on `/`, `/tasks/tsk_abc`, and `/momus-ui/app.js`
        let indexResp = try httpRequest(baseURL)
        XCTAssertEqual(indexResp.status, 200)
        XCTAssertTrue(String(decoding: indexResp.body, as: UTF8.self).contains("Momus Test UI"))

        let taskRouteResp = try httpRequest(baseURL.appendingPathComponent("tasks/tsk_12345"))
        XCTAssertEqual(taskRouteResp.status, 200)
        XCTAssertTrue(String(decoding: taskRouteResp.body, as: UTF8.self).contains("Momus Test UI"))

        let jsResp = try httpRequest(baseURL.appendingPathComponent("momus-ui/app.js"))
        XCTAssertEqual(jsResp.status, 200)
        XCTAssertEqual(String(decoding: jsResp.body, as: UTF8.self), "console.log('momus-ui');")

        // Stop removes runtime.json cleanly
        server.stop()
        XCTAssertNil(MomusStore.readRuntimeState(dataDirectory: dataDir))
    }

    // MARK: - 2. Task CRUD & Rounds

    func testTaskCRUDAndRounds() throws {
        let (server, _, _, baseURL) = try startTestServer()
        defer { server.stop() }

        let createReq = CreateTaskRequest(
            taskName: "优化登录页按钮间距",
            agentName: "codex-cli",
            sessionId: "thread_codex_001",
            projectName: "Momus",
            projectPath: "/tmp/momus",
            note: "首轮提交"
        )
        let createResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(createReq)
        )
        XCTAssertEqual(createResp.status, 201)

        struct CreateResp: Decodable {
            let ok: Bool
            let task: TaskRecord
            let reviewUrl: String
        }
        let created = try JSONDecoder().decode(CreateResp.self, from: createResp.body)
        XCTAssertTrue(created.ok)
        XCTAssertEqual(created.task.agentName, "Codex")
        XCTAssertEqual(created.task.currentRound, 1)
        XCTAssertEqual(created.task.status, .pendingReview)
        XCTAssertTrue(created.reviewUrl.hasSuffix("/tasks/\(created.task.id)"))

        // Second task for filter verification
        let createReq2 = CreateTaskRequest(
            taskName: "修复导航栏闪烁",
            agentName: "claude-code",
            sessionId: "sess_claude_002",
            projectName: "OtherProj",
            projectPath: "/tmp/other"
        )
        let createResp2 = try httpRequest(
            baseURL.appendingPathComponent("api/tasks"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(createReq2)
        )
        XCTAssertEqual(createResp2.status, 201)

        // List with filters
        struct ListResp: Decodable { let ok: Bool; let tasks: [TaskRecord] }
        let listURL = URL(string: "\(baseURL.absoluteString)/api/tasks?agent=Codex&project=Momus&q=%E7%99%BB%E5%BD%95")!
        let listResp = try httpRequest(listURL)
        XCTAssertEqual(listResp.status, 200)
        let listed = try JSONDecoder().decode(ListResp.self, from: listResp.body)
        XCTAssertEqual(listed.tasks.count, 1)
        XCTAssertEqual(listed.tasks.first?.id, created.task.id)

        // GET /api/tasks/:id
        let detailResp = try httpRequest(baseURL.appendingPathComponent("api/tasks/\(created.task.id)"))
        XCTAssertEqual(detailResp.status, 200)
        let detail = try JSONDecoder().decode(TaskDetailResponse.self, from: detailResp.body)
        XCTAssertEqual(detail.task.id, created.task.id)
        XCTAssertNotNil(detail.reviewUrl)

        // PATCH /api/tasks/:id
        let patchResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(created.task.id)"),
            method: "PATCH",
            headers: ["Content-Type": "application/json"],
            body: Data(#"{"status":"approved"}"#.utf8)
        )
        XCTAssertEqual(patchResp.status, 200)
        struct SingleTaskResp: Decodable { let ok: Bool; let task: TaskRecord }
        let patched = try JSONDecoder().decode(SingleTaskResp.self, from: patchResp.body)
        XCTAssertEqual(patched.task.status, .approved)

        // POST /api/tasks/:id/rounds
        let roundReq = NewRoundRequest(note: "根据反馈已调大间距", sessionId: "thread_codex_002")
        let roundResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(created.task.id)/rounds"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(roundReq)
        )
        XCTAssertEqual(roundResp.status, 200)
        let advanced = try JSONDecoder().decode(SingleTaskResp.self, from: roundResp.body)
        XCTAssertEqual(advanced.task.currentRound, 2)
        XCTAssertEqual(advanced.task.status, .pendingReview)
        XCTAssertEqual(advanced.task.sessionId, "thread_codex_002")
        XCTAssertEqual(advanced.task.note, "根据反馈已调大间距")

        // DELETE /api/tasks/:id
        let delResp = try httpRequest(baseURL.appendingPathComponent("api/tasks/\(created.task.id)"), method: "DELETE")
        XCTAssertEqual(delResp.status, 200)
        let afterDel = try httpRequest(baseURL.appendingPathComponent("api/tasks/\(created.task.id)"))
        XCTAssertEqual(afterDel.status, 404)
    }

    // MARK: - 3. Raw Binary & Multipart Streaming Uploads (`source == .user` 「我上传」)

    func testRawBinaryAndMultipartStreamingUploads() throws {
        let (server, store, _, baseURL) = try startTestServer()
        defer { server.stop() }

        let task = try store.createTask(CreateTaskRequest(
            taskName: "测试附件上传",
            agentName: "agy",
            sessionId: "conv_upload_001",
            projectName: "Momus",
            projectPath: "/tmp/momus"
        ))

        struct ArtResp: Decodable { let ok: Bool; let artifact: ArtifactRecord }

        // A. Raw binary upload with query filename (defaults to source == .user -> 「我上传」)
        let rawURL = URL(string: "\(baseURL.absoluteString)/api/tasks/\(task.id)/upload?filename=user%20shot.png")!
        let rawResp = try httpRequest(
            rawURL,
            method: "POST",
            headers: ["Content-Type": "image/png"],
            body: Self.samplePNGData
        )
        XCTAssertEqual(rawResp.status, 201)
        let rawArt = try JSONDecoder().decode(ArtResp.self, from: rawResp.body).artifact
        XCTAssertEqual(rawArt.source, .user)
        XCTAssertEqual(rawArt.kind, .image)
        XCTAssertEqual(rawArt.filename, "user shot.png")
        XCTAssertEqual(rawArt.sizeBytes, Int64(Self.samplePNGData.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: rawArt.storagePath!)), Self.samplePNGData)

        // B. Raw binary upload via X-Momus-Filename header + agent source
        let mdBytes = Data("# 验收说明\n\n- 完成".utf8)
        let hdrResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(task.id)/upload"),
            method: "POST",
            headers: [
                "Content-Type": "application/octet-stream",
                "X-Momus-Filename": "%E6%BC%94%E7%A4%BA.md",
                "X-Momus-Source": "agent",
            ],
            body: mdBytes
        )
        XCTAssertEqual(hdrResp.status, 201)
        let hdrArt = try JSONDecoder().decode(ArtResp.self, from: hdrResp.body).artifact
        XCTAssertEqual(hdrArt.source, .agent)
        XCTAssertEqual(hdrArt.kind, .markdown)
        XCTAssertEqual(hdrArt.filename, "演示.md")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: hdrArt.storagePath!)), mdBytes)

        // C. Streaming multipart/form-data upload spanning multiple 64 KB chunks (220 KB)
        let largeSize = 220 * 1024
        var largeBytes = Data(count: largeSize)
        largeBytes.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<largeSize {
                ptr[i] = UInt8((i * 31 + 7) & 0xFF)
            }
        }
        let boundary = "----MomusTestBoundary987654"
        var mpBody = Data()
        mpBody.append(contentsOf: "--\(boundary)\r\n".utf8)
        mpBody.append(contentsOf: "Content-Disposition: form-data; name=\"title\"\r\n\r\n".utf8)
        mpBody.append(contentsOf: "用户参考录屏\r\n".utf8)
        mpBody.append(contentsOf: "--\(boundary)\r\n".utf8)
        mpBody.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"ref-clip.mp4\"\r\n".utf8)
        mpBody.append(contentsOf: "Content-Type: video/mp4\r\n\r\n".utf8)
        mpBody.append(largeBytes)
        mpBody.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        let mpResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(task.id)/upload"),
            method: "POST",
            headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
            body: mpBody
        )
        XCTAssertEqual(mpResp.status, 201)
        let mpArt = try JSONDecoder().decode(ArtResp.self, from: mpResp.body).artifact
        XCTAssertEqual(mpArt.source, .user)
        XCTAssertEqual(mpArt.kind, .video)
        XCTAssertEqual(mpArt.title, "用户参考录屏")
        XCTAssertEqual(mpArt.filename, "ref-clip.mp4")
        XCTAssertEqual(mpArt.sizeBytes, Int64(largeSize))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: mpArt.storagePath!)), largeBytes)

        // Confirm task counters reflect 2 user uploads + 1 agent upload
        let refreshed = try store.getTask(id: task.id)
        XCTAssertEqual(refreshed?.artifactCount, 3)
        XCTAssertEqual(refreshed?.userUploadCount, 2)
    }

    // MARK: - 4. HTTP 206 Partial Content Range Streaming & ?download=1

    func testHTTP206RangePartialContentAndDownload() throws {
        let (server, store, _, baseURL) = try startTestServer()
        defer { server.stop() }

        let task = try store.createTask(CreateTaskRequest(
            taskName: "测试视频分段流式播放",
            agentName: "Codex",
            sessionId: "thr_range_01",
            projectName: "Momus",
            projectPath: "/tmp/momus"
        ))

        let totalSize = 256 * 1024
        var payload = Data(count: totalSize)
        payload.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<totalSize {
                ptr[i] = UInt8((i * 17 + 3) & 0xFF)
            }
        }

        struct ArtResp: Decodable { let ok: Bool; let artifact: ArtifactRecord }
        let upResp = try httpRequest(
            URL(string: "\(baseURL.absoluteString)/api/tasks/\(task.id)/upload?filename=clip.mp4")!,
            method: "POST",
            headers: ["Content-Type": "video/mp4"],
            body: payload
        )
        XCTAssertEqual(upResp.status, 201)
        let art = try JSONDecoder().decode(ArtResp.self, from: upResp.body).artifact

        let contentURL = baseURL.appendingPathComponent("api/artifacts/\(art.id)/content")

        // Full 200 response
        let fullResp = try httpRequest(contentURL)
        XCTAssertEqual(fullResp.status, 200)
        XCTAssertEqual(fullResp.headers["accept-ranges"], "bytes")
        XCTAssertEqual(fullResp.body, payload)

        // Small range: bytes=0-99
        let r1 = try httpRequest(contentURL, headers: ["Range": "bytes=0-99"])
        XCTAssertEqual(r1.status, 206)
        XCTAssertEqual(r1.headers["content-range"], "bytes 0-99/\(totalSize)")
        XCTAssertEqual(r1.body, payload.subdata(in: 0..<100))

        // Multi-chunk range crossing 64 KB boundaries: bytes=65500-140000
        let r2 = try httpRequest(contentURL, headers: ["Range": "bytes=65500-140000"])
        XCTAssertEqual(r2.status, 206)
        XCTAssertEqual(r2.headers["content-range"], "bytes 65500-140000/\(totalSize)")
        XCTAssertEqual(r2.body, payload.subdata(in: 65500..<140001))

        // Suffix range: bytes=-512
        let r3 = try httpRequest(contentURL, headers: ["Range": "bytes=-512"])
        XCTAssertEqual(r3.status, 206)
        XCTAssertEqual(r3.headers["content-range"], "bytes \(totalSize - 512)-\(totalSize - 1)/\(totalSize)")
        XCTAssertEqual(r3.body, payload.subdata(in: (totalSize - 512)..<totalSize))

        // Unsatisfiable range -> 416
        let r4 = try httpRequest(contentURL, headers: ["Range": "bytes=999999-1000100"])
        XCTAssertEqual(r4.status, 416)

        // ?download=1 -> Content-Disposition: attachment
        let dlResp = try httpRequest(URL(string: "\(contentURL.absoluteString)?download=1")!)
        XCTAssertEqual(dlResp.status, 200)
        XCTAssertTrue(dlResp.headers["content-disposition"]?.contains("attachment") == true)
        XCTAssertTrue(dlResp.headers["content-disposition"]?.contains("clip.mp4") == true)
    }

    // MARK: - 5. Static Web Source Preview & Referer / Cookie Fallback

    func testStaticWebPreviewAndRefererFallback() throws {
        let (server, store, _, baseURL) = try startTestServer()
        defer { server.stop() }

        let siteDir = try makeTempDir(prefix: "momus-static-site")
        try FileManager.default.createDirectory(at: siteDir.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siteDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try """
        <!doctype html>
        <html>
        <head><title>Static Preview</title></head>
        <body>
          <script src="/assets/app.js"></script>
          <a href="/sub/info.txt">Info</a>
        </body>
        </html>
        """.write(to: siteDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try "window.__MOMUS_STATIC__ = 42;".write(to: siteDir.appendingPathComponent("assets/app.js"), atomically: true, encoding: .utf8)
        try "static-sub-ok".write(to: siteDir.appendingPathComponent("sub/info.txt"), atomically: true, encoding: .utf8)

        let task = try store.createTask(CreateTaskRequest(
            taskName: "静态网页验收",
            agentName: "Claude Code",
            sessionId: "sess_static_01",
            projectName: "Landing",
            projectPath: siteDir.path
        ))
        let art = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .webSource,
                title: "静态落地页",
                metadata: ArtifactMetadata(sourceDir: siteDir.path)
            )
        )

        // Preview status reports static mode with 0 child processes
        struct PreviewResp: Decodable { let ok: Bool; let preview: WebPreviewInfo }
        let statusResp = try httpRequest(baseURL.appendingPathComponent("api/previews/\(art.id)/status"))
        XCTAssertEqual(statusResp.status, 200)
        let pInfo = try JSONDecoder().decode(PreviewResp.self, from: statusResp.body).preview
        XCTAssertEqual(pInfo.mode, "static")
        XCTAssertEqual(pInfo.state, "ready")

        let healthResp = try httpRequest(baseURL.appendingPathComponent("api/health"))
        let health = try JSONDecoder().decode(HealthResponse.self, from: healthResp.body)
        XCTAssertEqual(health.activeWebPreviews, 0)

        // GET /p/:id/ injects <base>, rewrites root-relative src/href, sets momus_preview cookie
        let htmlResp = try httpRequest(baseURL.appendingPathComponent("p/\(art.id)/"))
        XCTAssertEqual(htmlResp.status, 200)
        let html = String(decoding: htmlResp.body, as: UTF8.self)
        XCTAssertTrue(html.contains("<base href=\"/p/\(art.id)/\">"))
        XCTAssertTrue(html.contains("src=\"/p/\(art.id)/assets/app.js\""))
        XCTAssertTrue(htmlResp.headers["set-cookie"]?.contains("momus_preview=\(art.id)") == true)

        // Referer fallback for root-relative /assets/app.js
        let refResp = try httpRequest(
            baseURL.appendingPathComponent("assets/app.js"),
            headers: ["Referer": "\(baseURL.absoluteString)/p/\(art.id)/"]
        )
        XCTAssertEqual(refResp.status, 200)
        XCTAssertEqual(String(decoding: refResp.body, as: UTF8.self), "window.__MOMUS_STATIC__ = 42;")

        // Cookie fallback for root-relative /sub/info.txt
        let cookieResp = try httpRequest(
            baseURL.appendingPathComponent("sub/info.txt"),
            headers: ["Cookie": "momus_preview=\(art.id)"]
        )
        XCTAssertEqual(cookieResp.status, 200)
        XCTAssertEqual(String(decoding: cookieResp.body, as: UTF8.self), "static-sub-ok")
    }

    // MARK: - 6. Live Runnable Web Preview (Lazy Start, Reverse Proxy, Referer Fallback, Process-Group Stop) + web_url

    func testLiveProxiedWebPreviewAndWebUrl() throws {
        let (server, store, _, baseURL) = try startTestServer()
        defer { server.stop() }

        let appDir = try makeTempDir(prefix: "momus-runnable-web")
        let pyServer = """
        import http.server, os, sys
        port = int(os.environ['PORT'])
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                print('UPSTREAM_REQ ' + (fmt % args), flush=True)
            def do_GET(self):
                if self.path.startswith('/api-mock/ping'):
                    body = b'{"pong":true,"path":"' + self.path.encode() + b'"}'
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/json')
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    body = b'<!doctype html><html><body><h1>Live Preview OK</h1></body></html>'
                    self.send_response(200)
                    self.send_header('Content-Type', 'text/html; charset=utf-8')
                    self.send_header('X-Frame-Options', 'DENY')
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
        print('SERVER_BOOTING', flush=True)
        http.server.HTTPServer(('127.0.0.1', port), Handler).serve_forever()
        """
        let scriptURL = appDir.appendingPathComponent("dev_server.py")
        try pyServer.write(to: scriptURL, atomically: true, encoding: .utf8)

        let task = try store.createTask(CreateTaskRequest(
            taskName: "动态网页预览代理测试",
            agentName: "agy",
            sessionId: "conv_live_web",
            projectName: "WebApp",
            projectPath: appDir.path
        ))
        let art = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .webSource,
                title: "动态预览项目",
                metadata: ArtifactMetadata(
                    sourceDir: appDir.path,
                    startCommand: "python3 -u dev_server.py"
                )
            )
        )

        struct PreviewResp: Decodable { let ok: Bool; let preview: WebPreviewInfo }

        // Initially stopped (lazy startup)
        let beforeResp = try httpRequest(baseURL.appendingPathComponent("api/previews/\(art.id)/status"))
        let beforeInfo = try JSONDecoder().decode(PreviewResp.self, from: beforeResp.body).preview
        XCTAssertEqual(beforeInfo.mode, "process")
        XCTAssertEqual(beforeInfo.state, "stopped")

        // First visit to /p/:id/ lazily starts process & proxies response
        let pageResp = try httpRequest(baseURL.appendingPathComponent("p/\(art.id)/"))
        XCTAssertEqual(pageResp.status, 200)
        XCTAssertTrue(String(decoding: pageResp.body, as: UTF8.self).contains("Live Preview OK"))
        // X-Frame-Options must be stripped for iframe embedding!
        XCTAssertNil(pageResp.headers["x-frame-options"])
        XCTAssertTrue(pageResp.headers["set-cookie"]?.contains("momus_preview=\(art.id)") == true)

        // Status is now ready with captured logs & upstreamUrl
        let readyResp = try httpRequest(baseURL.appendingPathComponent("api/previews/\(art.id)/status"))
        let readyInfo = try JSONDecoder().decode(PreviewResp.self, from: readyResp.body).preview
        XCTAssertEqual(readyInfo.state, "ready")
        XCTAssertNotNil(readyInfo.upstreamUrl)
        XCTAssertTrue(readyInfo.recentLogs.contains { $0.contains("SERVER_BOOTING") })

        let healthActive = try JSONDecoder().decode(
            HealthResponse.self,
            from: try httpRequest(baseURL.appendingPathComponent("api/health")).body
        )
        XCTAssertEqual(healthActive.activeWebPreviews, 1)

        // Referer fallback transparently proxies root-relative `/api-mock/ping?x=1`
        let fallbackResp = try httpRequest(
            URL(string: "\(baseURL.absoluteString)/api-mock/ping?x=1")!,
            headers: ["Referer": "\(baseURL.absoluteString)/p/\(art.id)/"]
        )
        XCTAssertEqual(fallbackResp.status, 200)
        XCTAssertTrue(String(decoding: fallbackResp.body, as: UTF8.self).contains("/api-mock/ping?x=1"))

        // Also test external `web_url` artifact proxying to the same upstream URL
        let urlArt = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .webUrl,
                title: "外部 URL 代理",
                metadata: ArtifactMetadata(targetUrl: readyInfo.upstreamUrl!)
            )
        )
        let extResp = try httpRequest(baseURL.appendingPathComponent("p/\(urlArt.id)/api-mock/ping"))
        XCTAssertEqual(extResp.status, 200)
        XCTAssertTrue(String(decoding: extResp.body, as: UTF8.self).contains("\"pong\":true"))

        // Stop kills process group cleanly
        let stopResp = try httpRequest(baseURL.appendingPathComponent("api/previews/\(art.id)/stop"), method: "POST")
        XCTAssertEqual(stopResp.status, 200)
        let stoppedInfo = try JSONDecoder().decode(PreviewResp.self, from: stopResp.body).preview
        XCTAssertEqual(stoppedInfo.state, "stopped")

        let healthAfterStop = try JSONDecoder().decode(
            HealthResponse.self,
            from: try httpRequest(baseURL.appendingPathComponent("api/health")).body
        )
        XCTAssertEqual(healthAfterStop.activeWebPreviews, 0)
    }

    // MARK: - 7. Feedback Base64 PNG, Wait Channel Wakeup & Injectable Session Dispatcher

    func testFeedbackBase64WaitChannelAndPendingPull() throws {
        let (server, store, _, baseURL) = try startTestServer()
        defer { server.stop() }

        let codexTask = try store.createTask(CreateTaskRequest(
            taskName: "按钮居中与配色调整",
            agentName: "Codex",
            sessionId: "codex-thread-888",
            projectName: "Momus",
            projectPath: "/tmp"
        ))

        // Attach a user-uploaded file (「我上传」) so promptSummary includes it
        struct ArtResp: Decodable { let ok: Bool; let artifact: ArtifactRecord }
        let upResp = try httpRequest(
            URL(string: "\(baseURL.absoluteString)/api/tasks/\(codexTask.id)/upload?filename=spec.png")!,
            method: "POST",
            headers: ["Content-Type": "image/png"],
            body: Self.samplePNGData
        )
        let userArt = try JSONDecoder().decode(ArtResp.self, from: upResp.body).artifact

        // --- Part A: Active `GET /api/tasks/:id/wait` wakes immediately & marks `delivered_wait` ---
        let waitConnected = DispatchSemaphore(value: 0)
        let waitFinished = DispatchSemaphore(value: 0)
        final class WaitResult: @unchecked Sendable {
            var rawSSE = ""
        }
        let waitBox = WaitResult()

        DispatchQueue.global(qos: .userInitiated).async {
            guard let fd = try? POSIXSocket.connectTCP(host: "127.0.0.1", port: server.actualPort) else {
                waitConnected.signal()
                waitFinished.signal()
                return
            }
            defer { Darwin.close(fd) }
            POSIXSocket.setTimeouts(fd, readSeconds: 10, writeSeconds: 5)
            let req = "GET /api/tasks/\(codexTask.id)/wait?timeout=10 HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
            _ = try? POSIXSocket.writeAll(fd: fd, string: req)

            var buf = [UInt8](repeating: 0, count: 4096)
            var signalled = false
            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                let chunk = String(decoding: buf[0..<n], as: UTF8.self)
                waitBox.rawSSE += chunk
                if !signalled && waitBox.rawSSE.contains(": waiting") {
                    signalled = true
                    waitConnected.signal()
                }
                if waitBox.rawSSE.contains("event: feedback") && waitBox.rawSSE.contains("\n\n") {
                    break
                }
            }
            if !signalled { waitConnected.signal() }
            waitFinished.signal()
        }

        XCTAssertEqual(waitConnected.wait(timeout: .now() + 5), .success)

        // Submit feedback with data-URL base64 PNG while waiter is listening
        let fbReq = CreateFeedbackRequest(
            artifactId: userArt.id,
            decision: .changesRequested,
            comment: "红圈处按钮偏移 4px，请对齐参考图",
            annotations: [AnnotationShape(type: "circle", color: "#ef4444", x: 0.42, y: 0.65, label: "按钮偏左", index: 1)],
            annotatedImageBase64: "data:image/png;base64,\(Self.samplePNGData.base64EncodedString())",
            attachedArtifactIds: [userArt.id],
            contextNote: "第 1 轮主界面"
        )
        let fbResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(codexTask.id)/feedback"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(fbReq)
        )
        XCTAssertEqual(fbResp.status, 201)

        struct FbResp: Decodable {
            let ok: Bool
            let feedback: FeedbackRecord
            let payload: FeedbackDeliveryPayload
        }
        let createdFb = try JSONDecoder().decode(FbResp.self, from: fbResp.body)
        XCTAssertEqual(createdFb.feedback.deliveryState, .deliveredWait)
        XCTAssertNotNil(createdFb.feedback.annotatedImagePath)
        XCTAssertTrue(createdFb.payload.promptSummary.contains("红圈处按钮偏移 4px"))
        XCTAssertEqual(createdFb.payload.userUploads.count, 1)

        // Verify wait SSE received feedback payload
        XCTAssertEqual(waitFinished.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(waitBox.rawSSE.contains("event: feedback"))
        XCTAssertTrue(waitBox.rawSSE.contains(createdFb.feedback.id))

        // Verify annotated PNG image endpoint streams exact bytes
        let imgResp = try httpRequest(baseURL.appendingPathComponent("api/feedback/\(createdFb.feedback.id)/image"))
        XCTAssertEqual(imgResp.status, 200)
        XCTAssertEqual(imgResp.body, Self.samplePNGData)

        // Verify prompt.md & feedback.json files were written to disk
        let promptURL = try store.allocateFeedbackFilePath(taskId: codexTask.id, feedbackId: createdFb.feedback.id, suffix: "prompt.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: promptURL.path))
        let latestJsonURL = promptURL.deletingLastPathComponent().appendingPathComponent("feedback.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: latestJsonURL.path))

        // --- Part B: Without an active waiter, feedback stays cleanly `.pending` (no background CLI dispatch) ---
        let idleTask = try store.createTask(CreateTaskRequest(
            taskName: "无等待者时保持待拉取状态",
            agentName: "agy",
            sessionId: "agy-conv-22",
            projectName: "Momus",
            projectPath: "/tmp"
        ))
        let pendingReq = CreateFeedbackRequest(
            decision: .changesRequested,
            comment: "请修复卡片圆角"
        )
        let pendingResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(idleTask.id)/feedback"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(pendingReq)
        )
        XCTAssertEqual(pendingResp.status, 201)
        let createdPending = try JSONDecoder().decode(FbResp.self, from: pendingResp.body)
        XCTAssertEqual(createdPending.feedback.deliveryState, .pending)

        // Reverse-dispatch endpoint is removed
        let removedDispatch = try httpRequest(
            baseURL.appendingPathComponent("api/feedback/\(createdPending.feedback.id)/dispatch"),
            method: "POST"
        )
        XCTAssertEqual(removedDispatch.status, 404)
    }

    // MARK: - 8. SSE Event Hub Broadcast (`/api/events`)

    func testSSEEventBroadcast() throws {
        let (server, _, _, baseURL) = try startTestServer()
        defer { server.stop() }

        let connectedSem = DispatchSemaphore(value: 0)
        let receivedAllSem = DispatchSemaphore(value: 0)
        final class SSECollector: @unchecked Sendable {
            let lock = NSLock()
            var text = ""
            var fd: Int32 = -1
        }
        let collector = SSECollector()

        DispatchQueue.global(qos: .userInitiated).async {
            guard let fd = try? POSIXSocket.connectTCP(host: "127.0.0.1", port: server.actualPort) else {
                connectedSem.signal()
                receivedAllSem.signal()
                return
            }
            collector.lock.lock()
            collector.fd = fd
            collector.lock.unlock()

            POSIXSocket.setTimeouts(fd, readSeconds: 8, writeSeconds: 5)
            let req = "GET /api/events HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n"
            _ = try? POSIXSocket.writeAll(fd: fd, string: req)

            var buf = [UInt8](repeating: 0, count: 4096)
            var didConnect = false
            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                let chunk = String(decoding: buf[0..<n], as: UTF8.self)
                collector.lock.lock()
                collector.text += chunk
                let snapshot = collector.text
                collector.lock.unlock()

                if !didConnect && snapshot.contains(": connected") {
                    didConnect = true
                    connectedSem.signal()
                }
                if snapshot.contains("event: task_created")
                    && snapshot.contains("event: artifact_added")
                    && snapshot.contains("event: feedback_created")
                    && snapshot.contains("event: task_deleted") {
                    receivedAllSem.signal()
                    break
                }
            }
            if !didConnect { connectedSem.signal() }
            Darwin.close(fd)
        }

        XCTAssertEqual(connectedSem.wait(timeout: .now() + 5), .success)

        // Confirm health reports 1 active SSE client
        let h1 = try JSONDecoder().decode(HealthResponse.self, from: try httpRequest(baseURL.appendingPathComponent("api/health")).body)
        XCTAssertEqual(h1.activeSseClients, 1)

        // Trigger task_created -> artifact_added -> feedback_created -> task_deleted
        struct CreateResp: Decodable { let task: TaskRecord }
        let cResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(CreateTaskRequest(
                taskName: "SSE 广播测试",
                agentName: "agy",
                sessionId: "sse_01",
                projectName: "Momus",
                projectPath: "/tmp"
            ))
        )
        let taskId = try JSONDecoder().decode(CreateResp.self, from: cResp.body).task.id

        _ = try httpRequest(
            URL(string: "\(baseURL.absoluteString)/api/tasks/\(taskId)/upload?filename=a.txt")!,
            method: "POST",
            headers: ["Content-Type": "text/plain"],
            body: Data("hello".utf8)
        )
        _ = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(taskId)/feedback"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(CreateFeedbackRequest(decision: .approved, comment: "LGTM"))
        )
        _ = try httpRequest(baseURL.appendingPathComponent("api/tasks/\(taskId)"), method: "DELETE")

        XCTAssertEqual(receivedAllSem.wait(timeout: .now() + 5), .success)

        // Wait briefly for disconnect cleanup and verify activeSseClients returns to 0
        var activeAfter = 1
        for _ in 0..<30 {
            let h = try JSONDecoder().decode(HealthResponse.self, from: try httpRequest(baseURL.appendingPathComponent("api/health")).body)
            activeAfter = h.activeSseClients
            if activeAfter == 0 { break }
            usleep(30_000)
        }
        XCTAssertEqual(activeAfter, 0)
    }

    // MARK: - 9. Live WebSocket Relay (`MMF1` -> RFC 6455), `/api/targets`, `/api/live/:id/snapshot.png`

    func testWebSocketLiveRelayTargetsAndSnapshot() throws {
        let binDir = try makeTempDir(prefix: "momus-mock-capture")
        let mockCaptureURL = binDir.appendingPathComponent("MomusCapture")
        let mockScript = """
        #!/usr/bin/env python3
        import json, struct, sys

        PNG = bytes.fromhex('89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c63f8cfc0500f000485018084a98c210000000049454e44ae426082')
        JPEG = b'\\xff\\xd8\\xff\\xe0FAKEJPEG\\xff\\xd9'

        def emit_mmf1(pkt_type, meta_obj, payload=b''):
            meta_bytes = json.dumps(meta_obj).encode('utf-8')
            header = b'MMF1' + struct.pack('>BII', pkt_type, len(meta_bytes), len(payload))
            sys.stdout.buffer.write(header + meta_bytes + payload)
            sys.stdout.buffer.flush()

        args = sys.argv[1:]
        if '--list-targets' in args:
            print(json.dumps([{
                'kind': 'ios_simulator',
                'title': 'iPhone 16 Pro',
                'appName': 'Simulator',
                'simulatorUdid': 'SIM-UDID-1234',
                'simulatorName': 'iPhone 16 Pro',
                'state': 'Booted'
            }]))
            sys.exit(0)

        if '--snapshot' in args:
            if '--out' in args:
                out_path = args[args.index('--out') + 1]
                with open(out_path, 'wb') as f:
                    f.write(PNG)
            else:
                sys.stdout.buffer.write(PNG)
            sys.exit(0)

        if '--stream' in args:
            emit_mmf1(3, {'state': 'streaming', 'captureMode': 'mock'})
            emit_mmf1(1, {'width': 390, 'height': 844, 'seq': 1, 'timestampMs': 1000, 'captureMode': 'mock'}, JPEG)
            for line in sys.stdin:
                line = line.strip()
                if not line:
                    continue
                cmd = json.loads(line)
                if cmd.get('type') == 'snapshot':
                    emit_mmf1(2, {'width': 1, 'height': 1, 'seq': 2, 'timestampMs': 1001, 'requestId': cmd.get('requestId')}, PNG)
                    break
            sys.exit(0)
        """
        try mockScript.write(to: mockCaptureURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCaptureURL.path)

        let (server, store, _, baseURL) = try startTestServer(captureBinaryURL: mockCaptureURL)
        defer { server.stop() }

        // 1. GET /api/targets
        struct TargetsResp: Decodable { let ok: Bool; let targets: [LiveTargetInfo] }
        let tResp = try httpRequest(baseURL.appendingPathComponent("api/targets"))
        XCTAssertEqual(tResp.status, 200)
        let targets = try JSONDecoder().decode(TargetsResp.self, from: tResp.body).targets
        XCTAssertEqual(targets.count, 1)
        XCTAssertEqual(targets.first?.simulatorUdid, "SIM-UDID-1234")

        // Create ios_simulator artifact
        let task = try store.createTask(CreateTaskRequest(
            taskName: "iOS 模拟器实时交互",
            agentName: "agy",
            sessionId: "conv_live_01",
            projectName: "iOSApp",
            projectPath: "/tmp"
        ))
        let art = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .iosSimulator,
                title: "iPhone 16 Pro",
                metadata: ArtifactMetadata(simulatorUdid: "SIM-UDID-1234", simulatorName: "iPhone 16 Pro")
            )
        )

        // 2. GET /api/live/:id/snapshot.png (without WS open)
        let snapResp = try httpRequest(baseURL.appendingPathComponent("api/live/\(art.id)/snapshot.png"))
        XCTAssertEqual(snapResp.status, 200)
        XCTAssertEqual(snapResp.headers["content-type"], "image/png")
        XCTAssertEqual(snapResp.body.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]))

        // 3. RFC 6455 WebSocket live stream + command forwarding
        let fd = try POSIXSocket.connectTCP(host: "127.0.0.1", port: server.actualPort)
        defer { Darwin.close(fd) }
        POSIXSocket.setTimeouts(fd, readSeconds: 8, writeSeconds: 5)

        let clientKey = "dGhlIHNhbXBsZSBub25jZQ=="
        let wsReq =
            "GET /ws/live/\(art.id) HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(server.actualPort)\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Key: \(clientKey)\r\n" +
            "Sec-WebSocket-Version: 13\r\n\r\n"
        try POSIXSocket.writeAll(fd: fd, string: wsReq)

        let reader = SocketReader(fd: fd)
        let handshakeBlock = try reader.readHTTPHeaderBlock()
        let handshakeStr = String(decoding: handshakeBlock, as: UTF8.self)
        XCTAssertTrue(handshakeStr.contains("101 Switching Protocols"))
        XCTAssertTrue(handshakeStr.contains(WebSocketConnection.acceptKey(for: clientKey)))

        // Helper to read a server->client unmasked WS frame
        func readServerWSFrame() throws -> (opcode: UInt8, payload: Data) {
            let h = try reader.readExact(count: 2)
            let op = h[0] & 0x0F
            let len7 = UInt64(h[1] & 0x7F)
            var length = len7
            if len7 == 126 {
                let ext = try reader.readExact(count: 2)
                length = (UInt64(ext[0]) << 8) | UInt64(ext[1])
            } else if len7 == 127 {
                let ext = try reader.readExact(count: 8)
                length = 0
                for b in ext { length = (length << 8) | UInt64(b) }
            }
            let body = try reader.readExact(count: Int(length))
            return (op, Data(body))
        }

        // Frame 1: status JSON text frame
        let f1 = try readServerWSFrame()
        XCTAssertEqual(f1.opcode, 0x1)
        let statusObj = try JSONSerialization.jsonObject(with: f1.payload) as? [String: Any]
        XCTAssertEqual(statusObj?["type"] as? String, "status")
        XCTAssertEqual(statusObj?["captureMode"] as? String, "mock")

        // Frame 2: binary JPEG frame `[UInt32 BE metaLen][metaJSON][JPEG]`
        let f2 = try readServerWSFrame()
        XCTAssertEqual(f2.opcode, 0x2)
        XCTAssertGreaterThan(f2.payload.count, 4)
        let metaLen = (UInt32(f2.payload[0]) << 24)
            | (UInt32(f2.payload[1]) << 16)
            | (UInt32(f2.payload[2]) << 8)
            | UInt32(f2.payload[3])
        let metaBytes = f2.payload[4..<(4 + Int(metaLen))]
        let jpegBytes = f2.payload[(4 + Int(metaLen))...]
        let meta = try JSONDecoder().decode(CaptureFrameMeta.self, from: metaBytes)
        XCTAssertEqual(meta.width, 390)
        XCTAssertEqual(meta.height, 844)
        XCTAssertEqual(meta.seq, 1)
        XCTAssertTrue(jpegBytes.starts(with: [0xFF, 0xD8]))

        // Send masked client->server WS text `CaptureInputCommand` (`snapshot`)
        let cmdBytes = Array(#"{"type":"snapshot","requestId":"req-42"}"#.utf8)
        let mask: [UInt8] = [0x12, 0x34, 0x56, 0x78]
        var maskedFrame: [UInt8] = [0x81, UInt8(0x80 | cmdBytes.count)]
        maskedFrame.append(contentsOf: mask)
        for (i, b) in cmdBytes.enumerated() {
            maskedFrame.append(b ^ mask[i & 3])
        }
        try POSIXSocket.writeAll(fd: fd, bytes: maskedFrame)

        // Frame 3: snapshot JSON text frame echoed from mock MomusCapture
        let f3 = try readServerWSFrame()
        XCTAssertEqual(f3.opcode, 0x1)
        let snapObj = try JSONSerialization.jsonObject(with: f3.payload) as? [String: Any]
        XCTAssertEqual(snapObj?["type"] as? String, "snapshot")
        XCTAssertEqual(snapObj?["requestId"] as? String, "req-42")
        XCTAssertEqual(snapObj?["mimeType"] as? String, "image/png")
        XCTAssertNotNil(snapObj?["dataBase64"] as? String)
    }

    // MARK: - 10. Auth Token & Local-Path Artifact Streaming Copy

    func testAuthTokenAndLocalArtifactCopy() throws {
        let dataDir = try makeTempDir(prefix: "momus-auth-data")
        let store = try MomusStore(dataDirectory: dataDir)

        let options = MomusServerOptions(
            host: "127.0.0.1",
            port: 0,
            dataDirectory: dataDir,
            authToken: "secret-momus-token"
        )
        let server = MomusHTTPServer(options: options, store: store)
        try server.start()
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(server.actualPort)")!

        // /api/health remains readable without token
        XCTAssertEqual(try httpRequest(baseURL.appendingPathComponent("api/health")).status, 200)
        // /api/tasks rejects missing token with 401
        XCTAssertEqual(try httpRequest(baseURL.appendingPathComponent("api/tasks")).status, 401)
        // /api/tasks succeeds with Bearer token
        XCTAssertEqual(
            try httpRequest(baseURL.appendingPathComponent("api/tasks"), headers: ["Authorization": "Bearer secret-momus-token"]).status,
            200
        )

        // Create task + localPath artifact (streaming copy to blob)
        let task = try store.createTask(CreateTaskRequest(
            taskName: "鉴权与本地文件复制验证",
            agentName: "Cursor",
            sessionId: "cursor-trace-99",
            projectName: "Momus",
            projectPath: "/tmp"
        ))
        let srcDir = try makeTempDir(prefix: "momus-local-file")
        let localFile = srcDir.appendingPathComponent("notes.md")
        try "# Local Notes\nhello".write(to: localFile, atomically: true, encoding: .utf8)

        let artReq = CreateArtifactRequest(
            kind: .markdown,
            source: .agent,
            title: "本地说明",
            localPath: localFile.path
        )
        let artResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(task.id)/artifacts"),
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Authorization": "Bearer secret-momus-token",
            ],
            body: try JSONEncoder().encode(artReq)
        )
        XCTAssertEqual(artResp.status, 201)
        struct ArtResp: Decodable { let artifact: ArtifactRecord }
        let art = try JSONDecoder().decode(ArtResp.self, from: artResp.body).artifact
        XCTAssertNotNil(art.storagePath)
        XCTAssertTrue(art.storagePath?.hasPrefix(store.blobsDirectory.path) == true)

        // Submit feedback and verify files persist while delivery stays `.pending`
        let fbReq = CreateFeedbackRequest(
            artifactId: art.id,
            decision: .changesRequested,
            comment: "测试带鉴权提交反馈与文件落盘",
            annotatedImageBase64: Self.samplePNGData.base64EncodedString()
        )
        let fbResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(task.id)/feedback"),
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Authorization": "Bearer secret-momus-token",
            ],
            body: try JSONEncoder().encode(fbReq)
        )
        XCTAssertEqual(fbResp.status, 201)
        struct FbResp: Decodable { let feedback: FeedbackRecord }
        let created = try JSONDecoder().decode(FbResp.self, from: fbResp.body).feedback
        XCTAssertEqual(created.deliveryState, .pending)
        XCTAssertNotNil(created.annotatedImagePath)
        let promptURL = try store.allocateFeedbackFilePath(taskId: task.id, feedbackId: created.id, suffix: "prompt.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: promptURL.path))

        // Delete artifact cleanly
        let delArtResp = try httpRequest(
            baseURL.appendingPathComponent("api/artifacts/\(art.id)"),
            method: "DELETE",
            headers: ["Authorization": "Bearer secret-momus-token"]
        )
        XCTAssertEqual(delArtResp.status, 200)
        XCTAssertNil(try store.getArtifact(id: art.id))
    }

    // MARK: - 11. Proxied WebSocket Upgrade Tunnel (HMR over `/p/:artifactId/*`)

    func testProxiedWebSocketUpgradeTunnel() throws {
        // Start a tiny raw TCP WebSocket echo server acting as upstream dev server HMR socket
        let (upListenFd, upPort) = try POSIXSocket.createListeningSocket(host: "127.0.0.1", port: 0)
        defer { Darwin.close(upListenFd) }

        let upstreamDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { upstreamDone.signal() }
            POSIXSocket.setBlocking(upListenFd, blocking: true)
            guard let clientFd = POSIXSocket.acceptClient(listeningFd: upListenFd) else { return }
            defer { Darwin.close(clientFd) }
            let r = SocketReader(fd: clientFd)
            guard let block = try? r.readHTTPHeaderBlock(),
                  let head = try? HTTPRequestHead.parse(from: block),
                  let ws = try? WebSocketConnection.performHandshake(head: head, reader: r) else {
                return
            }
            defer { ws.close() }
            if let msg = try? ws.readMessage(), msg.opcode == .text {
                let text = String(decoding: msg.payload, as: UTF8.self)
                _ = ws.sendText("hmr-echo:\(text)")
            }
        }

        let (server, store, _, _) = try startTestServer()
        defer { server.stop() }

        let task = try store.createTask(CreateTaskRequest(
            taskName: "HMR WebSocket 代理测试",
            agentName: "agy",
            sessionId: "conv_hmr",
            projectName: "ViteApp",
            projectPath: "/tmp"
        ))
        let art = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .webUrl,
                title: "Vite HMR",
                metadata: ArtifactMetadata(targetUrl: "http://127.0.0.1:\(upPort)")
            )
        )

        // Connect WebSocket client through Momus `/p/:artifactId/__vite_hmr`
        let fd = try POSIXSocket.connectTCP(host: "127.0.0.1", port: server.actualPort)
        defer { Darwin.close(fd) }
        POSIXSocket.setTimeouts(fd, readSeconds: 5, writeSeconds: 5)

        let key = "dGhlIHNhbXBsZSBub25jZQ=="
        let req =
            "GET /p/\(art.id)/__vite_hmr HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(server.actualPort)\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Key: \(key)\r\n" +
            "Sec-WebSocket-Version: 13\r\n\r\n"
        try POSIXSocket.writeAll(fd: fd, string: req)

        let reader = SocketReader(fd: fd)
        let respBlock = try reader.readHTTPHeaderBlock()
        XCTAssertTrue(String(decoding: respBlock, as: UTF8.self).contains("101 Switching Protocols"))

        // Send masked text frame "ping-hmr"
        let payload = Array("ping-hmr".utf8)
        let mask: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD]
        var frame: [UInt8] = [0x81, UInt8(0x80 | payload.count)] + mask
        for (i, b) in payload.enumerated() { frame.append(b ^ mask[i & 3]) }
        try POSIXSocket.writeAll(fd: fd, bytes: frame)

        // Read echoed unmasked server frame
        let h = try reader.readExact(count: 2)
        XCTAssertEqual(h[0] & 0x0F, 0x1)
        let len = Int(h[1] & 0x7F)
        let body = try reader.readExact(count: len)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "hmr-echo:ping-hmr")

        _ = upstreamDone.wait(timeout: .now() + 3)
    }

    // MARK: - 12. Multi-Modal Annotations (Web DOM, Text Highlight, Code Line, Video Timeline, PDF)

    func testMultiModalAnnotationsPersistenceAndPromptFormatting() throws {
        let (server, store, _, baseURL) = try startTestServer()
        defer { server.stop() }

        let task = try store.createTask(CreateTaskRequest(
            taskName: "多模态批注精确回传测试",
            agentName: "Claude Code",
            sessionId: "sess_multimodal_01",
            projectName: "CheckoutWeb",
            projectPath: "/tmp/checkout-web"
        ))
        let webArt = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .webSource,
                title: "结算页预览",
                metadata: ArtifactMetadata(sourceDir: "/tmp/checkout-web/dist")
            )
        )
        let mdArt = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .markdown,
                title: "验收文档.md",
                filename: "review.md"
            )
        )
        let codeArt = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .file,
                title: "CheckoutButton.swift",
                filename: "CheckoutButton.swift"
            )
        )
        let videoArt = try store.createArtifact(
            taskId: task.id,
            req: CreateArtifactRequest(
                kind: .video,
                title: "交互录屏.mp4",
                filename: "demo.mp4"
            )
        )

        struct FbResp: Decodable {
            let ok: Bool
            let feedback: FeedbackRecord
            let payload: FeedbackDeliveryPayload
        }

        // 1. Web DOM Element + Multi-Select + Web Text + Web Area (ZERO screenshot image!)
        let webFbReq = CreateFeedbackRequest(
            artifactId: webArt.id,
            decision: .changesRequested,
            comment: "调整主按钮间距并修改运费提示",
            annotations: [
                AnnotationShape(
                    type: "web_element",
                    color: "#8b5cf6",
                    x: 0.06,
                    y: 0.90,
                    width: 0.88,
                    height: 0.05,
                    label: "左右内边距偏窄，圆角改为 12px",
                    index: 1,
                    category: "style",
                    element: AnnotationElementTarget(
                        tagName: "button",
                        displayName: #"button.pay-btn "立即支付 ¥199""#,
                        cssSelector: #"[data-testid="checkout-submit"]"#,
                        domPath: "main > .checkout-footer > button.pay-btn",
                        xpath: #"//*[@data-testid="checkout-submit"]"#,
                        attributes: ["data-testid": "checkout-submit", "type": "submit"],
                        outerHtmlSnippet: #"<button class="pay-btn" data-testid="checkout-submit">立即支付 ¥199</button>"#,
                        componentStack: ["App", "CheckoutPage", "PayFooter", "PrimaryButton"],
                        sourceFile: "src/components/PayFooter.tsx",
                        sourceLine: 54,
                        computedStyles: ["padding": "10px 12px", "border-radius": "6px", "color": "#ffffff"],
                        rectPx: [24, 760, 342, 44],
                        pagePath: "/checkout",
                        viewport: "390×844 (手机 390×844)"
                    )
                ),
                AnnotationShape(
                    type: "web_text",
                    color: "#f59e0b",
                    label: "改为「已含税费，满 99 元免运费」",
                    index: 2,
                    category: "copy",
                    element: AnnotationElementTarget(
                        cssSelector: ".price-summary > p.fee-note",
                        componentStack: ["PriceSummary"],
                        pagePath: "/checkout"
                    ),
                    textAnchor: AnnotationTextTarget(
                        quote: "含税与基础运费",
                        prefix: "总计 ¥199（",
                        suffix: "），支持 7 天无理由"
                    )
                ),
                AnnotationShape(
                    type: "web_area",
                    color: "#3b82f6",
                    x: 0.04,
                    y: 0.48,
                    width: 0.92,
                    height: 0.14,
                    label: "空白区域偏高，间距压到 24px",
                    index: 3,
                    category: "layout",
                    element: AnnotationElementTarget(
                        rectPx: [16, 410, 358, 120],
                        pagePath: "/checkout",
                        viewport: "390×844",
                        containedSelectors: [".coupon-row", ".total-bar"]
                    )
                ),
            ],
            contextNote: "页面路径 /checkout · 视口 390×844",
            annotationMode: "web_dom"
        )
        let webResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(task.id)/feedback"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(webFbReq)
        )
        XCTAssertEqual(webResp.status, 201)
        let webFb = try JSONDecoder().decode(FbResp.self, from: webResp.body)
        XCTAssertEqual(webFb.feedback.annotationMode, "web_dom")
        XCTAssertNil(webFb.feedback.annotatedImagePath)
        XCTAssertEqual(webFb.feedback.annotations.count, 3)
        XCTAssertEqual(webFb.feedback.annotations[0].element?.cssSelector, #"[data-testid="checkout-submit"]"#)
        XCTAssertEqual(webFb.feedback.annotations[0].element?.sourceFile, "src/components/PayFooter.tsx")
        XCTAssertTrue(webFb.payload.promptSummary.contains("网页元素 / 划词批注"))
        XCTAssertTrue(webFb.payload.promptSummary.contains(#"[data-testid="checkout-submit"]"#))
        XCTAssertTrue(webFb.payload.promptSummary.contains("<App> > <CheckoutPage> > <PayFooter> > <PrimaryButton>"))
        XCTAssertTrue(webFb.payload.promptSummary.contains("src/components/PayFooter.tsx:54"))
        XCTAssertTrue(webFb.payload.promptSummary.contains("border-radius: 6px"))
        XCTAssertTrue(webFb.payload.promptSummary.contains("含税与基础运费"))
        XCTAssertTrue(webFb.payload.promptSummary.contains(".coupon-row"))
        XCTAssertFalse(webFb.payload.promptSummary.contains("请根据以上带标记截图"))

        // 2. Markdown Text Highlight (W3C TextQuoteSelector + line mapping)
        let mdFbReq = CreateFeedbackRequest(
            artifactId: mdArt.id,
            decision: .changesRequested,
            comment: "文档补充安装路径说明",
            annotations: [
                AnnotationShape(
                    type: "text_highlight",
                    color: "#f59e0b",
                    label: "补充说明自定义 BIN_DIR 路径",
                    index: 1,
                    category: "copy",
                    textAnchor: AnnotationTextTarget(
                        quote: "默认安装于 ~/.local/bin/momus",
                        prefix: "命令行工具，",
                        suffix: "（应用内副本位于",
                        startOffset: 182,
                        endOffset: 207,
                        startLine: 8,
                        endLine: 8,
                        headingPath: "使用 Momus 进行成果可视化验收闭环",
                        suggestedReplacement: "默认安装于 ~/.local/bin/momus（可通过 BIN_DIR 自定义）"
                    )
                )
            ]
        )
        let mdResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(task.id)/feedback"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(mdFbReq)
        )
        XCTAssertEqual(mdResp.status, 201)
        let mdFb = try JSONDecoder().decode(FbResp.self, from: mdResp.body)
        XCTAssertEqual(mdFb.feedback.annotationMode, "text_highlight")
        XCTAssertTrue(mdFb.payload.promptSummary.contains("文本划线"))
        XCTAssertTrue(mdFb.payload.promptSummary.contains("第 8 行"))
        XCTAssertTrue(mdFb.payload.promptSummary.contains("建议替换为"))

        // 3. Code Line Range + Suggested Replacement
        let codeFbReq = CreateFeedbackRequest(
            artifactId: codeArt.id,
            decision: .changesRequested,
            comment: "超时配置提取为常量",
            annotations: [
                AnnotationShape(
                    type: "code_line",
                    color: "#6366f1",
                    label: "改为从 config 读取超时时间",
                    index: 1,
                    category: "suggestion",
                    textAnchor: AnnotationTextTarget(
                        startLine: 128,
                        endLine: 130,
                        codeSnippet: "128 | let timeout = 15.0",
                        suggestedReplacement: "let timeout = config.startupTimeoutSeconds",
                        filePath: "CheckoutButton.swift"
                    )
                )
            ]
        )
        let codeResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(task.id)/feedback"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(codeFbReq)
        )
        XCTAssertEqual(codeResp.status, 201)
        let codeFb = try JSONDecoder().decode(FbResp.self, from: codeResp.body)
        XCTAssertEqual(codeFb.feedback.annotationMode, "code_line")
        XCTAssertTrue(codeFb.payload.promptSummary.contains("CheckoutButton.swift:L128-L130"))
        XCTAssertTrue(codeFb.payload.promptSummary.contains("config.startupTimeoutSeconds"))

        // 4. Video Timeline Timestamp & Range
        let videoFbReq = CreateFeedbackRequest(
            artifactId: videoArt.id,
            decision: .comment,
            comment: "两处动效时间轴问题",
            annotations: [
                AnnotationShape(
                    type: "video_timestamp",
                    color: "#ef4444",
                    label: "弹窗弹出瞬间闪烁",
                    index: 1,
                    timeAnchor: AnnotationTimeTarget(startSeconds: 8.4, formatted: "00:08.4")
                ),
                AnnotationShape(
                    type: "video_timestamp",
                    color: "#10b981",
                    label: "滚动吸顶标题遮挡首行",
                    index: 2,
                    timeAnchor: AnnotationTimeTarget(startSeconds: 14.2, endSeconds: 17.5, formatted: "00:14.2 – 00:17.5")
                ),
            ]
        )
        let videoResp = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(task.id)/feedback"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(videoFbReq)
        )
        XCTAssertEqual(videoResp.status, 201)
        let videoFb = try JSONDecoder().decode(FbResp.self, from: videoResp.body)
        XCTAssertEqual(videoFb.feedback.annotationMode, "video_timeline")
        XCTAssertTrue(videoFb.payload.promptSummary.contains("视频时间点"))
        XCTAssertTrue(videoFb.payload.promptSummary.contains("00:08.4"))
        XCTAssertTrue(videoFb.payload.promptSummary.contains("视频区间"))
        XCTAssertTrue(videoFb.payload.promptSummary.contains("00:14.2 – 00:17.5"))

        // Verify SQLite round-trip on GET /api/tasks/:id/feedback
        struct ListFbResp: Decodable {
            let ok: Bool
            let feedback: [FeedbackRecord]
        }
        let fetchedResp = try httpRequest(baseURL.appendingPathComponent("api/tasks/\(task.id)/feedback"))
        XCTAssertEqual(fetchedResp.status, 200)
        let fetched = try JSONDecoder().decode(ListFbResp.self, from: fetchedResp.body)
        XCTAssertEqual(fetched.feedback.count, 4)
        let storedWeb = fetched.feedback.first { $0.id == webFb.feedback.id }
        XCTAssertEqual(storedWeb?.annotationMode, "web_dom")
        XCTAssertEqual(storedWeb?.annotations.first?.element?.componentStack, ["App", "CheckoutPage", "PayFooter", "PrimaryButton"])
        // GET /api/tasks/:id/feedback marks pending items as read (`delivered_pull`)
        XCTAssertEqual(storedWeb?.deliveryState, .deliveredPull)
    }

    // MARK: - 13. Feedback Read Tracking (`Agent 未读` -> `Agent 已读`)

    func testFeedbackReadTrackingAcrossPullShowAndNewRound() throws {
        let (server, store, _, baseURL) = try startTestServer()
        defer { server.stop() }

        struct FbResp: Decodable { let ok: Bool; let feedback: FeedbackRecord }
        struct DetailResp: Decodable { let ok: Bool; let task: TaskRecord; let feedback: [FeedbackRecord] }

        // Case A: Browser GET /api/tasks/:id does NOT mark pending feedback read, while GET /api/tasks/:id/feedback DOES
        let taskA = try store.createTask(CreateTaskRequest(
            taskName: "拉取反馈标记已读测试",
            agentName: "agy",
            sessionId: "sess_read_a",
            projectName: "Demo",
            projectPath: "/tmp"
        ))
        let fbA = try JSONDecoder().decode(
            FbResp.self,
            from: try httpRequest(
                baseURL.appendingPathComponent("api/tasks/\(taskA.id)/feedback"),
                method: "POST",
                headers: ["Content-Type": "application/json"],
                body: try JSONEncoder().encode(CreateFeedbackRequest(decision: .changesRequested, comment: "修改排版"))
            ).body
        ).feedback
        XCTAssertEqual(fbA.deliveryState, .pending)

        // Browser viewing detail should keep it unread
        let detailBefore = try JSONDecoder().decode(
            DetailResp.self,
            from: try httpRequest(baseURL.appendingPathComponent("api/tasks/\(taskA.id)")).body
        )
        XCTAssertEqual(detailBefore.feedback.first?.deliveryState, .pending)

        // Agent running `momus feedback` marks it read (`delivered_pull`)
        _ = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(taskA.id)/feedback"),
            headers: ["X-Momus-Client": "cli"]
        )
        let detailAfterPull = try JSONDecoder().decode(
            DetailResp.self,
            from: try httpRequest(baseURL.appendingPathComponent("api/tasks/\(taskA.id)")).body
        )
        XCTAssertEqual(detailAfterPull.feedback.first?.deliveryState, .deliveredPull)

        // Case B: Submitting a new round (`POST /api/tasks/:id/rounds`) marks prior round's pending feedback read
        let taskB = try store.createTask(CreateTaskRequest(
            taskName: "提交新轮次自动标记上轮反馈已读",
            agentName: "agy",
            sessionId: "sess_read_b",
            projectName: "Demo",
            projectPath: "/tmp"
        ))
        _ = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(taskB.id)/feedback"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(CreateFeedbackRequest(decision: .changesRequested, comment: "首轮修改意见"))
        )
        _ = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(taskB.id)/rounds"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(NewRoundRequest(note: "第 2 轮已修复"))
        )
        let detailB = try JSONDecoder().decode(
            DetailResp.self,
            from: try httpRequest(baseURL.appendingPathComponent("api/tasks/\(taskB.id)")).body
        )
        XCTAssertEqual(detailB.task.currentRound, 2)
        XCTAssertEqual(detailB.feedback.first?.deliveryState, .deliveredPull)

        // Case C: `GET /api/tasks/:id?ack=1` (momus show) marks pending feedback read
        let taskC = try store.createTask(CreateTaskRequest(
            taskName: "momus show 标记已读",
            agentName: "agy",
            sessionId: "sess_read_c",
            projectName: "Demo",
            projectPath: "/tmp"
        ))
        _ = try httpRequest(
            baseURL.appendingPathComponent("api/tasks/\(taskC.id)/feedback"),
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(CreateFeedbackRequest(decision: .changesRequested, comment: "请调整配色"))
        )
        let detailC = try JSONDecoder().decode(
            DetailResp.self,
            from: try httpRequest(URL(string: "\(baseURL.absoluteString)/api/tasks/\(taskC.id)?ack=1")!).body
        )
        XCTAssertEqual(detailC.feedback.first?.deliveryState, .deliveredPull)
    }
}
