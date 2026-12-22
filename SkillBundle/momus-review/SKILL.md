---
name: momus-review
description: 通过 momus CLI 将编码智能体的开发成果（iOS 模拟器实时交互、macOS 应用实时交互、Web 源码/页面预览、截图图片、录屏视频、Markdown 文档与任意文件）提交至 Momus 网页端供人类可视化验收、截图批注、上传参考附件（「我上传」），并通过 momus wait / momus feedback 接收带标注截图与修改意见，完成多轮验收闭环。适用于 UI/页面联调、App 视觉验收、设计稿核对、Demo 展示及任何需要人类直观审阅并迭代修改的任务。
---

# 使用 Momus 进行成果可视化验收闭环

`momus` 是轻量级成果可视化验收平台（`net.lesir.momus`）的命令行工具，默认安装于 `~/.local/bin/momus`（应用内副本位于 `/Applications/Momus.app/Contents/MacOS/momus`）。

**智能体调用约定**：请始终添加 `--format json`（或 `-format json`），并检查命令退出码与返回 JSON 中的 `"ok"` 字段。

---

## 一、提交新验收任务的 4 项必填元信息约束

创建新任务（`momus submit` 不带 `--task-id`）时，每条任务在网页端都会直接展示给审阅者并与当前智能体会话关联，因此必须满足以下 4 项约束：

1. **任务名称（`--task` 必填）**：用一句简明的单行自然语言概括本次要验收的成果（建议 6–30 字，上限 120 字 / 256 字节，例如 `"验收首页暗色主题与响应式布局"`）。也可通过 `MOMUS_TASK` 传入。禁止留空、填 `-`、填多行文本或填命令名。
2. **智能体身份（`--agent` 默认省略，自动识别）**：`momus` 会自动从环境变量与父进程树识别规范产品名（如 `Claude Code`、`Codex`、`agy`、`Gemini CLI`、`Cursor` 等）。如确需显式指定，请传规范产品名，不要编造内部 worker 代号或拼接 PID。
3. **智能体 Session ID（`--session-id` 自动识别或必填）**：`momus` 会优先自动读取当前智能体的会话环境变量（`ANTIGRAVITY_CONVERSATION_ID`、`CLAUDE_CODE_SESSION_ID`、`CODEX_THREAD_ID`、`CODEX_SESSION_ID`、`GEMINI_SESSION_ID`、`OPENCODE_SESSION_ID`、`CLINE_TASK_ID`、`GOOSE_SESSION_ID`、`CURSOR_TRACE_ID`、`MOMUS_SESSION_ID`）。**若环境中未自动注入会话 ID，命令会报错拦截；此时必须显式传入 `--session-id <当前会话ID>`**，确保任务可反向关联到对应会话。
4. **所属项目（`--project` + `--cwd` 默认自动识别）**：默认自动向上查找 `.git` 根目录（或取当前目录名）作为 `projectName` 与 `projectPath`，必要时可用 `--project <项目名>` 或 `--cwd <项目目录>` 覆盖。

---

## 二、提交多种交付物（可重复、可混搭）

单次 `momus submit` 支持同时附加多个不同类型的交付物，并可用 `--title <展示名>` 为相邻交付物指定清晰标题：

- **iOS 模拟器实时交互**：`--ios-sim booted`（自动匹配当前已启动模拟器）或 `--ios-sim "iPhone 16 Pro"` / `--ios-sim <UDID>`
- **macOS 应用实时交互**：`--macos-app <应用名或BundleID>`，可配合 `--window-title <标题>`、`--pid <PID>`、`--window-id <窗口ID>`
- **Web 源码目录或 HTML 预览**：`--web <目录或HTML路径>`（静态目录零额外进程直接托管；可运行项目按需启动并同源反代），可配合 `--web-cmd "<启动命令>"` 与 `--web-port <端口>`
- **已在运行的网页 URL**：`--url http://127.0.0.1:5173`
- **图片 / 视频 / Markdown / 任意文件**：`--file <文件路径>`（流式上传，自动推断为图片、视频、Markdown、HTML 或通用文件）

### 示例：同时提交 Web 预览、iOS 模拟器与自测截图

```bash
momus submit --format json \
  --task "验收新版结算页交互与 iOS 样式适配" \
  --note "已按设计稿调整圆角、价格字号与暗色对比度" \
  --web ./web-dist --title "H5 结算页" \
  --ios-sim booted --title "iOS 模拟器真机效果" \
  --file ./docs/review-notes.md --title "改动说明" \
  --file ./tmp/checkout-dark.png --title "暗色模式自测图"
```

提交成功后，请务必把返回 JSON 中的 **`reviewUrl`**（以及 `lanReviewUrls`，方便手机/平板局域网打开）清晰告知用户，请用户点击链接验收。

> 提示：如果不确定当前有哪些可实时捕获的窗口或模拟器，先运行 `momus targets --format json` 查看列表。

---

## 三、获取并处理人类验收反馈

支持两种验收协同方式：

### 方式 A：同步等待（适合用户正在线即时验收）

在 `submit` 时直接加 `--wait`，或提交后单独执行 `momus wait`：

```bash
momus wait --task-id tsk_xxxxxxxxxxxx --timeout 1800 --format json
```

### 方式 B：按需主动拉取或由用户复制反馈

- Momus 不会擅自后台拉起外部 Agent CLI 进程，避免会话冲突或超时误判。
- 当审阅者在网页端提交带标记截图与修改意见后，你可以随时主动拉取最新反馈（或直接接收用户从网页端一键复制的结构化反馈）：

```bash
momus feedback --task-id tsk_xxxxxxxxxxxx --latest --format json
```

### 收到反馈后的必做检查步骤

收到 `FeedbackDeliveryPayload`（或回传的文本摘要）后，请逐项检查：

1. **查看决策 `feedback.decision`**：
   - `approved`：验收通过，任务完成。
   - `changes_requested`：需要修改，请继续执行以下步骤。
   - `comment`：用户补充评论，按需响应。
2. **按批注方式（`feedback.annotationMode` 与 `feedback.annotations`）精准定位修改点**（无需截图时 Momus 不会冗余生成图片）：
   - **网页元素 / 划词 / 区域批注（`web_dom`）**：直接读取 `annotations[].element`（包含唯一 `cssSelector`、`domPath`、React/Vue/Svelte `componentStack`、`sourceFile:sourceLine`、非默认 `computedStyles`、`outerHtmlSnippet`、`rectPx`、`pagePath`、`viewport`）与 `textAnchor`（划词上下文），以及格式化的 `promptSummary`，可直接精准定位源码与样式。
   - **Markdown 划线批注（`text_highlight`）**：读取 `annotations[].textAnchor` 中的 `quote`/`prefix`/`suffix`、`headingPath`、自动映射的源码 `startLine–endLine` 与可选 `suggestedReplacement`。
   - **代码 / 文本行批注（`code_line`）**：读取 `filePath`、`startLine–endLine`、`codeSnippet` 与可选 `suggestedReplacement`（GitHub PR 风格建议替换代码）。
   - **视频时间轴批注（`video_timeline`）**：读取 `annotations[].timeAnchor` 的 `startSeconds` / `endSeconds` / `formatted`（如 `00:12.4 – 00:16.8`）。
   - **PDF 页码批注（`pdf_page`）**：读取 `textAnchor.pageNumber` 与 `textAnchor.quote`。
   - **图片钉标 / 截图画布批注（`image_pin` / `screenshot`）**：当存在 `feedback.annotatedImagePath`（及 `feedback.rawImagePath`）时，直接读取带标记截图并结合 `feedback.annotations` 坐标与 `feedback.contextNote` 修改。
3. **检查用户手动上传的参考附件 `userUploads`（「我上传」）**：
   - 审阅者在网页端可能直接拖入或上传了参考图、设计稿、录屏视频、日志或文档（标记为 `source: "user"` / 「我上传」）。
   - 请务必读取 `userUploads[].storagePath` 中的本地文件作为修改依据。

---

## 四、完成修改后提交新一轮验收

不要为同一需求重复创建碎片化新任务！修改完成后，使用原任务的 `--task-id` 提交下一轮：

```bash
momus submit --format json \
  --task-id tsk_xxxxxxxxxxxx \
  --note "第 2 轮：已修复主按钮右对齐偏差，并按用户上传的参考图调整阴影" \
  --web ./web-dist --title "H5 结算页（已修复）" \
  --file ./tmp/checkout-round2.png --title "第 2 轮自测图"
```

这会自动递增轮次（`currentRound + 1`）、将任务状态重置为 `pending_review`，并在同一条任务时间线下展示新交付物，方便审阅者前后对比。

如需仅向当前轮次补充交付物（不递增轮次），使用：

```bash
momus add --task-id tsk_xxxxxxxxxxxx --file ./tmp/extra-log.txt --format json
```

---

## 五、查询与服务排障

- 查看所有任务：`momus list --format json`（支持 `--status pending_review|changes_requested|approved|archived`、`--project`、`--agent`、`--query`）
- 查看任务完整详情：`momus show --task-id <id> --format json`
- 诊断后台服务、内存占用、LaunchAgent 与系统权限：`momus doctor --format json`
- 服务离线时启动后台服务：`momus service start`（或前台临时运行 `momus serve`）
