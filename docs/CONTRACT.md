# Momus Architecture & Integration Contract (`net.lesir.momus`)

## 1. Memory-First Process Architecture
- `MomusDaemon` (always-resident LaunchAgent `net.lesir.momus`):
  - Links ONLY `MomusShared`, `MomusStorage` (`libsqlite3`), `MomusManagement`, `MomusServer`.
  - NEVER links or initializes `AppKit`, `SwiftUI`, `ScreenCaptureKit`, `CoreGraphics`, `WebKit`, or heavy networking frameworks.
  - Target idle physical footprint: **< 15 MB** (ideally ~4–10 MB).
  - SQLite pragmas: `journal_mode=WAL`, `synchronous=NORMAL`, `cache_size=-512` (512 KB cap), `mmap_size=0`, `temp_store=FILE`.
  - Streaming I/O: all uploads, downloads, video Range requests, and static files stream in 64 KB chunks (`MomusConstants.streamChunkSize`) directly to/from disk.
  - Idle memory release: when active clients/workers reach 0, call `sqlite3_db_release_memory` + `MomusConstants.releaseIdleMemory()`.
- `MomusCapture` (ephemeral on-demand worker):
  - Spawned ONLY when a browser connects to `/ws/live/:artifactId` or when `/api/targets` / `momus targets` is requested.
  - Communicates over stdin (NDJSON `CaptureInputCommand`) and stdout (framed binary `MMF1` packets).
  - Terminated automatically after `captureIdleTimeoutSeconds` (default 5s) with zero connected viewers.
- Web Source Previews:
  - Static HTML/directory -> served directly by `MomusDaemon` (0 extra processes).
  - Runnable web project (`package.json` / `--web-cmd`) -> spawned lazily on first `/p/:artifactId/` visit, killed by process group (`killpg`) after `webPreviewIdleTimeoutSeconds` idle.

## 2. Shared Data Storage (`MomusStorage`)
Data dir: `~/Library/Application Support/Momus` (overridable via `MOMUS_DATA_DIR` / `--data-dir`).
- `momus.db` (SQLite3)
- `blobs/<taskId>/<artifactId>-<safeFilename>`
- `blobs/<taskId>/feedback/<feedbackId>-annotated.png`
- `blobs/<taskId>/feedback/<feedbackId>-raw.png`
- `blobs/<taskId>/feedback/<feedbackId>-prompt.md`
- `runtime.json` (`RuntimeState`)
- `config.json` (`MomusConfig`)

### Public `MomusStore` API (`Sources/MomusStorage/MomusStore.swift`)
Thread-safe (`final class MomusStore: @unchecked Sendable` guarded by `NSLock`):
- `init(dataDirectory: URL) throws`
- `releaseMemory()` (calls `sqlite3_db_release_memory`)
- `createTask(_ req: CreateTaskRequest) throws -> TaskRecord`
- `listTasks(status: TaskStatus?, project: String?, agent: String?, query: String?) throws -> [TaskRecord]`
- `getTask(id: String) throws -> TaskRecord?`
- `getTaskDetail(id: String, reviewBaseUrl: String?) throws -> TaskDetailResponse?`
- `updateTaskStatus(id: String, status: TaskStatus) throws -> TaskRecord?`
- `advanceRound(taskId: String, note: String?, sessionId: String?, agentName: String?) throws -> TaskRecord?`
- `deleteTask(id: String) throws -> Bool` (also deletes task blob dir)
- `createArtifact(taskId: String, req: CreateArtifactRequest, storedPath: String?, sizeBytes: Int64) throws -> ArtifactRecord`
- `listArtifacts(taskId: String, round: Int?) throws -> [ArtifactRecord]`
- `getArtifact(id: String) throws -> ArtifactRecord?`
- `deleteArtifact(id: String) throws -> Bool`
- `createFeedback(taskId: String, req: CreateFeedbackRequest, annotatedImagePath: String?, rawImagePath: String?) throws -> FeedbackRecord`
- `updateFeedbackDelivery(id: String, state: DeliveryState, detail: String?) throws -> FeedbackRecord?`
- `listFeedback(taskId: String) throws -> [FeedbackRecord]`
- `getFeedback(id: String) throws -> FeedbackRecord?`
- `buildFeedbackDeliveryPayload(feedbackId: String) throws -> FeedbackDeliveryPayload?`
- `allocateBlobPath(taskId: String, artifactId: String, filename: String) throws -> URL`
- `allocateFeedbackFilePath(taskId: String, feedbackId: String, suffix: String) throws -> URL`
- `copyLocalFileToBlob(sourcePath: String, taskId: String, artifactId: String, filename: String) throws -> (path: String, sizeBytes: Int64)` (streaming 64 KB chunks!)
- `taskCount() throws -> Int`

## 3. HTTP / SSE / WebSocket API (`MomusServer`)

### Health & Discovery
- `GET /api/health` -> `HealthResponse`
- `GET /api/targets` -> `{ "ok": true, "targets": [LiveTargetInfo] }` (spawns `MomusCapture --list-targets`)

### Tasks
- `GET /api/tasks?status=&project=&agent=&q=` -> `{ "ok": true, "tasks": [TaskRecord] }`
- `POST /api/tasks` -> body `CreateTaskRequest` -> `201` `{ "ok": true, "task": TaskRecord, "reviewUrl": "..." }`
- `GET /api/tasks/:taskId` -> `{ "ok": true, "task": TaskRecord, "artifacts": [ArtifactRecord], "feedback": [FeedbackRecord], "reviewUrl": "..." }`
- `PATCH /api/tasks/:taskId` -> `{ "status": "approved" | "archived" | "pending_review" | "changes_requested" }` -> `{ "ok": true, "task": TaskRecord }`
- `DELETE /api/tasks/:taskId` -> `{ "ok": true, "deleted": true }`
- `POST /api/tasks/:taskId/rounds` -> body `NewRoundRequest` -> `{ "ok": true, "task": TaskRecord }`

### Artifacts & Manual User Uploads (「我上传」)
- `POST /api/tasks/:taskId/artifacts` -> JSON `CreateArtifactRequest` (agent submitting live targets, web_source, web_url, or local file path on host). Returns `201` `{ "ok": true, "artifact": ArtifactRecord }`.
- `POST /api/tasks/:taskId/upload` -> Streaming raw binary upload (preferred, zero multipart overhead) OR `multipart/form-data`!
  - Query params or headers:
    - `filename` (query param or `X-Momus-Filename` URL-encoded)
    - `source` (`user` default for web uploads -> 「我上传」, or `agent` for CLI upload)
    - `title` (optional, defaults to filename)
    - `kind` (optional, auto-inferred from filename/mimeType via `MomusConstants.inferArtifactKind`)
    - `round` (optional, defaults to task's `currentRound`)
  - Streams directly to disk in 64 KB chunks!
  - Returns `201` `{ "ok": true, "artifact": ArtifactRecord }`.
- `DELETE /api/artifacts/:artifactId` -> `{ "ok": true, "deleted": true }`
- `GET /api/artifacts/:artifactId/content` -> Streams artifact file with `Content-Type`, `Accept-Ranges: bytes`, full `206 Partial Content` Range support! Query `?download=1` adds `Content-Disposition: attachment; filename="..."`.

### Interactive Web Source Previews (Same-Origin Reverse Proxy)
- `GET /api/previews/:artifactId/status` -> `{ "ok": true, "preview": WebPreviewInfo }`
- `POST /api/previews/:artifactId/start` -> starts/wakes preview -> `{ "ok": true, "preview": WebPreviewInfo }`
- `POST /api/previews/:artifactId/stop` -> stops preview process -> `{ "ok": true, "preview": WebPreviewInfo }`
- `ANY /p/:artifactId` and `/p/:artifactId/*` ->
  - For static `web_source`: streams static files directly from `sourceDir`, injecting `<base href="/p/:artifactId/">` into HTML documents when no `<base>` tag exists and rewriting simple root-relative `/...` asset paths cleanly; sets cookie `momus_preview=<artifactId>` so Referer/cookie fallback resolves absolute `/assets/...` requests too!
  - For runnable `web_source` / `web_url`: lazily starts process (if needed), proxies HTTP requests + WebSocket upgrades (HMR!) to `127.0.0.1:<port>`, and supports Referer/cookie fallback for root-relative asset requests when the request path doesn't match `/api/*`, `/ws/*`, `/p/*`, `/assets/*` (Momus own UI static assets live under `/momus-ui/*` so they NEVER collide with user web app `/assets/*` or `/src/*`!!).
  - **IMPORTANT UI STATIC PATH**: All Momus Web UI static files live under `/momus-ui/` (e.g., `/momus-ui/app.css`, `/momus-ui/app.js`) while `/` and `/tasks/:id` serve `index.html`. That guarantees ZERO path collisions when proxying user web apps that request `/assets/*`, `/src/*`, `/@vite/*`, `/_next/*`!

### Feedback & Multi-Modal Annotation
- `POST /api/tasks/:taskId/feedback` -> JSON `CreateFeedbackRequest`:
  - Supports multi-modal semantic annotations (`annotationMode`: `web_dom`, `text_highlight`, `code_line`, `video_timeline`, `pdf_page`, `image_pin`, `screenshot`) — non-visual formats (Web DOM, Markdown, Code/Text, Video Timeline, PDF) do NOT require screenshot images.
  - Structured `annotations: [AnnotationShape]` supports:
    - Web DOM (`web_element`, `web_elements`, `web_text`, `web_area`) with `element` (`cssSelector`, `domPath`, `xpath`, `componentStack`, `sourceFile`, `sourceLine`, `computedStyles`, `attributes`, `outerHtmlSnippet`, `rectPx`, `pagePath`, `viewport`, `containedSelectors`, `relatedTargets`)
    - Markdown / Code / Text / PDF (`text_highlight`, `code_line`, `pdf_page`) with `textAnchor` (W3C `quote`/`prefix`/`suffix`, `startOffset`/`endOffset`, `startLine`/`endLine`, `headingPath`, `codeSnippet`, `suggestedReplacement`, `pageNumber`)
    - Video Timeline (`video_timestamp`) with `timeAnchor` (`startSeconds`, `endSeconds`, `formatted`)
    - Canvas / Image (`circle`, `rect`, `arrow`, `pen`, `pin`, `text`) with normalized `x`/`y`/`width`/`height`
  - Optionally saves `annotatedImageBase64` -> `blobs/<taskId>/feedback/<id>-annotated.png` (and optional `rawImageBase64`) when visual markup or opt-in viewport snapshot is attached.
  - Writes human+agent readable `prompt.md` and `feedback.json` alongside any images
  - Updates task status (`changes_requested` when decision == `changes_requested`, `approved` when decision == `approved`)
  - Wakes any active SSE waiter (`GET /api/tasks/:taskId/wait`) -> sets `deliveryState = .deliveredWait`; otherwise stays `.pending` for `momus feedback` pull or one-click copy in browser (Momus does not spawn external coding-agent CLIs).
  - Returns `201` `{ "ok": true, "feedback": FeedbackRecord, "payload": FeedbackDeliveryPayload }`.
- `GET /api/feedback/:feedbackId/image` -> Streams annotated PNG (`?raw=1` streams raw PNG).
- `GET /api/tasks/:taskId/feedback` -> `{ "ok": true, "feedback": [FeedbackRecord], "latestPayload": FeedbackDeliveryPayload? }`.

### Real-Time Events & Agent Wait
- `GET /api/events` -> SSE stream (`text/event-stream`) broadcasting JSON events:
  - `event: task_created`, `task_updated`, `task_deleted`, `artifact_added`, `artifact_deleted`, `feedback_created`, `feedback_updated`
- `GET /api/tasks/:taskId/wait?afterRound=<n>&timeout=<sec>` -> Long-running SSE/wait endpoint for `momus wait`:
  - Immediately delivers the latest feedback if a feedback newer than `afterFeedbackId` already exists, OR blocks cleanly until feedback/approval arrives or timeout expires, emitting `event: feedback` with `FeedbackDeliveryPayload` JSON!

### Live iOS Simulator & macOS App Streaming WebSocket
- `GET /ws/live/:artifactId` -> RFC 6455 WebSocket upgrade!
  - Spawns (or attaches to existing shared) `MomusCapture` process for this `artifactId`.
  - Server -> Browser messages:
    - **Binary WebSocket frame**: `[metaLen: UInt32 BE][metaJSON UTF-8 (`CaptureFrameMeta`)][JPEG bytes]`
    - **Text WebSocket frame**: JSON `{ "type": "status" | "error" | "snapshot", ... }` (for `snapshot`, includes `requestId`, `mimeType: "image/png"`, `dataBase64` or snapshot URL!)
  - Browser -> Server messages:
    - **Text WebSocket frame**: JSON `CaptureInputCommand` (`mousemove`, `mousedown`, `mouseup`, `click`, `dblclick`, `rightclick`, `wheel`, `keydown`, `keyup`, `text`, `shortcut`, `sim_action`, `snapshot`, `quality`, `retarget`)
  - Also `GET /api/live/:artifactId/snapshot.png` -> captures one crisp lossless PNG frame via `MomusCapture` (works even without an open WS!).

## 4. `MomusCapture` CLI & Pipe Protocol
Invocation by `MomusServer`:
1. `MomusCapture --list-targets` -> prints JSON array `[LiveTargetInfo]` to stdout and exits 0.
2. `MomusCapture --snapshot --kind <ios_simulator|macos_app> [--app ...] [--bundle-id ...] [--window-title ...] [--window-id ...] [--pid ...] [--sim-udid ...] [--out <path>]` -> captures one PNG (to `--out` or stdout) and exits 0.
3. `MomusCapture --stream --kind <ios_simulator|macos_app> [--app ...] [--bundle-id ...] [--window-title ...] [--window-id ...] [--pid ...] [--sim-udid ...] [--fps 15] [--max-width 1280] [--quality 0.78]`
   - Reads newline-delimited JSON `CaptureInputCommand` from `stdin` (exits cleanly on EOF or `SIGTERM`).
   - Writes framed binary packets to `stdout`:
     - Bytes `0..3`: ASCII `"MMF1"`
     - Byte `4`: `CapturePacketType.rawValue` (`1`=jpegFrame, `2`=pngSnapshot, `3`=statusJson, `4`=errorJson)
     - Bytes `5..8`: `metaLen` (`UInt32` big-endian)
     - Bytes `9..12`: `payloadLen` (`UInt32` big-endian)
     - Next `metaLen` bytes: UTF-8 JSON (`CaptureFrameMeta` for types 1/2, or status/error JSON for types 3/4)
     - Next `payloadLen` bytes: raw JPEG/PNG bytes (empty for types 3/4)

## 5. `momus` CLI Surface
Global options: `--format <text|json>` (and `-format <text|json>`), `--server <url>`, `--data-dir <path>`.
- `momus submit` — create task (or new round with `--task-id <id>`) and attach artifacts:
  - Required for new task: `--task <单行描述>` (or `MOMUS_TASK`)
  - Auto-detected + overridable:
    - `--agent <name>` (`MOMUS_AGENT` -> `AgentIdentity.resolveAgent`)
    - `--session-id <id>` (`MOMUS_SESSION_ID` -> `AgentIdentity.resolveSessionId`; required if auto-detection finds none!)
    - `--project <name>` (`MOMUS_PROJECT` -> `AgentIdentity.resolveProject` from git root / cwd)
    - `--cwd <path>` (defaults to current working directory)
  - Artifacts (repeatable):
    - `--file <path>` (auto-infers image/video/markdown/web/file)
    - `--web <dir-or-html>` (optional `--web-cmd <cmd>`, `--web-port <port>`)
    - `--url <http://...>`
    - `--macos-app <name-or-bundleId>` (optional `--window-title <title>`, `--pid <pid>`, `--window-id <id>`)
    - `--ios-sim <udid-or-name-or-booted>`
    - `--title <title>`, `--note <round-note>`
  - `--wait` (optional: wait for feedback after submitting), `--timeout <seconds>`
- `momus add --task-id <id> [--file ... | --web ... | --url ... | --macos-app ... | --ios-sim ...]`
- `momus wait --task-id <id> [--timeout <sec>]`
- `momus feedback --task-id <id> [--latest]`
- `momus list [--status ...] [--project ...] [--agent ...]`
- `momus show --task-id <id>`
- `momus targets`
- `momus serve [--host 0.0.0.0] [--port 7890] [--data-dir ...] [--web-dir ...]`
- `momus service <install|start|stop|restart|status|uninstall>`
- `momus skill <list|install|sync|uninstall> [--target gemini|codex|claude|agents|all]`
- `momus doctor`
- `momus install` / `momus uninstall`
