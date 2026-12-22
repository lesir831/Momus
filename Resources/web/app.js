// Resources/web/app.js
// Momus Web Studio — Main Application Controller
// Built with crafted zero-dependency primitives distilled from vibedesign.tips (Tips 001–031).

import {
  ANNOTATION_CATEGORY_META,
  ANNOTATION_MODE_META,
  ANNOTATION_TYPE_META,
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
  formatTimecode,
  formatVideoTimestamp,
  getAgentTone,
  inferAnnotationMode,
  isDownloadableKind,
  isPdfArtifact,
  isTextPreviewableArtifact,
  stripDataUrlPrefix,
  updateTaskStatus,
  uploadUserArtifact,
} from './api.js';
import { AnnotationDraftDock } from './annotation-dock.js';
import { AnnotationStudio } from './annotator.js';
import { LiveViewer } from './live.js';
import { captureElementToPngDataUrl, renderMarkdown } from './markdown.js';
import { WebPreviewViewer } from './preview.js';
import { CodeLineAnnotator, PdfPageAnnotator, TextHighlightAnnotator } from './text-annotator.js';
import { VideoTimelineAnnotator } from './video-annotator.js';
import {
  ToastManager,
  TooltipManager,
  attachScrollEdgeFades,
  closeActivePopover,
  middleTruncate,
  middleTruncateFilename,
  mountCurveLoader,
  openAnchoredPopover,
  openConfirmDialog,
  openPopconfirm,
  renderFeedbackEmptyIcon,
  renderNoResultsSvg,
  renderWorkspaceWireframeSvg,
  syncSegmentedIndicator,
  withLockedButton,
} from './ui.js';

const THEME_KEY = 'momus_theme';
const FEEDBACK_PREF_KEY = 'momus_feedback_panel';

// Crisp monochrome inline SVG icons (16px optical grid, 1.55px stroke)
const ICONS = {
  iphone:
    '<svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.5"><rect x="4" y="1.8" width="8" height="12.4" rx="1.8"/><path d="M6.8 12.1h2.4" stroke-linecap="round"/></svg>',
  desktop:
    '<svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.5"><rect x="1.8" y="2.5" width="12.4" height="8.4" rx="1.5"/><path d="M5.6 13.5h4.8M8 10.9v2.6" stroke-linecap="round"/></svg>',
  globe:
    '<svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.5"><circle cx="8" cy="8" r="5.8"/><path d="M2.2 8h11.6M8 2.2c1.7 1.6 2.6 3.6 2.6 5.8S9.7 12.2 8 13.8C6.3 12.2 5.4 10.2 5.4 8S6.3 3.8 8 2.2Z"/></svg>',
  image:
    '<svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.5"><rect x="2" y="2.8" width="12" height="10.4" rx="1.6"/><circle cx="5.6" cy="6.2" r="1"/><path d="m2.8 11.6 3.4-3.2 2.6 2.4 1.7-1.4 2.7 2.6" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  video:
    '<svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.5"><rect x="1.8" y="3.4" width="9" height="9.2" rx="1.6"/><path d="m10.8 6.8 3.4-1.9v6.2l-3.4-1.9" stroke-linejoin="round"/></svg>',
  markdown:
    '<svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.5"><rect x="1.8" y="3.2" width="12.4" height="9.6" rx="1.5"/><path d="M4.2 10.2V5.8L6 7.9l1.8-2.1v4.4M10.8 6v4.1m0 0-1.4-1.4m1.4 1.4 1.4-1.4" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  file:
    '<svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.5"><path d="M4 2.2h5.1l2.9 2.9v8.7a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V3.2a1 1 0 0 1 1-1Z"/><path d="M9 2.2v3h3"/></svg>',
  download:
    '<svg viewBox="0 0 14 14" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round"><path d="M7 2.2v6.6m0 0L4.6 6.4M7 8.8l2.4-2.4M2.8 11.4h8.4"/></svg>',
  close:
    '<svg viewBox="0 0 14 14" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><path d="M3.5 3.5l7 7M10.5 3.5l-7 7"/></svg>',
  copy:
    '<svg viewBox="0 0 14 14" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><rect x="4.8" y="4.8" width="7" height="7" rx="1.4"/><path d="M9.2 4.8V3.4A1.2 1.2 0 0 0 8 2.2H3.4A1.2 1.2 0 0 0 2.2 3.4V8a1.2 1.2 0 0 0 1.2 1.2h1.4"/></svg>',
  archive:
    '<svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="3" width="12" height="3" rx="1"/><path d="M3.5 6v6.5A1.5 1.5 0 0 0 5 14h6a1.5 1.5 0 0 0 1.5-1.5V6M6.5 9.2h3"/></svg>',
  link:
    '<svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M6.8 9.2 9.2 6.8M5.2 7.6 3.7 9.1a2.6 2.6 0 1 0 3.7 3.7l1.5-1.5M10.8 8.4l1.5-1.5a2.6 2.6 0 1 0-3.7-3.7L7.1 4.7"/></svg>',
  trash:
    '<svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M3 4.5h10M6 4.5V3.3c0-.4.3-.8.8-.8h2.4c.5 0 .8.4.8.8v1.2M4.3 4.5l.6 8.3c.1.7.6 1.2 1.3 1.2h3.6c.7 0 1.2-.5 1.3-1.2l.6-8.3"/></svg>',
  check:
    '<svg viewBox="0 0 14 14" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M2.8 7.4 5.6 10.2 11.2 4.2"/></svg>',
};

function kindIconSvg(kind) {
  const key = ARTIFACT_KIND_META[kind]?.icon || 'file';
  return ICONS[key] || ICONS.file;
}

// MARK: - Inline Media Viewers (Image, Video, Markdown, File)

class ImageViewer {
  constructor(container, { task = null, artifact, userUploads = [], onAnnotate, onFeedbackSubmitted, onToast }) {
    this.container = container;
    this.task = task;
    this.artifact = artifact;
    this.userUploads = userUploads;
    this.onAnnotate = onAnnotate;
    this.onFeedbackSubmitted = onFeedbackSubmitted;
    this.onToast = onToast;

    this.mode = 'view'; // 'view' | 'pin' (Figma-style quick on-canvas pins)
    this.zoom = 1;
    this.fitZoom = 1;
    this.panX = 0;
    this.panY = 0;
    this.checkerboard = false;
    this.dragging = false;
    this.dragStart = { x: 0, y: 0, panX: 0, panY: 0 };
    this.pendingPin = null;
    this.highlightedPinId = null;

    this._onWindowMove = (e) => this.handleDragMove(e);
    this._onWindowUp = () => this.handleDragEnd();
    this._onResize = () => {
      if (this.els?.img?.naturalWidth && Math.abs(this.zoom - this.fitZoom) < 0.02) {
        this.fitToStage();
      } else {
        this.renderPinsOverlay();
      }
    };

    this.render();
    this.initDock();
    this.bindEvents();
  }

  setTaskContext({ task, userUploads }) {
    if (task) this.task = task;
    if (Array.isArray(userUploads)) this.userUploads = userUploads;
    this.dock?.setTaskContext({ task: this.task, userUploads: this.userUploads });
  }

  render() {
    const src = artifactContentUrl(this.artifact.id);
    const downloadHref = artifactContentUrl(this.artifact.id, { download: true });

    this.container.innerHTML = `
      <div class="viewer-shell image-viewer">
        <div class="viewer-toolbar">
          <div class="toolbar-group">
            <div class="segmented" data-el="img-mode-seg" role="group" aria-label="图片操作模式">
              <button type="button" class="seg-btn active" data-img-mode="view" data-label="浏览缩放">浏览缩放</button>
              <button type="button" class="seg-btn" data-img-mode="pin" data-label="点选钉标" data-tip="Figma 风格：直接点击图片任意位置放置序号批注钉">点选钉标</button>
            </div>

            <span class="toolbar-divider" aria-hidden="true"></span>

            <div class="toolbar-cluster is-tight">
              <button type="button" class="btn btn-xs btn-secondary icon-only" data-action="zoom-out" data-tip="缩小" aria-label="缩小">−</button>
              <span class="meta-chip mono tabular" data-el="zoom-chip">100%</span>
              <button type="button" class="btn btn-xs btn-secondary icon-only" data-action="zoom-in" data-tip="放大" aria-label="放大">+</button>
              <button type="button" class="btn btn-xs btn-ghost" data-action="zoom-fit">适应窗口</button>
              <button type="button" class="btn btn-xs btn-ghost" data-action="zoom-100">100%</button>
            </div>

            <span class="toolbar-divider" aria-hidden="true"></span>

            <div class="toolbar-cluster">
              <button type="button" class="btn btn-xs btn-ghost" data-action="toggle-checker" aria-pressed="false">透明网格</button>
              <span class="meta-chip subtle mono tabular" data-el="dim-chip">${
                this.artifact.sizeBytes > 0 ? formatBytes(this.artifact.sizeBytes) : '加载中…'
              }</span>
            </div>
          </div>
          <div class="toolbar-group">
            <div class="toolbar-cluster">
              <a class="btn btn-sm btn-secondary" href="${downloadHref}" download>下载原文件</a>
              <button type="button" class="btn btn-sm btn-primary" data-action="annotate">画笔工作室</button>
            </div>
          </div>
        </div>
        <div class="image-stage" data-el="stage">
          <div class="image-canvas-wrap" data-el="canvas-wrap">
            <img class="image-stage-img is-loading" data-el="img" src="${src}" alt="${escapeHtml(this.artifact.title)}" draggable="false" />
            <div class="image-pins-layer" data-el="pins-layer"></div>
          </div>
          <form class="inline-popover hidden" data-el="pin-popover" autocomplete="off">
            <span class="inline-popover-badge" data-el="pin-badge">1</span>
            <input type="text" class="inline-popover-input" data-el="pin-input" placeholder="输入此位置批注，Enter 确认…" />
            <button type="submit" class="btn btn-xs btn-primary">确定</button>
            <button type="button" class="btn btn-xs btn-ghost" data-action="cancel-pin">取消</button>
          </form>
        </div>
        <div class="dock-slot hidden" data-el="dock-slot"></div>
      </div>
    `;

    this.els = {
      root: this.container.firstElementChild,
      modeSeg: this.container.querySelector('[data-el="img-mode-seg"]'),
      stage: this.container.querySelector('[data-el="stage"]'),
      canvasWrap: this.container.querySelector('[data-el="canvas-wrap"]'),
      img: this.container.querySelector('[data-el="img"]'),
      pinsLayer: this.container.querySelector('[data-el="pins-layer"]'),
      pinPopover: this.container.querySelector('[data-el="pin-popover"]'),
      pinBadge: this.container.querySelector('[data-el="pin-badge"]'),
      pinInput: this.container.querySelector('[data-el="pin-input"]'),
      dockSlot: this.container.querySelector('[data-el="dock-slot"]'),
      zoomChip: this.container.querySelector('[data-el="zoom-chip"]'),
      dimChip: this.container.querySelector('[data-el="dim-chip"]'),
      checkerBtn: this.container.querySelector('[data-action="toggle-checker"]'),
    };
    requestAnimationFrame(() => syncSegmentedIndicator(this.els.modeSeg, '.active'));
  }

  initDock() {
    this.dock = new AnnotationDraftDock(this.els.dockSlot, {
      task: this.task,
      artifact: this.artifact,
      annotationMode: 'image_pin',
      userUploads: this.userUploads,
      getContextNote: () => {
        const nw = this.els.img?.naturalWidth || 0;
        const nh = this.els.img?.naturalHeight || 0;
        return nw && nh ? `图片原图 (${nw}×${nh})` : this.artifact.title;
      },
      beforeSubmit: async ({ items }) => this.renderBakedPinImages(items),
      onHighlightItem: (item) => {
        this.highlightedPinId = item ? item.id : null;
        this.renderPinsOverlay();
      },
      onFocusItem: (item) => {
        if (!item) return;
        this.highlightedPinId = item.id;
        this.renderPinsOverlay();
        this.openEditPinPopover(item);
      },
      onChange: () => this.renderPinsOverlay(),
      onSubmitted: (res) => {
        this.renderPinsOverlay();
        this.onFeedbackSubmitted?.(res);
      },
      onToast: (msg, tone) => this.onToast?.(msg, tone),
    });
  }

  bindEvents() {
    this.els.root.addEventListener('click', (evt) => {
      const pinBtn = evt.target.closest('[data-img-pin-id]');
      if (pinBtn) {
        evt.stopPropagation();
        const item = this.dock.getItems().find((i) => i.id === pinBtn.dataset.imgPinId);
        if (item) this.openEditPinPopover(item);
        return;
      }

      const btn = evt.target.closest('button');
      if (!btn) return;
      if (btn.dataset.imgMode) {
        this.setMode(btn.dataset.imgMode);
        return;
      }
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
        this.els.stage.classList.toggle('is-checkerboard', this.checkerboard);
        this.els.checkerBtn.setAttribute('aria-pressed', String(this.checkerboard));
      } else if (action === 'annotate') {
        this.openAnnotation();
      } else if (action === 'cancel-pin') {
        this.hidePinPopover();
      }
    });

    this.els.pinPopover.addEventListener('submit', (evt) => {
      evt.preventDefault();
      this.commitPinPopover();
    });

    const onImageReady = () => {
      if (!this.els?.img?.isConnected) return;
      const nw = this.els.img.naturalWidth;
      const nh = this.els.img.naturalHeight;
      const sizeText = this.artifact.sizeBytes > 0 ? ` · ${formatBytes(this.artifact.sizeBytes)}` : '';
      this.els.dimChip.textContent = `${nw}×${nh}${sizeText}`;
      this.fitToStage();
      this.els.img.classList.remove('is-loading');
      this.renderPinsOverlay();
    };

    this.els.img.addEventListener('load', () => {
      if (typeof this.els.img.decode === 'function') {
        this.els.img.decode().then(onImageReady, onImageReady);
      } else {
        onImageReady();
      }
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

    this.els.stage.addEventListener('pointerdown', (evt) => {
      if (evt.button !== 0) return;
      if (evt.target.closest('.inline-popover, [data-img-pin-id]')) return;

      if (this.mode === 'pin') {
        const imgRect = this.els.img.getBoundingClientRect();
        if (
          evt.clientX >= imgRect.left &&
          evt.clientX <= imgRect.right &&
          evt.clientY >= imgRect.top &&
          evt.clientY <= imgRect.bottom
        ) {
          evt.preventDefault();
          const nx = Math.min(1, Math.max(0, (evt.clientX - imgRect.left) / Math.max(1, imgRect.width)));
          const ny = Math.min(1, Math.max(0, (evt.clientY - imgRect.top) / Math.max(1, imgRect.height)));
          this.openCreatePinPopover(nx, ny, evt.clientX, evt.clientY);
        }
        return;
      }

      evt.preventDefault();
      this.dragging = true;
      this.els.stage.classList.add('is-panning');
      this.dragStart = { x: evt.clientX, y: evt.clientY, panX: this.panX, panY: this.panY };
    });

    window.addEventListener('pointermove', this._onWindowMove);
    window.addEventListener('pointerup', this._onWindowUp);
    window.addEventListener('resize', this._onResize);
  }

  setMode(mode) {
    this.mode = mode === 'pin' ? 'pin' : 'view';
    this.els.stage.classList.toggle('is-pin-mode', this.mode === 'pin');
    this.els.modeSeg.querySelectorAll('[data-img-mode]').forEach((b) => {
      b.classList.toggle('active', b.dataset.imgMode === this.mode);
    });
    syncSegmentedIndicator(this.els.modeSeg, '.active');
    if (this.mode !== 'pin') this.hidePinPopover();
  }

  openCreatePinPopover(nx, ny, clientX, clientY) {
    const nextIdx = this.dock.getItems().length + 1;
    this.pendingPin = { mode: 'create', nx: Number(nx.toFixed(4)), ny: Number(ny.toFixed(4)), index: nextIdx };
    this.showPinPopoverAt(clientX, clientY, nextIdx, '');
  }

  openEditPinPopover(item) {
    const s = item.shape || item;
    const imgRect = this.els.img.getBoundingClientRect();
    const cx = imgRect.left + (s.x || 0) * imgRect.width;
    const cy = imgRect.top + (s.y || 0) * imgRect.height;
    this.pendingPin = { mode: 'edit', editId: item.id, nx: s.x, ny: s.y, index: item.index };
    this.showPinPopoverAt(cx, cy, item.index, s.label || '');
  }

  showPinPopoverAt(clientX, clientY, badgeNum, initialText) {
    const stageRect = this.els.stage.getBoundingClientRect();
    const pop = this.els.pinPopover;
    this.els.pinBadge.textContent = String(badgeNum);
    this.els.pinBadge.style.background = '#ef4444';
    this.els.pinInput.value = initialText;
    pop.classList.remove('hidden');

    const localX = clientX - stageRect.left;
    const localY = clientY - stageRect.top;
    const maxL = Math.max(8, stageRect.width - 300);
    const maxT = Math.max(8, stageRect.height - 48);
    pop.style.left = `${Math.min(maxL, Math.max(8, localX + 14))}px`;
    pop.style.top = `${Math.min(maxT, Math.max(8, localY - 18))}px`;
    setTimeout(() => {
      this.els.pinInput.focus();
      this.els.pinInput.select();
    }, 10);
  }

  hidePinPopover() {
    this.pendingPin = null;
    this.els.pinPopover.classList.add('hidden');
  }

  commitPinPopover() {
    if (!this.pendingPin) return;
    const label = this.els.pinInput.value.trim();
    if (!label) {
      this.onToast?.('请填写钉标批注说明', 'info');
      this.els.pinInput.focus();
      return;
    }
    const { mode, editId, nx, ny } = this.pendingPin;
    const nw = this.els.img.naturalWidth || 0;
    const nh = this.els.img.naturalHeight || 0;
    const pxSuffix = nw && nh ? ` (${Math.round(nx * nw)}px, ${Math.round(ny * nh)}px)` : '';

    const shape = {
      type: 'pin',
      color: '#ef4444',
      x: nx,
      y: ny,
      label,
    };

    if (mode === 'edit' && editId) {
      this.dock.updateItem(editId, {
        shape,
        targetSummary: `钉标${pxSuffix}`,
      });
    } else {
      this.dock.addItem({
        shape,
        targetSummary: `钉标${pxSuffix}`,
      });
    }
    this.hidePinPopover();
    this.renderPinsOverlay();
  }

  renderPinsOverlay() {
    if (!this.els?.pinsLayer || !this.dock) return;
    const items = this.dock.getItems();
    const invScale = this.zoom && this.zoom !== 1 ? 1 / this.zoom : 1;
    this.els.pinsLayer.innerHTML = items
      .map((item) => {
        const s = item.shape || item;
        const isHi = this.highlightedPinId === item.id;
        return `<button
          type="button"
          class="wa-pin-badge${isHi ? ' is-highlighted' : ''}"
          data-img-pin-id="${escapeHtml(item.id)}"
          title="${escapeHtml(`#${item.index} ${s.label || ''}`)}"
          style="left:${(s.x || 0) * 100}%;top:${(s.y || 0) * 100}%;--pin-color:${escapeHtml(
            s.color || '#ef4444'
          )};transform:translate(-50%,-50%) scale(${invScale})"
        >${item.index}</button>`;
      })
      .join('');
  }

  renderBakedPinImages(items) {
    const img = this.els.img;
    if (!img || !img.complete || !img.naturalWidth) return null;
    const w = img.naturalWidth;
    const h = img.naturalHeight;
    const rawCanvas = document.createElement('canvas');
    rawCanvas.width = w;
    rawCanvas.height = h;
    rawCanvas.getContext('2d').drawImage(img, 0, 0, w, h);
    const rawDataUrl = rawCanvas.toDataURL('image/png');

    const annCanvas = document.createElement('canvas');
    annCanvas.width = w;
    annCanvas.height = h;
    const ctx = annCanvas.getContext('2d');
    ctx.drawImage(img, 0, 0, w, h);

    const baseScale = Math.max(1, Math.min(w, h) / 760);
    for (const item of items) {
      const s = item.shape || item;
      const px = (s.x || 0) * w;
      const py = (s.y || 0) * h;
      const r = Math.max(14, 15 * baseScale);
      ctx.save();
      ctx.beginPath();
      ctx.arc(px, py, r, 0, Math.PI * 2);
      ctx.fillStyle = s.color || '#ef4444';
      ctx.fill();
      ctx.lineWidth = Math.max(2, 2.5 * baseScale);
      ctx.strokeStyle = '#ffffff';
      ctx.stroke();

      ctx.fillStyle = '#ffffff';
      ctx.font = `700 ${Math.round(r * 1.15)}px -apple-system, BlinkMacSystemFont, sans-serif`;
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      ctx.fillText(String(item.index), px, py + 0.5);
      ctx.restore();
    }

    return {
      annotatedImageBase64: stripDataUrlPrefix(annCanvas.toDataURL('image/png')),
      rawImageBase64: stripDataUrlPrefix(rawDataUrl),
    };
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
    this.els.stage.classList.remove('is-panning');
  }

  fitToStage() {
    const nw = this.els.img.naturalWidth;
    const nh = this.els.img.naturalHeight;
    if (!nw || !nh) return;
    const sw = Math.max(200, this.els.stage.clientWidth - 48);
    const sh = Math.max(200, this.els.stage.clientHeight - 48);
    this.fitZoom = Math.min(1, sw / nw, sh / nh);
    this.panX = 0;
    this.panY = 0;
    this.setZoom(this.fitZoom);
  }

  setZoom(next) {
    this.zoom = Math.min(8, Math.max(0.1, next));
    this.els.zoomChip.textContent = `${Math.round(this.zoom * 100)}%`;
    this.applyTransform();
    this.renderPinsOverlay();
  }

  applyTransform() {
    this.els.canvasWrap.style.transform = `translate3d(${this.panX}px, ${this.panY}px, 0) scale(${this.zoom})`;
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
    window.removeEventListener('pointermove', this._onWindowMove);
    window.removeEventListener('pointerup', this._onWindowUp);
    window.removeEventListener('resize', this._onResize);
  }
}

class VideoViewer {
  constructor(container, { task = null, artifact, userUploads = [], onAnnotate, onFeedbackSubmitted, onToast }) {
    this.container = container;
    this.task = task;
    this.artifact = artifact;
    this.userUploads = userUploads;
    this.onAnnotate = onAnnotate;
    this.onFeedbackSubmitted = onFeedbackSubmitted;
    this.onToast = onToast;

    this.render();
    this.initTimelineAnnotator();
    this.bindEvents();
  }

  setTaskContext({ task, userUploads }) {
    if (task) this.task = task;
    if (Array.isArray(userUploads)) this.userUploads = userUploads;
    this.dock?.setTaskContext({ task: this.task, userUploads: this.userUploads });
  }

  render() {
    const src = artifactContentUrl(this.artifact.id);
    const downloadHref = artifactContentUrl(this.artifact.id, { download: true });

    this.container.innerHTML = `
      <div class="viewer-shell video-viewer">
        <div class="viewer-toolbar">
          <div class="toolbar-group">
            <div class="toolbar-cluster">
              <span class="meta-chip mono tabular" data-el="time-chip">00:00.0</span>
              <span class="meta-chip subtle">时间轴批注 (HTTP 206)</span>
              ${
                this.artifact.sizeBytes > 0
                  ? `<span class="meta-chip subtle mono tabular">${formatBytes(this.artifact.sizeBytes)}</span>`
                  : ''
              }
            </div>
          </div>
          <div class="toolbar-group">
            <a class="btn btn-sm btn-secondary" href="${downloadHref}" download>下载原文件</a>
            <span class="toolbar-divider" aria-hidden="true"></span>
            <div class="toolbar-cluster">
              <button type="button" class="btn btn-sm btn-secondary" data-action="capture-frame" data-tip="截取当前帧并用画笔/箭头圈选画面局部">截取帧画图</button>
              <button type="button" class="btn btn-sm btn-primary" data-action="mark-timestamp" data-tip="在当前播放时间点打标批注（快捷键 M）">标记当前时间点</button>
            </div>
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
        <div class="vt-slot" data-el="vt-slot"></div>
        <div class="dock-slot hidden" data-el="dock-slot"></div>
      </div>
    `;

    this.els = {
      root: this.container.firstElementChild,
      video: this.container.querySelector('[data-el="video"]'),
      timeChip: this.container.querySelector('[data-el="time-chip"]'),
      vtSlot: this.container.querySelector('[data-el="vt-slot"]'),
      dockSlot: this.container.querySelector('[data-el="dock-slot"]'),
    };
  }

  initTimelineAnnotator() {
    this.dock = new AnnotationDraftDock(this.els.dockSlot, {
      task: this.task,
      artifact: this.artifact,
      annotationMode: 'video_timeline',
      userUploads: this.userUploads,
      getContextNote: () => {
        const dur = Number(this.els.video?.duration) || 0;
        const dim =
          this.els.video?.videoWidth && this.els.video?.videoHeight
            ? ` · ${this.els.video.videoWidth}×${this.els.video.videoHeight}`
            : '';
        return dur > 0 ? `视频总长 ${formatTimecode(dur)}${dim}` : this.artifact.title;
      },
      onHighlightItem: (item) => this.timeline?.highlightDraftItem(item),
      onFocusItem: (item) => this.timeline?.focusDraftItem(item),
      onChange: () => this.timeline?.renderTrack(),
      onSubmitted: (res) => {
        this.timeline?.renderTrack();
        this.onFeedbackSubmitted?.(res);
      },
      onToast: (msg, tone) => this.onToast?.(msg, tone),
    });

    this.timeline = new VideoTimelineAnnotator({
      videoEl: this.els.video,
      mountEl: this.els.vtSlot,
      dock: this.dock,
      onToast: (msg, tone) => this.onToast?.(msg, tone),
    });
  }

  bindEvents() {
    this.els.video.addEventListener('timeupdate', () => {
      const label = formatVideoTimestamp(this.els.video.currentTime).replace('视频位置 ', '');
      this.els.timeChip.textContent = label;
    });

    this.els.root.addEventListener('click', (evt) => {
      const btn = evt.target.closest('button');
      if (!btn) return;
      if (btn.dataset.action === 'capture-frame') {
        this.captureCurrentFrame();
      } else if (btn.dataset.action === 'mark-timestamp') {
        this.timeline?.openPointComposer(this.els.video.currentTime || 0);
      }
    });
  }

  focusAnnotation(ann) {
    this.timeline?.focusSubmittedAnnotation(ann);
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
    this.timeline?.destroy();
    if (this.els?.video) {
      this.els.video.pause();
      this.els.video.removeAttribute('src');
      this.els.video.load();
    }
  }
}

class MarkdownViewer {
  constructor(container, { task = null, artifact, userUploads = [], onAnnotate, onFeedbackSubmitted, onToast }) {
    this.container = container;
    this.task = task;
    this.artifact = artifact;
    this.userUploads = userUploads;
    this.onAnnotate = onAnnotate;
    this.onFeedbackSubmitted = onFeedbackSubmitted;
    this.onToast = onToast;
    this.mode = 'rendered';
    this.rawText = '';
    this.destroyed = false;
    this.stopLoader = null;
    this.textAnnotator = null;
    this.codeAnnotator = null;

    this.render();
    this.initDock();
    this.bindEvents();
    this.loadContent();
  }

  setTaskContext({ task, userUploads }) {
    if (task) this.task = task;
    if (Array.isArray(userUploads)) this.userUploads = userUploads;
    this.dock?.setTaskContext({ task: this.task, userUploads: this.userUploads });
  }

  render() {
    const downloadHref = artifactContentUrl(this.artifact.id, { download: true });

    this.container.innerHTML = `
      <div class="viewer-shell markdown-viewer">
        <div class="viewer-toolbar">
          <div class="toolbar-group">
            <div class="segmented" data-el="md-seg" role="group" aria-label="Markdown 视图模式">
              <button type="button" class="seg-btn is-active" data-mode="rendered" data-label="渲染视图">渲染视图</button>
              <button type="button" class="seg-btn" data-mode="source" data-label="源码行批注">源码行批注</button>
            </div>
            <span class="toolbar-divider" aria-hidden="true"></span>
            <div class="toolbar-cluster">
              <span class="meta-chip subtle" data-el="md-hint">选中任意文本即可划线批注 · 自动映射章节与源码行号</span>
              ${
                this.artifact.sizeBytes > 0
                  ? `<span class="meta-chip subtle mono tabular">${formatBytes(this.artifact.sizeBytes)}</span>`
                  : ''
              }
            </div>
          </div>
          <div class="toolbar-group">
            <div class="toolbar-cluster">
              <a class="btn btn-sm btn-secondary" href="${downloadHref}" download>下载原文件</a>
              <button type="button" class="btn btn-sm btn-ghost" data-action="snapshot" data-tip="仅在需要视觉画图批注排版时使用">截图画图</button>
            </div>
          </div>
        </div>
        <div class="markdown-stage" data-el="stage">
          <div class="empty-state">
            <div class="curve-loader-slot" data-el="md-loader"></div>
            <div class="empty-desc">正在加载 Markdown 文档…</div>
          </div>
        </div>
        <div class="dock-slot hidden" data-el="dock-slot"></div>
      </div>
    `;

    this.els = {
      root: this.container.firstElementChild,
      stage: this.container.querySelector('[data-el="stage"]'),
      seg: this.container.querySelector('[data-el="md-seg"]'),
      hint: this.container.querySelector('[data-el="md-hint"]'),
      loader: this.container.querySelector('[data-el="md-loader"]'),
      dockSlot: this.container.querySelector('[data-el="dock-slot"]'),
      snapshotBtn: this.container.querySelector('[data-action="snapshot"]'),
    };
    this.stopLoader = mountCurveLoader(this.els.loader, { size: 26, state: 'working' });
    requestAnimationFrame(() => syncSegmentedIndicator(this.els.seg, '.is-active'));
  }

  initDock() {
    this.dock = new AnnotationDraftDock(this.els.dockSlot, {
      task: this.task,
      artifact: this.artifact,
      annotationMode: 'text_highlight',
      userUploads: this.userUploads,
      getContextNote: () =>
        `Markdown 文档 · ${this.artifact.filename || this.artifact.title}（${
          this.mode === 'rendered' ? '划线批注' : '源码行批注'
        }）`,
      onHighlightItem: (item) => {
        this.textAnnotator?.highlightDraftItem(item);
        this.codeAnnotator?.highlightDraftItem(item);
      },
      onFocusItem: (item) => {
        if (!item) return;
        const s = item.shape || item;
        if (s.type === 'code_line' && this.mode !== 'source') {
          this.switchMode('source');
          setTimeout(() => this.codeAnnotator?.focusDraftItem(item), 40);
        } else if (s.type === 'text_highlight' && this.mode !== 'rendered') {
          this.switchMode('rendered');
          setTimeout(() => this.textAnnotator?.focusDraftItem(item), 40);
        } else {
          this.textAnnotator?.focusDraftItem(item);
          this.codeAnnotator?.focusDraftItem(item);
        }
      },
      onChange: () => {
        this.textAnnotator?.reapplyAllMarks();
        this.codeAnnotator?.render();
      },
      onSubmitted: (res) => {
        this.textAnnotator?.reapplyAllMarks();
        this.codeAnnotator?.render();
        this.onFeedbackSubmitted?.(res);
      },
      onToast: (msg, tone) => this.onToast?.(msg, tone),
    });
  }

  switchMode(nextMode) {
    this.mode = nextMode === 'source' ? 'source' : 'rendered';
    this.els.seg.querySelectorAll('[data-mode]').forEach((el) => {
      el.classList.toggle('is-active', el.dataset.mode === this.mode);
    });
    syncSegmentedIndicator(this.els.seg, '.is-active');
    this.els.hint.textContent =
      this.mode === 'rendered'
        ? '选中任意文本即可划线批注 · 自动映射章节与源码行号'
        : '点击行号或 Shift+点击选择多行区间 · 支持建议替换文案';
    this.renderBody();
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
        this.switchMode(btn.dataset.mode);
      } else if (btn.dataset.action === 'snapshot') {
        this.captureSnapshot();
      }
    });
  }

  async loadContent() {
    try {
      this.rawText = await fetchArtifactText(this.artifact.id);
      if (this.destroyed) return;
      this.stopLoader?.();
      this.renderBody();
    } catch (err) {
      if (this.destroyed) return;
      this.stopLoader?.();
      this.els.stage.innerHTML = `
        <div class="empty-state">
          <div class="empty-title">读取文档失败</div>
          <div class="empty-desc">${escapeHtml(err.message)}</div>
        </div>
      `;
    }
  }

  destroySubAnnotators() {
    this.textAnnotator?.destroy();
    this.textAnnotator = null;
    this.codeAnnotator?.destroy();
    this.codeAnnotator = null;
  }

  renderBody() {
    this.destroySubAnnotators();
    if (this.mode === 'source') {
      this.els.stage.innerHTML = '<div class="markdown-source-host" data-el="source-host"></div>';
      const host = this.els.stage.querySelector('[data-el="source-host"]');
      this.codeAnnotator = new CodeLineAnnotator({
        container: host,
        rawText: this.rawText,
        filePath: this.artifact.filename || this.artifact.title || 'document.md',
        dock: this.dock,
        onToast: (msg, tone) => this.onToast?.(msg, tone),
      });
    } else {
      this.els.stage.innerHTML = `<article class="markdown-body" data-el="capture-target">${renderMarkdown(
        this.rawText
      )}</article>`;
      const article = this.els.stage.querySelector('.markdown-body');
      this.textAnnotator = new TextHighlightAnnotator({
        rootEl: article,
        rawText: this.rawText,
        filePath: this.artifact.filename || this.artifact.title || 'document.md',
        dock: this.dock,
        onToast: (msg, tone) => this.onToast?.(msg, tone),
      });
    }
  }

  focusAnnotation(ann) {
    if (!ann) return;
    if (ann.type === 'code_line') {
      if (this.mode !== 'source') this.switchMode('source');
      setTimeout(() => this.codeAnnotator?.focusSubmittedAnnotation(ann), 60);
    } else if (ann.type === 'text_highlight') {
      if (this.mode !== 'rendered') this.switchMode('rendered');
      setTimeout(() => this.textAnnotator?.focusSubmittedAnnotation(ann), 60);
    }
  }

  async captureSnapshot() {
    const target = this.els.stage.querySelector('[data-el="capture-target"]');
    if (!target) return;
    await withLockedButton(this.els.snapshotBtn, async () => {
      try {
        const stageRect = this.els.stage.getBoundingClientRect();
        const targetRect = target.getBoundingClientRect();
        const width = Math.min(Math.round(targetRect.width), Math.round(stageRect.width));
        const height = Math.min(
          Math.round(targetRect.height),
          Math.max(480, Math.round(stageRect.height - 20))
        );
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
      }
    });
  }

  destroy() {
    this.destroyed = true;
    this.destroySubAnnotators();
    this.stopLoader?.();
  }
}

class FileViewer {
  constructor(container, { task = null, artifact, userUploads = [], onFeedbackSubmitted, onToast }) {
    this.container = container;
    this.task = task;
    this.artifact = artifact;
    this.userUploads = userUploads;
    this.onFeedbackSubmitted = onFeedbackSubmitted;
    this.onToast = onToast;
    this.destroyed = false;
    this.codeAnnotator = null;
    this.pdfAnnotator = null;
    this.dock = null;

    if (isPdfArtifact(this.artifact)) {
      this.renderPdfView();
    } else if (isTextPreviewableArtifact(this.artifact)) {
      this.renderCodeTextView();
      this.loadCodeTextContent();
    } else {
      this.renderBinaryCardView();
    }
  }

  setTaskContext({ task, userUploads }) {
    if (task) this.task = task;
    if (Array.isArray(userUploads)) this.userUploads = userUploads;
    this.dock?.setTaskContext({ task: this.task, userUploads: this.userUploads });
  }

  renderCodeTextView() {
    const art = this.artifact;
    const downloadHref = artifactContentUrl(art.id, { download: true });
    const localPath = art.storagePath || art.metadata?.originalPath || '';

    this.container.innerHTML = `
      <div class="viewer-shell file-code-viewer">
        <div class="viewer-toolbar">
          <div class="toolbar-group">
            <span class="meta-chip mono">${escapeHtml(art.filename || art.title)}</span>
            <span class="toolbar-divider" aria-hidden="true"></span>
            <div class="toolbar-cluster">
              <span class="meta-chip subtle">点击行号或划选代码即可行级批注 · Shift+点击多行</span>
              ${art.sizeBytes > 0 ? `<span class="meta-chip subtle mono tabular">${formatBytes(art.sizeBytes)}</span>` : ''}
            </div>
          </div>
          <div class="toolbar-group">
            <div class="toolbar-cluster">
              ${
                localPath
                  ? `<button type="button" class="btn btn-sm btn-ghost mono" data-copy-path="${escapeHtml(localPath)}" data-tip="点击复制本地路径">复制路径</button>`
                  : ''
              }
              <a class="btn btn-sm btn-secondary" href="${downloadHref}" download>下载原文件</a>
            </div>
          </div>
        </div>
        <div class="code-viewer-stage" data-el="code-stage">
          <div class="empty-state">
            <div class="empty-desc">正在加载文本内容…</div>
          </div>
        </div>
        <div class="dock-slot hidden" data-el="dock-slot"></div>
      </div>
    `;

    this.els = {
      codeStage: this.container.querySelector('[data-el="code-stage"]'),
      dockSlot: this.container.querySelector('[data-el="dock-slot"]'),
    };

    this.dock = new AnnotationDraftDock(this.els.dockSlot, {
      task: this.task,
      artifact: this.artifact,
      annotationMode: 'code_line',
      userUploads: this.userUploads,
      getContextNote: () => `代码 / 文本文件 · ${this.artifact.filename || this.artifact.title}`,
      onHighlightItem: (item) => this.codeAnnotator?.highlightDraftItem(item),
      onFocusItem: (item) => this.codeAnnotator?.focusDraftItem(item),
      onChange: () => this.codeAnnotator?.render(),
      onSubmitted: (res) => {
        this.codeAnnotator?.render();
        this.onFeedbackSubmitted?.(res);
      },
      onToast: (msg, tone) => this.onToast?.(msg, tone),
    });

    const copyBtn = this.container.querySelector('[data-copy-path]');
    if (copyBtn) {
      copyBtn.addEventListener('click', async () => {
        const ok = await copyToClipboard(copyBtn.dataset.copyPath);
        this.onToast?.(ok ? '已复制本地文件路径' : '复制失败', ok ? 'success' : 'error');
      });
    }
  }

  async loadCodeTextContent() {
    try {
      const content = await fetchArtifactText(this.artifact.id);
      if (this.destroyed) return;
      this.codeAnnotator = new CodeLineAnnotator({
        container: this.els.codeStage,
        rawText: content,
        filePath: this.artifact.filename || this.artifact.title || 'file.txt',
        dock: this.dock,
        onToast: (msg, tone) => this.onToast?.(msg, tone),
      });
    } catch (err) {
      if (this.destroyed) return;
      this.els.codeStage.innerHTML = `
        <div class="empty-state">
          <div class="empty-title">读取文本失败</div>
          <div class="empty-desc">${escapeHtml(err.message)}</div>
        </div>
      `;
    }
  }

  renderPdfView() {
    const art = this.artifact;
    const pdfUrl = artifactContentUrl(art.id);
    const downloadHref = artifactContentUrl(art.id, { download: true });

    this.container.innerHTML = `
      <div class="viewer-shell pdf-viewer">
        <div class="viewer-toolbar">
          <div class="toolbar-group">
            <span class="meta-chip mono">${escapeHtml(art.filename || art.title)}</span>
            <span class="toolbar-divider" aria-hidden="true"></span>
            <div class="toolbar-cluster">
              <span class="meta-chip subtle">PDF 嵌入式预览 · 支持页码与引文批注</span>
              ${art.sizeBytes > 0 ? `<span class="meta-chip subtle mono tabular">${formatBytes(art.sizeBytes)}</span>` : ''}
            </div>
          </div>
          <div class="toolbar-group">
            <a class="btn btn-sm btn-secondary" href="${downloadHref}" download>下载 PDF</a>
          </div>
        </div>
        <div class="pdf-bar-slot" data-el="pdf-bar"></div>
        <div class="pdf-stage">
          <iframe class="pdf-iframe" data-el="pdf-iframe" data-base-src="${pdfUrl}" src="${pdfUrl}" title="${escapeHtml(art.title)}"></iframe>
        </div>
        <div class="dock-slot hidden" data-el="dock-slot"></div>
      </div>
    `;

    this.els = {
      pdfBar: this.container.querySelector('[data-el="pdf-bar"]'),
      pdfIframe: this.container.querySelector('[data-el="pdf-iframe"]'),
      dockSlot: this.container.querySelector('[data-el="dock-slot"]'),
    };

    this.dock = new AnnotationDraftDock(this.els.dockSlot, {
      task: this.task,
      artifact: this.artifact,
      annotationMode: 'pdf_page',
      userUploads: this.userUploads,
      getContextNote: () => `PDF 文档 · ${this.artifact.filename || this.artifact.title}`,
      onFocusItem: (item) => {
        const p = item?.shape?.textAnchor?.pageNumber;
        if (p) this.pdfAnnotator?.jumpToPage(p);
      },
      onSubmitted: (res) => this.onFeedbackSubmitted?.(res),
      onToast: (msg, tone) => this.onToast?.(msg, tone),
    });

    this.pdfAnnotator = new PdfPageAnnotator({
      barEl: this.els.pdfBar,
      iframeEl: this.els.pdfIframe,
      filePath: art.filename || art.title,
      dock: this.dock,
      onToast: (msg, tone) => this.onToast?.(msg, tone),
    });
  }

  renderBinaryCardView() {
    const art = this.artifact;
    const downloadHref = artifactContentUrl(art.id, { download: true });
    const isUser = art.source === 'user';
    const localPath = art.storagePath || art.metadata?.originalPath || '';

    this.container.innerHTML = `
      <div class="viewer-shell file-viewer">
        <div class="file-stage">
          <div class="file-card">
            <div class="file-card-left">
              <div class="file-card-icon" aria-hidden="true">${kindIconSvg(art.kind)}</div>
              <div class="file-card-info">
                <div class="file-card-name" data-tip-overflow="${escapeHtml(art.filename || art.title)}">${escapeHtml(
                  art.filename || art.title
                )}</div>
                <div class="file-card-meta">
                  ${isUser ? '<span class="source-tag-user">我上传</span>' : '<span>Agent 提交</span>'}
                  <span class="tabular">第 ${art.round} 轮</span>
                  <span class="mono">${escapeHtml(art.mimeType || 'application/octet-stream')}</span>
                  <span class="mono tabular">${formatBytes(art.sizeBytes)}</span>
                  <span data-tip="${escapeHtml(formatFullTime(art.createdAt))}">${formatRelativeTime(art.createdAt)}</span>
                </div>
                ${
                  localPath
                    ? `<div class="file-card-meta">
                        <button type="button" class="meta-copy-btn mono" data-copy-path="${escapeHtml(
                          localPath
                        )}" data-tip="点击复制本地路径">${escapeHtml(middleTruncate(localPath, 46, 20))}</button>
                      </div>`
                    : ''
                }
              </div>
            </div>
            <a class="btn btn-primary" href="${downloadHref}" download>下载原文件</a>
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

  focusAnnotation(ann) {
    if (!ann) return;
    if (ann.type === 'code_line') {
      this.codeAnnotator?.focusSubmittedAnnotation(ann);
    } else if (ann.type === 'pdf_page' && ann.textAnchor?.pageNumber) {
      this.pdfAnnotator?.jumpToPage(ann.textAnchor.pageNumber);
    }
  }

  destroy() {
    this.destroyed = true;
    this.codeAnnotator?.destroy();
  }
}

// MARK: - Main Momus Application Controller

class MomusApp {
  constructor() {
    // Tip 023: Enable iOS Safari :active touch responsiveness
    document.addEventListener('touchstart', () => {}, { passive: true });

    this.toast = new ToastManager();
    this.tooltips = new TooltipManager();

    let savedFeedbackOpen = true;
    try {
      const stored = localStorage.getItem(FEEDBACK_PREF_KEY);
      if (stored === 'false') savedFeedbackOpen = false;
    } catch {
      // ignore
    }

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
      desktopFeedbackPref: savedFeedbackOpen,
      feedbackOpen: false,
      mobileSidebarOpen: false,
    };

    this.currentViewer = null;
    this.mountedArtifactId = null;
    this.mountedArtifactKind = null;
    this.searchDebounce = null;
    this.sseRefreshTimer = null;
    this.healthTimer = null;
    this.dragDepth = 0;
    this._wasCompact = this.isCompactViewport();

    this.cacheElements();
    this.initStaticChrome();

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
    this.applyPanelState();
    this.startRealtime();
    this.boot();
  }

  cacheElements() {
    this.els = {
      app: document.getElementById('app'),
      drawerBackdrop: document.getElementById('drawer-backdrop'),
      sidebar: document.getElementById('sidebar'),
      brandHomeLink: document.getElementById('brand-home-link'),
      themeSwitch: document.getElementById('theme-switch'),
      telemetryTrigger: document.getElementById('telemetry-trigger'),
      sseIndicator: document.getElementById('sse-indicator'),
      sseLabel: document.getElementById('sse-label'),
      daemonMemBadge: document.getElementById('daemon-mem-badge'),

      searchInput: document.getElementById('search-input'),
      searchKbd: document.getElementById('search-kbd'),
      searchClear: document.getElementById('search-clear'),
      statusTabs: document.getElementById('status-tabs'),
      projectFilter: document.getElementById('project-filter'),
      agentFilter: document.getElementById('agent-filter'),
      archivedToggle: document.getElementById('archived-toggle'),
      taskList: document.getElementById('task-list'),

      welcomeView: document.getElementById('welcome-view'),
      welcomeMenuBtn: document.getElementById('welcome-menu-btn'),
      welcomeWireframe: document.getElementById('welcome-wireframe'),
      copySampleCmd: document.getElementById('copy-sample-cmd'),
      sampleCliCmd: document.getElementById('sample-cli-cmd'),
      welcomeEndpoints: document.getElementById('welcome-endpoints'),

      taskWorkspace: document.getElementById('task-workspace'),
      dropzoneOverlay: document.getElementById('dropzone-overlay'),
      mobileSidebarBtn: document.getElementById('mobile-sidebar-btn'),
      taskStatusDot: document.getElementById('task-status-dot'),
      taskTitle: document.getElementById('task-title'),
      taskStatusLabel: document.getElementById('task-status-label'),
      taskAgentDot: document.getElementById('task-agent-dot'),
      taskAgentName: document.getElementById('task-agent-name'),
      taskSessionBtn: document.getElementById('task-session-btn'),
      taskSessionText: document.getElementById('task-session-text'),
      taskProjectName: document.getElementById('task-project-name'),
      taskIdText: document.getElementById('task-id-text'),
      roundSelect: document.getElementById('round-select'),
      uploadInput: document.getElementById('upload-input'),
      approveTaskBtn: document.getElementById('approve-task-btn'),
      toggleFeedbackBtn: document.getElementById('toggle-feedback-btn'),
      feedbackToggleCount: document.getElementById('feedback-toggle-count'),
      taskMoreBtn: document.getElementById('task-more-btn'),
      taskNoteBar: document.getElementById('task-note-bar'),

      stripScrollLeft: document.getElementById('strip-scroll-left'),
      artifactStrip: document.getElementById('artifact-strip'),
      stripScrollRight: document.getElementById('strip-scroll-right'),
      stageContainer: document.getElementById('stage-container'),

      feedbackPanel: document.getElementById('feedback-panel'),
      feedbackCountBadge: document.getElementById('feedback-count-badge'),
      quickCommentBtn: document.getElementById('quick-comment-btn'),
      closeFeedbackBtn: document.getElementById('close-feedback-btn'),
      feedbackList: document.getElementById('feedback-list'),

      studioMount: document.getElementById('studio-mount'),
      lightboxMount: document.getElementById('lightbox-mount'),
      modalMount: document.getElementById('modal-mount'),
    };
  }

  initStaticChrome() {
    // Tip 022: Monochrome wireframe welcome illustration
    if (this.els.welcomeWireframe) {
      this.els.welcomeWireframe.innerHTML = renderWorkspaceWireframeSvg();
    }

    // Tip 008 & 029: Dynamic scroll edge fade masks
    attachScrollEdgeFades(this.els.taskList, { axis: 'y' });
    attachScrollEdgeFades(this.els.artifactStrip, { axis: 'x' });
    attachScrollEdgeFades(this.els.feedbackList, { axis: 'y' });
  }

  // MARK: - Theme

  initTheme() {
    const current = document.documentElement.dataset.theme === 'dark' ? 'dark' : 'light';
    this.applyTheme(current, { persist: false });
  }

  applyTheme(theme, { persist = true } = {}) {
    const normalized = theme === 'dark' ? 'dark' : 'light';
    document.documentElement.dataset.theme = normalized;
    if (persist) {
      try {
        localStorage.setItem(THEME_KEY, normalized);
      } catch {
        // ignore
      }
    }
    this.els.themeSwitch?.querySelectorAll('[data-theme-set]').forEach((btn) => {
      const isMatch = btn.dataset.themeSet === normalized;
      btn.classList.toggle('is-active', isMatch);
      btn.setAttribute('aria-pressed', String(isMatch));
    });
    requestAnimationFrame(() => {
      syncSegmentedIndicator(this.els.themeSwitch, '.is-active');
      syncSegmentedIndicator(this.els.statusTabs, '.is-active');
    });
  }

  // MARK: - Responsive Panel & Drawer State

  isCompactViewport() {
    return window.innerWidth <= 1180;
  }

  isMobileViewport() {
    return window.innerWidth <= 860;
  }

  applyPanelState() {
    const hasTask = Boolean(this.state.activeTaskId && this.state.detail);
    const shouldOpenFeedback = hasTask && this.state.feedbackOpen;
    this.els.app.dataset.feedbackOpen = shouldOpenFeedback ? 'true' : 'false';
    this.els.toggleFeedbackBtn?.setAttribute('aria-pressed', String(shouldOpenFeedback));
    this.els.sidebar.classList.toggle('is-mobile-open', this.state.mobileSidebarOpen);

    const backdropActive =
      (this.isMobileViewport() && this.state.mobileSidebarOpen) ||
      (this.isCompactViewport() && shouldOpenFeedback);
    this.els.drawerBackdrop.classList.toggle('is-open', backdropActive);
  }

  toggleFeedbackPanel(forceState = null) {
    const next = typeof forceState === 'boolean' ? forceState : !this.state.feedbackOpen;
    this.state.feedbackOpen = next;
    if (!this.isCompactViewport()) {
      this.state.desktopFeedbackPref = next;
      try {
        localStorage.setItem(FEEDBACK_PREF_KEY, String(next));
      } catch {
        // ignore
      }
    } else if (next) {
      this.state.mobileSidebarOpen = false;
    }
    this.applyPanelState();
  }

  setMobileSidebar(open) {
    this.state.mobileSidebarOpen = Boolean(open);
    if (open && this.isCompactViewport()) {
      this.state.feedbackOpen = false;
    }
    this.applyPanelState();
  }

  closeMobileDrawers() {
    this.state.mobileSidebarOpen = false;
    if (this.isCompactViewport()) {
      this.state.feedbackOpen = false;
    }
    this.applyPanelState();
  }

  // MARK: - Boot & URL Routing

  async boot() {
    const initialTaskId = this.parseTaskIdFromPath();
    await Promise.all([this.loadHealth(), this.seedFilterOptions(), this.loadTasks()]);

    if (initialTaskId) {
      await this.selectTask(initialTaskId, { pushUrl: false });
    }

    this.healthTimer = setInterval(() => this.loadHealth(), 15000);
    requestAnimationFrame(() => {
      syncSegmentedIndicator(this.els.themeSwitch, '.is-active');
      syncSegmentedIndicator(this.els.statusTabs, '.is-active');
    });
  }

  parseTaskIdFromPath() {
    const match = window.location.pathname.match(/^\/tasks\/([^/]+)\/?$/);
    return match ? decodeURIComponent(match[1]) : null;
  }

  // MARK: - Event Binding

  bindGlobalEvents() {
    // Theme segmented switch
    this.els.themeSwitch.addEventListener('click', (evt) => {
      const btn = evt.target.closest('[data-theme-set]');
      if (!btn) return;
      this.applyTheme(btn.dataset.themeSet);
    });

    // Brand home link
    this.els.brandHomeLink.addEventListener('click', (evt) => {
      evt.preventDefault();
      this.closeMobileDrawers();
      this.clearSelectedTask({ pushUrl: true });
    });

    // Telemetry Popover (memory, workers, LAN URLs)
    this.els.telemetryTrigger.addEventListener('click', () => {
      this.openTelemetryPopover();
    });

    // Copy sample CLI command on Welcome view
    this.els.copySampleCmd?.addEventListener('click', async () => {
      const text = this.els.sampleCliCmd?.textContent?.trim() || '';
      if (!text) return;
      const ok = await copyToClipboard(text);
      if (ok) {
        this.els.copySampleCmd.textContent = '已复制';
        setTimeout(() => {
          if (this.els.copySampleCmd) this.els.copySampleCmd.textContent = '复制命令';
        }, 1400);
        this.showToast('已复制示例命令', 'success');
      } else {
        this.showToast('无法访问剪贴板', 'error');
      }
    });

    // Mobile drawers & right panel toggle
    this.els.welcomeMenuBtn?.addEventListener('click', () => this.setMobileSidebar(true));
    this.els.mobileSidebarBtn?.addEventListener('click', () => this.setMobileSidebar(true));
    this.els.toggleFeedbackBtn?.addEventListener('click', () => this.toggleFeedbackPanel());
    this.els.closeFeedbackBtn?.addEventListener('click', () => this.toggleFeedbackPanel(false));
    this.els.drawerBackdrop?.addEventListener('click', () => this.closeMobileDrawers());

    // Search + `/` shortcut
    const syncSearchChrome = () => {
      const hasQuery = this.els.searchInput.value.length > 0;
      this.els.searchKbd.classList.toggle('hidden', hasQuery);
      this.els.searchClear.classList.toggle('hidden', !hasQuery);
    };

    this.els.searchInput.addEventListener('input', () => {
      syncSearchChrome();
      this.state.filters.q = this.els.searchInput.value.trim();
      clearTimeout(this.searchDebounce);
      this.searchDebounce = setTimeout(() => this.loadTasks(), 160);
    });

    this.els.searchInput.addEventListener('keydown', (evt) => {
      if (evt.key === 'Escape') {
        if (this.els.searchInput.value) {
          this.els.searchInput.value = '';
          this.state.filters.q = '';
          syncSearchChrome();
          this.loadTasks();
        } else {
          this.els.searchInput.blur();
        }
      }
    });

    this.els.searchClear.addEventListener('click', () => {
      this.els.searchInput.value = '';
      this.state.filters.q = '';
      syncSearchChrome();
      this.els.searchInput.focus();
      this.loadTasks();
    });

    window.addEventListener('keydown', (evt) => {
      if (evt.key === '/' && !evt.metaKey && !evt.ctrlKey && !evt.altKey) {
        const active = document.activeElement;
        const isTyping =
          active &&
          (active.tagName === 'INPUT' ||
            active.tagName === 'TEXTAREA' ||
            active.tagName === 'SELECT' ||
            active.isContentEditable);
        if (!isTyping && !this.studio.isOpen) {
          evt.preventDefault();
          if (this.isMobileViewport()) this.setMobileSidebar(true);
          this.els.searchInput.focus();
          this.els.searchInput.select();
        }
      }
    });

    // Status segmented control
    this.els.statusTabs.addEventListener('click', (evt) => {
      const tab = evt.target.closest('.seg-btn');
      if (!tab) return;
      this.state.filters.status = tab.dataset.status || '';
      this.els.archivedToggle.setAttribute('aria-pressed', 'false');
      this.syncStatusTabsUI();
      this.loadTasks();
    });

    // Archived filter toggle
    this.els.archivedToggle.addEventListener('click', () => {
      const showingArchived = this.state.filters.status === 'archived';
      this.state.filters.status = showingArchived ? '' : 'archived';
      this.els.archivedToggle.setAttribute('aria-pressed', String(!showingArchived));
      this.syncStatusTabsUI();
      this.loadTasks();
    });

    // Project & Agent dropdowns
    this.els.projectFilter.addEventListener('change', () => {
      this.state.filters.project = this.els.projectFilter.value;
      this.loadTasks();
    });

    this.els.agentFilter.addEventListener('change', () => {
      this.state.filters.agent = this.els.agentFilter.value;
      this.loadTasks();
    });

    // Task list clicks + Clear Filters button inside empty state
    this.els.taskList.addEventListener('click', async (evt) => {
      if (evt.target.closest('[data-clear-filters="1"]')) {
        this.resetFilters();
        return;
      }
      const card = evt.target.closest('[data-task-id]');
      if (!card) return;
      if (this.isMobileViewport()) this.setMobileSidebar(false);
      await this.selectTask(card.dataset.taskId, { pushUrl: true });
    });

    // Session ID copy in task header
    this.els.taskSessionBtn.addEventListener('click', async () => {
      const sessionId = this.state.detail?.task?.sessionId;
      if (!sessionId) return;
      const ok = await copyToClipboard(sessionId);
      this.showToast(ok ? `已复制完整 Session ID` : '复制失败', ok ? 'success' : 'error');
    });

    // Round select
    this.els.roundSelect.addEventListener('change', () => {
      const val = this.els.roundSelect.value;
      this.state.selectedRound = val === 'all' ? 'all' : Number(val);
      this.ensureSelectedArtifact();
      this.renderArtifactStrip();
      this.syncViewerStage({ keepIfSame: true });
    });

    // Upload input
    this.els.uploadInput.addEventListener('change', () => {
      const files = Array.from(this.els.uploadInput.files || []);
      this.els.uploadInput.value = '';
      if (files.length) {
        this.uploadFiles(files);
      }
    });

    // Approve button (with Tip 028 width-locked busy state)
    this.els.approveTaskBtn.addEventListener('click', () => this.toggleApproveTask());

    // Overflow More menu (Archive with Undo Toast / Copy Link / Permanent Delete Dialog)
    this.els.taskMoreBtn.addEventListener('click', () => this.openTaskMoreMenu());

    // Artifact strip scroll arrows
    this.els.stripScrollLeft?.addEventListener('click', () => {
      this.els.artifactStrip.scrollBy({
        left: -Math.round(this.els.artifactStrip.clientWidth * 0.6),
        behavior: 'smooth',
      });
    });
    this.els.stripScrollRight?.addEventListener('click', () => {
      this.els.artifactStrip.scrollBy({
        left: Math.round(this.els.artifactStrip.clientWidth * 0.6),
        behavior: 'smooth',
      });
    });

    // Artifact strip selection, download & anchored Popconfirm delete
    this.els.artifactStrip.addEventListener('click', (evt) => {
      const delBtn = evt.target.closest('[data-delete-artifact]');
      if (delBtn) {
        evt.stopPropagation();
        this.confirmDeleteArtifact(delBtn, delBtn.dataset.deleteArtifact);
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

    // Feedback Panel actions
    this.els.quickCommentBtn.addEventListener('click', () => this.openTextFeedbackDialog());

    this.els.feedbackList.addEventListener('click', async (evt) => {
      const thumb = evt.target.closest('[data-lightbox-feedback]');
      if (thumb) {
        const fbId = thumb.dataset.lightboxFeedback;
        const fb = this.state.detail?.feedback?.find((f) => f.id === fbId);
        if (fb) this.openLightbox(fb);
        return;
      }

      const focusAnnBtn = evt.target.closest('[data-focus-fb]');
      if (focusAnnBtn) {
        const fb = this.state.detail?.feedback?.find((f) => f.id === focusAnnBtn.dataset.focusFb);
        const idx = Number(focusAnnBtn.dataset.focusAnnIdx);
        const ann = fb?.annotations?.[idx];
        if (fb && ann) {
          this.jumpToFeedbackAnnotation(fb, ann);
        }
        return;
      }

      const jumpArt = evt.target.closest('[data-jump-artifact]');
      if (jumpArt) {
        this.jumpToArtifact(jumpArt.dataset.jumpArtifact);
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
          if (ok) {
            const orig = copyFbBtn.innerHTML;
            copyFbBtn.innerHTML = `${ICONS.check}<span>已复制</span>`;
            setTimeout(() => {
              if (copyFbBtn.isConnected) copyFbBtn.innerHTML = orig;
            }, 1400);
          }
          this.showToast(
            ok ? '已复制完整结构化反馈（含截图与附件本地路径）' : '复制失败',
            ok ? 'success' : 'error'
          );
        }
      }
    });

    // Resize sync for segmented controls & responsive panels
    window.addEventListener('resize', () => {
      const nowCompact = this.isCompactViewport();
      if (nowCompact !== this._wasCompact) {
        this._wasCompact = nowCompact;
        if (nowCompact) {
          this.state.feedbackOpen = false;
        } else {
          this.state.mobileSidebarOpen = false;
          this.state.feedbackOpen = this.state.desktopFeedbackPref;
        }
      }
      syncSegmentedIndicator(this.els.themeSwitch, '.is-active');
      syncSegmentedIndicator(this.els.statusTabs, '.is-active');
      this.applyPanelState();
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

  syncStatusTabsUI() {
    const cur = this.state.filters.status;
    this.els.statusTabs.querySelectorAll('.seg-btn').forEach((btn) => {
      const isActive = cur !== 'archived' && (btn.dataset.status || '') === cur;
      btn.classList.toggle('is-active', isActive);
      btn.setAttribute('aria-selected', String(isActive));
    });
    syncSegmentedIndicator(this.els.statusTabs, '.is-active');
  }

  resetFilters() {
    this.state.filters = { status: '', project: '', agent: '', q: '' };
    this.els.searchInput.value = '';
    this.els.searchKbd.classList.remove('hidden');
    this.els.searchClear.classList.add('hidden');
    this.els.projectFilter.value = '';
    this.els.agentFilter.value = '';
    this.els.archivedToggle.setAttribute('aria-pressed', 'false');
    this.syncStatusTabsUI();
    this.loadTasks();
  }

  hasFileDrag(evt) {
    const types = evt.dataTransfer?.types;
    if (!types) return false;
    return Array.from(types).includes('Files');
  }

  // MARK: - SSE & Daemon Telemetry

  startRealtime() {
    this.eventStream = new MomusEventStream({
      onStateChange: (state, extra) => {
        this.state.sseState = state;
        this.els.sseIndicator.dataset.state = state;
        const labelMap = {
          connected: '实时同步',
          connecting: '连接中',
          reconnecting: '重连中',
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
      this.els.daemonMemBadge.textContent = formatMemoryMB(footprint);
      this.renderWelcomeEndpoints();
    } catch {
      this.els.daemonMemBadge.textContent = '离线';
    }
  }

  openTelemetryPopover() {
    const h = this.state.health;
    const footprint = h?.memory?.physicalFootprintBytes ?? 0;
    const rss = h?.memory?.residentBytes ?? 0;
    const pid = h?.memory?.pid ?? '—';
    const cap = h?.activeCaptureWorkers ?? 0;
    const prev = h?.activeWebPreviews ?? 0;
    const sse = h?.activeSseClients ?? 0;

    const urls = [];
    if (h?.localUrl) urls.push({ label: '本机', url: h.localUrl });
    if (Array.isArray(h?.lanUrls)) {
      h.lanUrls.forEach((u, i) => urls.push({ label: i === 0 ? '局域网' : `地址 ${i + 1}`, url: u }));
    }

    openAnchoredPopover(this.els.telemetryTrigger, {
      className: 'telemetry-popover',
      align: 'start',
      contentHtml: `
        <div class="telemetry-pop-row">
          <span class="telemetry-pop-label">常驻服务</span>
          <span class="telemetry-pop-val mono">v${escapeHtml(h?.version || '0.1.0')} · PID ${escapeHtml(String(pid))}</span>
        </div>
        <div class="telemetry-pop-row">
          <span class="telemetry-pop-label">物理内存</span>
          <span class="telemetry-pop-val mono tabular">${formatMemoryMB(footprint)} (RSS ${formatMemoryMB(rss)})</span>
        </div>
        <div class="telemetry-pop-row">
          <span class="telemetry-pop-label">活跃通道</span>
          <span class="telemetry-pop-val tabular">采集 ${cap} · 预览 ${prev} · SSE ${sse}</span>
        </div>
        ${
          urls.length > 0
            ? `<div class="telemetry-pop-urls">
                ${urls
                  .map(
                    (item) => `
                    <button type="button" class="telemetry-url-btn" data-copy-url="${escapeHtml(item.url)}">
                      <span class="telemetry-url-meta">
                        <span class="telemetry-url-tag">${escapeHtml(item.label)}</span>
                        <span class="telemetry-url-href mono">${escapeHtml(item.url)}</span>
                      </span>
                      ${ICONS.copy}
                    </button>`
                  )
                  .join('')}
              </div>`
            : ''
        }
      `,
      onMount: (panel, close) => {
        panel.addEventListener('click', async (evt) => {
          const btn = evt.target.closest('[data-copy-url]');
          if (!btn) return;
          const ok = await copyToClipboard(btn.dataset.copyUrl);
          this.showToast(ok ? `已复制 ${btn.dataset.copyUrl}` : '复制失败', ok ? 'success' : 'error');
          close(false);
        });
      },
    });
  }

  renderWelcomeEndpoints() {
    const h = this.state.health;
    if (!h || !this.els.welcomeEndpoints) return;
    const urls = [];
    if (h.localUrl) urls.push({ label: '本机', url: h.localUrl });
    if (Array.isArray(h.lanUrls)) {
      h.lanUrls.forEach((u, idx) => urls.push({ label: idx === 0 ? '局域网 / 远程' : '备选地址', url: u }));
    }
    this.els.welcomeEndpoints.innerHTML = urls
      .map(
        (item) =>
          `<button type="button" class="endpoint-chip" data-welcome-copy="${escapeHtml(
            item.url
          )}" data-tip="点击复制访问地址">${escapeHtml(item.label)} · ${escapeHtml(item.url)}</button>`
      )
      .join('');

    this.els.welcomeEndpoints.querySelectorAll('[data-welcome-copy]').forEach((btn) => {
      btn.addEventListener('click', async () => {
        const ok = await copyToClipboard(btn.dataset.welcomeCopy);
        this.showToast(ok ? `已复制 ${btn.dataset.welcomeCopy}` : '复制失败', ok ? 'success' : 'error');
      });
    });
  }

  // MARK: - Task List & Filters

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
      this.els.taskList.innerHTML = `
        <div class="empty-state is-compact">
          <div class="empty-title">加载任务失败</div>
          <div class="empty-desc">${escapeHtml(err.message)}</div>
        </div>
      `;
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
      '<option value="">全部智能体</option>' +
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
      const hasFilter = Boolean(
        this.state.filters.status ||
          this.state.filters.project ||
          this.state.filters.agent ||
          this.state.filters.q
      );
      if (hasFilter) {
        this.els.taskList.innerHTML = `
          <div class="empty-state is-compact">
            ${renderNoResultsSvg()}
            <div class="empty-title">无匹配任务</div>
            <div class="empty-desc">尝试调整状态、项目筛选或清除搜索关键词</div>
            <div class="empty-actions">
              <button type="button" class="btn btn-xs btn-secondary" data-clear-filters="1">清除筛选</button>
            </div>
          </div>
        `;
      } else {
        this.els.taskList.innerHTML = `
          <div class="empty-state is-compact">
            ${renderNoResultsSvg()}
            <div class="empty-title">暂无验收任务</div>
            <div class="empty-desc">在终端或 Coding Agent 中运行 momus submit 后，任务将实时出现在此处。</div>
          </div>
        `;
      }
      return;
    }

    this.els.taskList.innerHTML = tasks
      .map((t) => {
        const active = t.id === this.state.activeTaskId ? ' is-active' : '';
        const st = STATUS_META[t.status] || { label: t.status, tone: 'pending' };
        const agentTone = getAgentTone(t.agentName);
        const artCount = t.artifactCount ?? 0;
        const userCount = t.userUploadCount ?? 0;
        const fbCount = t.feedbackCount ?? 0;

        return `
          <button type="button" class="task-card${active}" data-task-id="${escapeHtml(t.id)}" role="listitem">
            <div class="task-card-main">
              <div class="task-card-top">
                <span class="task-card-title">${escapeHtml(t.taskName)}</span>
                <span class="task-card-status" data-tip="${escapeHtml(st.label)} · 第 ${t.currentRound} 轮">
                  <span class="status-dot tone-${st.tone}" aria-hidden="true"></span>
                </span>
              </div>
              <div class="task-card-meta">
                <span class="agent-dot tone-${agentTone}" aria-hidden="true"></span>
                <span class="task-card-agent">${escapeHtml(t.agentName)}</span>
                <span aria-hidden="true">·</span>
                <span class="task-card-project">${escapeHtml(t.projectName)}</span>
                <span aria-hidden="true">·</span>
                <span class="tabular">R${t.currentRound}</span>
              </div>
            </div>
            <div class="task-card-foot">
              <span class="task-card-counts tabular">
                <span>${artCount} 产物</span>
                ${userCount > 0 ? `<span class="task-card-user-tag">我上传 ${userCount}</span>` : ''}
                ${fbCount > 0 ? `<span>${fbCount} 反馈</span>` : ''}
              </span>
              <span class="tabular" data-tip="${escapeHtml(formatFullTime(t.updatedAt))}">${formatRelativeTime(
                t.updatedAt
              )}</span>
            </div>
          </button>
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
      closeActivePopover();
      this.destroyCurrentViewer();
      this.state.selectedRound = 'latest';
      this.state.selectedArtifactId = null;
      this.state.feedbackOpen = !this.isCompactViewport() && this.state.desktopFeedbackPref;
    }

    this.renderTaskList();
    await this.loadTaskDetail(taskId, { silent: false, keepViewerIfSame: !isSwitchingTask });
  }

  clearSelectedTask({ pushUrl = true } = {}) {
    closeActivePopover();
    this.destroyCurrentViewer();
    this.state.activeTaskId = null;
    this.state.detail = null;
    this.state.selectedArtifactId = null;
    this.state.feedbackOpen = false;
    if (pushUrl && window.location.pathname !== '/') {
      window.history.pushState({}, '', '/');
    }
    this.els.taskWorkspace.classList.add('hidden');
    this.els.welcomeView.classList.remove('hidden');
    this.applyPanelState();
    document.title = 'Momus · 交互验收工作台';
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

      if (prevRound != null && resp.task.currentRound > prevRound) {
        this.state.selectedRound = 'latest';
      }

      this.els.welcomeView.classList.add('hidden');
      this.els.taskWorkspace.classList.remove('hidden');
      this.applyPanelState();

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
    this.els.taskTitle.setAttribute('data-tip-overflow', task.taskName);

    const st = STATUS_META[task.status] || { label: task.status, tone: 'pending' };
    this.els.taskStatusDot.className = `status-dot is-lg tone-${st.tone}`;
    this.els.taskStatusLabel.className = `status-inline tone-${st.tone}`;
    this.els.taskStatusLabel.textContent = st.label;

    const agentTone = getAgentTone(task.agentName);
    this.els.taskAgentDot.className = `agent-dot tone-${agentTone}`;
    this.els.taskAgentName.textContent = task.agentName || 'unknown';

    const sessionDisplay = middleTruncate(task.sessionId || '-', 16, 4);
    this.els.taskSessionText.textContent = sessionDisplay;
    this.els.taskSessionBtn.setAttribute(
      'data-tip',
      `点击复制完整 Session ID：${task.sessionId || '-'}`
    );

    this.els.taskProjectName.textContent = task.projectName || '—';
    this.els.taskProjectName.setAttribute('data-tip-overflow', task.projectPath || task.projectName || '');
    this.els.taskIdText.textContent = task.id;

    if (task.note) {
      this.els.taskNoteBar.textContent = `轮次备注：${task.note}`;
      this.els.taskNoteBar.classList.remove('hidden');
    } else {
      this.els.taskNoteBar.classList.add('hidden');
    }

    // Round selector
    const maxRound = Math.max(
      task.currentRound || 1,
      ...(this.state.detail.artifacts || []).map((a) => a.round || 1)
    );
    const activeRoundVal =
      this.state.selectedRound === 'latest' ? task.currentRound : this.state.selectedRound;

    const options = [
      `<option value="all"${activeRoundVal === 'all' ? ' selected' : ''}>全部轮次</option>`,
    ];
    for (let r = maxRound; r >= 1; r -= 1) {
      const suffix = r === task.currentRound ? ' · 当前' : '';
      options.push(
        `<option value="${r}"${activeRoundVal === r ? ' selected' : ''}>第 ${r} 轮${suffix}</option>`
      );
    }
    this.els.roundSelect.innerHTML = options.join('');

    // Approve button visual state
    const isApproved = task.status === 'approved';
    this.els.approveTaskBtn.classList.toggle('is-approved', isApproved);
    const labelEl = this.els.approveTaskBtn.querySelector('[data-el="approve-label"]');
    if (labelEl) {
      labelEl.textContent = isApproved ? '已通过' : '验收通过';
    }
    this.els.approveTaskBtn.setAttribute(
      'data-tip',
      isApproved ? '点击恢复为「待验收」状态' : '标记此任务为验收通过'
    );
  }

  getVisibleArtifacts() {
    const detail = this.state.detail;
    if (!detail) return [];
    const all = detail.artifacts || [];
    if (this.state.selectedRound === 'all') return all;
    const roundNum =
      this.state.selectedRound === 'latest'
        ? detail.task.currentRound
        : Number(this.state.selectedRound);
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
      this.els.artifactStrip.innerHTML = `
        <div class="artifact-strip-empty">
          <span>当前轮次暂无交付物，可拖入本地文件或点击上传附件（「我上传」）</span>
          <button type="button" class="btn btn-xs btn-secondary" data-trigger-upload="1">上传附件</button>
        </div>
      `;
      return;
    }

    this.els.artifactStrip.innerHTML = visible
      .map((art) => {
        const active = art.id === this.state.selectedArtifactId ? ' is-active' : '';
        const meta = ARTIFACT_KIND_META[art.kind] || { label: art.kind, short: art.kind };
        const isUser = art.source === 'user';
        const canDownload = isDownloadableKind(art.kind);
        const dlUrl = canDownload ? artifactContentUrl(art.id, { download: true }) : '';
        const shortName = middleTruncateFilename(art.title || art.filename || meta.label, 26);

        return `
          <div class="artifact-chip${active}" data-artifact-id="${escapeHtml(art.id)}" role="tab" aria-selected="${
            active ? 'true' : 'false'
          }" tabindex="0">
            <span class="artifact-chip-icon" data-tip="${escapeHtml(meta.label)}" aria-hidden="true">${kindIconSvg(
              art.kind
            )}</span>
            <span class="artifact-chip-copy">
              <span class="artifact-chip-title" data-tip-overflow="${escapeHtml(art.title)}">${escapeHtml(
                shortName
              )}</span>
              ${isUser ? '<span class="source-tag-user">我上传</span>' : ''}
              ${showRound ? `<span class="artifact-chip-sub tabular">R${art.round}</span>` : ''}
              ${
                art.sizeBytes > 0
                  ? `<span class="artifact-chip-sub mono tabular">${formatBytes(art.sizeBytes)}</span>`
                  : ''
              }
            </span>
            <span class="artifact-chip-actions">
              ${
                canDownload
                  ? `<a class="chip-mini-btn" href="${dlUrl}" download data-tip="下载原文件" aria-label="下载原文件">${ICONS.download}</a>`
                  : ''
              }
              <button
                type="button"
                class="chip-mini-btn is-danger"
                data-delete-artifact="${escapeHtml(art.id)}"
                data-tip="移除此交付物"
                aria-label="移除此交付物"
              >${ICONS.close}</button>
            </span>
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
        // ignore
      }
    }
    this.currentViewer = null;
    this.mountedArtifactId = null;
    this.mountedArtifactKind = null;
    if (this.els?.stageContainer) {
      this.els.stageContainer.innerHTML = '';
    }
  }

  syncViewerStage({ keepIfSame = true } = {}) {
    const visible = this.getVisibleArtifacts();
    const artifact = visible.find((a) => a.id === this.state.selectedArtifactId) || null;

    if (!artifact) {
      this.destroyCurrentViewer();
      this.els.stageContainer.innerHTML = `
        <div class="empty-state" style="margin:auto;">
          ${renderWorkspaceWireframeSvg()}
          <div class="empty-title">尚无待预览的交付物</div>
          <div class="empty-desc">将图片、视频、Markdown、HTML 或任意本地文件直接拖拽到此工作区，将自动标注为「我上传」。</div>
          <div class="empty-actions">
            <button type="button" class="btn btn-sm btn-secondary" data-empty-upload="1">选择本地文件</button>
          </div>
        </div>
      `;
      this.els.stageContainer
        .querySelector('[data-empty-upload="1"]')
        ?.addEventListener('click', () => this.els.uploadInput.click());
      return;
    }

    const detail = this.state.detail;
    const userUploads = (detail?.artifacts || []).filter((a) => a.source === 'user');

    if (
      keepIfSame &&
      this.mountedArtifactId === artifact.id &&
      this.mountedArtifactKind === artifact.kind &&
      this.currentViewer
    ) {
      this.currentViewer.setTaskContext?.({ task: detail?.task, userUploads });
      return;
    }

    this.destroyCurrentViewer();
    this.mountedArtifactId = artifact.id;
    this.mountedArtifactKind = artifact.kind;

    const callbacks = {
      task: detail?.task || null,
      artifact,
      userUploads,
      onToast: (msg, tone) => this.showToast(msg, tone),
      onAnnotate: ({ imageDataUrl, artifact: targetArt, contextNote }) => {
        this.openAnnotationStudio({ imageDataUrl, artifact: targetArt, contextNote });
      },
      onFeedbackSubmitted: () => {
        if (this.state.activeTaskId) {
          this.loadTaskDetail(this.state.activeTaskId, { silent: true, keepViewerIfSame: true });
          this.loadTasks();
        }
      },
    };

    if (artifact.kind === 'ios_simulator' || artifact.kind === 'macos_app') {
      this.currentViewer = new LiveViewer(this.els.stageContainer, callbacks);
    } else if (artifact.kind === 'web_source' || artifact.kind === 'web_url') {
      this.currentViewer = new WebPreviewViewer(this.els.stageContainer, callbacks);
    } else if (artifact.kind === 'image') {
      this.currentViewer = new ImageViewer(this.els.stageContainer, callbacks);
    } else if (artifact.kind === 'video') {
      this.currentViewer = new VideoViewer(this.els.stageContainer, callbacks);
    } else if (artifact.kind === 'markdown') {
      this.currentViewer = new MarkdownViewer(this.els.stageContainer, callbacks);
    } else {
      this.currentViewer = new FileViewer(this.els.stageContainer, callbacks);
    }
  }

  jumpToFeedbackAnnotation(fb, ann) {
    if (fb.artifactId && fb.artifactId !== this.state.selectedArtifactId) {
      this.jumpToArtifact(fb.artifactId);
      setTimeout(() => {
        this.currentViewer?.focusAnnotation?.(ann);
      }, 360);
    } else {
      this.currentViewer?.focusAnnotation?.(ann);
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
    if (this.isCompactViewport()) {
      this.toggleFeedbackPanel(false);
    }
  }

  // MARK: - Streaming Manual Uploads (Tip 016 In-Place Progress -> Result Toast)

  async uploadFiles(files) {
    const task = this.state.detail?.task;
    if (!task || !files.length) return;

    const round =
      this.state.selectedRound === 'all' || this.state.selectedRound === 'latest'
        ? task.currentRound
        : Number(this.state.selectedRound);

    const totalFiles = files.length;
    const firstName = middleTruncateFilename(files[0].name || '文件', 22);
    const progToast = this.toast.progress(
      totalFiles === 1 ? `正在上传 ${firstName}…` : `正在上传 ${totalFiles} 个文件…`
    );

    let uploadedCount = 0;
    let lastUploaded = null;
    let lastError = null;

    for (let i = 0; i < totalFiles; i += 1) {
      const file = files[i];
      const displayName = middleTruncateFilename(file.name || '文件', 22);
      try {
        const resp = await uploadUserArtifact(task.id, file, {
          round,
          onProgress: ({ percent }) => {
            const overall = Math.round(((i + percent / 100) / totalFiles) * 100);
            const label =
              totalFiles === 1
                ? `正在上传 ${displayName} (${percent}%)`
                : `正在上传 (${i + 1}/${totalFiles}) ${displayName} (${percent}%)`;
            progToast.update(label, overall);
          },
        });
        uploadedCount += 1;
        lastUploaded = resp.artifact || null;
      } catch (err) {
        lastError = err;
      }
    }

    if (uploadedCount > 0) {
      const doneMsg =
        uploadedCount === 1
          ? `已上传「${middleTruncateFilename(lastUploaded?.title || files[0].name, 22)}」，标注为「我上传」`
          : `已上传 ${uploadedCount} 个参考附件，标注为「我上传」`;
      progToast.resolve(doneMsg, 'success');

      if (lastUploaded && this.state.activeTaskId === task.id) {
        this.state.selectedArtifactId = lastUploaded.id;
        await this.loadTaskDetail(task.id, { silent: true, keepViewerIfSame: false });
        await this.loadTasks();
      }
    } else {
      progToast.resolve(`上传失败：${lastError?.message || '未知错误'}`, 'error', 4600);
    }
  }

  // MARK: - Task & Artifact Mutations (Tip 009 Interruption-Matched Overlays)

  async toggleApproveTask() {
    const task = this.state.detail?.task;
    if (!task) return;
    const nextStatus = task.status === 'approved' ? 'pending_review' : 'approved';

    await withLockedButton(this.els.approveTaskBtn, async () => {
      try {
        if (nextStatus === 'approved') {
          await createFeedback(task.id, {
            round: task.currentRound,
            decision: 'approved',
            comment: '验收通过',
          });
        } else {
          await updateTaskStatus(task.id, nextStatus);
        }
        this.showToast(
          nextStatus === 'approved' ? '任务已标记为验收通过' : '任务已恢复为待验收',
          'success'
        );
        await Promise.all([
          this.loadTaskDetail(task.id, { silent: true, keepViewerIfSame: true }),
          this.loadTasks(),
        ]);
      } catch (err) {
        this.showToast(err.message || '更新任务状态失败', 'error');
      }
    });
  }

  openTaskMoreMenu() {
    const task = this.state.detail?.task;
    if (!task) return;
    const isArchived = task.status === 'archived';

    openAnchoredPopover(this.els.taskMoreBtn, {
      align: 'end',
      contentHtml: `
        <button type="button" class="vdt-menu-item" data-menu-act="archive">
          ${ICONS.archive}
          <span>${isArchived ? '取消归档' : '归档任务'}</span>
        </button>
        <button type="button" class="vdt-menu-item" data-menu-act="copy-link">
          ${ICONS.link}
          <span>复制任务链接</span>
        </button>
        <div class="vdt-menu-sep" role="separator"></div>
        <button type="button" class="vdt-menu-item is-danger" data-menu-act="delete">
          ${ICONS.trash}
          <span>永久删除任务…</span>
        </button>
      `,
      onMount: (panel, close) => {
        panel.addEventListener('click', async (evt) => {
          const item = evt.target.closest('[data-menu-act]');
          if (!item) return;
          const act = item.dataset.menuAct;
          close(false);

          if (act === 'archive') {
            await this.toggleArchiveWithUndo(task);
          } else if (act === 'copy-link') {
            const url = this.state.detail?.reviewUrl || window.location.href;
            const ok = await copyToClipboard(url);
            this.showToast(ok ? '已复制任务链接' : '复制失败', ok ? 'success' : 'error');
          } else if (act === 'delete') {
            this.confirmDeleteTask(task);
          }
        });
      },
    });
  }

  /**
   * Tip 009 & 016: Reversible Archive executes immediately with an Undo Toast + countdown ring.
   */
  async toggleArchiveWithUndo(task) {
    const prevStatus = task.status;
    const nextStatus = prevStatus === 'archived' ? 'pending_review' : 'archived';
    try {
      await updateTaskStatus(task.id, nextStatus);
      await Promise.all([
        this.loadTaskDetail(task.id, { silent: true, keepViewerIfSame: true }),
        this.loadTasks(),
      ]);

      this.toast.show(nextStatus === 'archived' ? '任务已归档' : '已取消归档', {
        tone: 'info',
        duration: 6000,
        actionLabel: '撤销',
        countdown: true,
        doneMessage: '已恢复原状态',
        onAction: async () => {
          await updateTaskStatus(task.id, prevStatus);
          if (this.state.activeTaskId === task.id) {
            await this.loadTaskDetail(task.id, { silent: true, keepViewerIfSame: true });
          }
          await this.loadTasks();
        },
      });
    } catch (err) {
      this.showToast(err.message || '操作失败', 'error');
    }
  }

  /**
   * Tip 009 & 026: Irreversible high-impact Delete Task uses a native <dialog> showModal() naming the action.
   */
  confirmDeleteTask(task) {
    openConfirmDialog({
      title: '永久删除验收任务',
      description: `将永久删除「${task.taskName}」及其全部产物、参考附件与批注截图，此操作不可恢复。`,
      confirmLabel: '永久删除任务',
      cancelLabel: '取消',
      danger: true,
      onConfirm: async () => {
        await deleteTask(task.id);
        this.showToast('已永久删除任务', 'info');
        this.clearSelectedTask({ pushUrl: true });
        await this.loadTasks();
      },
    });
  }

  /**
   * Tip 009: Irreversible single-item Delete Artifact uses an anchored Popconfirm right at the trigger.
   */
  confirmDeleteArtifact(anchorBtn, artifactId) {
    const art = this.state.detail?.artifacts?.find((a) => a.id === artifactId);
    if (!art) return;
    openPopconfirm(anchorBtn, {
      title: '移除此交付物？',
      description: `将从当前任务中移除「${middleTruncateFilename(art.title, 28)}」，不可恢复。`,
      confirmLabel: '确认移除',
      cancelLabel: '取消',
      danger: true,
      onConfirm: async () => {
        await deleteArtifact(artifactId);
        this.showToast(`已移除「${middleTruncateFilename(art.title, 24)}」`, 'info');
        if (this.state.activeTaskId) {
          await Promise.all([
            this.loadTaskDetail(this.state.activeTaskId, { silent: true, keepViewerIfSame: true }),
            this.loadTasks(),
          ]);
        }
      },
    });
  }

  // MARK: - Right Panel: Editorial Feedback Timeline

  renderFeedbackPanel() {
    const detail = this.state.detail;
    if (!detail) return;
    const list = detail.feedback || [];
    const artifacts = detail.artifacts || [];
    const artifactMap = new Map(artifacts.map((a) => [a.id, a]));

    this.els.feedbackCountBadge.textContent = String(list.length);
    this.els.feedbackToggleCount.textContent = String(list.length);

    if (list.length === 0) {
      this.els.feedbackList.innerHTML = `
        <div class="empty-state is-compact">
          ${renderFeedbackEmptyIcon()}
          <div class="empty-title">尚无验收反馈</div>
          <div class="empty-desc">网页支持元素点选/划词批注，文档与代码支持划线/行级批注，视频支持时间轴打标，图片支持钉标与画笔工作室；等待中的 momus wait 会实时收到反馈。</div>
        </div>
      `;
      return;
    }

    const renderAnnotationRow = (fb, a, idx) => {
      const tag = a.type === 'pin' && a.index != null ? `P${a.index}` : `#${a.index ?? idx + 1}`;
      const catMeta = a.category ? ANNOTATION_CATEGORY_META[a.category] : null;
      const typeMeta = ANNOTATION_TYPE_META[a.type] || { short: a.type };
      const dotColor = a.color || catMeta?.color || '#ef4444';

      const isJumpable = [
        'web_element',
        'web_elements',
        'web_text',
        'web_area',
        'text_highlight',
        'code_line',
        'video_timestamp',
        'pdf_page',
      ].includes(a.type);

      let targetTitle = '';
      let subMeta = '';
      if (a.type === 'web_element' || a.type === 'web_elements') {
        targetTitle = a.element?.displayName || a.element?.cssSelector || '页面元素';
        const parts = [];
        if (Array.isArray(a.element?.componentStack) && a.element.componentStack.length) {
          parts.push(`<${a.element.componentStack[a.element.componentStack.length - 1]}>`);
        }
        if (a.element?.cssSelector && a.element.cssSelector !== targetTitle) {
          parts.push(middleTruncate(a.element.cssSelector, 30, 8));
        }
        subMeta = parts.join(' · ');
      } else if (a.type === 'web_text' || a.type === 'text_highlight') {
        const q = a.textAnchor?.quote || '';
        targetTitle = q ? `“${middleTruncate(q, 32, 8)}”` : typeMeta.short;
        const parts = [];
        if (a.textAnchor?.headingPath) parts.push(middleTruncate(a.textAnchor.headingPath, 20, 6));
        if (a.textAnchor?.startLine != null) {
          parts.push(
            a.textAnchor.endLine && a.textAnchor.endLine > a.textAnchor.startLine
              ? `L${a.textAnchor.startLine}–${a.textAnchor.endLine}`
              : `L${a.textAnchor.startLine}`
          );
        }
        if (a.element?.cssSelector) parts.push(middleTruncate(a.element.cssSelector, 24, 6));
        subMeta = parts.join(' · ');
      } else if (a.type === 'web_area') {
        const r = a.element?.rectPx;
        targetTitle = Array.isArray(r) && r.length >= 4 ? `选区 ${r[2]}×${r[3]}px` : '网页区域';
        const count = a.element?.containedSelectors?.length || 0;
        if (count > 0) subMeta = `覆盖 ${count} 个元素`;
      } else if (a.type === 'code_line') {
        const ta = a.textAnchor;
        targetTitle =
          ta?.startLine != null
            ? ta.endLine && ta.endLine > ta.startLine
              ? `L${ta.startLine}–L${ta.endLine}`
              : `L${ta.startLine}`
            : '代码行';
        if (ta?.suggestedReplacement) subMeta = '含建议替换代码';
      } else if (a.type === 'video_timestamp') {
        targetTitle = a.timeAnchor?.formatted || (a.timeAnchor ? formatTimecode(a.timeAnchor.startSeconds) : '时间点');
      } else if (a.type === 'pdf_page') {
        targetTitle = a.textAnchor?.pageNumber != null ? `第 ${a.textAnchor.pageNumber} 页` : 'PDF 页面';
        if (a.textAnchor?.quote) subMeta = `“${middleTruncate(a.textAnchor.quote, 26, 6)}”`;
      }

      if (!isJumpable) {
        const note = a.label ? a.label : `[${typeMeta.short}]`;
        return `<div class="feedback-ann-item">
          <span class="feedback-ann-dot" style="background:${escapeHtml(dotColor)}">${tag}</span>
          <span class="feedback-ann-text">${escapeHtml(note)}</span>
        </div>`;
      }

      return `<button
        type="button"
        class="feedback-ann-card"
        data-focus-fb="${escapeHtml(fb.id)}"
        data-focus-ann-idx="${idx}"
        data-tip="点击定位到原位置"
      >
        <span class="feedback-ann-dot" style="background:${escapeHtml(dotColor)}">${tag}</span>
        <span class="feedback-ann-card-body">
          <span class="feedback-ann-card-top">
            <span class="dock-type-pill">${escapeHtml(typeMeta.short)}</span>
            ${
              catMeta
                ? `<span class="dock-cat-pill" style="--cat-color:${escapeHtml(catMeta.color)}">${escapeHtml(
                    catMeta.label
                  )}</span>`
                : ''
            }
            <span class="feedback-ann-target mono">${escapeHtml(middleTruncate(targetTitle, 32, 8))}</span>
          </span>
          ${a.label ? `<span class="feedback-ann-note">${escapeHtml(a.label)}</span>` : ''}
          ${subMeta ? `<span class="feedback-ann-sub mono">${escapeHtml(subMeta)}</span>` : ''}
        </span>
      </button>`;
    };

    this.els.feedbackList.innerHTML = list
      .map((fb) => {
        const dec = DECISION_META[fb.decision] || { label: fb.decision, tone: 'comment' };
        const del = DELIVERY_META[fb.deliveryState] || { label: fb.deliveryState || '已记录', tone: 'neutral' };
        const resolvedMode = inferAnnotationMode(fb);
        const modeMeta = resolvedMode ? ANNOTATION_MODE_META[resolvedMode] : null;
        const targetArt = fb.artifactId ? artifactMap.get(fb.artifactId) : null;
        const anns = Array.isArray(fb.annotations) ? fb.annotations : [];
        const attachedArts = (fb.attachedArtifactIds || [])
          .map((id) => artifactMap.get(id))
          .filter(Boolean);

        return `
          <article class="feedback-card">
            <div class="feedback-card-meta">
              <div class="feedback-card-head">
                <div class="feedback-card-head-left">
                  <span class="decision-pill tone-${dec.tone}">${escapeHtml(dec.label)}</span>
                  ${modeMeta ? `<span class="mode-badge tone-${modeMeta.tone}">${escapeHtml(modeMeta.short)}</span>` : ''}
                  <span class="round-tag tabular">第 ${fb.round} 轮</span>
                </div>
                <span class="feedback-time tabular" data-tip="${escapeHtml(formatFullTime(fb.createdAt))}">${formatRelativeTime(
                  fb.createdAt
                )}</span>
              </div>

              ${
                targetArt || fb.contextNote
                  ? `<div class="feedback-context-line">
                      ${
                        targetArt
                          ? `<button type="button" class="feedback-target-link" data-jump-artifact="${escapeHtml(
                              targetArt.id
                            )}" data-tip="切换到此交付物">${escapeHtml(
                              middleTruncateFilename(targetArt.title, 26)
                            )}</button>`
                          : ''
                      }
                      ${
                        fb.contextNote
                          ? `<span data-tip-overflow="${escapeHtml(fb.contextNote)}">${escapeHtml(
                              middleTruncate(fb.contextNote, 28, 10)
                            )}</span>`
                          : ''
                      }
                    </div>`
                  : ''
              }
            </div>

            ${
              fb.annotatedImagePath
                ? `<div class="feedback-thumb-wrap" data-lightbox-feedback="${escapeHtml(
                    fb.id
                  )}" role="button" tabindex="0" aria-label="查看大图与原图对比">
                    <img class="feedback-thumb" src="${feedbackImageUrl(fb.id)}" alt="带标记截图" loading="lazy" />
                    <span class="feedback-thumb-badge">查看原图${anns.length ? ` · ${anns.length} 处标注` : ''}</span>
                  </div>`
                : ''
            }

            <div class="feedback-comment">${escapeHtml(fb.comment || '')}</div>

            ${
              anns.length > 0
                ? `<div class="feedback-ann-list">
                    ${anns.map((a, idx) => renderAnnotationRow(fb, a, idx)).join('')}
                  </div>`
                : ''
            }

            ${
              attachedArts.length > 0
                ? `<div class="feedback-uploads-list">
                    ${attachedArts
                      .map(
                        (ua) =>
                          `<button type="button" class="feedback-upload-chip" data-jump-artifact="${escapeHtml(
                            ua.id
                          )}">
                            <span class="source-tag-user">我上传</span>
                            <span>${escapeHtml(middleTruncateFilename(ua.title, 22))}</span>
                          </button>`
                      )
                      .join('')}
                  </div>`
                : ''
            }

            <div class="feedback-delivery-row">
              <span class="delivery-status tone-${del.tone}" data-tip="${escapeHtml(
                fb.deliveryDetail || del.label
              )}">${escapeHtml(del.label)}</span>
              <button
                type="button"
                class="btn btn-xs btn-ghost"
                data-copy-feedback="${escapeHtml(fb.id)}"
                data-tip="复制带精确定位、截图与附件路径的结构化反馈"
              >${ICONS.copy}<span>复制给 Agent</span></button>
            </div>
          </article>
        `;
      })
      .join('');
  }

  // MARK: - Lightbox & Native <dialog> Text Feedback Form

  openLightbox(feedback) {
    const hasRaw = Boolean(feedback.rawImagePath);
    let showingRaw = false;

    const mount = this.els.lightboxMount;
    mount.classList.remove('hidden');
    mount.innerHTML = `
      <div class="lightbox-backdrop" data-el="lb-backdrop" role="dialog" aria-modal="true" aria-label="反馈截图原图预览">
        <div class="lightbox-shell">
          <div class="lightbox-header">
            <div class="toolbar-group">
              <span class="lightbox-title tabular">第 ${feedback.round} 轮反馈截图</span>
              ${
                feedback.contextNote
                  ? `<span class="meta-chip subtle">${escapeHtml(feedback.contextNote)}</span>`
                  : ''
              }
            </div>
            <div class="toolbar-group">
              ${
                hasRaw
                  ? `<div class="segmented" data-el="lb-seg">
                      <button type="button" class="seg-btn is-active" data-lb-mode="annotated" data-label="标注图">标注图</button>
                      <button type="button" class="seg-btn" data-lb-mode="raw" data-label="原始图">原始图</button>
                    </div>`
                  : ''
              }
              <a class="btn btn-sm btn-secondary" data-el="lb-download" href="${feedbackImageUrl(
                feedback.id
              )}" download="momus-${escapeHtml(feedback.id)}.png">下载截图</a>
              <button type="button" class="close-disc close-disc-sm" data-el="lb-close" data-tip="关闭 (Esc)" aria-label="关闭">
                ${ICONS.close}
              </button>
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
    const seg = mount.querySelector('[data-el="lb-seg"]');
    const img = mount.querySelector('[data-el="lb-img"]');
    const dl = mount.querySelector('[data-el="lb-download"]');
    if (seg) requestAnimationFrame(() => syncSegmentedIndicator(seg, '.is-active'));

    backdrop.addEventListener('click', (evt) => {
      if (evt.target === backdrop || evt.target.closest('[data-el="lb-close"]')) {
        close();
        return;
      }
      const modeBtn = evt.target.closest('[data-lb-mode]');
      if (modeBtn) {
        showingRaw = modeBtn.dataset.lbMode === 'raw';
        backdrop.querySelectorAll('[data-lb-mode]').forEach((b) => {
          b.classList.toggle('is-active', b === modeBtn);
        });
        if (seg) syncSegmentedIndicator(seg, '.is-active');
        const nextUrl = feedbackImageUrl(feedback.id, { raw: showingRaw });
        img.src = nextUrl;
        dl.href = nextUrl;
      }
    });
  }

  openTextFeedbackDialog() {
    const detail = this.state.detail;
    if (!detail) return;
    const task = detail.task;
    const userUploads = (detail.artifacts || []).filter((a) => a.source === 'user');
    const selectedArt = (detail.artifacts || []).find((a) => a.id === this.state.selectedArtifactId);

    const dialog = document.createElement('dialog');
    dialog.className = 'vdt-dialog';
    dialog.innerHTML = `
      <form data-el="fb-form" novalidate>
        <div class="vdt-dialog-head">
          <h3 class="vdt-dialog-title">提交文字反馈</h3>
          <button type="button" class="close-disc close-disc-sm" data-dlg-close aria-label="关闭">
            ${ICONS.close}
          </button>
        </div>
        <div class="vdt-dialog-body">
          <div class="form-section">
            <label class="form-label" for="dlg-fb-decision">验收结论</label>
            <select id="dlg-fb-decision" class="select-compact select-full" data-el="fb-decision">
              <option value="changes_requested" selected>需要修改（将任务标记为「需修改」）</option>
              <option value="comment">仅评论（不改变任务状态）</option>
              <option value="approved">验收通过（将任务标记为「已通过」）</option>
            </select>
          </div>
          <div class="form-section">
            <label class="form-label" for="dlg-fb-comment">反馈意见 <span class="required-mark">*</span></label>
            <textarea
              id="dlg-fb-comment"
              class="studio-textarea"
              data-el="fb-comment"
              rows="5"
              placeholder="具体描述需要修改的细节或补充意见（支持 ⌘+Enter 提交）…"
            ></textarea>
            <div class="field-hint-line" data-el="fb-hint"></div>
          </div>
          ${
            userUploads.length > 0
              ? `<div class="form-section">
                  <label class="form-label">附带「我上传」参考附件</label>
                  <div class="upload-ref-list">
                    ${userUploads
                      .map(
                        (u) => `<label class="upload-ref-item">
                          <input type="checkbox" name="attached" value="${escapeHtml(u.id)}" />
                          <span class="upload-ref-copy">
                            <span class="upload-ref-title">${escapeHtml(u.title)}</span>
                            <span class="upload-ref-meta">
                              <span class="source-tag-user">我上传</span>
                              <span class="tabular">第 ${u.round} 轮</span>
                            </span>
                          </span>
                        </label>`
                      )
                      .join('')}
                  </div>
                </div>`
              : ''
          }
        </div>
        <div class="vdt-dialog-foot">
          <button type="button" class="btn btn-secondary" data-dlg-close>取消</button>
          <button type="submit" class="btn btn-primary" data-el="fb-submit">提交反馈</button>
        </div>
      </form>
    `;
    document.body.appendChild(dialog);

    const form = dialog.querySelector('[data-el="fb-form"]');
    const commentInput = dialog.querySelector('[data-el="fb-comment"]');
    const hintEl = dialog.querySelector('[data-el="fb-hint"]');
    const submitBtn = dialog.querySelector('[data-el="fb-submit"]');

    const finish = () => {
      dialog.classList.remove('is-open');
      setTimeout(() => {
        if (dialog.open) dialog.close();
        dialog.remove();
      }, 150);
    };

    dialog.addEventListener('click', (evt) => {
      if (evt.target === dialog || evt.target.closest('[data-dlg-close]')) {
        finish();
      }
    });
    dialog.addEventListener('cancel', (evt) => {
      evt.preventDefault();
      finish();
    });

    commentInput.addEventListener('input', () => {
      if (hintEl.classList.contains('is-error')) {
        hintEl.textContent = '';
        hintEl.classList.remove('is-error');
      }
    });

    commentInput.addEventListener('keydown', (evt) => {
      if ((evt.metaKey || evt.ctrlKey) && evt.key === 'Enter') {
        evt.preventDefault();
        form.requestSubmit();
      }
    });

    form.addEventListener('submit', async (evt) => {
      evt.preventDefault();
      const comment = commentInput.value.trim();
      if (!comment) {
        hintEl.textContent = '请填写反馈意见后再提交';
        hintEl.classList.add('is-error');
        commentInput.focus();
        return;
      }

      const decision = dialog.querySelector('[data-el="fb-decision"]').value;
      const attachedArtifactIds = Array.from(
        form.querySelectorAll('input[name="attached"]:checked')
      ).map((el) => el.value);

      await withLockedButton(submitBtn, async () => {
        try {
          const result = await createFeedback(task.id, {
            round: task.currentRound,
            artifactId: selectedArt?.id || null,
            decision,
            comment,
            attachedArtifactIds,
          });
          const deliveredWait = result?.feedback?.deliveryState === 'delivered_wait';
          this.showToast(
            deliveredWait ? '反馈已提交并实时送达等待中的 Agent' : '文字反馈已提交',
            'success'
          );
          finish();
          await Promise.all([
            this.loadTaskDetail(task.id, { silent: true, keepViewerIfSame: true }),
            this.loadTasks(),
          ]);
        } catch (err) {
          this.showToast(err.message || '提交失败', 'error');
        }
      });
    });

    dialog.showModal();
    requestAnimationFrame(() => {
      dialog.classList.add('is-open');
      commentInput.focus();
    });
  }

  // MARK: - Unified Toast Helper

  showToast(message, tone = 'info') {
    this.toast.show(message, { tone });
  }
}

window.addEventListener('DOMContentLoaded', () => {
  window.__momusApp = new MomusApp();
});
