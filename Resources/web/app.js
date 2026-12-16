// Resources/web/app.js
// Main application controller for Momus Web Studio (zero external dependencies).

import {
  ARTIFACT_KIND_META,
  DECISION_META,
  DELIVERY_META,
  MomusEventStream,
  STATUS_META,
  artifactContentUrl,
  buildAgentFeedbackPrompt,
  copyToClipboard,
  createFeedback,
  deleteArtifact,
  deleteTask,
  dispatchFeedback,
  escapeHtml,
  feedbackImageUrl,
  fetchArtifactText,
  fetchHealth,
  fetchTaskDetail,
  fetchTasks,
  formatBytes,
  formatFullTime,
  formatMemoryMB,
  formatRelativeTime,
  formatVideoTimestamp,
  getAgentTone,
  isDownloadableKind,
  isTextPreviewableArtifact,
  shortenSessionId,
  updateTaskStatus,
  uploadUserArtifact,
} from './api.js';
import { AnnotationStudio } from './annotator.js';
import { LiveViewer } from './live.js';
import { captureElementToPngDataUrl, renderMarkdown } from './markdown.js';
import { WebPreviewViewer } from './preview.js';

const THEME_KEY = 'momus_theme';

// Crisp Inline SVG Icons
const ICONS = {
  sun: '<svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><circle cx="10" cy="10" r="3.5"/><path d="M10 2.5v2M10 15.5v2M2.5 10h2M15.5 10h2M4.7 4.7l1.4 1.4M13.9 13.9l1.4 1.4M15.3 4.7l-1.4 1.4M6.1 13.9l-1.4 1.4"/></svg>',
  moon: '<svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M16.5 11.8A6.8 6.8 0 0 1 8.2 3.5a6.8 6.8 0 1 0 8.3 8.3Z"/></svg>',
  iphone: '<svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="5" y="2.2" width="10" height="15.6" rx="2.2"/><path d="M8.5 15.2h3" stroke-linecap="round"/></svg>',
  desktop: '<svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="2.5" y="3.2" width="15" height="10.4" rx="1.8"/><path d="M7.2 16.8h5.6M10 13.6v3.2" stroke-linecap="round"/></svg>',
  globe: '<svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.6"><circle cx="10" cy="10" r="7.2"/><path d="M2.8 10h14.4M10 2.8c2.2 2.1 3.3 4.5 3.3 7.2S12.2 15.1 10 17.2C7.8 15.1 6.7 12.7 6.7 10S7.8 4.9 10 2.8Z"/></svg>',
  image: '<svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="2.8" y="3.5" width="14.4" height="13" rx="2"/><circle cx="7.2" cy="7.8" r="1.3"/><path d="m3.6 14.5 4.2-4 3.2 3 2.1-1.8 3.3 3.3" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  video: '<svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="2.5" y="4.2" width="11" height="11.6" rx="2"/><path d="m13.5 8.5 4-2.3v7.6l-4-2.3" stroke-linejoin="round"/></svg>',
  markdown: '<svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.6"><rect x="2.5" y="4" width="15" height="12" rx="1.8"/><path d="M5.2 12.8V7.2l2.3 2.6 2.3-2.6v5.6M13.5 7.4v5.2m0 0-1.7-1.7m1.7 1.7 1.7-1.7" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  file: '<svg viewBox="0 0 20 20" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.6"><path d="M5.2 2.8h6.3l3.3 3.3v11.1a1.2 1.2 0 0 1-1.2 1.2H5.2a1.2 1.2 0 0 1-1.2-1.2V4a1.2 1.2 0 0 1 1.2-1.2Z"/><path d="M11.2 2.8v3.6h3.6"/></svg>',
  download: '<svg viewBox="0 0 20 20" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M10 3.5v9m0 0-3.2-3.2M10 12.5l3.2-3.2M4 15.8h12"/></svg>',
};

function kindIconSvg(kind) {
  const key = ARTIFACT_KIND_META[kind]?.icon || 'file';
  return ICONS[key] || ICONS.file;
}

// MARK: - Inline Media Viewers (Image, Video, Markdown, File)

class ImageViewer {
  constructor(container, { artifact, onAnnotate, onToast }) {
    this.container = container;
    this.artifact = artifact;
    this.onAnnotate = onAnnotate;
    this.onToast = onToast;

    this.zoom = 1;
    this.fitZoom = 1;
    this.panX = 0;
    this.panY = 0;
    this.checkerboard = false;
    this.dragging = false;
    this.dragStart = { x: 0, y: 0, panX: 0, panY: 0 };

    this._onWindowMove = (e) => this.handleDragMove(e);
    this._onWindowUp = () => this.handleDragEnd();

    this.render();
    this.bindEvents();
  }

  render() {
    const src = artifactContentUrl(this.artifact.id);
    const downloadHref = artifactContentUrl(this.artifact.id, { download: true });

    this.container.innerHTML = `
      <div class="viewer-shell image-viewer">
        <div class="viewer-toolbar">
          <div class="toolbar-group">
            <button type="button" class="btn btn-xs btn-subtle" data-action="zoom-out" title="缩小">−</button>
            <span class="meta-chip mono" data-el="zoom-chip">100%</span>
            <button type="button" class="btn btn-xs btn-subtle" data-action="zoom-in" title="放大">+</button>
            <button type="button" class="btn btn-xs btn-ghost" data-action="zoom-fit">适配</button>
            <button type="button" class="btn btn-xs btn-ghost" data-action="zoom-100">100%</button>
            <button type="button" class="btn btn-xs btn-ghost" data-action="toggle-checker">透明棋盘</button>
            <span class="meta-chip mono" data-el="dim-chip">${
              this.artifact.sizeBytes > 0 ? formatBytes(this.artifact.sizeBytes) : '加载中…'
            }</span>
          </div>
          <div class="toolbar-group">
            <a class="btn btn-sm btn-ghost" href="${downloadHref}" download>下载原文件</a>
            <button type="button" class="btn btn-sm btn-primary" data-action="annotate">直接批注</button>
          </div>
        </div>
        <div class="image-stage" data-el="stage">
          <img class="image-viewer-img" data-el="img" src="${src}" alt="${escapeHtml(this.artifact.title)}" />
        </div>
      </div>
    `;

    this.els = {
      root: this.container.firstElementChild,
      stage: this.container.querySelector('[data-el="stage"]'),
      img: this.container.querySelector('[data-el="img"]'),
      zoomChip: this.container.querySelector('[data-el="zoom-chip"]'),
      dimChip: this.container.querySelector('[data-el="dim-chip"]'),
      checkerBtn: this.container.querySelector('[data-action="toggle-checker"]'),
    };
  }

  bindEvents() {
    this.els.root.addEventListener('click', (evt) => {
      const btn = evt.target.closest('button');
      if (!btn) return;
      const action = btn.dataset.action;
      if (action === 'zoom-in') this.setZoom(this.zoom * 1.25);
      else if (action === 'zoom-out') this.setZoom(this.zoom / 1.25);
      else if (action === 'zoom-fit') this.fitToStage();
      else if (action === 'zoom-100') {
        this.panX = 0;
        this.panY = 0;
        this.setZoom(1);
      } else if (action === 'toggle-checker') {
        this.checkerboard = !this.checkerboard;
        this.els.stage.classList.toggle('checkerboard', this.checkerboard);
        this.els.checkerBtn.classList.toggle('active', this.checkerboard);
      } else if (action === 'annotate') {
        this.openAnnotation();
      }
    });

    this.els.img.addEventListener('load', () => {
      const nw = this.els.img.naturalWidth;
      const nh = this.els.img.naturalHeight;
      const sizeText = this.artifact.sizeBytes > 0 ? ` · ${formatBytes(this.artifact.sizeBytes)}` : '';
      this.els.dimChip.textContent = `${nw}×${nh}${sizeText}`;
      this.fitToStage();
    });

    this.els.stage.addEventListener(
      'wheel',
      (evt) => {
        evt.preventDefault();
        const factor = evt.deltaY < 0 ? 1.12 : 0.89;
        this.setZoom(this.zoom * factor);
      },
      { passive: false }
    );

    this.els.stage.addEventListener('mousedown', (evt) => {
      if (evt.button !== 0) return;
      evt.preventDefault();
      this.dragging = true;
      this.els.stage.classList.add('dragging');
      this.dragStart = { x: evt.clientX, y: evt.clientY, panX: this.panX, panY: this.panY };
    });

    window.addEventListener('mousemove', this._onWindowMove);
    window.addEventListener('mouseup', this._onWindowUp);
  }

  handleDragMove(evt) {
    if (!this.dragging) return;
    this.panX = this.dragStart.panX + (evt.clientX - this.dragStart.x);
    this.panY = this.dragStart.panY + (evt.clientY - this.dragStart.y);
    this.applyTransform();
  }

  handleDragEnd() {
    if (!this.dragging) return;
    this.dragging = false;
    this.els.stage.classList.remove('dragging');
  }

  fitToStage() {
    const nw = this.els.img.naturalWidth;
    const nh = this.els.img.naturalHeight;
    if (!nw || !nh) return;
    const sw = Math.max(200, this.els.stage.clientWidth - 40);
    const sh = Math.max(200, this.els.stage.clientHeight - 40);
    this.fitZoom = Math.min(1, sw / nw, sh / nh);
    this.panX = 0;
    this.panY = 0;
    this.setZoom(this.fitZoom);
  }

  setZoom(next) {
    this.zoom = Math.min(8, Math.max(0.1, next));
    this.els.zoomChip.textContent = `${Math.round(this.zoom * 100)}%`;
    this.applyTransform();
  }

  applyTransform() {
    this.els.img.style.transform = `translate(${this.panX}px, ${this.panY}px) scale(${this.zoom})`;
  }

  openAnnotation() {
    const img = this.els.img;
    if (!img.complete) {
      this.onToast?.('图片尚未加载完成，请稍候再试', 'error');
      return;
    }
    const width = img.naturalWidth || img.width || 1280;
    const height = img.naturalHeight || img.height || 720;
    try {
      const canvas = document.createElement('canvas');
      canvas.width = width;
      canvas.height = height;
      canvas.getContext('2d').drawImage(img, 0, 0, width, height);
      const dataUrl = canvas.toDataURL('image/png');
      this.onAnnotate?.({
        imageDataUrl: dataUrl,
        artifact: this.artifact,
        contextNote: `图片原图 (${width}×${height})`,
      });
    } catch (err) {
      this.onToast?.(err.message || '无法导出图片用于批注', 'error');
    }
  }

  destroy() {
    window.removeEventListener('mousemove', this._onWindowMove);
    window.removeEventListener('mouseup', this._onWindowUp);
  }
}

class VideoViewer {
  constructor(container, { artifact, onAnnotate, onToast }) {
    this.container = container;
    this.artifact = artifact;
    this.onAnnotate = onAnnotate;
    this.onToast = onToast;

    this.render();
    this.bindEvents();
  }

  render() {
    const src = artifactContentUrl(this.artifact.id);
    const downloadHref = artifactContentUrl(this.artifact.id, { download: true });

    this.container.innerHTML = `
      <div class="viewer-shell video-viewer">
        <div class="viewer-toolbar">
          <div class="toolbar-group">
            <span class="meta-chip">视频流式播放 (HTTP 206)</span>
            <span class="meta-chip mono" data-el="time-chip">00:00.0</span>
            ${
              this.artifact.sizeBytes > 0
                ? `<span class="meta-chip mono">${formatBytes(this.artifact.sizeBytes)}</span>`
                : ''
            }
          </div>
          <div class="toolbar-group">
            <a class="btn btn-sm btn-ghost" href="${downloadHref}" download>下载原文件</a>
            <button type="button" class="btn btn-sm btn-primary" data-action="capture-frame">截取当前帧并批注</button>
          </div>
        </div>
        <div class="video-stage">
          <video
            class="video-player"
            data-el="video"
            controls
            preload="metadata"
            playsinline
            src="${src}"
          ></video>
        </div>
      </div>
    `;

    this.els = {
      root: this.container.firstElementChild,
      video: this.container.querySelector('[data-el="video"]'),
      timeChip: this.container.querySelector('[data-el="time-chip"]'),
    };
  }

  bindEvents() {
    this.els.video.addEventListener('timeupdate', () => {
      const label = formatVideoTimestamp(this.els.video.currentTime).replace('视频位置 ', '');
      this.els.timeChip.textContent = label;
    });

    this.els.root.addEventListener('click', (evt) => {
      const btn = evt.target.closest('button');
      if (!btn || btn.dataset.action !== 'capture-frame') return;
      this.captureCurrentFrame();
    });
  }

  captureCurrentFrame() {
    const video = this.els.video;
    if (!video.videoWidth || !video.videoHeight) {
      this.onToast?.('视频帧尚未就绪，请先播放或拖动进度条', 'error');
      return;
    }
    video.pause();
    try {
      const canvas = document.createElement('canvas');
      canvas.width = video.videoWidth;
      canvas.height = video.videoHeight;
      canvas.getContext('2d').drawImage(video, 0, 0, canvas.width, canvas.height);
      const dataUrl = canvas.toDataURL('image/png');
      this.onAnnotate?.({
        imageDataUrl: dataUrl,
        artifact: this.artifact,
        contextNote: formatVideoTimestamp(video.currentTime),
      });
    } catch (err) {
      this.onToast?.(err.message || '截取视频帧失败', 'error');
    }
  }

  destroy() {
    if (this.els?.video) {
      this.els.video.pause();
      this.els.video.removeAttribute('src');
      this.els.video.load();
    }
  }
}

class MarkdownViewer {
  constructor(container, { artifact, onAnnotate, onToast }) {
    this.container = container;
    this.artifact = artifact;
    this.onAnnotate = onAnnotate;
    this.onToast = onToast;
    this.mode = 'rendered';
    this.rawText = '';
    this.destroyed = false;

    this.render();
    this.bindEvents();
    this.loadContent();
  }

  render() {
    const downloadHref = artifactContentUrl(this.artifact.id, { download: true });

    this.container.innerHTML = `
      <div class="viewer-shell markdown-viewer">
        <div class="viewer-toolbar">
          <div class="toolbar-group">
            <div class="segmented" role="group" aria-label="Markdown 视图模式">
              <button type="button" class="seg-btn active" data-mode="rendered">渲染视图</button>
              <button type="button" class="seg-btn" data-mode="source">源码视图</button>
            </div>
            ${
              this.artifact.sizeBytes > 0
                ? `<span class="meta-chip mono">${formatBytes(this.artifact.sizeBytes)}</span>`
                : ''
            }
          </div>
          <div class="toolbar-group">
            <a class="btn btn-sm btn-ghost" href="${downloadHref}" download>下载原文件</a>
            <button type="button" class="btn btn-sm btn-primary" data-action="snapshot">截图并批注</button>
          </div>
        </div>
        <div class="markdown-stage" data-el="stage">
          <div class="empty-state-box">正在加载 Markdown 文档…</div>
        </div>
      </div>
    `;

    this.els = {
      root: this.container.firstElementChild,
      stage: this.container.querySelector('[data-el="stage"]'),
      snapshotBtn: this.container.querySelector('[data-action="snapshot"]'),
    };
  }

  bindEvents() {
    this.els.root.addEventListener('click', async (evt) => {
      const copyBtn = evt.target.closest('[data-copy-code="1"]');
      if (copyBtn) {
        const codeEl = copyBtn.closest('.md-code-block')?.querySelector('pre code');
        if (codeEl) {
          const ok = await copyToClipboard(codeEl.textContent || '');
          this.onToast?.(ok ? '已复制代码块' : '复制失败', ok ? 'success' : 'error');
        }
        return;
      }

      const btn = evt.target.closest('button');
      if (!btn) return;
      if (btn.dataset.mode) {
        this.mode = btn.dataset.mode;
        this.els.root.querySelectorAll('[data-mode]').forEach((el) => {
          el.classList.toggle('active', el.dataset.mode === this.mode);
        });
        this.renderBody();
      } else if (btn.dataset.action === 'snapshot') {
        this.captureSnapshot();
      }
    });
  }

  async loadContent() {
    try {
      this.rawText = await fetchArtifactText(this.artifact.id);
      if (this.destroyed) return;
      this.renderBody();
    } catch (err) {
      if (this.destroyed) return;
      this.els.stage.innerHTML = `<div class="empty-state-box"><div class="empty-state-title">读取文档失败</div><div class="empty-state-desc">${escapeHtml(
        err.message
      )}</div></div>`;
    }
  }

  renderBody() {
    if (this.mode === 'source') {
      this.els.stage.innerHTML = `<pre class="markdown-source mono" data-el="capture-target">${escapeHtml(
        this.rawText
      )}</pre>`;
    } else {
      this.els.stage.innerHTML = `<article class="markdown-body" data-el="capture-target">${renderMarkdown(
        this.rawText
      )}</article>`;
    }
  }

  async captureSnapshot() {
    const target = this.els.stage.querySelector('[data-el="capture-target"]');
    if (!target) return;
    const btn = this.els.snapshotBtn;
    const orig = btn.textContent;
    btn.disabled = true;
    btn.textContent = '截图中…';
    try {
      const stageRect = this.els.stage.getBoundingClientRect();
      const targetRect = target.getBoundingClientRect();
      const width = Math.min(Math.round(targetRect.width), Math.round(stageRect.width));
      const height = Math.min(Math.round(targetRect.height), Math.max(480, Math.round(stageRect.height - 20)));
      const scrollOffset = Math.max(0, Math.round(this.els.stage.scrollTop - 24));
      const dataUrl = await captureElementToPngDataUrl(target, {
        width,
        height,
        scrollY: scrollOffset,
      });
      this.onAnnotate?.({
        imageDataUrl: dataUrl,
        artifact: this.artifact,
        contextNote: `Markdown 文档 · ${this.mode === 'rendered' ? '渲染视图' : '源码视图'}`,
      });
    } catch (err) {
      this.onToast?.(err.message || '截取 Markdown 画面失败', 'error');
    } finally {
      btn.disabled = false;
      btn.textContent = orig;
    }
  }

  destroy() {
    this.destroyed = true;
  }
}

class FileViewer {
  constructor(container, { artifact, onToast }) {
    this.container = container;
    this.artifact = artifact;
    this.onToast = onToast;
    this.destroyed = false;
    this.render();
    this.loadPreviewIfText();
  }

  render() {
    const art = this.artifact;
    const downloadHref = artifactContentUrl(art.id, { download: true });
    const isUser = art.source === 'user';
    const localPath = art.storagePath || art.metadata?.originalPath || '';

    this.container.innerHTML = `
      <div class="viewer-shell file-viewer">
        <div class="file-stage">
          <div class="file-detail-card">
            <div class="file-detail-info">
              <div class="file-detail-meta">
                <span class="source-pill ${isUser ? 'source-user' : 'source-agent'}">${
                  isUser ? '我上传' : 'Agent 提交'
                }</span>
                <span class="meta-chip">通用文件</span>
                <span class="round-pill">第 ${art.round} 轮</span>
              </div>
              <div class="file-detail-title">${escapeHtml(art.filename || art.title)}</div>
              <div class="file-detail-meta">
                <span class="mono">${escapeHtml(art.mimeType || 'application/octet-stream')}</span>
                <span>·</span>
                <span class="mono">${formatBytes(art.sizeBytes)}</span>
                <span>·</span>
                <span title="${escapeHtml(formatFullTime(art.createdAt))}">${formatRelativeTime(art.createdAt)}</span>
              </div>
              ${
                localPath
                  ? `<div class="file-detail-meta"><button type="button" class="copy-chip mono" data-copy-path="${escapeHtml(
                      localPath
                    )}" title="点击复制本地路径">${escapeHtml(localPath)}</button></div>`
                  : ''
              }
            </div>
            <div>
              <a class="btn btn-primary" href="${downloadHref}" download>↓ 下载原文件</a>
            </div>
          </div>
          <div class="file-text-preview hidden" data-el="text-preview">
            <div class="file-text-preview-head">
              <span>文本预览（&lt; 128 KB）</span>
              <span class="mono">${escapeHtml(art.filename || art.title)}</span>
            </div>
            <pre class="mono" data-el="text-body"></pre>
          </div>
        </div>
      </div>
    `;

    const copyBtn = this.container.querySelector('[data-copy-path]');
    if (copyBtn) {
      copyBtn.addEventListener('click', async () => {
        const ok = await copyToClipboard(copyBtn.dataset.copyPath);
        this.onToast?.(ok ? '已复制本地文件路径' : '复制失败', ok ? 'success' : 'error');
      });
    }
  }

  async loadPreviewIfText() {
    if (!isTextPreviewableArtifact(this.artifact)) return;
    try {
      const content = await fetchArtifactText(this.artifact.id);
      if (this.destroyed) return;
      const box = this.container.querySelector('[data-el="text-preview"]');
      const body = this.container.querySelector('[data-el="text-body"]');
      if (box && body) {
        body.textContent = content;
        box.classList.remove('hidden');
      }
    } catch {
      // non-fatal; user still has download button
    }
  }

  destroy() {
    this.destroyed = true;
  }
}

// MARK: - Main Studio Application

class MomusApp {
  constructor() {
    this.state = {
      health: null,
      sseState: 'connecting',
      tasks: [],
      knownProjects: new Set(),
      knownAgents: new Set(),
      filters: {
        status: '',
        project: '',
        agent: '',
        q: '',
      },
      activeTaskId: null,
      detail: null, // { task, artifacts, feedback, reviewUrl }
      selectedRound: 'latest', // 'all' | number | 'latest'
      selectedArtifactId: null,
      uploads: [], // active streaming uploads
    };

    this.currentViewer = null;
    this.mountedArtifactId = null;
    this.mountedArtifactKind = null;
    this.searchDebounce = null;
    this.sseRefreshTimer = null;
    this.healthTimer = null;
    this.dragDepth = 0;

    this.cacheElements();
    this.studio = new AnnotationStudio(this.els.studioMount, {
      onToast: (msg, tone) => this.showToast(msg, tone),
      onSubmitted: () => {
        if (this.state.activeTaskId) {
          this.loadTaskDetail(this.state.activeTaskId, { silent: true, keepViewerIfSame: true });
          this.loadTasks();
        }
      },
      onUserUploaded: () => {
        if (this.state.activeTaskId) {
          this.loadTaskDetail(this.state.activeTaskId, { silent: true, keepViewerIfSame: true });
          this.loadTasks();
        }
      },
    });

    this.initTheme();
    this.bindGlobalEvents();
    this.startRealtime();
    this.boot();
  }

  cacheElements() {
    this.els = {
      sidebar: document.getElementById('sidebar'),
      sidebarCloseBtn: document.getElementById('sidebar-close-btn'),
      drawerBackdrop: document.getElementById('drawer-backdrop'),
      brandHomeLink: document.getElementById('brand-home-link'),
      themeToggle: document.getElementById('theme-toggle'),
      healthBar: document.getElementById('health-bar'),
      sseIndicator: document.getElementById('sse-indicator'),
      sseLabel: document.getElementById('sse-label'),
      daemonMemory: document.getElementById('daemon-memory'),
      daemonWorkers: document.getElementById('daemon-workers'),
      daemonAddr: document.getElementById('daemon-addr'),
      taskSearch: document.getElementById('task-search'),
      statusPills: document.getElementById('status-pills'),
      projectFilter: document.getElementById('project-filter'),
      agentFilter: document.getElementById('agent-filter'),
      taskList: document.getElementById('task-list'),

      welcomeView: document.getElementById('welcome-view'),
      welcomeEndpoints: document.getElementById('welcome-endpoints'),
      taskWorkspace: document.getElementById('task-workspace'),
      taskTitle: document.getElementById('task-title'),
      taskStatusBadge: document.getElementById('task-status-badge'),
      taskMetaRow: document.getElementById('task-meta-row'),
      taskNoteRow: document.getElementById('task-note-row'),
      roundSelect: document.getElementById('round-select'),
      uploadBtn: document.getElementById('upload-btn'),
      uploadInput: document.getElementById('upload-input'),
      approveBtn: document.getElementById('approve-btn'),
      archiveBtn: document.getElementById('archive-btn'),
      deleteTaskBtn: document.getElementById('delete-task-btn'),
      uploadQueue: document.getElementById('upload-queue'),
      artifactStrip: document.getElementById('artifact-strip'),
      viewerStage: document.getElementById('viewer-stage'),
      dropzoneOverlay: document.getElementById('dropzone-overlay'),

      feedbackPanel: document.getElementById('feedback-panel'),
      feedbackDrawerBtn: document.getElementById('feedback-drawer-btn'),
      feedbackDrawerCount: document.getElementById('feedback-drawer-count'),
      feedbackCloseBtn: document.getElementById('feedback-close-btn'),
      feedbackCountBadge: document.getElementById('feedback-count-badge'),
      quickFeedbackBtn: document.getElementById('quick-feedback-btn'),
      feedbackList: document.getElementById('feedback-list'),

      studioMount: document.getElementById('annotation-studio-mount'),
      lightboxMount: document.getElementById('lightbox-mount'),
      modalMount: document.getElementById('modal-mount'),
      toastContainer: document.getElementById('toast-container'),
    };
  }

  // MARK: - Theme

  initTheme() {
    let saved = 'dark';
    try {
      saved = localStorage.getItem(THEME_KEY) || 'dark';
    } catch {
      saved = 'dark';
    }
    this.applyTheme(saved === 'light' ? 'light' : 'dark');
  }

  applyTheme(theme) {
    document.documentElement.dataset.theme = theme;
    this.els.themeToggle.innerHTML = theme === 'dark' ? ICONS.sun : ICONS.moon;
    this.els.themeToggle.title = theme === 'dark' ? '切换浅色工作台' : '切换深色工作台';
    try {
      localStorage.setItem(THEME_KEY, theme);
    } catch {
      // ignore
    }
  }

  // MARK: - Boot & URL Routing

  async boot() {
    const initialTaskId = this.parseTaskIdFromPath();
    await Promise.all([this.loadHealth(), this.seedFilterOptions(), this.loadTasks()]);

    if (initialTaskId) {
      await this.selectTask(initialTaskId, { pushUrl: false });
    } else if (this.state.tasks.length > 0 && window.innerWidth > 960) {
      // Keep welcome screen or auto-select? Welcome screen lets users see endpoints cleanly unless a task URL is visited;
      // actually if tasks exist, clicking one is instant, or stay on welcome when on '/'.
    }

    this.healthTimer = setInterval(() => this.loadHealth(), 15000);
  }

  parseTaskIdFromPath() {
    const match = window.location.pathname.match(/^\/tasks\/([^/]+)\/?$/);
    return match ? decodeURIComponent(match[1]) : null;
  }

  // MARK: - Event Binding

  bindGlobalEvents() {
    this.els.themeToggle.addEventListener('click', () => {
      const next = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
      this.applyTheme(next);
    });

    this.els.brandHomeLink.addEventListener('click', (evt) => {
      evt.preventDefault();
      this.clearSelectedTask({ pushUrl: true });
    });

    // Responsive drawers
    document.addEventListener('click', (evt) => {
      if (evt.target.closest('[data-open-sidebar="1"]')) {
        this.openDrawer('sidebar');
      }
    });
    this.els.sidebarCloseBtn.addEventListener('click', () => this.closeDrawers());
    this.els.feedbackDrawerBtn.addEventListener('click', () => this.openDrawer('feedback'));
    this.els.feedbackCloseBtn.addEventListener('click', () => this.closeDrawers());
    this.els.drawerBackdrop.addEventListener('click', () => this.closeDrawers());

    // Daemon address copy
    this.els.daemonAddr.addEventListener('click', async () => {
      const h = this.state.health;
      const addr = (h?.lanUrls && h.lanUrls[0]) || h?.localUrl || window.location.origin;
      const ok = await copyToClipboard(addr);
      this.showToast(ok ? `已复制访问地址：${addr}` : '复制失败', ok ? 'success' : 'error');
    });

    // Filters
    this.els.taskSearch.addEventListener('input', () => {
      this.state.filters.q = this.els.taskSearch.value.trim();
      clearTimeout(this.searchDebounce);
      this.searchDebounce = setTimeout(() => this.loadTasks(), 180);
    });

    this.els.statusPills.addEventListener('click', (evt) => {
      const pill = evt.target.closest('.filter-pill');
      if (!pill) return;
      this.state.filters.status = pill.dataset.status || '';
      this.els.statusPills.querySelectorAll('.filter-pill').forEach((el) => {
        el.classList.toggle('active', el === pill);
      });
      this.loadTasks();
    });

    this.els.projectFilter.addEventListener('change', () => {
      this.state.filters.project = this.els.projectFilter.value;
      this.loadTasks();
    });

    this.els.agentFilter.addEventListener('change', () => {
      this.state.filters.agent = this.els.agentFilter.value;
      this.loadTasks();
    });

    // Task list clicks (including Session ID copy inside card)
    this.els.taskList.addEventListener('click', async (evt) => {
      const copyBtn = evt.target.closest('[data-copy-session]');
      if (copyBtn) {
        evt.stopPropagation();
        await this.handleCopyChip(copyBtn, copyBtn.dataset.copySession, '已复制完整 Session ID');
        return;
      }
      const card = evt.target.closest('[data-task-id]');
      if (!card) return;
      this.closeDrawers();
      await this.selectTask(card.dataset.taskId, { pushUrl: true });
    });

    // Task workspace header actions
    this.els.taskMetaRow.addEventListener('click', async (evt) => {
      const copyBtn = evt.target.closest('[data-copy-session]');
      if (copyBtn) {
        await this.handleCopyChip(copyBtn, copyBtn.dataset.copySession, '已复制完整 Session ID');
      }
    });

    this.els.roundSelect.addEventListener('change', () => {
      const val = this.els.roundSelect.value;
      this.state.selectedRound = val === 'all' ? 'all' : Number(val);
      this.ensureSelectedArtifact();
      this.renderArtifactStrip();
      this.syncViewerStage({ keepIfSame: true });
    });

    this.els.uploadBtn.addEventListener('click', () => {
      this.els.uploadInput.click();
    });

    this.els.uploadInput.addEventListener('change', () => {
      const files = Array.from(this.els.uploadInput.files || []);
      this.els.uploadInput.value = '';
      if (files.length) {
        this.uploadFiles(files);
      }
    });

    this.els.approveBtn.addEventListener('click', () => this.toggleApproveTask());
    this.els.archiveBtn.addEventListener('click', () => this.toggleArchiveTask());
    this.els.deleteTaskBtn.addEventListener('click', () => this.confirmDeleteTask());

    // Drag & Drop Manual Upload over Task Workspace
    const ws = this.els.taskWorkspace;
    ws.addEventListener('dragenter', (evt) => {
      if (!this.hasFileDrag(evt)) return;
      evt.preventDefault();
      this.dragDepth += 1;
      this.els.dropzoneOverlay.classList.remove('hidden');
    });
    ws.addEventListener('dragover', (evt) => {
      if (!this.hasFileDrag(evt)) return;
      evt.preventDefault();
      if (evt.dataTransfer) evt.dataTransfer.dropEffect = 'copy';
    });
    ws.addEventListener('dragleave', (evt) => {
      if (!this.hasFileDrag(evt)) return;
      evt.preventDefault();
      this.dragDepth = Math.max(0, this.dragDepth - 1);
      if (this.dragDepth === 0) {
        this.els.dropzoneOverlay.classList.add('hidden');
      }
    });
    ws.addEventListener('drop', (evt) => {
      if (!this.hasFileDrag(evt)) return;
      evt.preventDefault();
      this.dragDepth = 0;
      this.els.dropzoneOverlay.classList.add('hidden');
      const files = Array.from(evt.dataTransfer?.files || []);
      if (files.length) {
        this.uploadFiles(files);
      }
    });

    // Artifact strip clicks
    this.els.artifactStrip.addEventListener('click', (evt) => {
      const delBtn = evt.target.closest('[data-delete-artifact]');
      if (delBtn) {
        evt.stopPropagation();
        this.confirmDeleteArtifact(delBtn.dataset.deleteArtifact);
        return;
      }
      if (evt.target.closest('a[download]')) {
        evt.stopPropagation();
        return;
      }
      if (evt.target.closest('[data-trigger-upload="1"]')) {
        this.els.uploadInput.click();
        return;
      }
      const chip = evt.target.closest('[data-artifact-id]');
      if (!chip) return;
      this.state.selectedArtifactId = chip.dataset.artifactId;
      this.renderArtifactStrip();
      this.syncViewerStage({ keepIfSame: false });
    });

    this.els.artifactStrip.addEventListener('keydown', (evt) => {
      if (evt.key !== 'Enter' && evt.key !== ' ') return;
      const chip = evt.target.closest('[data-artifact-id]');
      if (!chip) return;
      evt.preventDefault();
      this.state.selectedArtifactId = chip.dataset.artifactId;
      this.renderArtifactStrip();
      this.syncViewerStage({ keepIfSame: false });
    });

    // Feedback panel actions
    this.els.quickFeedbackBtn.addEventListener('click', () => this.openTextFeedbackModal());

    this.els.feedbackList.addEventListener('click', async (evt) => {
      const thumb = evt.target.closest('[data-lightbox-feedback]');
      if (thumb) {
        const fbId = thumb.dataset.lightboxFeedback;
        const fb = this.state.detail?.feedback?.find((f) => f.id === fbId);
        if (fb) this.openLightbox(fb);
        return;
      }

      const jumpArt = evt.target.closest('[data-jump-artifact]');
      if (jumpArt) {
        this.jumpToArtifact(jumpArt.dataset.jumpArtifact);
        return;
      }

      const dispatchBtn = evt.target.closest('[data-dispatch-feedback]');
      if (dispatchBtn) {
        await this.handleRedispatch(dispatchBtn, dispatchBtn.dataset.dispatchFeedback);
        return;
      }

      const copyFbBtn = evt.target.closest('[data-copy-feedback]');
      if (copyFbBtn) {
        const fb = this.state.detail?.feedback?.find((f) => f.id === copyFbBtn.dataset.copyFeedback);
        if (fb && this.state.detail) {
          const prompt = buildAgentFeedbackPrompt(
            this.state.detail.task,
            fb,
            this.state.detail.artifacts || []
          );
          const ok = await copyToClipboard(prompt);
          this.showToast(
            ok ? '已复制完整结构化反馈（含截图与附件本地路径）' : '复制失败',
            ok ? 'success' : 'error'
          );
        }
      }
    });

    // Browser history navigation
    window.addEventListener('popstate', () => {
      const taskId = this.parseTaskIdFromPath();
      if (taskId) {
        this.selectTask(taskId, { pushUrl: false });
      } else {
        this.clearSelectedTask({ pushUrl: false });
      }
    });
  }

  hasFileDrag(evt) {
    const types = evt.dataTransfer?.types;
    if (!types) return false;
    return Array.from(types).includes('Files');
  }

  openDrawer(which) {
    this.closeDrawers();
    this.els.drawerBackdrop.classList.remove('hidden');
    if (which === 'sidebar') this.els.sidebar.classList.add('drawer-open');
    if (which === 'feedback') this.els.feedbackPanel.classList.add('drawer-open');
  }

  closeDrawers() {
    this.els.sidebar.classList.remove('drawer-open');
    this.els.feedbackPanel.classList.remove('drawer-open');
    this.els.drawerBackdrop.classList.add('hidden');
  }

  // MARK: - SSE & Daemon Health

  startRealtime() {
    this.eventStream = new MomusEventStream({
      onStateChange: (state, extra) => {
        this.state.sseState = state;
        this.els.sseIndicator.dataset.state = state;
        const labelMap = {
          connected: '实时同步',
          connecting: '连接中…',
          reconnecting: '重连中…',
          error: '已断开',
        };
        this.els.sseLabel.textContent = labelMap[state] || state;
        if (state === 'connected' && extra?.reconnected) {
          this.loadHealth();
          this.loadTasks();
          if (this.state.activeTaskId) {
            this.loadTaskDetail(this.state.activeTaskId, { silent: true, keepViewerIfSame: true });
          }
        }
      },
      onEvent: (type, payload) => {
        this.handleSseEvent(type, payload);
      },
    });
    this.eventStream.start();
  }

  handleSseEvent(type, payload) {
    clearTimeout(this.sseRefreshTimer);
    this.sseRefreshTimer = setTimeout(() => {
      this.loadTasks();
      this.loadHealth();
      const eventTaskId = payload?.taskId || payload?.task?.id || payload?.id;
      if (type === 'task_deleted' && eventTaskId && eventTaskId === this.state.activeTaskId) {
        this.showToast('当前任务已被删除', 'info');
        this.clearSelectedTask({ pushUrl: true });
        return;
      }
      if (this.state.activeTaskId && (!eventTaskId || eventTaskId === this.state.activeTaskId)) {
        this.loadTaskDetail(this.state.activeTaskId, { silent: true, keepViewerIfSame: true });
      }
    }, 120);
  }

  async loadHealth() {
    try {
      const health = await fetchHealth();
      this.state.health = health;
      const footprint = health.memory?.physicalFootprintBytes ?? 0;
      const rss = health.memory?.residentBytes ?? 0;
      const pid = health.memory?.pid ?? '-';
      this.els.daemonMemory.textContent = `内存 ${formatMemoryMB(footprint)}`;
      this.els.daemonMemory.classList.toggle('warn', footprint > 25 * 1024 * 1024);
      this.els.healthBar.title = `MomusDaemon v${health.version || ''} (${
        health.bundleId || 'net.lesir.momus'
      })\nPID: ${pid}\n物理内存 (phys_footprint): ${formatMemoryMB(footprint)}\nRSS: ${formatMemoryMB(
        rss
      )}\n活跃 SSE 客户端: ${health.activeSseClients ?? 0}`;

      const cap = health.activeCaptureWorkers ?? 0;
      const prev = health.activeWebPreviews ?? 0;
      this.els.daemonWorkers.textContent = `采集 ${cap} · 预览 ${prev}`;

      const addrDisplay = `${health.host || '127.0.0.1'}:${health.port || 7890}`;
      this.els.daemonAddr.textContent = addrDisplay;
      if (Array.isArray(health.lanUrls) && health.lanUrls.length > 0) {
        this.els.daemonAddr.title = `点击复制局域网地址：${health.lanUrls[0]}\n本机地址：${health.localUrl}`;
      }

      this.renderWelcomeEndpoints();
    } catch {
      this.els.daemonMemory.textContent = '离线';
    }
  }

  renderWelcomeEndpoints() {
    const h = this.state.health;
    if (!h) return;
    const urls = [];
    if (h.localUrl) urls.push({ label: '本机地址', url: h.localUrl });
    if (Array.isArray(h.lanUrls)) {
      h.lanUrls.forEach((u, idx) => urls.push({ label: idx === 0 ? '局域网 / Tailscale' : '其他地址', url: u }));
    }
    this.els.welcomeEndpoints.innerHTML = urls
      .map(
        (item) =>
          `<button type="button" class="copy-chip mono" data-welcome-copy="${escapeHtml(
            item.url
          )}" title="点击复制访问地址">${escapeHtml(item.label)}: ${escapeHtml(item.url)}</button>`
      )
      .join('');

    this.els.welcomeEndpoints.querySelectorAll('[data-welcome-copy]').forEach((btn) => {
      btn.addEventListener('click', async () => {
        await this.handleCopyChip(btn, btn.dataset.welcomeCopy, `已复制 ${btn.dataset.welcomeCopy}`);
      });
    });
  }

  // MARK: - Tasks List & Filters

  async seedFilterOptions() {
    try {
      const resp = await fetchTasks();
      const tasks = resp.tasks || [];
      tasks.forEach((t) => {
        if (t.projectName) this.state.knownProjects.add(t.projectName);
        if (t.agentName) this.state.knownAgents.add(t.agentName);
      });
      this.renderFilterSelects();
    } catch {
      // non-fatal
    }
  }

  async loadTasks() {
    try {
      const resp = await fetchTasks(this.state.filters);
      const tasks = resp.tasks || [];
      this.state.tasks = tasks;
      tasks.forEach((t) => {
        if (t.projectName) this.state.knownProjects.add(t.projectName);
        if (t.agentName) this.state.knownAgents.add(t.agentName);
      });
      this.renderFilterSelects();
      this.renderTaskList();
    } catch (err) {
      this.els.taskList.innerHTML = `<div class="empty-state-box"><div class="empty-state-title">加载任务失败</div><div class="empty-state-desc">${escapeHtml(
        err.message
      )}</div></div>`;
    }
  }

  renderFilterSelects() {
    const projects = Array.from(this.state.knownProjects).sort((a, b) => a.localeCompare(b));
    const agents = Array.from(this.state.knownAgents).sort((a, b) => a.localeCompare(b));

    const curProj = this.state.filters.project;
    this.els.projectFilter.innerHTML =
      '<option value="">全部项目</option>' +
      projects
        .map(
          (p) =>
            `<option value="${escapeHtml(p)}"${p === curProj ? ' selected' : ''}>${escapeHtml(p)}</option>`
        )
        .join('');

    const curAgent = this.state.filters.agent;
    this.els.agentFilter.innerHTML =
      '<option value="">全部 Agent</option>' +
      agents
        .map(
          (a) =>
            `<option value="${escapeHtml(a)}"${a === curAgent ? ' selected' : ''}>${escapeHtml(a)}</option>`
        )
        .join('');
  }

  renderTaskList() {
    const tasks = this.state.tasks;
    if (!tasks.length) {
      const hasFilter =
        this.state.filters.status ||
        this.state.filters.project ||
        this.state.filters.agent ||
        this.state.filters.q;
      this.els.taskList.innerHTML = `
        <div class="empty-state-box">
          <div class="empty-state-title">${hasFilter ? '没有匹配当前筛选的任务' : '暂无验收任务'}</div>
          <div class="empty-state-desc">${
            hasFilter
              ? '尝试切换状态筛选或清空搜索关键词'
              : '在任意 Coding Agent 中运行 momus submit 后，任务将实时出现在这里。'
          }</div>
        </div>
      `;
      return;
    }

    this.els.taskList.innerHTML = tasks
      .map((t) => {
        const active = t.id === this.state.activeTaskId ? ' active' : '';
        const st = STATUS_META[t.status] || { label: t.status, tone: 'pending' };
        const tone = getAgentTone(t.agentName);
        const artCount = t.artifactCount ?? 0;
        const userCount = t.userUploadCount ?? 0;
        const fbCount = t.feedbackCount ?? 0;

        return `
          <article class="task-card${active}" data-task-id="${escapeHtml(t.id)}" role="listitem">
            <div class="task-card-top">
              <div class="task-card-title" title="${escapeHtml(t.taskName)}">${escapeHtml(t.taskName)}</div>
              <div class="task-card-badges">
                <span class="round-pill">第 ${t.currentRound} 轮</span>
                <span class="status-pill tone-${st.tone}">${st.label}</span>
              </div>
            </div>
            <div class="task-card-mid">
              <span class="agent-badge tone-${tone}">${escapeHtml(t.agentName)}</span>
              <button
                type="button"
                class="copy-chip mono"
                data-copy-session="${escapeHtml(t.sessionId)}"
                title="点击复制完整 Session ID：${escapeHtml(t.sessionId)}"
              >${escapeHtml(shortenSessionId(t.sessionId))}</button>
              <span class="task-project-chip" title="${escapeHtml(t.projectPath || t.projectName)}">${escapeHtml(
                t.projectName
              )}</span>
            </div>
            <div class="task-card-foot">
              <div class="task-counts">
                <span>交付物 ${artCount}</span>
                ${userCount > 0 ? `<span class="task-user-upload-pill">我上传 ${userCount}</span>` : ''}
                <span>反馈 ${fbCount}</span>
              </div>
              <span title="${escapeHtml(formatFullTime(t.updatedAt))}">${formatRelativeTime(t.updatedAt)}</span>
            </div>
          </article>
        `;
      })
      .join('');
  }

  // MARK: - Task Selection & Detail Workspace

  async selectTask(taskId, { pushUrl = true } = {}) {
    if (!taskId) return;
    const isSwitchingTask = this.state.activeTaskId !== taskId;
    this.state.activeTaskId = taskId;

    if (pushUrl) {
      const targetUrl = `/tasks/${encodeURIComponent(taskId)}`;
      if (window.location.pathname !== targetUrl) {
        window.history.pushState({ taskId }, '', targetUrl);
      }
    }

    if (isSwitchingTask) {
      this.destroyCurrentViewer();
      this.state.selectedRound = 'latest';
      this.state.selectedArtifactId = null;
    }

    this.renderTaskList();
    await this.loadTaskDetail(taskId, { silent: false, keepViewerIfSame: !isSwitchingTask });
  }

  clearSelectedTask({ pushUrl = true } = {}) {
    this.destroyCurrentViewer();
    this.state.activeTaskId = null;
    this.state.detail = null;
    this.state.selectedArtifactId = null;
    if (pushUrl && window.location.pathname !== '/') {
      window.history.pushState({}, '', '/');
    }
    this.els.taskWorkspace.classList.add('hidden');
    this.els.feedbackPanel.classList.add('hidden');
    this.els.welcomeView.classList.remove('hidden');
    document.title = 'Momus · 智能体交付交互验收工作台';
    this.renderTaskList();
  }

  async loadTaskDetail(taskId, { silent = false, keepViewerIfSame = true } = {}) {
    try {
      const resp = await fetchTaskDetail(taskId);
      if (this.state.activeTaskId !== taskId) return;

      const prevRound = this.state.detail?.task?.currentRound;
      this.state.detail = {
        task: resp.task,
        artifacts: resp.artifacts || [],
        feedback: resp.feedback || [],
        reviewUrl: resp.reviewUrl || null,
      };

      // If agent submitted a brand new round, switch round selector to latest automatically
      if (prevRound != null && resp.task.currentRound > prevRound) {
        this.state.selectedRound = 'latest';
      }

      this.els.welcomeView.classList.add('hidden');
      this.els.taskWorkspace.classList.remove('hidden');
      this.els.feedbackPanel.classList.remove('hidden');

      this.renderTaskHeader();
      this.ensureSelectedArtifact();
      this.renderArtifactStrip();
      this.syncViewerStage({ keepIfSame: keepViewerIfSame });
      this.renderFeedbackPanel();
    } catch (err) {
      if (!silent) {
        this.showToast(err.message || '加载任务详情失败', 'error');
      }
      if (err.status === 404) {
        this.clearSelectedTask({ pushUrl: true });
      }
    }
  }

  renderTaskHeader() {
    const task = this.state.detail?.task;
    if (!task) return;

    document.title = `${task.taskName} · Momus`;
    this.els.taskTitle.textContent = task.taskName;
    this.els.taskTitle.title = task.taskName;

    const st = STATUS_META[task.status] || { label: task.status, tone: 'pending' };
    this.els.taskStatusBadge.className = `status-pill tone-${st.tone}`;
    this.els.taskStatusBadge.textContent = st.label;

    const tone = getAgentTone(task.agentName);
    this.els.taskMetaRow.innerHTML = `
      <span class="agent-badge tone-${tone}">${escapeHtml(task.agentName)}</span>
      <button
        type="button"
        class="copy-chip mono"
        data-copy-session="${escapeHtml(task.sessionId)}"
        title="点击复制完整 Session ID：${escapeHtml(task.sessionId)}"
      >Session: ${escapeHtml(shortenSessionId(task.sessionId))}</button>
      <span class="meta-chip" title="项目路径：${escapeHtml(task.projectPath)}">项目: ${escapeHtml(
        task.projectName
      )}</span>
      <span class="meta-chip mono" title="任务 ID">${escapeHtml(task.id)}</span>
    `;

    if (task.note) {
      this.els.taskNoteRow.textContent = `轮次备注：${task.note}`;
      this.els.taskNoteRow.classList.remove('hidden');
    } else {
      this.els.taskNoteRow.classList.add('hidden');
    }

    // Round selector
    const maxRound = Math.max(
      task.currentRound || 1,
      ...(this.state.detail.artifacts || []).map((a) => a.round || 1)
    );
    const activeRoundVal =
      this.state.selectedRound === 'latest' ? task.currentRound : this.state.selectedRound;

    const options = [`<option value="all"${activeRoundVal === 'all' ? ' selected' : ''}>全部轮次</option>`];
    for (let r = maxRound; r >= 1; r -= 1) {
      const suffix = r === task.currentRound ? '（当前）' : '';
      options.push(
        `<option value="${r}"${activeRoundVal === r ? ' selected' : ''}>第 ${r} 轮${suffix}</option>`
      );
    }
    this.els.roundSelect.innerHTML = options.join('');

    // Approve & Archive buttons reflect current state cleanly
    if (task.status === 'approved') {
      this.els.approveBtn.textContent = '↺ 重新待验收';
      this.els.approveBtn.className = 'btn btn-sm btn-ghost';
    } else {
      this.els.approveBtn.textContent = '✓ 验收通过';
      this.els.approveBtn.className = 'btn btn-sm btn-success';
    }

    this.els.archiveBtn.textContent = task.status === 'archived' ? '取消归档' : '归档';
  }

  getVisibleArtifacts() {
    const detail = this.state.detail;
    if (!detail) return [];
    const all = detail.artifacts || [];
    if (this.state.selectedRound === 'all') return all;
    const roundNum =
      this.state.selectedRound === 'latest' ? detail.task.currentRound : Number(this.state.selectedRound);
    return all.filter((a) => a.round === roundNum);
  }

  ensureSelectedArtifact() {
    const visible = this.getVisibleArtifacts();
    if (visible.length === 0) {
      this.state.selectedArtifactId = null;
      return;
    }
    const stillVisible = visible.some((a) => a.id === this.state.selectedArtifactId);
    if (!stillVisible) {
      this.state.selectedArtifactId = visible[0].id;
    }
  }

  renderArtifactStrip() {
    const visible = this.getVisibleArtifacts();
    const showRound = this.state.selectedRound === 'all';

    if (visible.length === 0) {
      const taskId = this.state.detail?.task?.id || '';
      this.els.artifactStrip.innerHTML = `
        <div class="artifact-empty-strip">
          <span>当前轮次暂无交付物。你可以拖入本地文件或点击右侧上传参考附件（「我上传」），或在 Agent 中运行 <code class="mono">momus add --task-id ${escapeHtml(
            taskId
          )} ...</code></span>
          <button type="button" class="btn btn-xs btn-subtle" data-trigger-upload="1">↑ 上传附件</button>
        </div>
      `;
      return;
    }

    this.els.artifactStrip.innerHTML = visible
      .map((art) => {
        const active = art.id === this.state.selectedArtifactId ? ' active' : '';
        const meta = ARTIFACT_KIND_META[art.kind] || { label: art.kind, short: art.kind };
        const isUser = art.source === 'user';
        const canDownload = isDownloadableKind(art.kind);
        const dlUrl = canDownload ? artifactContentUrl(art.id, { download: true }) : '';

        return `
          <div class="artifact-chip${active}" data-artifact-id="${escapeHtml(art.id)}" role="button" tabindex="0">
            <span class="artifact-chip-icon" title="${escapeHtml(meta.label)}">${kindIconSvg(art.kind)}</span>
            <div class="artifact-chip-body">
              <div class="artifact-chip-title" title="${escapeHtml(art.title)}">${escapeHtml(art.title)}</div>
              <div class="artifact-chip-meta">
                <span class="source-pill ${isUser ? 'source-user' : 'source-agent'}">${
                  isUser ? '我上传' : 'Agent 提交'
                }</span>
                <span>${escapeHtml(meta.label)}</span>
                ${showRound ? `<span>R${art.round}</span>` : ''}
                ${art.sizeBytes > 0 ? `<span class="mono">${formatBytes(art.sizeBytes)}</span>` : ''}
              </div>
            </div>
            <div class="artifact-chip-actions">
              ${
                canDownload
                  ? `<a class="icon-btn icon-btn-xs" href="${dlUrl}" download title="下载原文件">${ICONS.download}</a>`
                  : ''
              }
              <button
                type="button"
                class="icon-btn icon-btn-xs icon-btn-danger"
                data-delete-artifact="${escapeHtml(art.id)}"
                title="删除此交付物"
              >×</button>
            </div>
          </div>
        `;
      })
      .join('');
  }

  // MARK: - Viewer Mounting

  destroyCurrentViewer() {
    if (this.currentViewer && typeof this.currentViewer.destroy === 'function') {
      try {
        this.currentViewer.destroy();
      } catch {
        // ignore cleanup error
      }
    }
    this.currentViewer = null;
    this.mountedArtifactId = null;
    this.mountedArtifactKind = null;
    if (this.els?.viewerStage) {
      this.els.viewerStage.innerHTML = '';
    }
  }

  syncViewerStage({ keepIfSame = true } = {}) {
    const visible = this.getVisibleArtifacts();
    const artifact = visible.find((a) => a.id === this.state.selectedArtifactId) || null;

    if (!artifact) {
      this.destroyCurrentViewer();
      this.els.viewerStage.innerHTML = `
        <div class="empty-state-box" style="margin:auto;">
          <div class="empty-state-title">尚无待预览的交付物</div>
          <div class="empty-state-desc">直接将图片、视频、Markdown、HTML 或任意文件拖拽到此工作区即可上传并标注为「我上传」。</div>
        </div>
      `;
      return;
    }

    if (
      keepIfSame &&
      this.mountedArtifactId === artifact.id &&
      this.mountedArtifactKind === artifact.kind &&
      this.currentViewer
    ) {
      return;
    }

    this.destroyCurrentViewer();
    this.mountedArtifactId = artifact.id;
    this.mountedArtifactKind = artifact.kind;

    const callbacks = {
      artifact,
      onToast: (msg, tone) => this.showToast(msg, tone),
      onAnnotate: ({ imageDataUrl, artifact: targetArt, contextNote }) => {
        this.openAnnotationStudio({ imageDataUrl, artifact: targetArt, contextNote });
      },
    };

    if (artifact.kind === 'ios_simulator' || artifact.kind === 'macos_app') {
      this.currentViewer = new LiveViewer(this.els.viewerStage, callbacks);
    } else if (artifact.kind === 'web_source' || artifact.kind === 'web_url') {
      this.currentViewer = new WebPreviewViewer(this.els.viewerStage, callbacks);
    } else if (artifact.kind === 'image') {
      this.currentViewer = new ImageViewer(this.els.viewerStage, callbacks);
    } else if (artifact.kind === 'video') {
      this.currentViewer = new VideoViewer(this.els.viewerStage, callbacks);
    } else if (artifact.kind === 'markdown') {
      this.currentViewer = new MarkdownViewer(this.els.viewerStage, callbacks);
    } else {
      this.currentViewer = new FileViewer(this.els.viewerStage, callbacks);
    }
  }

  openAnnotationStudio({ imageDataUrl, artifact, contextNote }) {
    const detail = this.state.detail;
    if (!detail) return;
    const userUploads = (detail.artifacts || []).filter((a) => a.source === 'user');
    this.studio.open({
      imageDataUrl,
      task: detail.task,
      artifact,
      contextNote,
      userUploads,
    });
  }

  jumpToArtifact(artifactId) {
    const all = this.state.detail?.artifacts || [];
    const target = all.find((a) => a.id === artifactId);
    if (!target) {
      this.showToast('对应的交付物已不存在', 'info');
      return;
    }
    if (this.state.selectedRound !== 'all') {
      const activeRound =
        this.state.selectedRound === 'latest'
          ? this.state.detail.task.currentRound
          : Number(this.state.selectedRound);
      if (target.round !== activeRound) {
        this.state.selectedRound = target.round;
        this.renderTaskHeader();
      }
    }
    this.state.selectedArtifactId = target.id;
    this.renderArtifactStrip();
    this.syncViewerStage({ keepIfSame: false });
    this.closeDrawers();
  }

  // MARK: - Streaming Manual Uploads (「我上传」)

  async uploadFiles(files) {
    const task = this.state.detail?.task;
    if (!task) return;

    const round =
      this.state.selectedRound === 'all' || this.state.selectedRound === 'latest'
        ? task.currentRound
        : Number(this.state.selectedRound);

    let lastUploaded = null;

    for (const file of files) {
      const uploadId = `up_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      const entry = {
        id: uploadId,
        name: file.name,
        percent: 0,
        loaded: 0,
        total: file.size || 0,
      };
      this.state.uploads.push(entry);
      this.renderUploadQueue();

      try {
        const resp = await uploadUserArtifact(task.id, file, {
          round,
          onProgress: ({ loaded, total, percent }) => {
            entry.loaded = loaded;
            entry.total = total;
            entry.percent = percent;
            this.renderUploadQueue();
          },
        });
        lastUploaded = resp.artifact || null;
        this.showToast(`已上传「${file.name}」，标注为「我上传」`, 'success');
      } catch (err) {
        this.showToast(`上传 ${file.name} 失败：${err.message}`, 'error');
      } finally {
        this.state.uploads = this.state.uploads.filter((u) => u.id !== uploadId);
        this.renderUploadQueue();
      }
    }

    if (lastUploaded && this.state.activeTaskId === task.id) {
      this.state.selectedArtifactId = lastUploaded.id;
      await this.loadTaskDetail(task.id, { silent: true, keepViewerIfSame: false });
      await this.loadTasks();
    }
  }

  renderUploadQueue() {
    if (this.state.uploads.length === 0) {
      this.els.uploadQueue.classList.add('hidden');
      this.els.uploadQueue.innerHTML = '';
      return;
    }
    this.els.uploadQueue.classList.remove('hidden');
    this.els.uploadQueue.innerHTML = this.state.uploads
      .map(
        (u) => `
        <div class="upload-item">
          <span class="source-pill source-user">我上传</span>
          <span class="upload-item-name" title="${escapeHtml(u.name)}">${escapeHtml(u.name)}</span>
          <div class="upload-bar-track"><div class="upload-bar-fill" style="width:${u.percent}%"></div></div>
          <span class="upload-item-pct mono">${u.percent}%</span>
        </div>
      `
      )
      .join('');
  }

  // MARK: - Task & Artifact Mutations

  async toggleApproveTask() {
    const task = this.state.detail?.task;
    if (!task) return;
    const nextStatus = task.status === 'approved' ? 'pending_review' : 'approved';
    try {
      if (nextStatus === 'approved') {
        // Also record an approved feedback entry if user wants clean timeline & wakes any `momus wait`!
        await createFeedback(task.id, {
          round: task.currentRound,
          decision: 'approved',
          comment: '验收通过',
          dispatchToAgent: false,
        });
      } else {
        await updateTaskStatus(task.id, nextStatus);
      }
      this.showToast(nextStatus === 'approved' ? '任务已标记为验收通过' : '任务已恢复为待验收', 'success');
      await Promise.all([
        this.loadTaskDetail(task.id, { silent: true, keepViewerIfSame: true }),
        this.loadTasks(),
      ]);
    } catch (err) {
      this.showToast(err.message || '更新任务状态失败', 'error');
    }
  }

  async toggleArchiveTask() {
    const task = this.state.detail?.task;
    if (!task) return;
    const nextStatus = task.status === 'archived' ? 'pending_review' : 'archived';
    try {
      await updateTaskStatus(task.id, nextStatus);
      this.showToast(nextStatus === 'archived' ? '任务已归档' : '任务已取消归档', 'info');
      await Promise.all([
        this.loadTaskDetail(task.id, { silent: true, keepViewerIfSame: true }),
        this.loadTasks(),
      ]);
    } catch (err) {
      this.showToast(err.message || '操作失败', 'error');
    }
  }

  confirmDeleteTask() {
    const task = this.state.detail?.task;
    if (!task) return;
    this.openConfirmModal({
      title: '删除验收任务',
      message: `确定删除任务「${task.taskName}」及其全部附件和反馈截图吗？此操作不可撤销。`,
      confirmLabel: '确认删除',
      danger: true,
      onConfirm: async () => {
        await deleteTask(task.id);
        this.showToast('任务已删除', 'info');
        this.clearSelectedTask({ pushUrl: true });
        await this.loadTasks();
      },
    });
  }

  confirmDeleteArtifact(artifactId) {
    const art = this.state.detail?.artifacts?.find((a) => a.id === artifactId);
    if (!art) return;
    this.openConfirmModal({
      title: '删除交付物 / 附件',
      message: `确定从当前任务中移除「${art.title}」吗？`,
      confirmLabel: '删除',
      danger: true,
      onConfirm: async () => {
        await deleteArtifact(artifactId);
        this.showToast(`已删除「${art.title}」`, 'info');
        if (this.state.activeTaskId) {
          await Promise.all([
            this.loadTaskDetail(this.state.activeTaskId, { silent: true, keepViewerIfSame: true }),
            this.loadTasks(),
          ]);
        }
      },
    });
  }

  // MARK: - Right Panel: Feedback & Round History

  renderFeedbackPanel() {
    const detail = this.state.detail;
    if (!detail) return;
    const list = detail.feedback || [];
    const artifacts = detail.artifacts || [];
    const artifactMap = new Map(artifacts.map((a) => [a.id, a]));

    this.els.feedbackCountBadge.textContent = String(list.length);
    this.els.feedbackDrawerCount.textContent = String(list.length);

    if (list.length === 0) {
      this.els.feedbackList.innerHTML = `
        <div class="empty-state-box">
          <div class="empty-state-title">尚无验收反馈记录</div>
          <div class="empty-state-desc">点击中间视图中的「截图并批注」，或点击右上角「+ 文字反馈」提交修改意见，Momus 将自动送达等待中的 Agent 或回传至原会话。</div>
        </div>
      `;
      return;
    }

    this.els.feedbackList.innerHTML = list
      .map((fb) => {
        const dec = DECISION_META[fb.decision] || { label: fb.decision, tone: 'comment' };
        const del = DELIVERY_META[fb.deliveryState] || { label: fb.deliveryState, tone: 'neutral' };
        const targetArt = fb.artifactId ? artifactMap.get(fb.artifactId) : null;
        const anns = Array.isArray(fb.annotations) ? fb.annotations : [];
        const attachedArts = (fb.attachedArtifactIds || [])
          .map((id) => artifactMap.get(id))
          .filter(Boolean);

        return `
          <article class="feedback-card">
            <div class="feedback-card-head">
              <div class="feedback-card-head-left">
                <span class="status-pill tone-${dec.tone}">${dec.label}</span>
                <span class="round-pill">第 ${fb.round} 轮</span>
              </div>
              <span class="feedback-time" title="${escapeHtml(formatFullTime(fb.createdAt))}">${formatRelativeTime(
                fb.createdAt
              )}</span>
            </div>

            ${
              targetArt || fb.contextNote
                ? `<div class="feedback-target-row">
                    ${
                      targetArt
                        ? `<button type="button" class="feedback-target-btn" data-jump-artifact="${escapeHtml(
                            targetArt.id
                          )}" title="点击切换到此交付物">对象：${escapeHtml(targetArt.title)}</button>`
                        : ''
                    }
                    ${
                      fb.contextNote
                        ? `<span class="meta-chip" title="${escapeHtml(fb.contextNote)}">${escapeHtml(
                            fb.contextNote
                          )}</span>`
                        : ''
                    }
                  </div>`
                : ''
            }

            ${
              fb.annotatedImagePath
                ? `<div class="feedback-thumb-wrap" data-lightbox-feedback="${escapeHtml(
                    fb.id
                  )}" title="点击查看大图与原图对比">
                    <img class="feedback-thumb" src="${feedbackImageUrl(fb.id)}" alt="带标记截图" loading="lazy" />
                    <span class="feedback-thumb-badge">查看大图${anns.length ? ` · ${anns.length} 处标注` : ''}</span>
                  </div>`
                : ''
            }

            <div class="feedback-comment">${escapeHtml(fb.comment || '')}</div>

            ${
              anns.length > 0
                ? `<div class="feedback-ann-list">
                    ${anns
                      .map((a, idx) => {
                        const tag = a.type === 'pin' && a.index != null ? `P${a.index}` : `#${idx + 1}`;
                        const note = a.label ? a.label : `[${a.type}]`;
                        return `<div class="feedback-ann-item">
                          <span class="feedback-ann-dot" style="background:${escapeHtml(
                            a.color || '#ef4444'
                          )}">${tag}</span>
                          <span>${escapeHtml(note)}</span>
                        </div>`;
                      })
                      .join('')}
                  </div>`
                : ''
            }

            ${
              attachedArts.length > 0
                ? `<div class="feedback-target-row">
                    ${attachedArts
                      .map(
                        (ua) =>
                          `<button type="button" class="feedback-target-btn" data-jump-artifact="${escapeHtml(
                            ua.id
                          )}"><span class="source-pill source-user">我上传</span> ${escapeHtml(ua.title)}</button>`
                      )
                      .join('')}
                  </div>`
                : ''
            }

            <div class="feedback-delivery-row">
              <span
                class="delivery-pill tone-${del.tone}"
                title="${escapeHtml(fb.deliveryDetail || del.label)}"
              >${del.label}</span>
              <div class="feedback-card-actions">
                <button
                  type="button"
                  class="btn btn-xs btn-subtle"
                  data-dispatch-feedback="${escapeHtml(fb.id)}"
                  title="触发 Momus 将此条反馈重新派发至原 Agent 会话"
                >重新回传</button>
                <button
                  type="button"
                  class="btn btn-xs btn-ghost"
                  data-copy-feedback="${escapeHtml(fb.id)}"
                  title="复制带本地图片与附件路径的结构化反馈提示词"
                >复制反馈给 Agent</button>
              </div>
            </div>
          </article>
        `;
      })
      .join('');
  }

  async handleRedispatch(btn, feedbackId) {
    const orig = btn.textContent;
    btn.disabled = true;
    btn.textContent = '回传中…';
    try {
      const resp = await dispatchFeedback(feedbackId);
      const st = resp.feedback?.deliveryState;
      const detail = resp.feedback?.deliveryDetail;
      if (st === 'dispatch_failed') {
        this.showToast(`回传失败：${detail || '请检查本机 Agent CLI 是否可用'}`, 'error');
      } else {
        this.showToast('已触发回传至原 Agent 会话', 'success');
      }
      if (this.state.activeTaskId) {
        await this.loadTaskDetail(this.state.activeTaskId, { silent: true, keepViewerIfSame: true });
      }
    } catch (err) {
      this.showToast(err.message || '重新回传失败', 'error');
    } finally {
      btn.disabled = false;
      btn.textContent = orig;
    }
  }

  // MARK: - Lightbox & Modals

  openLightbox(feedback) {
    const hasRaw = Boolean(feedback.rawImagePath);
    let showingRaw = false;

    const mount = this.els.lightboxMount;
    mount.classList.remove('hidden');
    mount.innerHTML = `
      <div class="modal-backdrop" data-el="lb-backdrop" role="dialog" aria-modal="true" aria-label="验收截图原图预览">
        <div class="lightbox-shell">
          <div class="modal-header">
            <div class="toolbar-group">
              <h3 class="modal-title">第 ${feedback.round} 轮反馈截图</h3>
              ${
                feedback.contextNote
                  ? `<span class="meta-chip">${escapeHtml(feedback.contextNote)}</span>`
                  : ''
              }
            </div>
            <div class="toolbar-group">
              ${
                hasRaw
                  ? `<div class="segmented">
                      <button type="button" class="seg-btn active" data-lb-mode="annotated">标注图</button>
                      <button type="button" class="seg-btn" data-lb-mode="raw">原始图</button>
                    </div>`
                  : ''
              }
              <a class="btn btn-xs btn-subtle" data-el="lb-download" href="${feedbackImageUrl(
                feedback.id
              )}" download="momus-${escapeHtml(feedback.id)}.png">下载截图</a>
              <button type="button" class="btn btn-xs btn-ghost" data-el="lb-close">关闭 (Esc)</button>
            </div>
          </div>
          <div class="lightbox-stage">
            <img data-el="lb-img" src="${feedbackImageUrl(feedback.id)}" alt="验收反馈截图" />
          </div>
        </div>
      </div>
    `;

    const close = () => {
      window.removeEventListener('keydown', onEsc);
      mount.innerHTML = '';
      mount.classList.add('hidden');
    };
    const onEsc = (evt) => {
      if (evt.key === 'Escape') close();
    };
    window.addEventListener('keydown', onEsc);

    const backdrop = mount.querySelector('[data-el="lb-backdrop"]');
    const img = mount.querySelector('[data-el="lb-img"]');
    const dl = mount.querySelector('[data-el="lb-download"]');

    backdrop.addEventListener('click', (evt) => {
      if (evt.target === backdrop || evt.target.closest('[data-el="lb-close"]')) {
        close();
        return;
      }
      const modeBtn = evt.target.closest('[data-lb-mode]');
      if (modeBtn) {
        showingRaw = modeBtn.dataset.lbMode === 'raw';
        backdrop.querySelectorAll('[data-lb-mode]').forEach((b) => {
          b.classList.toggle('active', b === modeBtn);
        });
        const nextUrl = feedbackImageUrl(feedback.id, { raw: showingRaw });
        img.src = nextUrl;
        dl.href = nextUrl;
      }
    });
  }

  openTextFeedbackModal() {
    const detail = this.state.detail;
    if (!detail) return;
    const task = detail.task;
    const userUploads = (detail.artifacts || []).filter((a) => a.source === 'user');
    const selectedArt = (detail.artifacts || []).find((a) => a.id === this.state.selectedArtifactId);

    const mount = this.els.modalMount;
    mount.classList.remove('hidden');
    mount.innerHTML = `
      <div class="modal-backdrop" data-el="m-backdrop" role="dialog" aria-modal="true" aria-label="提交文字反馈">
        <form class="modal-card" data-el="m-form">
          <div class="modal-header">
            <h3 class="modal-title">提交文字反馈</h3>
            <button type="button" class="icon-btn icon-btn-xs" data-el="m-close">×</button>
          </div>
          <div class="modal-body">
            <div class="form-section">
              <label class="form-label">结论</label>
              <select class="filter-select" data-el="m-decision">
                <option value="changes_requested" selected>需修改并回传 Agent</option>
                <option value="comment">仅评论</option>
                <option value="approved">验收通过</option>
              </select>
            </div>
            <div class="form-section">
              <label class="form-label">反馈意见</label>
              <textarea class="studio-textarea" data-el="m-comment" rows="5" placeholder="输入具体修改意见或补充说明…" required></textarea>
            </div>
            ${
              userUploads.length > 0
                ? `<div class="form-section">
                    <label class="form-label">引用「我上传」参考附件</label>
                    <div class="upload-ref-list">
                      ${userUploads
                        .map(
                          (u) => `<label class="upload-ref-item">
                            <input type="checkbox" name="attached" value="${escapeHtml(u.id)}" />
                            <span class="upload-ref-title">${escapeHtml(u.title)}</span>
                          </label>`
                        )
                        .join('')}
                    </div>
                  </div>`
                : ''
            }
            <label class="toggle-row">
              <input type="checkbox" data-el="m-dispatch" checked />
              <span class="toggle-track"></span>
              <span class="toggle-copy">
                <span class="toggle-title">自动回传至原 Agent 会话</span>
                <span class="toggle-sub">${escapeHtml(task.agentName)} · <span class="mono">${escapeHtml(
                  shortenSessionId(task.sessionId)
                )}</span></span>
              </span>
            </label>
          </div>
          <div class="modal-footer">
            <button type="button" class="btn btn-ghost" data-el="m-close">取消</button>
            <button type="submit" class="btn btn-primary" data-el="m-submit">提交反馈</button>
          </div>
        </form>
      </div>
    `;

    const close = () => {
      window.removeEventListener('keydown', onEsc);
      mount.innerHTML = '';
      mount.classList.add('hidden');
    };
    const onEsc = (evt) => {
      if (evt.key === 'Escape') close();
    };
    window.addEventListener('keydown', onEsc);

    const backdrop = mount.querySelector('[data-el="m-backdrop"]');
    const form = mount.querySelector('[data-el="m-form"]');
    const commentInput = mount.querySelector('[data-el="m-comment"]');
    const submitBtn = mount.querySelector('[data-el="m-submit"]');

    backdrop.addEventListener('click', (evt) => {
      if (evt.target === backdrop || evt.target.closest('[data-el="m-close"]')) {
        close();
      }
    });

    form.addEventListener('submit', async (evt) => {
      evt.preventDefault();
      const comment = commentInput.value.trim();
      if (!comment) return;
      const decision = mount.querySelector('[data-el="m-decision"]').value;
      const dispatchToAgent = mount.querySelector('[data-el="m-dispatch"]').checked;
      const attachedArtifactIds = Array.from(form.querySelectorAll('input[name="attached"]:checked')).map(
        (el) => el.value
      );

      submitBtn.disabled = true;
      submitBtn.textContent = '提交中…';
      try {
        await createFeedback(task.id, {
          round: task.currentRound,
          artifactId: selectedArt?.id || null,
          decision,
          comment,
          attachedArtifactIds,
          dispatchToAgent,
        });
        this.showToast('文字反馈已提交', 'success');
        close();
        await Promise.all([
          this.loadTaskDetail(task.id, { silent: true, keepViewerIfSame: true }),
          this.loadTasks(),
        ]);
      } catch (err) {
        this.showToast(err.message || '提交失败', 'error');
        submitBtn.disabled = false;
        submitBtn.textContent = '提交反馈';
      }
    });

    setTimeout(() => commentInput.focus(), 10);
  }

  openConfirmModal({ title, message, confirmLabel = '确定', danger = false, onConfirm }) {
    const mount = this.els.modalMount;
    mount.classList.remove('hidden');
    mount.innerHTML = `
      <div class="modal-backdrop" data-el="c-backdrop" role="dialog" aria-modal="true">
        <div class="modal-card">
          <div class="modal-header">
            <h3 class="modal-title">${escapeHtml(title)}</h3>
            <button type="button" class="icon-btn icon-btn-xs" data-el="c-close">×</button>
          </div>
          <div class="modal-body">
            <div>${escapeHtml(message)}</div>
          </div>
          <div class="modal-footer">
            <button type="button" class="btn btn-ghost" data-el="c-close">取消</button>
            <button type="button" class="btn ${danger ? 'btn-danger' : 'btn-primary'}" data-el="c-confirm">${escapeHtml(
              confirmLabel
            )}</button>
          </div>
        </div>
      </div>
    `;

    const close = () => {
      window.removeEventListener('keydown', onEsc);
      mount.innerHTML = '';
      mount.classList.add('hidden');
    };
    const onEsc = (evt) => {
      if (evt.key === 'Escape') close();
    };
    window.addEventListener('keydown', onEsc);

    const backdrop = mount.querySelector('[data-el="c-backdrop"]');
    const confirmBtn = mount.querySelector('[data-el="c-confirm"]');

    backdrop.addEventListener('click', async (evt) => {
      if (evt.target === backdrop || evt.target.closest('[data-el="c-close"]')) {
        close();
        return;
      }
      if (evt.target === confirmBtn) {
        confirmBtn.disabled = true;
        try {
          await onConfirm();
          close();
        } catch (err) {
          this.showToast(err.message || '操作失败', 'error');
          confirmBtn.disabled = false;
        }
      }
    });
  }

  // MARK: - Helpers

  async handleCopyChip(el, text, toastMsg) {
    const ok = await copyToClipboard(text);
    if (ok) {
      el.classList.add('copied');
      const prev = el.textContent;
      el.textContent = '✓ 已复制';
      setTimeout(() => {
        el.classList.remove('copied');
        el.textContent = prev;
      }, 1200);
      if (toastMsg) this.showToast(toastMsg, 'success');
    } else {
      this.showToast('无法访问剪贴板', 'error');
    }
  }

  showToast(message, tone = 'info') {
    const el = document.createElement('div');
    el.className = `toast tone-${tone}`;
    el.textContent = message;
    this.els.toastContainer.appendChild(el);
    setTimeout(() => {
      el.style.opacity = '0';
      el.style.transform = 'translateY(6px)';
      el.style.transition = 'opacity 180ms ease, transform 180ms ease';
      setTimeout(() => el.remove(), 200);
    }, 3200);
  }
}

// Boot Momus Web Studio
window.__momusApp = new MomusApp();
