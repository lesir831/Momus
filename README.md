# Momus (`net.lesir.momus`)

**Momus** 是一套面向 AI Coding Agent（`Claude Code`、`Codex`、`agy`、`Gemini CLI`、`Cursor` 等）的**超低内存占用、局域网可访问的交互式视觉与交付验收工作台**。

当 Coding Agent 完成页面开发、iOS 模拟器构建、macOS 原生应用改动或产出图片/视频/文档后，只需一条 `momus submit` 命令即可提交验收任务；开发者在浏览器（本机、局域网、Tailscale 或 SSH 隧道均可）打开 Momus Web 工作台，即可：

- **实时操控**运行中的 **iOS 模拟器**与 **macOS 应用**（鼠标点击、拖拽滑动、滚轮、键盘、中文 IME 输入、模拟器硬件快捷键）
- **交互式预览网页源码**（静态 HTML 零进程直出，Vite/Next/前端工程按需拉起并在单端口同源反代 + HMR 透传）
- **原生查看与流式播放**图片（缩放/平移/棋盘格）、视频（HTTP `206` 拖动与当前帧截取）、Markdown（渲染/源码切换）及任意文件下载
- **手动拖拽/选择上传参考附件**，与 Agent 交付物并列展示并清晰标注为 **「我上传」**，支持与批注反馈一并回传
- **截图圈选批注**（圈选、矩形、箭头、画笔、序号标注 `①②③`、文字说明），一键提交修改意见并**自动唤醒等待中的 Agent 或反向回传至原 Agent 会话**，形成高效的多轮迭代闭环

---

## 核心特性

1. **严格的智能体任务上下文关联**
   - 每条新建任务自动识别并校验四项元数据：**智能体身份**（`agentName`）、**单行任务名称**（`taskName`）、**智能体 Session ID**（`sessionId`）与**项目名称及路径**（`projectName` / `projectPath`）。
   - 支持从环境变量与祖先进程链自动识别 `Claude Code`、`Codex`、`agy`、`Gemini CLI`、`Cursor` 等主流 Agent，并按 Agent 映射对应 Session ID，确保反馈能准确回传原会话。
2. **全类型交互式交付物预览**
   - `ios_simulator`：ScreenCaptureKit 低延迟串流 + `simctl` 自动兜底 + 硬件按键栏（Home / 摇一摇 / 旋转 / 深浅外观 / 锁屏）。
   - `macos_app`：ScreenCaptureKit 窗口级串流 + 实时鼠标/滚轮/键盘/中文输入远程操控。
   - `web_source` / `web_url`：同源反代 `/p/:artifactId/`，支持多尺寸视口切换（自适应 / 桌面 1440 / 平板 768 / 手机 390×844）、路径栏导航、进程日志抽屉与 DOM / 屏幕截图。
   - `image` / `video` / `markdown` / `file`：覆盖图片缩放批注、视频 206 流式播放与抽帧批注、XSS 安全的离线 GFM Markdown 渲染，以及 64 KB 分块流式原文件下载。
3. **手动上传参考附件（「我上传」）**
   - 支持在任务页点击「上传附件」或直接拖拽本地文件到工作区，通过原始二进制流（`POST /api/tasks/:taskId/upload?source=user`）直传落盘，带实时进度条。
   - 上传文件在列表、交付物条与反馈提示词中统一醒目标注为 **「我上传」**，享有完全一致的在线预览、直接批注与原文件下载体验。
4. **截图批注与反向回传闭环**
   - 内置全功能截图批注工作室，同时保存带标注 PNG、原始 PNG、归一化标注坐标（`AnnotationShape[]`）与结构化 `prompt.md`。
   - 提交修改意见后，优先唤醒阻塞等待中的 `momus wait`；若无等待进程且开启自动回传，则异步调用对应 Agent CLI 将带图路径与「我上传」附件路径的反馈派发回原会话，也支持随时「重新回传」或一键「复制反馈给 Agent」。
5. **100% 离线、零外部 CDN 依赖**
   - Web UI 全部静态资源托管于 `/momus-ui/*`（与被反代的用户网页 `/assets/*`、`/src/*`、`/p/*` 零冲突），无需构建工具或外网字体/CDN，开箱即用于局域网与 Tailscale。

---

## 超低内存进程架构 (`net.lesir.momus`)

Momus 从架构层面将常驻服务与重型图形/前端运行时彻底隔离：

```text
┌─────────────────────────────────────────────────────────────────────────┐
│  MomusDaemon (常驻 LaunchAgent: net.lesir.momus, 目标闲置物理内存 < 15 MB)  │
│  • 仅链接 Foundation / Darwin / libsqlite3（绝不链接 AppKit / SCK / WebKit） │
│  • 纯 POSIX Socket + GCD 调度，64 KB 分块流式上传 / 下载 / HTTP 206 Range   │
│  • SQLite WAL + 512 KB Page Cache 上限 + mmap 禁用 + 闲置主动内存回收       │
│  • 静态网页直出（0 子进程）+ /momus-ui/* 离线前端 + SSE 实时推送             │
└───────────────────┬─────────────────────────────────┬───────────────────┘
                    │ 按需拉起（无人观看 5s 自动退出）     │ 按需拉起（闲置 180s killpg 清理）
                    ▼                                 ▼
┌───────────────────────────────────────┐ ┌───────────────────────────────┐
│  MomusCapture (瞬态按需采集子进程)       │ │  Web Preview 工程进程组         │
│  • ScreenCaptureKit / simctl / CGEvent│ │  • package.json / --web-cmd   │
│  • stdin NDJSON 指令 + stdout MMF1 帧  │ │  • 独立进程组 setpgid + HMR 反代 │
└───────────────────────────────────────┘ └───────────────────────────────┘
```

数据默认存储于 `~/Library/Application Support/Momus`（可通过 `MOMUS_DATA_DIR` 或 `--data-dir` 覆盖）：

- `momus.db`：SQLite3 任务、交付物与反馈元数据
- `blobs/<taskId>/<artifactId>-<filename>`：流式落盘的交付物与「我上传」附件
- `blobs/<taskId>/feedback/<feedbackId>-{annotated.png,raw.png,prompt.md}`：批注截图与反馈提示词
- `runtime.json` / `config.json`：守护进程运行地址与配置

---

## 快速开始

### 环境要求

- macOS 14.0+ (Sonoma 及以上)
- Swift 6.0+ / Xcode Command Line Tools

### 构建与本机安装

```bash
# 1. 构建发布版 App Bundle (build/Momus.app，标识符 net.lesir.momus)
./scripts/build_bundle.sh

# 2. 安装到 /Applications/Momus.app，软链 ~/.local/bin/momus，
#    注册并启动 LaunchAgent (net.lesir.momus)，同时同步 momus-review Skill
./scripts/install_local.sh

# 3. 检查守护进程内存、服务状态与系统权限
momus doctor
```

启动后在浏览器访问 `http://127.0.0.1:7890`（或侧边栏顶部显示的局域网 / Tailscale 地址）即可打开工作台。

### 开发模式直接运行

```bash
swift build
.build/debug/momus serve --host 0.0.0.0 --port 7890 --web-dir ./Resources/web
```

---

## CLI 使用指南 (`momus`)

全局参数：`--format <text|json>`（兼容 `-format json`）、`--server <url>`、`--data-dir <path>`。
服务器地址按优先级自动发现：`--server` > `MOMUS_SERVER` > `runtime.json` > `http://127.0.0.1:7890`。

### 新建任务必填/自动识别字段

首次提交任务（`momus submit` 不带 `--task-id`）时，Momus 会自动采集并校验以下 4 项元数据：

| 字段 | CLI 参数 | 环境变量 | 自动识别逻辑 |
| :--- | :--- | :--- | :--- |
| **任务名称**（必填） | `--task <单行描述>` | `MOMUS_TASK` | 1–120 字非空单行文本 |
| **智能体身份** | `--agent <名称>` | `MOMUS_AGENT` | 环境变量与祖先进程识别（`Claude Code` / `Codex` / `agy` / `Gemini CLI` / `Cursor` 等） |
| **Session ID**（必填） | `--session-id <ID>` | `MOMUS_SESSION_ID` | 自动读取 `CODEX_THREAD_ID`、`CLAUDE_CODE_SESSION_ID`、`ANTIGRAVITY_CONVERSATION_ID`、`GEMINI_SESSION_ID` 等；若均缺失则要求显式传入 |
| **项目名称与路径** | `--project <名称>` / `--cwd <路径>` | `MOMUS_PROJECT` | 自动向上查找 Git 根目录名或当前目录名 |

### 常用提交与验收命令

```bash
# 1. 提交静态或可运行网页源码，并阻塞等待验收反馈（JSON 格式便于 Agent 解析）
momus submit \
  --task "重构设置页深色主题与卡片间距" \
  --web ./dist \
  --wait --format json

# 2. 提交需启动开发服务器的 Web 工程（自动按需拉起并闲置休眠）
momus submit \
  --task "验收后台数据看板交互" \
  --web ./frontend --web-cmd "npm run dev -- --port $PORT"

# 3. 提交运行中的 iOS 模拟器 + 设计参考图（支持单次混传多种交付物）
momus submit \
  --task "验证 iOS 登录页动画与表单校验" \
  --ios-sim booted \
  --file ./docs/login-spec.md \
  --file ./assets/expected-ui.png

# 4. 提交运行中的 macOS 应用窗口
momus targets                                    # 查看当前可采集的窗口与已启动模拟器
momus submit --task "验收 macOS 菜单栏弹窗" --macos-app "MyApp" --window-title "Preferences"

# 5. 根据用户截图批注修改完成后，提交新一轮验收（轮次 +1，状态重置为 pending_review）
momus submit --task-id tsk_xxxxxxxxxxxx --note "已修复按钮右侧对齐与字体字重" --web ./dist --wait

# 6. 向已有任务追加交付物、查看任务与历史反馈
momus add --task-id tsk_xxxxxxxxxxxx --file ./demo.mp4
momus list --status changes_requested
momus show --task-id tsk_xxxxxxxxxxxx
momus feedback --task-id tsk_xxxxxxxxxxxx --latest --format json
```

### 服务、Skill 与诊断管理

```bash
# LaunchAgent 守护进程管理 (net.lesir.momus)
momus service <install|start|stop|restart|status|uninstall>

# Coding Agent Skill 管理 (momus-review，带 SHA-256 校验，绝不静默覆盖用户自定义内容)
momus skill list
momus skill install --target all                 # 支持 gemini | codex | claude | agents | all
momus skill sync --target all
momus skill uninstall --target all

# 系统自检与卸载
momus doctor
momus uninstall
```

---

## Coding Agent 集成与反向反馈回传

安装 `momus-review` Skill 后，Coding Agent 将自动遵循标准验收循环：

1. **提交验收**：调用 `momus submit --task "..." <交付物参数>` 并向用户返回可点击的 Review URL（`/tasks/:taskId`）。
2. **接收反馈**：
   - **等待模式（推荐）**：Agent 运行 `momus submit ... --wait --format json` 或 `momus wait --task-id <id> --format json`，用户在 Web 端提交修改意见或点击「验收通过」后毫秒级唤醒，状态标为「已送达等待中 Agent」。
   - **反向会话回传**：若 Agent 未在等待，且开启「自动回传至原 Agent 会话」，`MomusDaemon` 会依据任务记录的 `(agentName, sessionId, projectPath)` 异步派发回原会话：
     - `Codex`：`codex queue --thread <sessionId> --resume --cd <projectPath> --message <prompt>`（自动回退 `codex exec resume`）
     - `Claude Code`：`claude --resume <sessionId> -p <prompt>`
     - `agy`：`agy --conversation <sessionId> --print <prompt>`
     - `Gemini CLI`：`gemini --resume <sessionId> -p <prompt>`
     - **自定义派发命令**：可在 `~/Library/Application Support/Momus/config.json` 中配置 `customDispatchCommand`，Momus 会注入 `MOMUS_TASK_ID`、`MOMUS_FEEDBACK_ID`、`MOMUS_SESSION_ID`、`MOMUS_AGENT`、`MOMUS_PROMPT_FILE`、`MOMUS_IMAGE_PATH` 环境变量。
3. **查看带标记截图与「我上传」附件**：Agent 直接读取反馈载荷中的 `annotatedImagePath`、`rawImagePath` 与 `userUploads[].storagePath`，完成修复后运行 `momus submit --task-id <id> ...` 进入下一轮。

---

## Web 工作台操作流

1. **左侧任务列表**：顶部实时展示守护进程物理内存（`内存 X.X MB`）、活跃采集/预览子进程数及访问地址；支持按状态（`全部` / `待验收` / `需修改` / `已通过` / `已归档`）、项目、Agent 与关键词筛选，并支持深色/浅色主题切换。
2. **中间验收工作区**：
   - 切换轮次（`第 N 轮` / `全部轮次`）与交付物卡片，支持「验收通过」「归档」「删除」。
   - 随时点击 **「上传附件」** 或直接拖拽任意文件到工作区，流式上传并标注为 **「我上传」**。
   - 在 iOS 模拟器 / macOS 应用画面中直接点击/拖动/滚轮/输入中文；在网页预览中切换桌面/平板/手机视口、查看服务日志；在视频中拖动进度条截取任意帧。
3. **截图批注工作室**：使用圈选、矩形、箭头、画笔、序号标注（`①②③` 附带短评）或文字工具标出问题，填写修改意见并可选勾选「我上传」参考附件，一键提交并回传。
4. **右侧反馈与轮次历史**：按时间线查看每轮结论、放大对比带标注截图与原图、查看回传状态，并支持一键「重新回传」或「复制反馈给 Agent」。

---

## 测试与内存基准验证

```bash
# 运行全部 Swift 单元测试与集成测试
swift test

# 校验 Web UI 全部 JS 模块语法
node --check Resources/web/*.js

# 运行守护进程闲置 / 流式上传下载 / 闲置回收内存基准测试
./scripts/bench_memory.sh
```

---

## 权限与常见问题

- **macOS 录屏与辅助功能权限**：
  - 实时采集 macOS 应用窗口及使用 ScreenCaptureKit 采集模拟器需要授予 `Momus`（`net.lesir.momus`）**屏幕录制（Screen Recording）**权限；远程点击、滑动与键盘输入需要授予**辅助功能（Accessibility）**权限。
  - 若尚未授予屏幕录制权限，iOS 模拟器串流会自动平滑回退至 `xcrun simctl io screenshot` 模式，依然可用。
  - 运行 `momus doctor` 可快速检查当前权限与守护进程状态。
- **网页预览截图**：
  - 同源预览默认通过 DOM 快照直接导出高清 PNG；若页面包含 WebGL、Canvas 跨域贴图或复杂阴影，可点击预览工具栏中的 **「屏幕截取」** 获取逐像素精确截图。
