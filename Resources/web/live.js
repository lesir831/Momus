// Resources/web/live.js
// Real-time interactive viewer for iOS Simulator and macOS App targets over /ws/live/:artifactId.

import { escapeHtml, liveSnapshotUrl, withTokenQuery } from './api.js';
import { mountCurveLoader, syncSegmentedIndicator } from './ui.js';

const QUALITY_PRESETS = {
  smooth: { label: '流畅 15fps', fps: 15, maxWidth: 1280, jpegQuality: 0.72 },
  hd: { label: '高清 10fps', fps: 10, maxWidth: 1920, jpegQuality: 0.88 },
};

const SIM_ACTIONS = [
  { action: 'home', label: 'Home' },
  { action: 'shake', label: '摇一摇' },
  { action: 'rotate_left', label: '左旋' },
  { action: 'rotate_right', label: '右旋' },
  { action: 'appearance_dark', label: '深色' },
  { action: 'appearance_light', label: '浅色' },
  { action: 'lock', label: '锁屏' },
];

const CAPTURE_MODE_LABELS = {
  sck: 'ScreenCaptureKit',
  simctl: 'simctl 兜底',
  cgwindow: 'CGWindow',
};

function collectModifiers(evt) {
  const mods = [];
  if (evt.metaKey) mods.push('meta');
  if (evt.ctrlKey) mods.push('ctrl');
  if (evt.altKey) mods.push('alt');
  if (evt.shiftKey) mods.push('shift');
  return mods;
}

export class LiveViewer {
  constructor(container, { artifact, onAnnotate, onToast }) {
    this.container = container;
    this.artifact = artifact;
    this.onAnnotate = onAnnotate;
    this.onToast = onToast;

    this.ws = null;
    this.destroyed = false;
    this.paused = false;
    this.qualityKey = 'smooth';
    this.reconnectTimer = null;
    this.reconnectAttempts = 0;

    // Low-memory single-slot frame pipeline
    this.decoding = false;
    this.pendingFrame = null;
    this.frameWidth = 0;
    this.frameHeight = 0;
    this.lastMeta = null;
    this.captureMode = '';

    // FPS tracking
    this.frameTimestamps = [];
    this.fpsTimer = null;

    // Interaction state
    this.isPointerDown = false;
    this.activeButton = 'left';
    this.lastMoveSentAt = 0;
    this.lastWheelSentAt = 0;
    this.stageFocused = false;

    // Pending WS snapshot callbacks keyed by requestId
    this.pendingSnapshots = new Map();

    // Bound window handlers for cleanup
    this._onWindowMouseUp = (e) => this.handleWindowMouseUp(e);
    this._onKeyDown = (e) => this.handleKeyEvent('keydown', e);
    this._onKeyUp = (e) => this.handleKeyEvent('keyup', e);

    this.render();
    this.bindEvents();
    this.connect();
    this.fpsTimer = setInterval(() => this.updateFpsDisplay(), 500);
  }

  render() {
    const isSim = this.artifact.kind === 'ios_simulator';
    const meta = this.artifact.metadata || {};
    const targetSubtitle = isSim
      ? meta.simulatorName || meta.simulatorUdid || this.artifact.title
      : meta.windowTitle || meta.appName || meta.bundleId || this.artifact.title;

    this.container.innerHTML = `
      <div class="viewer-shell live-viewer">
        <div class="viewer-toolbar">
          <div class="toolbar-group">
            <span class="live-conn-pill" data-el="conn-pill" data-state="connecting">
              <span class="status-dot"></span>
              <span data-el="conn-text">连接中…</span>
            </span>
            <span class="toolbar-divider" aria-hidden="true"></span>
            <div class="toolbar-cluster">
              <span class="meta-chip mono tabular" data-el="metrics-chip">-- × -- · 0.0 fps</span>
              <span class="meta-chip subtle" data-el="mode-chip" data-tip="${escapeHtml(targetSubtitle)}">${escapeHtml(
                isSim ? 'iOS 模拟器' : 'macOS 应用'
              )}</span>
            </div>
          </div>
          <div class="toolbar-group">
            <div class="segmented" data-el="quality-seg" role="group" aria-label="画质模式">
              <button type="button" class="seg-btn active" data-action="quality" data-quality="smooth" data-label="流畅 15fps">流畅 15fps</button>
              <button type="button" class="seg-btn" data-action="quality" data-quality="hd" data-label="高清 10fps">高清 10fps</button>
            </div>
            <span class="toolbar-divider" aria-hidden="true"></span>
            <div class="toolbar-cluster is-tight">
              <button type="button" class="btn btn-sm btn-ghost" data-action="toggle-pause" data-tip="暂停或恢复实时画面">暂停</button>
              <button type="button" class="btn btn-sm btn-ghost" data-action="reconnect" data-tip="重新连接采集进程">重连</button>
            </div>
            <span class="toolbar-divider" aria-hidden="true"></span>
            <button type="button" class="btn btn-sm btn-primary" data-action="snapshot">截图并批注</button>
          </div>
        </div>

        ${
          isSim
            ? `<div class="sim-bar" role="toolbar" aria-label="模拟器硬件控制">
                <span class="sim-bar-label">模拟器操作</span>
                ${SIM_ACTIONS.map(
                  (item) =>
                    `<button type="button" class="btn btn-xs btn-subtle" data-sim-action="${item.action}">${item.label}</button>`
                ).join('')}
              </div>`
            : ''
        }

        <div class="live-stage" data-el="stage" tabindex="0" aria-label="远程实时交互画面">
          <div class="live-canvas-wrap" data-el="canvas-wrap">
            <canvas class="live-canvas" data-el="canvas"></canvas>
            <div class="live-focus-hint" data-el="focus-hint">点击画面即可远程操作 · 聚焦后支持键盘输入</div>
          </div>

          <div class="stage-overlay" data-el="loading-overlay">
            <div class="curve-loader-slot" data-el="curve-loader"></div>
            <div class="overlay-title" data-el="loading-title">正在按需唤醒采集进程…</div>
            <div class="overlay-desc">${escapeHtml(targetSubtitle)}</div>
          </div>

          <div class="stage-overlay error-overlay hidden" data-el="error-overlay">
            <div class="overlay-icon">!</div>
            <div class="overlay-title">无法获取实时画面</div>
            <div class="overlay-desc" data-el="error-message"></div>
            <div class="overlay-actions">
              <button type="button" class="btn btn-sm btn-primary" data-action="reconnect">重试连接</button>
              <button type="button" class="btn btn-sm btn-subtle" data-action="retarget">重新定位窗口</button>
            </div>
          </div>
        </div>

        <form class="live-ime-bar" data-el="ime-form" autocomplete="off">
          <span class="ime-label">文本 / 中文输入</span>
          <input
            type="text"
            class="ime-input"
            data-el="ime-input"
            placeholder="输入中文或任意文本后按 Enter 发送至目标应用…"
          />
          <button type="submit" class="btn btn-sm btn-subtle">发送文本</button>
        </form>
      </div>
    `;

    this.els = {
      connPill: this.container.querySelector('[data-el="conn-pill"]'),
      connText: this.container.querySelector('[data-el="conn-text"]'),
      metricsChip: this.container.querySelector('[data-el="metrics-chip"]'),
      modeChip: this.container.querySelector('[data-el="mode-chip"]'),
      stage: this.container.querySelector('[data-el="stage"]'),
      canvasWrap: this.container.querySelector('[data-el="canvas-wrap"]'),
      canvas: this.container.querySelector('[data-el="canvas"]'),
      focusHint: this.container.querySelector('[data-el="focus-hint"]'),
      loadingOverlay: this.container.querySelector('[data-el="loading-overlay"]'),
      loadingTitle: this.container.querySelector('[data-el="loading-title"]'),
      errorOverlay: this.container.querySelector('[data-el="error-overlay"]'),
      errorMessage: this.container.querySelector('[data-el="error-message"]'),
      imeForm: this.container.querySelector('[data-el="ime-form"]'),
      imeInput: this.container.querySelector('[data-el="ime-input"]'),
      pauseBtn: this.container.querySelector('[data-action="toggle-pause"]'),
      snapshotBtn: this.container.querySelector('[data-action="snapshot"]'),
      qualitySeg: this.container.querySelector('[data-el="quality-seg"]'),
      curveLoader: this.container.querySelector('[data-el="curve-loader"]'),
    };
    this.ctx = this.els.canvas.getContext('2d', { alpha: false });
    this.stopCurveLoader = mountCurveLoader(this.els.curveLoader, { size: 30, state: 'working' });
    requestAnimationFrame(() => syncSegmentedIndicator(this.els.qualitySeg, '.active'));
  }

  bindEvents() {
    const root = this.container.firstElementChild;
    if (!root) return;

    // Toolbar buttons
    root.addEventListener('click', (evt) => {
      const btn = evt.target.closest('button');
      if (!btn) return;

      const simAction = btn.dataset.simAction;
      if (simAction) {
        this.sendCommand({ type: 'sim_action', action: simAction });
        this.onToast?.(`已发送模拟器指令：${btn.textContent.trim()}`, 'info');
        return;
      }

      const action = btn.dataset.action;
      if (action === 'quality') {
        const key = btn.dataset.quality;
        if (QUALITY_PRESETS[key]) {
          this.qualityKey = key;
          root.querySelectorAll('[data-action="quality"]').forEach((el) => {
            el.classList.toggle('active', el.dataset.quality === key);
          });
          syncSegmentedIndicator(this.els.qualitySeg, '.active');
          const preset = QUALITY_PRESETS[key];
          this.sendCommand({
            type: 'quality',
            fps: preset.fps,
            maxWidth: preset.maxWidth,
            jpegQuality: preset.jpegQuality,
          });
          this.onToast?.(`已切换画质：${preset.label}`, 'info');
        }
      } else if (action === 'toggle-pause') {
        this.paused = !this.paused;
        this.els.pauseBtn.textContent = this.paused ? '继续' : '暂停';
        this.els.pauseBtn.classList.toggle('active', this.paused);
        if (this.paused) {
          this.setConnectionState('paused', '已暂停');
        } else {
          if (this.ws && this.ws.readyState === WebSocket.OPEN) {
            this.setConnectionState('live', '实时串流');
          } else {
            this.reconnect();
          }
        }
      } else if (action === 'reconnect') {
        this.reconnect();
      } else if (action === 'retarget') {
        this.hideError();
        if (this.ws && this.ws.readyState === WebSocket.OPEN) {
          this.sendCommand({ type: 'retarget' });
          this.onToast?.('正在重新定位目标窗口…', 'info');
        } else {
          this.reconnect();
        }
      } else if (action === 'snapshot') {
        this.captureAndAnnotate();
      }
    });

    // Canvas mouse & scroll interaction
    const canvas = this.els.canvas;

    canvas.addEventListener('mousedown', (evt) => {
      if (evt.button !== 0 && evt.button !== 2) return;
      evt.preventDefault();
      this.els.stage.focus({ preventScroll: true });
      const pt = this.normalizedPoint(evt);
      if (!pt) return;
      const button = evt.button === 2 ? 'right' : 'left';
      this.isPointerDown = true;
      this.activeButton = button;
      this.sendCommand({ type: 'mousedown', x: pt.x, y: pt.y, button });
    });

    canvas.addEventListener('mousemove', (evt) => {
      const now = performance.now();
      const minInterval = this.isPointerDown ? 20 : 33; // ~50Hz drag, ~30Hz hover
      if (now - this.lastMoveSentAt < minInterval) return;
      const pt = this.normalizedPoint(evt);
      if (!pt) return;
      this.lastMoveSentAt = now;
      const cmd = { type: 'mousemove', x: pt.x, y: pt.y };
      if (this.isPointerDown) {
        cmd.button = this.activeButton;
      }
      this.sendCommand(cmd);
    });

    canvas.addEventListener('mouseup', (evt) => {
      if (!this.isPointerDown) return;
      evt.preventDefault();
      const pt = this.normalizedPoint(evt);
      const button = evt.button === 2 ? 'right' : this.activeButton;
      this.isPointerDown = false;
      if (pt) {
        this.sendCommand({ type: 'mouseup', x: pt.x, y: pt.y, button });
      }
    });

    canvas.addEventListener('dblclick', (evt) => {
      evt.preventDefault();
      const pt = this.normalizedPoint(evt);
      if (!pt) return;
      this.sendCommand({ type: 'dblclick', x: pt.x, y: pt.y, button: 'left' });
    });

    canvas.addEventListener('contextmenu', (evt) => {
      evt.preventDefault();
      const pt = this.normalizedPoint(evt);
      if (!pt) return;
      this.sendCommand({ type: 'rightclick', x: pt.x, y: pt.y, button: 'right' });
    });

    canvas.addEventListener(
      'wheel',
      (evt) => {
        evt.preventDefault();
        const now = performance.now();
        if (now - this.lastWheelSentAt < 25) return;
        const pt = this.normalizedPoint(evt);
        if (!pt) return;
        this.lastWheelSentAt = now;
        this.sendCommand({
          type: 'wheel',
          x: pt.x,
          y: pt.y,
          deltaX: Math.round(evt.deltaX),
          deltaY: Math.round(evt.deltaY),
        });
      },
      { passive: false }
    );

    // Stage focus for keyboard forwarding
    this.els.stage.addEventListener('focus', () => {
      this.stageFocused = true;
      this.els.stage.classList.add('focused');
    });
    this.els.stage.addEventListener('blur', () => {
      this.stageFocused = false;
      this.els.stage.classList.remove('focused');
    });

    window.addEventListener('mouseup', this._onWindowMouseUp);
    window.addEventListener('keydown', this._onKeyDown);
    window.addEventListener('keyup', this._onKeyUp);

    // IME / Chinese Text Input Bar
    this.els.imeForm.addEventListener('submit', (evt) => {
      evt.preventDefault();
      const text = this.els.imeInput.value;
      if (!text) return;
      if (this.sendCommand({ type: 'text', text })) {
        this.els.imeInput.value = '';
        this.onToast?.('已发送文本到目标应用', 'info');
      }
    });

    this.els.imeInput.addEventListener('keydown', (evt) => {
      // Prevent stage keyboard handler from intercepting while typing IME text
      evt.stopPropagation();
    });
    this.els.imeInput.addEventListener('keyup', (evt) => {
      evt.stopPropagation();
    });
  }

  handleWindowMouseUp(evt) {
    if (!this.isPointerDown) return;
    const pt = this.normalizedPoint(evt);
    this.isPointerDown = false;
    if (pt) {
      this.sendCommand({ type: 'mouseup', x: pt.x, y: pt.y, button: this.activeButton });
    }
  }

  handleKeyEvent(type, evt) {
    if (!this.stageFocused || this.destroyed) return;
    if (evt.isComposing) return;
    const active = document.activeElement;
    if (active && (active.tagName === 'INPUT' || active.tagName === 'TEXTAREA' || active.isContentEditable)) {
      return;
    }
    // Keep browser reload / devtools shortcuts intact
    if ((evt.metaKey || evt.ctrlKey) && (evt.key === 'r' || evt.key === 'R')) return;
    evt.preventDefault();
    this.sendCommand({
      type,
      code: evt.code,
      key: evt.key,
      modifiers: collectModifiers(evt),
    });
  }

  normalizedPoint(evt) {
    const rect = this.els.canvas.getBoundingClientRect();
    if (!rect || rect.width <= 0 || rect.height <= 0) return null;
    const x = Math.min(1, Math.max(0, (evt.clientX - rect.left) / rect.width));
    const y = Math.min(1, Math.max(0, (evt.clientY - rect.top) / rect.height));
    return { x: Number(x.toFixed(4)), y: Number(y.toFixed(4)) };
  }

  connect() {
    if (this.destroyed) return;
    this.clearReconnect();
    this.closeSocket();

    const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const path = withTokenQuery(`/ws/live/${encodeURIComponent(this.artifact.id)}`);
    const url = `${proto}//${window.location.host}${path}`;

    this.setConnectionState('connecting', '连接中…');
    if (this.frameWidth === 0) {
      this.els.loadingOverlay.classList.remove('hidden');
    }

    const ws = new WebSocket(url);
    ws.binaryType = 'arraybuffer';
    this.ws = ws;

    ws.onopen = () => {
      if (this.destroyed || this.ws !== ws) return;
      this.reconnectAttempts = 0;
      this.hideError();
      this.setConnectionState(this.paused ? 'paused' : 'live', this.paused ? '已暂停' : '实时串流');
      const preset = QUALITY_PRESETS[this.qualityKey];
      if (preset) {
        this.sendCommand({
          type: 'quality',
          fps: preset.fps,
          maxWidth: preset.maxWidth,
          jpegQuality: preset.jpegQuality,
        });
      }
    };

    ws.onmessage = (evt) => {
      if (this.destroyed || this.ws !== ws) return;
      if (evt.data instanceof ArrayBuffer) {
        this.handleBinaryFrame(evt.data);
      } else if (typeof evt.data === 'string') {
        this.handleTextMessage(evt.data);
      }
    };

    ws.onerror = () => {
      if (this.destroyed || this.ws !== ws) return;
      this.setConnectionState('error', '连接异常');
    };

    ws.onclose = () => {
      if (this.destroyed || this.ws !== ws) return;
      this.ws = null;
      this.setConnectionState('reconnecting', '断开重连中…');
      const delay = Math.min(1000 * Math.pow(1.6, this.reconnectAttempts), 8000);
      this.reconnectAttempts += 1;
      this.reconnectTimer = setTimeout(() => this.connect(), delay);
    };
  }

  reconnect() {
    this.paused = false;
    this.els.pauseBtn.textContent = '暂停';
    this.els.pauseBtn.classList.remove('active');
    this.hideError();
    this.reconnectAttempts = 0;
    this.connect();
  }

  closeSocket() {
    if (this.ws) {
      try {
        this.ws.onopen = null;
        this.ws.onmessage = null;
        this.ws.onerror = null;
        this.ws.onclose = null;
        this.ws.close();
      } catch {
        // ignore close errors
      }
      this.ws = null;
    }
  }

  clearReconnect() {
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
  }

  sendCommand(cmd) {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) {
      return false;
    }
    try {
      this.ws.send(JSON.stringify(cmd));
      return true;
    } catch {
      return false;
    }
  }

  handleBinaryFrame(buffer) {
    if (this.paused) return;
    if (buffer.byteLength < 8) return;

    const view = new DataView(buffer);
    const metaLen = view.getUint32(0, false); // Big-endian UInt32
    if (4 + metaLen >= buffer.byteLength) return;

    let meta = null;
    try {
      const metaBytes = new Uint8Array(buffer, 4, metaLen);
      const metaText = new TextDecoder('utf-8').decode(metaBytes);
      meta = JSON.parse(metaText);
    } catch {
      meta = null;
    }

    const jpegView = new Uint8Array(buffer, 4 + metaLen);
    const blob = new Blob([jpegView], { type: 'image/jpeg' });

    if (this.decoding) {
      // Drop stale queued frame to keep latency and browser RAM bounded
      this.pendingFrame = { blob, meta };
      return;
    }
    this.decodeAndDraw(blob, meta);
  }

  async decodeAndDraw(blob, meta) {
    this.decoding = true;
    let bitmap = null;
    try {
      bitmap = await createImageBitmap(blob);
      if (this.destroyed) {
        bitmap.close();
        return;
      }

      const w = bitmap.width || meta?.width || this.frameWidth || 1;
      const h = bitmap.height || meta?.height || this.frameHeight || 1;
      if (this.els.canvas.width !== w || this.els.canvas.height !== h) {
        this.els.canvas.width = w;
        this.els.canvas.height = h;
        this.frameWidth = w;
        this.frameHeight = h;
      }

      this.ctx.drawImage(bitmap, 0, 0, w, h);
      bitmap.close();
      bitmap = null;

      if (meta) {
        this.lastMeta = meta;
        if (meta.captureMode && meta.captureMode !== this.captureMode) {
          this.captureMode = meta.captureMode;
          this.updateModeBadge();
        }
      }

      this.els.loadingOverlay.classList.add('hidden');
      this.hideError();

      const now = performance.now();
      this.frameTimestamps.push(now);
      if (this.frameTimestamps.length > 45) {
        this.frameTimestamps.shift();
      }
    } catch {
      if (bitmap) {
        try {
          bitmap.close();
        } catch {
          // ignore
        }
      }
    } finally {
      this.decoding = false;
      if (this.pendingFrame && !this.destroyed && !this.paused) {
        const next = this.pendingFrame;
        this.pendingFrame = null;
        this.decodeAndDraw(next.blob, next.meta);
      }
    }
  }

  handleTextMessage(rawText) {
    let msg = null;
    try {
      msg = JSON.parse(rawText);
    } catch {
      return;
    }
    if (!msg || typeof msg !== 'object') return;

    if (msg.type === 'status') {
      if (msg.captureMode) {
        this.captureMode = msg.captureMode;
        this.updateModeBadge();
      }
      if (msg.message) {
        this.els.loadingTitle.textContent = msg.message;
      }
      if (!this.paused) {
        this.setConnectionState('live', msg.state === 'starting' ? '启动采集…' : '实时串流');
      }
    } else if (msg.type === 'error') {
      const text = msg.message || msg.error || '采集进程返回未知错误，请检查录屏权限或目标窗口状态。';
      this.showError(text);
    } else if (msg.type === 'snapshot') {
      const reqId = msg.requestId;
      const resolver = reqId ? this.pendingSnapshots.get(reqId) : null;
      if (resolver) {
        this.pendingSnapshots.delete(reqId);
        resolver(msg);
      } else if (this.pendingSnapshots.size === 1) {
        // Fallback when backend omits requestId
        const [firstKey, firstResolver] = this.pendingSnapshots.entries().next().value;
        this.pendingSnapshots.delete(firstKey);
        firstResolver(msg);
      }
    }
  }

  updateModeBadge() {
    const isSim = this.artifact.kind === 'ios_simulator';
    const base = isSim ? 'iOS 模拟器' : 'macOS 应用';
    const modeLabel = CAPTURE_MODE_LABELS[this.captureMode] || this.captureMode;
    this.els.modeChip.textContent = modeLabel ? `${base} · ${modeLabel}` : base;
  }

  updateFpsDisplay() {
    if (this.destroyed) return;
    const cutoff = performance.now() - 1500;
    while (this.frameTimestamps.length > 0 && this.frameTimestamps[0] < cutoff) {
      this.frameTimestamps.shift();
    }
    const fps = this.paused ? 0 : this.frameTimestamps.length / 1.5;
    const dim = this.frameWidth > 0 ? `${this.frameWidth}×${this.frameHeight}` : '-- × --';
    this.els.metricsChip.textContent = `${dim} · ${fps.toFixed(1)} fps`;
  }

  setConnectionState(state, text) {
    if (!this.els.connPill) return;
    this.els.connPill.dataset.state = state;
    this.els.connText.textContent = text;
  }

  showError(message) {
    this.els.loadingOverlay.classList.add('hidden');
    this.els.errorMessage.textContent = message;
    this.els.errorOverlay.classList.remove('hidden');
    this.setConnectionState('error', '采集异常');
  }

  hideError() {
    this.els.errorOverlay.classList.add('hidden');
  }

  buildContextNote() {
    const isSim = this.artifact.kind === 'ios_simulator';
    const prefix = isSim ? 'iOS 模拟器' : 'macOS 应用';
    const detail =
      this.lastMeta?.windowTitle ||
      this.lastMeta?.appName ||
      this.artifact.metadata?.simulatorName ||
      this.artifact.metadata?.windowTitle ||
      this.artifact.title;
    const dim = this.frameWidth > 0 ? ` (${this.frameWidth}×${this.frameHeight})` : '';
    return `${prefix} · ${detail}${dim}`;
  }

  async captureAndAnnotate() {
    if (this.destroyed) return;
    const btn = this.els.snapshotBtn;
    const origText = btn.textContent;
    btn.disabled = true;
    btn.textContent = '截图中…';

    try {
      let dataUrl = null;

      // 1. Prefer crisp lossless PNG via WebSocket snapshot command
      if (this.ws && this.ws.readyState === WebSocket.OPEN) {
        dataUrl = await this.requestWsSnapshot(2200);
      }

      // 2. Fallback to HTTP snapshot endpoint if canvas has no frame yet
      if (!dataUrl && this.frameWidth === 0) {
        dataUrl = await this.fetchHttpSnapshot();
      }

      // 3. Instant fallback to live canvas frame so annotation never fails
      if (!dataUrl && this.frameWidth > 0 && this.els.canvas.width > 0) {
        dataUrl = this.els.canvas.toDataURL('image/png');
      }

      if (!dataUrl) {
        this.onToast?.('当前尚无可用画面，请等待串流连接后再试', 'error');
        return;
      }

      this.onAnnotate?.({
        imageDataUrl: dataUrl,
        artifact: this.artifact,
        contextNote: this.buildContextNote(),
      });
    } catch (err) {
      this.onToast?.(err.message || '截图失败', 'error');
    } finally {
      btn.disabled = false;
      btn.textContent = origText;
    }
  }

  requestWsSnapshot(timeoutMs) {
    return new Promise((resolve) => {
      const requestId = `snap_${Date.now()}_${Math.random().toString(36).slice(2, 7)}`;
      const timer = setTimeout(() => {
        this.pendingSnapshots.delete(requestId);
        resolve(null);
      }, timeoutMs);

      this.pendingSnapshots.set(requestId, (msg) => {
        clearTimeout(timer);
        if (msg.dataBase64) {
          const mime = msg.mimeType || 'image/png';
          const raw = msg.dataBase64.startsWith('data:')
            ? msg.dataBase64
            : `data:${mime};base64,${msg.dataBase64}`;
          resolve(raw);
          return;
        }
        resolve(null);
      });

      const sent = this.sendCommand({ type: 'snapshot', requestId });
      if (!sent) {
        clearTimeout(timer);
        this.pendingSnapshots.delete(requestId);
        resolve(null);
      }
    });
  }

  async fetchHttpSnapshot() {
    try {
      const resp = await fetch(liveSnapshotUrl(this.artifact.id));
      if (!resp.ok) return null;
      const blob = await resp.blob();
      return await new Promise((resolve, reject) => {
        const reader = new FileReader();
        reader.onload = () => resolve(reader.result);
        reader.onerror = reject;
        reader.readAsDataURL(blob);
      });
    } catch {
      return null;
    }
  }

  destroy() {
    this.destroyed = true;
    this.stopCurveLoader?.();
    this.clearReconnect();
    this.closeSocket();
    if (this.fpsTimer) {
      clearInterval(this.fpsTimer);
      this.fpsTimer = null;
    }
    window.removeEventListener('mouseup', this._onWindowMouseUp);
    window.removeEventListener('keydown', this._onKeyDown);
    window.removeEventListener('keyup', this._onKeyUp);
    this.pendingFrame = null;
    this.pendingSnapshots.clear();
    if (this.els?.canvas) {
      this.els.canvas.width = 0;
      this.els.canvas.height = 0;
    }
  }
}
