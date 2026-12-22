// Resources/web/preview.js
// Interactive same-origin Web preview viewer with industry-leading live DOM Element / Multi-Select / Area / Text Annotation.

import { AnnotationDraftDock } from './annotation-dock.js';
import { escapeHtml, fetchPreviewStatus, startPreview, stopPreview } from './api.js';
import { captureElementToPngDataUrl } from './markdown.js';
import { mountCurveLoader, syncSegmentedIndicator } from './ui.js';
import { WebAnnotator } from './web-annotator.js';

const VIEWPORT_PRESETS = {
  fluid: { label: '自适应', width: null, height: null },
  desktop: { label: '桌面 1440', width: 1440, height: 900 },
  tablet: { label: '平板 768', width: 768, height: 1024 },
  mobile: { label: '手机 390×844', width: 390, height: 844 },
};

function statusPresentation(preview) {
  if (!preview) return { label: '检查中…', tone: 'neutral' };
  if (preview.state === 'error') return { label: '启动失败', tone: 'danger' };
  if (preview.state === 'starting') return { label: '启动中…', tone: 'pending' };
  if (preview.state === 'stopped') return { label: '已休眠', tone: 'neutral' };
  if (preview.mode === 'static') return { label: '静态托管', tone: 'success' };
  if (preview.mode === 'external_url') return { label: '外部代理', tone: 'indigo' };
  return { label: '运行中', tone: 'success' };
}

export class WebPreviewViewer {
  constructor(container, { task = null, artifact, userUploads = [], onAnnotate, onFeedbackSubmitted, onToast }) {
    this.container = container;
    this.task = task;
    this.artifact = artifact;
    this.userUploads = userUploads;
    this.onAnnotate = onAnnotate;
    this.onFeedbackSubmitted = onFeedbackSubmitted;
    this.onToast = onToast;

    this.destroyed = false;
    this.preview = null;
    this.viewport = 'fluid';
    this.viewportScale = 1;
    this.logsOpen = false;
    this.pollTimer = null;
    this.currentRelativePath = '/';
    this.basePreviewPath = `/p/${encodeURIComponent(artifact.id)}/`;
    this.resizeObserver = null;

    this.render();
    this.initAnnotator();
    this.bindEvents();
    this.initPreview();
  }

  setTaskContext({ task, userUploads }) {
    if (task) this.task = task;
    if (Array.isArray(userUploads)) this.userUploads = userUploads;
    this.dock?.setTaskContext({ task: this.task, userUploads: this.userUploads });
  }

  render() {
    this.container.innerHTML = `
      <div class="viewer-shell preview-viewer">
        <div class="viewer-toolbar preview-toolbar-top">
          <div class="toolbar-group">
            <span class="preview-status-pill" data-el="status-pill" data-tone="neutral">
              <span class="status-dot"></span>
              <span data-el="status-text">检查中…</span>
            </span>

            <span class="toolbar-divider" aria-hidden="true"></span>

            <div class="segmented preview-mode-seg" data-el="mode-seg" role="group" aria-label="网页交互或批注模式">
              <button type="button" class="seg-btn active" data-web-mode="browse" data-label="交互浏览" data-tip="正常点击和操作网页（快捷键 V）">
                交互浏览
              </button>
              <button type="button" class="seg-btn" data-web-mode="annotate" data-label="元素批注" data-tip="点选 DOM 元素、拖选区域或划词批注（快捷键 A）">
                元素批注
              </button>
            </div>

            <span class="toolbar-divider" aria-hidden="true"></span>

            <div class="toolbar-cluster">
              <div class="segmented" data-el="viewport-seg" role="group" aria-label="视口预设">
                ${Object.entries(VIEWPORT_PRESETS)
                  .map(
                    ([key, meta]) =>
                      `<button type="button" class="seg-btn${key === 'fluid' ? ' active' : ''}" data-viewport="${key}" data-label="${meta.label}">${meta.label}</button>`
                  )
                  .join('')}
              </div>
              <span class="meta-chip mono tabular hidden" data-el="scale-chip">100%</span>
            </div>
          </div>

          <div class="toolbar-group">
            <div class="toolbar-cluster is-tight">
              <button type="button" class="btn btn-sm btn-ghost hidden" data-action="start-stop">启动</button>
              <button type="button" class="btn btn-sm btn-ghost" data-action="toggle-logs">日志</button>
            </div>

            <span class="toolbar-divider" aria-hidden="true"></span>

            <div class="toolbar-cluster">
              <button type="button" class="btn btn-sm btn-ghost" data-action="dom-capture" data-tip="将当前视口截成图片并在画布上画箭头/圈选">截图画图</button>
              <button type="button" class="btn btn-sm btn-secondary" data-action="display-capture" data-tip="通过浏览器屏幕截取精确像素（适合 WebGL 或跨域资源）">屏幕截取</button>
              <button type="button" class="btn btn-sm btn-primary" data-action="quick-annotate" data-tip="开启元素点选与划词批注模式（快捷键 A）">开始批注</button>
            </div>
          </div>
        </div>

        <!-- Contextual Sub-Toolbar shown when Web Annotate Mode is active -->
        <div class="wa-subbar hidden" data-el="wa-subbar">
          <div class="toolbar-group">
            <div class="segmented" data-el="subtool-seg" role="group" aria-label="网页批注工具">
              <button type="button" class="seg-btn active" data-subtool="element" data-label="点选元素 / 框选">点选元素 / 框选</button>
              <button type="button" class="seg-btn" data-subtool="text" data-label="划词批注">划词批注</button>
            </div>
            <span class="toolbar-divider" aria-hidden="true"></span>
            <div class="toolbar-cluster is-tight">
              <button type="button" class="btn btn-xs btn-ghost" data-action="toggle-freeze" aria-pressed="false" data-tip="冻结 CSS 动画、过渡和视频，方便选中动态状态（快捷键 F）">
                冻结动画
              </button>
              <button type="button" class="btn btn-xs btn-ghost active" data-action="toggle-pins" aria-pressed="true" data-tip="显示或隐藏页面上的序号标记（快捷键 H）">
                显示标记
              </button>
            </div>
          </div>
          <div class="wa-subbar-hint" data-el="wa-hint">
            单击选中元素 · 拖拽框选区域 · ⌘+点击多选 · ↑/↓ 切换父子层级 · 按住 Alt 临时点击网页
          </div>
        </div>

        <div class="preview-url-bar">
          <button type="button" class="btn btn-xs btn-ghost icon-only" data-action="reload" data-tip="刷新预览页面" aria-label="刷新预览页面">
            <svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M13.2 8a5.2 5.2 0 1 1-1.4-3.5M13.2 3.2v2.7h-2.7"/></svg>
          </button>
          <form class="preview-path-form" data-el="path-form">
            <span class="preview-path-prefix mono">/p/${escapeHtml(this.artifact.id)}</span>
            <input type="text" class="preview-path-input mono" data-el="path-input" value="/" aria-label="预览相对路径" />
          </form>
          <a class="btn btn-xs btn-ghost" data-el="open-tab" href="${this.basePreviewPath}" target="_blank" rel="noopener noreferrer">新标签打开 ↗</a>
        </div>

        <div class="preview-stage" data-el="stage">
          <div class="preview-frame-outer" data-el="frame-outer" data-viewport="fluid">
            <div class="preview-frame-shell" data-el="frame-shell">
              <iframe
                class="preview-iframe"
                data-el="iframe"
                title="${escapeHtml(this.artifact.title)}"
                sandbox="allow-same-origin allow-scripts allow-forms allow-popups allow-modals allow-downloads"
              ></iframe>
              <div class="web-ann-overlay" data-el="web-ann-overlay"></div>
            </div>
          </div>

          <div class="stage-overlay" data-el="loading-overlay">
            <div class="curve-loader-slot" data-el="curve-loader"></div>
            <div class="overlay-title" data-el="loading-title">正在准备网页预览环境…</div>
            <div class="overlay-desc" data-el="loading-desc"></div>
          </div>

          <div class="stage-overlay error-overlay hidden" data-el="error-overlay">
            <div class="overlay-icon">!</div>
            <div class="overlay-title">网页预览启动失败</div>
            <div class="overlay-desc" data-el="error-message"></div>
            <div class="overlay-actions">
              <button type="button" class="btn btn-sm btn-primary" data-action="retry-start">重新启动</button>
              <button type="button" class="btn btn-sm btn-subtle" data-action="toggle-logs">查看日志</button>
            </div>
          </div>
        </div>

        <!-- Unified Annotation Draft Queue & Submit Dock -->
        <div class="dock-slot hidden" data-el="dock-slot"></div>

        <div class="preview-logs-drawer hidden" data-el="logs-drawer">
          <div class="logs-drawer-header">
            <span class="logs-title">预览进程日志</span>
            <div class="toolbar-group">
              <button type="button" class="btn btn-xs btn-ghost" data-action="refresh-logs">刷新日志</button>
              <button type="button" class="btn btn-xs btn-ghost" data-action="toggle-logs">收起</button>
            </div>
          </div>
          <pre class="logs-body mono" data-el="logs-body">暂无日志输出</pre>
        </div>
      </div>
    `;

    this.els = {
      statusPill: this.container.querySelector('[data-el="status-pill"]'),
      statusText: this.container.querySelector('[data-el="status-text"]'),
      scaleChip: this.container.querySelector('[data-el="scale-chip"]'),
      startStopBtn: this.container.querySelector('[data-action="start-stop"]'),
      logsBtn: this.container.querySelector('[data-action="toggle-logs"]'),
      domCaptureBtn: this.container.querySelector('[data-action="dom-capture"]'),
      displayCaptureBtn: this.container.querySelector('[data-action="display-capture"]'),
      quickAnnotateBtn: this.container.querySelector('[data-action="quick-annotate"]'),
      modeSeg: this.container.querySelector('[data-el="mode-seg"]'),
      subbar: this.container.querySelector('[data-el="wa-subbar"]'),
      subtoolSeg: this.container.querySelector('[data-el="subtool-seg"]'),
      waHint: this.container.querySelector('[data-el="wa-hint"]'),
      freezeBtn: this.container.querySelector('[data-action="toggle-freeze"]'),
      pinsBtn: this.container.querySelector('[data-action="toggle-pins"]'),
      pathForm: this.container.querySelector('[data-el="path-form"]'),
      pathInput: this.container.querySelector('[data-el="path-input"]'),
      openTab: this.container.querySelector('[data-el="open-tab"]'),
      stage: this.container.querySelector('[data-el="stage"]'),
      frameOuter: this.container.querySelector('[data-el="frame-outer"]'),
      frameShell: this.container.querySelector('[data-el="frame-shell"]'),
      iframe: this.container.querySelector('[data-el="iframe"]'),
      webAnnOverlay: this.container.querySelector('[data-el="web-ann-overlay"]'),
      dockSlot: this.container.querySelector('[data-el="dock-slot"]'),
      loadingOverlay: this.container.querySelector('[data-el="loading-overlay"]'),
      loadingTitle: this.container.querySelector('[data-el="loading-title"]'),
      loadingDesc: this.container.querySelector('[data-el="loading-desc"]'),
      errorOverlay: this.container.querySelector('[data-el="error-overlay"]'),
      errorMessage: this.container.querySelector('[data-el="error-message"]'),
      logsDrawer: this.container.querySelector('[data-el="logs-drawer"]'),
      logsBody: this.container.querySelector('[data-el="logs-body"]'),
      viewportSeg: this.container.querySelector('[data-el="viewport-seg"]'),
      curveLoader: this.container.querySelector('[data-el="curve-loader"]'),
    };
    this.stopCurveLoader = mountCurveLoader(this.els.curveLoader, { size: 30, state: 'working' });
    requestAnimationFrame(() => {
      syncSegmentedIndicator(this.els.viewportSeg, '.active');
      syncSegmentedIndicator(this.els.modeSeg, '.active');
    });
  }

  initAnnotator() {
    this.dock = new AnnotationDraftDock(this.els.dockSlot, {
      task: this.task,
      artifact: this.artifact,
      annotationMode: 'web_dom',
      userUploads: this.userUploads,
      extraToggles: [
        {
          id: 'attachSnapshot',
          label: '附带视口截图',
          checked: false,
          tip: '默认仅回传精确 DOM/组件/样式/划词位置，勾选后额外附带一张带序号标记的视口截图',
        },
      ],
      getContextNote: () => this.buildContextNote(),
      beforeSubmit: async ({ items, extraState }) => {
        if (!extraState.attachSnapshot) return null;
        try {
          const snap = await this.webAnnotator.captureAnnotatedViewport(items);
          return snap || null;
        } catch {
          return null;
        }
      },
      onHighlightItem: (item) => this.webAnnotator?.highlightDraftItem(item),
      onFocusItem: (item) => this.webAnnotator?.focusDraftItem(item),
      onChange: () => this.webAnnotator?.scheduleOverlaySync(),
      onSubmitted: (res) => {
        this.webAnnotator?.scheduleOverlaySync();
        this.onFeedbackSubmitted?.(res);
      },
      onToast: (msg, tone) => this.onToast?.(msg, tone),
    });

    this.webAnnotator = new WebAnnotator({
      iframe: this.els.iframe,
      overlayEl: this.els.webAnnOverlay,
      dock: this.dock,
      getPagePath: () => {
        this.syncPathFromIframe();
        return this.currentRelativePath || '/';
      },
      getViewportInfo: () => ({
        label: VIEWPORT_PRESETS[this.viewport]?.label || '自适应',
        scale: this.viewportScale || 1,
      }),
      onModeChange: (state) => this.syncAnnotatorChrome(state),
      onToast: (msg, tone) => this.onToast?.(msg, tone),
      onNavigateToPath: (relPath) => this.loadIframePath(relPath),
    });
  }

  syncAnnotatorChrome(state) {
    const isAnnotate = state.mode === 'annotate';
    this.els.modeSeg.querySelectorAll('[data-web-mode]').forEach((btn) => {
      btn.classList.toggle('active', btn.dataset.webMode === state.mode);
    });
    syncSegmentedIndicator(this.els.modeSeg, '.active');

    this.els.subbar.classList.toggle('hidden', !isAnnotate);
    this.els.quickAnnotateBtn.textContent = isAnnotate ? '退出批注' : '开始批注';
    this.els.quickAnnotateBtn.classList.toggle('btn-primary', !isAnnotate);
    this.els.quickAnnotateBtn.classList.toggle('btn-secondary', isAnnotate);

    this.els.subtoolSeg.querySelectorAll('[data-subtool]').forEach((btn) => {
      btn.classList.toggle('active', btn.dataset.subtool === state.subTool);
    });
    if (isAnnotate) {
      requestAnimationFrame(() => syncSegmentedIndicator(this.els.subtoolSeg, '.active'));
    }

    this.els.waHint.textContent =
      state.subTool === 'text'
        ? '在网页上拖拽选中任意文字即可划词批注 · 自动记录原文上下文与所在 DOM 元素'
        : '单击选中元素 · 拖拽框选区域 · ⌘+点击多选 · ↑/↓ 切换父子层级 · 按住 Alt 临时点击网页';

    this.els.freezeBtn.classList.toggle('active', state.animationsFrozen);
    this.els.freezeBtn.setAttribute('aria-pressed', String(state.animationsFrozen));
    this.els.freezeBtn.textContent = state.animationsFrozen ? '恢复动画' : '冻结动画';

    this.els.pinsBtn.classList.toggle('active', state.pinsVisible);
    this.els.pinsBtn.setAttribute('aria-pressed', String(state.pinsVisible));
  }

  bindEvents() {
    const root = this.container.firstElementChild;
    if (!root) return;

    root.addEventListener('click', (evt) => {
      const btn = evt.target.closest('button');
      if (!btn) return;

      const webMode = btn.dataset.webMode;
      if (webMode) {
        this.webAnnotator.setMode(webMode);
        return;
      }

      const subtool = btn.dataset.subtool;
      if (subtool) {
        this.webAnnotator.setSubTool(subtool);
        return;
      }

      const vp = btn.dataset.viewport;
      if (vp && VIEWPORT_PRESETS[vp]) {
        this.setViewport(vp);
        return;
      }

      const action = btn.dataset.action;
      if (action === 'reload') {
        this.reloadIframe();
      } else if (action === 'start-stop') {
        this.toggleStartStop();
      } else if (action === 'retry-start') {
        this.startServer();
      } else if (action === 'toggle-logs') {
        this.logsOpen = !this.logsOpen;
        this.els.logsDrawer.classList.toggle('hidden', !this.logsOpen);
        this.els.logsBtn.classList.toggle('active', this.logsOpen);
        if (this.logsOpen) {
          this.refreshStatus({ autoStart: false });
        }
      } else if (action === 'refresh-logs') {
        this.refreshStatus({ autoStart: false });
      } else if (action === 'dom-capture') {
        this.captureDomSnapshot();
      } else if (action === 'display-capture') {
        this.captureViaDisplayMedia();
      } else if (action === 'quick-annotate') {
        const cur = this.webAnnotator.getState().mode;
        this.webAnnotator.setMode(cur === 'annotate' ? 'browse' : 'annotate');
      } else if (action === 'toggle-freeze') {
        this.webAnnotator.toggleAnimationFreeze();
      } else if (action === 'toggle-pins') {
        this.webAnnotator.togglePinsVisible();
      }
    });

    this.els.pathForm.addEventListener('submit', (evt) => {
      evt.preventDefault();
      let rel = this.els.pathInput.value.trim() || '/';
      if (!rel.startsWith('/')) rel = `/${rel}`;
      this.currentRelativePath = rel;
      this.loadIframePath(rel);
    });

    this.els.iframe.addEventListener('load', () => {
      if (this.destroyed) return;
      this.syncPathFromIframe();
      this.webAnnotator.attachToIframe();
    });

    if (typeof ResizeObserver !== 'undefined') {
      this.resizeObserver = new ResizeObserver(() => this.applyViewportLayout());
      this.resizeObserver.observe(this.els.stage);
    }
  }

  /**
   * Public hook called by MomusApp when user clicks a submitted web annotation in the Feedback Panel.
   */
  focusAnnotation(ann) {
    this.webAnnotator?.focusSubmittedAnnotation(ann);
  }

  async initPreview() {
    await this.refreshStatus({ autoStart: true });
  }

  async refreshStatus({ autoStart = false } = {}) {
    if (this.destroyed) return;
    try {
      const resp = await fetchPreviewStatus(this.artifact.id);
      if (this.destroyed) return;
      const preview = resp.preview || resp;
      this.applyPreviewInfo(preview);

      if (preview.state === 'stopped' && autoStart) {
        await this.startServer();
      } else if (preview.state === 'starting') {
        this.schedulePoll();
      } else if (preview.state === 'ready') {
        this.clearPoll();
        if (!this.els.iframe.getAttribute('src')) {
          this.loadIframePath(this.currentRelativePath);
        }
      }
    } catch (err) {
      if (this.destroyed) return;
      this.showError(err.message || '无法查询预览状态');
    }
  }

  async startServer() {
    if (this.destroyed) return;
    this.clearPoll();
    this.els.errorOverlay.classList.add('hidden');
    this.els.loadingOverlay.classList.remove('hidden');
    this.els.loadingTitle.textContent = '正在按需启动预览服务…';
    this.els.loadingDesc.textContent =
      this.artifact.metadata?.startCommand || this.artifact.metadata?.sourceDir || this.artifact.metadata?.targetUrl || '';
    this.setStatusPill('启动中…', 'pending');

    try {
      const resp = await startPreview(this.artifact.id);
      if (this.destroyed) return;
      const preview = resp.preview || resp;
      this.applyPreviewInfo(preview);
      if (preview.state === 'ready') {
        this.loadIframePath(this.currentRelativePath);
      } else if (preview.state === 'starting') {
        this.schedulePoll();
      }
    } catch (err) {
      if (this.destroyed) return;
      this.showError(err.message || '启动预览服务失败');
    }
  }

  async stopServer() {
    if (this.destroyed) return;
    this.clearPoll();
    try {
      const resp = await stopPreview(this.artifact.id);
      if (this.destroyed) return;
      const preview = resp.preview || resp;
      this.applyPreviewInfo(preview);
      this.els.iframe.removeAttribute('src');
      this.els.loadingOverlay.classList.remove('hidden');
      this.els.loadingTitle.textContent = '预览服务已休眠以释放内存';
      this.els.loadingDesc.textContent = '点击右上角「启动」可随时重新唤醒';
      this.onToast?.('预览进程已停止', 'info');
    } catch (err) {
      this.onToast?.(err.message || '停止服务失败', 'error');
    }
  }

  async toggleStartStop() {
    if (!this.preview) return;
    if (this.preview.state === 'ready' || this.preview.state === 'starting') {
      await this.stopServer();
    } else {
      await this.startServer();
    }
  }

  applyPreviewInfo(preview) {
    this.preview = preview;
    if (preview.previewPath) {
      this.basePreviewPath = preview.previewPath.endsWith('/')
        ? preview.previewPath
        : `${preview.previewPath}/`;
    }
    const { label, tone } = statusPresentation(preview);
    this.setStatusPill(label, tone);

    const isProcess = preview.mode === 'process';
    this.els.startStopBtn.classList.toggle('hidden', !isProcess);
    if (isProcess) {
      const running = preview.state === 'ready' || preview.state === 'starting';
      this.els.startStopBtn.textContent = running ? '停止' : '启动';
    }

    if (Array.isArray(preview.recentLogs) && preview.recentLogs.length > 0) {
      this.els.logsBody.textContent = preview.recentLogs.join('\n');
      this.els.logsBody.scrollTop = this.els.logsBody.scrollHeight;
    } else {
      this.els.logsBody.textContent =
        preview.mode === 'static'
          ? '静态托管模式：由 MomusDaemon 直接流式提供文件，无额外子进程日志。'
          : '暂无日志输出';
    }

    if (preview.state === 'ready') {
      this.els.loadingOverlay.classList.add('hidden');
      this.els.errorOverlay.classList.add('hidden');
    } else if (preview.state === 'starting') {
      this.els.errorOverlay.classList.add('hidden');
      this.els.loadingOverlay.classList.remove('hidden');
      this.els.loadingTitle.textContent = '正在启动预览服务…';
      this.els.loadingDesc.textContent = preview.upstreamUrl || this.artifact.metadata?.startCommand || '';
    } else if (preview.state === 'error') {
      this.showError(preview.errorMessage || '预览进程异常退出，请查看日志。');
    }
  }

  setStatusPill(label, tone) {
    this.els.statusPill.dataset.tone = tone;
    this.els.statusText.textContent = label;
  }

  showError(message) {
    this.clearPoll();
    this.els.loadingOverlay.classList.add('hidden');
    this.els.errorMessage.textContent = message;
    this.els.errorOverlay.classList.remove('hidden');
    this.setStatusPill('启动失败', 'danger');
  }

  schedulePoll() {
    this.clearPoll();
    this.pollTimer = setTimeout(() => this.refreshStatus({ autoStart: false }), 900);
  }

  clearPoll() {
    if (this.pollTimer) {
      clearTimeout(this.pollTimer);
      this.pollTimer = null;
    }
  }

  fullUrlForRelative(relPath) {
    const cleanRel = (relPath || '/').replace(/^\/+/, '');
    return `${this.basePreviewPath}${cleanRel}`;
  }

  loadIframePath(relPath) {
    const url = this.fullUrlForRelative(relPath);
    this.els.pathInput.value = relPath.startsWith('/') ? relPath : `/${relPath}`;
    this.els.openTab.href = url;
    this.els.iframe.src = url;
  }

  reloadIframe() {
    try {
      if (this.els.iframe.contentWindow) {
        this.els.iframe.contentWindow.location.reload();
        return;
      }
    } catch {
      // fall through
    }
    this.loadIframePath(this.currentRelativePath);
  }

  syncPathFromIframe() {
    try {
      const loc = this.els.iframe.contentWindow?.location;
      if (!loc || loc.href === 'about:blank') return;
      const prefixNoSlash = this.basePreviewPath.replace(/\/$/, '');
      let pathname = loc.pathname || '/';
      if (pathname.startsWith(prefixNoSlash)) {
        pathname = pathname.slice(prefixNoSlash.length) || '/';
      }
      const fullRel = `${pathname}${loc.search || ''}${loc.hash || ''}`;
      this.currentRelativePath = fullRel;
      this.els.pathInput.value = fullRel;
      this.els.openTab.href = this.fullUrlForRelative(fullRel);
    } catch {
      // ignore if cross-origin navigation occurred inside iframe
    }
  }

  setViewport(key) {
    this.viewport = key;
    this.container.querySelectorAll('[data-viewport]').forEach((el) => {
      if (el.tagName === 'BUTTON') {
        el.classList.toggle('active', el.dataset.viewport === key);
      }
    });
    this.els.frameOuter.dataset.viewport = key;
    syncSegmentedIndicator(this.els.viewportSeg, '.active');
    this.applyViewportLayout();
  }

  applyViewportLayout() {
    const preset = VIEWPORT_PRESETS[this.viewport];
    const shell = this.els.frameShell;
    const outer = this.els.frameOuter;
    if (!preset || !preset.width) {
      this.viewportScale = 1;
      shell.style.width = '100%';
      shell.style.height = '100%';
      shell.style.transform = '';
      outer.style.width = '100%';
      outer.style.height = '100%';
      this.els.scaleChip.classList.add('hidden');
      this.webAnnotator?.scheduleOverlaySync();
      return;
    }

    const availW = Math.max(240, this.els.stage.clientWidth - 48);
    const availH = Math.max(240, this.els.stage.clientHeight - 48);
    const scale = Math.min(1, availW / preset.width, availH / preset.height);
    this.viewportScale = scale;

    shell.style.width = `${preset.width}px`;
    shell.style.height = `${preset.height}px`;
    shell.style.transform = scale < 0.999 ? `scale(${scale})` : '';
    shell.style.transformOrigin = 'top left';

    outer.style.width = `${Math.round(preset.width * scale)}px`;
    outer.style.height = `${Math.round(preset.height * scale)}px`;

    this.els.scaleChip.textContent = `${Math.round(scale * 100)}%`;
    this.els.scaleChip.classList.remove('hidden');
    this.webAnnotator?.scheduleOverlaySync();
  }

  buildContextNote() {
    this.syncPathFromIframe();
    const presetLabel = VIEWPORT_PRESETS[this.viewport]?.label || '自适应';
    const w = this.els.iframe.contentWindow?.innerWidth || Math.round(this.els.iframe.clientWidth);
    const h = this.els.iframe.contentWindow?.innerHeight || Math.round(this.els.iframe.clientHeight);
    return `页面路径 ${this.currentRelativePath || '/'} · 视口 ${w}×${h}（${presetLabel}）`;
  }

  async captureDomSnapshot() {
    const btn = this.els.domCaptureBtn;
    const orig = btn.textContent;
    btn.disabled = true;
    btn.textContent = '截图中…';
    try {
      this.syncPathFromIframe();
      const doc = this.els.iframe.contentDocument;
      const win = this.els.iframe.contentWindow;
      if (!doc || !win || !doc.documentElement) {
        throw new Error('当前预览页面受跨域策略限制，无法直接采集 DOM');
      }

      const preset = VIEWPORT_PRESETS[this.viewport];
      const w = preset?.width || Math.max(320, Math.round(this.els.iframe.clientWidth));
      const h = preset?.height || Math.max(240, Math.round(this.els.iframe.clientHeight));

      const dataUrl = await captureElementToPngDataUrl(doc.documentElement, {
        ownerWindow: win,
        width: w,
        height: h,
        scrollX: win.scrollX || 0,
        scrollY: win.scrollY || 0,
      });

      this.onAnnotate?.({
        imageDataUrl: dataUrl,
        artifact: this.artifact,
        contextNote: this.buildContextNote(),
      });
    } catch (err) {
      this.onToast?.(
        `${err.message || 'DOM 截图失败'} — 可点击「屏幕截取」获取精确画面`,
        'error'
      );
    } finally {
      btn.disabled = false;
      btn.textContent = orig;
    }
  }

  async captureViaDisplayMedia() {
    if (!navigator.mediaDevices || typeof navigator.mediaDevices.getDisplayMedia !== 'function') {
      this.onToast?.('当前浏览器环境不支持屏幕截取（需 localhost 或 HTTPS）', 'error');
      return;
    }

    const btn = this.els.displayCaptureBtn;
    const orig = btn.textContent;
    btn.disabled = true;
    btn.textContent = '等待授权…';

    let stream = null;
    try {
      this.syncPathFromIframe();
      stream = await navigator.mediaDevices.getDisplayMedia({
        video: { cursor: 'never' },
        audio: false,
        preferCurrentTab: true,
      });

      const video = document.createElement('video');
      video.srcObject = stream;
      video.muted = true;
      await video.play();

      await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));

      const vw = video.videoWidth;
      const vh = video.videoHeight;
      if (!vw || !vh) {
        throw new Error('未能获取到有效屏幕画面');
      }

      const track = stream.getVideoTracks()[0];
      const settings = track?.getSettings?.() || {};
      const iframeRect = this.els.iframe.getBoundingClientRect();

      const canvas = document.createElement('canvas');
      const ctx = canvas.getContext('2d');

      const isCurrentTab =
        settings.displaySurface === 'browser' &&
        Math.abs(vw / Math.max(1, window.innerWidth) - vh / Math.max(1, window.innerHeight)) < 0.25 &&
        iframeRect.width > 40 &&
        iframeRect.height > 40;

      if (isCurrentTab) {
        const scaleX = vw / window.innerWidth;
        const scaleY = vh / window.innerHeight;
        const sx = Math.max(0, Math.round(iframeRect.left * scaleX));
        const sy = Math.max(0, Math.round(iframeRect.top * scaleY));
        const sw = Math.min(vw - sx, Math.round(iframeRect.width * scaleX));
        const sh = Math.min(vh - sy, Math.round(iframeRect.height * scaleY));
        canvas.width = Math.max(1, sw);
        canvas.height = Math.max(1, sh);
        ctx.drawImage(video, sx, sy, sw, sh, 0, 0, canvas.width, canvas.height);
      } else {
        canvas.width = vw;
        canvas.height = vh;
        ctx.drawImage(video, 0, 0, vw, vh);
      }

      const dataUrl = canvas.toDataURL('image/png');
      this.onAnnotate?.({
        imageDataUrl: dataUrl,
        artifact: this.artifact,
        contextNote: this.buildContextNote(),
      });
    } catch (err) {
      if (err && err.name !== 'NotAllowedError' && err.name !== 'AbortError') {
        this.onToast?.(err.message || '屏幕截取失败', 'error');
      }
    } finally {
      if (stream) {
        stream.getTracks().forEach((t) => t.stop());
      }
      btn.disabled = false;
      btn.textContent = orig;
    }
  }

  destroy() {
    this.destroyed = true;
    this.webAnnotator?.destroy();
    this.stopCurveLoader?.();
    this.clearPoll();
    if (this.resizeObserver) {
      this.resizeObserver.disconnect();
      this.resizeObserver = null;
    }
    if (this.els?.iframe) {
      this.els.iframe.src = 'about:blank';
    }
  }
}
