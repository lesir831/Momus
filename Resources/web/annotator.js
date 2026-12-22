// Resources/web/annotator.js
// Full-featured Screenshot & Annotation Studio with normalized AnnotationShape export and feedback submission.

import {
  ARTIFACT_KIND_META,
  createFeedback,
  escapeHtml,
  formatBytes,
  stripDataUrlPrefix,
  uploadUserArtifact,
} from './api.js';
import { syncSegmentedIndicator } from './ui.js';

const TOOLS = [
  { id: 'circle', label: '圈选', key: '1', icon: '◯' },
  { id: 'rect', label: '矩形', key: '2', icon: '▢' },
  { id: 'arrow', label: '箭头', key: '3', icon: '↗' },
  { id: 'pen', label: '画笔', key: '4', icon: '✎' },
  { id: 'pin', label: '序号标注', key: '5', icon: '①' },
  { id: 'text', label: '文字', key: '6', icon: 'T' },
];

const COLORS = [
  { hex: '#ef4444', name: '警示红' },
  { hex: '#f59e0b', name: '琥珀黄' },
  { hex: '#10b981', name: '翡翠绿' },
  { hex: '#3b82f6', name: '钴蓝' },
];

const STROKE_WIDTHS = [
  { id: 'thin', label: '细', factor: 0.7 },
  { id: 'medium', label: '中', factor: 1.0 },
  { id: 'thick', label: '粗', factor: 1.65 },
];

const TOOL_LABELS = {
  circle: '圈选',
  rect: '矩形',
  arrow: '箭头',
  pen: '画笔',
  pin: '序号',
  text: '文字',
};

function clamp01(v) {
  return Math.min(1, Math.max(0, v));
}

function round4(v) {
  return Number(clamp01(v).toFixed(4));
}

export class AnnotationStudio {
  constructor(mountEl, { onToast, onSubmitted, onUserUploaded }) {
    this.mountEl = mountEl;
    this.onToast = onToast;
    this.onSubmitted = onSubmitted;
    this.onUserUploaded = onUserUploaded;

    this.isOpen = false;
    this.task = null;
    this.artifact = null;
    this.contextNote = '';
    this.userUploads = [];
    this.selectedUploadIds = new Set();

    this.baseImage = null;
    this.rawDataUrl = '';
    this.imgWidth = 0;
    this.imgHeight = 0;

    // Drawing state
    this.tool = 'circle';
    this.color = COLORS[0].hex;
    this.strokeFactor = 1.0;
    this.shapes = [];
    this.redoStack = [];
    this.activeShape = null;
    this.isDrawing = false;
    this.pendingPopover = null; // { kind: 'pin'|'text', x, y, index }

    this.decision = 'changes_requested';
    this.submitting = false;

    this._onKeyDown = (e) => this.handleGlobalKeyDown(e);
    this._onWindowUp = (e) => this.handlePointerUp(e);
  }

  async open({ imageDataUrl, task, artifact = null, contextNote = '', userUploads = [] }) {
    this.task = task;
    this.artifact = artifact;
    this.contextNote = contextNote || '';
    this.userUploads = Array.isArray(userUploads) ? [...userUploads] : [];
    this.selectedUploadIds = new Set();
    this.rawDataUrl = imageDataUrl;

    this.tool = 'circle';
    this.color = COLORS[0].hex;
    this.strokeFactor = 1.0;
    this.shapes = [];
    this.redoStack = [];
    this.activeShape = null;
    this.isDrawing = false;
    this.pendingPopover = null;
    this.decision = 'changes_requested';
    this.submitting = false;

    const img = await new Promise((resolve, reject) => {
      const image = new Image();
      image.onload = () => resolve(image);
      image.onerror = () => reject(new Error('无法加载截图用于批注'));
      image.src = imageDataUrl;
    });

    this.baseImage = img;
    this.imgWidth = img.naturalWidth || img.width || 1280;
    this.imgHeight = img.naturalHeight || img.height || 720;

    // Normalize raw PNG data URL cleanly in case input was JPEG/WebP
    const rawCanvas = document.createElement('canvas');
    rawCanvas.width = this.imgWidth;
    rawCanvas.height = this.imgHeight;
    rawCanvas.getContext('2d').drawImage(img, 0, 0, this.imgWidth, this.imgHeight);
    this.rawDataUrl = rawCanvas.toDataURL('image/png');

    this.isOpen = true;
    this.render();
    this.bindEvents();
    this.redraw();
    window.addEventListener('keydown', this._onKeyDown);
    window.addEventListener('pointerup', this._onWindowUp);
  }

  close() {
    if (!this.isOpen) return;
    this.isOpen = false;
    window.removeEventListener('keydown', this._onKeyDown);
    window.removeEventListener('pointerup', this._onWindowUp);
    if (this.els?.canvas) {
      this.els.canvas.width = 0;
      this.els.canvas.height = 0;
    }
    this.baseImage = null;
    this.rawDataUrl = '';
    this.mountEl.innerHTML = '';
    this.mountEl.classList.add('hidden');
  }

  render() {
    const artifactLabel = this.artifact ? this.artifact.title : '当前任务画面';

    this.mountEl.classList.remove('hidden');
    this.mountEl.innerHTML = `
      <div class="studio-backdrop" role="dialog" aria-modal="true" aria-label="截图批注工作室">
        <div class="studio-shell">
          <header class="studio-topbar">
            <div class="studio-brand">
              <span class="studio-title">截图批注工作室</span>
              <span class="meta-chip">${escapeHtml(artifactLabel)}</span>
              <span class="meta-chip mono">${this.imgWidth}×${this.imgHeight}</span>
            </div>

            <div class="studio-tools" role="toolbar" aria-label="标注工具">
              <div class="tool-group">
                ${TOOLS.map(
                  (t) =>
                    `<button type="button" class="tool-btn${t.id === this.tool ? ' active' : ''}" data-tool="${t.id}" data-tip="${t.label}（快捷键 ${t.key}）">
                      <span class="tool-icon" aria-hidden="true">${t.icon}</span>
                      <span class="tool-label">${t.label}</span>
                    </button>`
                ).join('')}
              </div>

              <span class="tool-divider"></span>

              <div class="tool-group color-group" role="group" aria-label="标注颜色">
                ${COLORS.map(
                  (c) =>
                    `<button type="button" class="color-swatch${c.hex === this.color ? ' active' : ''}" data-color="${c.hex}" data-tip="${c.name}" aria-label="${c.name}" style="--swatch-color:${c.hex}"></button>`
                ).join('')}
              </div>

              <span class="tool-divider"></span>

              <div class="segmented" data-el="stroke-seg" role="group" aria-label="线条粗细">
                ${STROKE_WIDTHS.map(
                  (s) =>
                    `<button type="button" class="seg-btn${s.factor === this.strokeFactor ? ' active' : ''}" data-stroke="${s.factor}" data-label="${s.label}">${s.label}</button>`
                ).join('')}
              </div>

              <span class="tool-divider"></span>

              <div class="tool-group">
                <button type="button" class="btn btn-xs btn-ghost" data-action="undo" data-tip="撤销 (⌘Z)" disabled>撤销</button>
                <button type="button" class="btn btn-xs btn-ghost" data-action="redo" data-tip="重做 (⇧⌘Z)" disabled>重做</button>
                <button type="button" class="btn btn-xs btn-ghost" data-action="clear" data-tip="清空全部标注" disabled>清空</button>
              </div>
            </div>

            <div class="studio-close-wrap">
              <button type="button" class="close-disc close-disc-sm" data-action="close" data-tip="关闭 (Esc)" aria-label="关闭">
                <svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><path d="M4 4l8 8M12 4l-8 8"/></svg>
              </button>
            </div>
          </header>

          <div class="studio-body">
            <div class="studio-canvas-area" data-el="canvas-area">
              <div class="studio-canvas-frame" data-el="canvas-frame">
                <canvas class="studio-canvas" data-el="canvas"></canvas>
                <form class="inline-popover hidden" data-el="inline-popover" autocomplete="off">
                  <span class="inline-popover-badge" data-el="popover-badge">1</span>
                  <input type="text" class="inline-popover-input" data-el="popover-input" placeholder="输入简短说明（可选），Enter 确认…" />
                  <button type="submit" class="btn btn-xs btn-primary">确定</button>
                  <button type="button" class="btn btn-xs btn-ghost" data-action="cancel-popover">取消</button>
                </form>
              </div>
              <div class="studio-canvas-hint">拖拽绘制圈选 / 矩形 / 箭头 / 画笔；选择「序号标注」或「文字」后点击画面放置标记</div>
            </div>

            <aside class="studio-sidebar">
              <div class="studio-sidebar-scroll">
                <div class="form-section">
                  <label class="form-label">验收结论</label>
                  <div class="decision-grid">
                    <button type="button" class="decision-card active" data-decision="changes_requested">
                      <span class="decision-card-title">需要修改</span>
                      <span class="decision-card-desc">标记任务为「需修改」，供 Agent 拉取或通过等待通道接收</span>
                    </button>
                    <button type="button" class="decision-card" data-decision="comment">
                      <span class="decision-card-title">仅评论</span>
                      <span class="decision-card-desc">记录截图与批注，不改变当前任务状态</span>
                    </button>
                  </div>
                </div>

                <div class="form-section">
                  <label class="form-label" for="studio-comment-input">
                    修改意见 / 批注说明
                    <span class="required-mark" data-el="required-mark">*</span>
                  </label>
                  <textarea
                    id="studio-comment-input"
                    class="studio-textarea"
                    data-el="comment-input"
                    rows="5"
                    placeholder="具体描述需要修改的视觉细节、交互问题或预期效果（支持 ⌘+Enter 提交）…"
                  ></textarea>
                  <div class="field-hint-line" data-el="comment-hint"></div>
                </div>

                <div class="form-section">
                  <label class="form-label" for="studio-context-input">上下文位置（可选）</label>
                  <input
                    id="studio-context-input"
                    type="text"
                    class="studio-input"
                    data-el="context-input"
                    value="${escapeHtml(this.contextNote)}"
                    placeholder="如页面路径、视频时间点或窗口名称"
                  />
                </div>

                <div class="form-section">
                  <div class="form-label-row">
                    <label class="form-label">画面标注列表 (<span data-el="shape-count">0</span>)</label>
                  </div>
                  <div class="annotation-list" data-el="annotation-list">
                    <div class="empty-inline">在左侧画布上圈选或添加序号标注后将显示在此处</div>
                  </div>
                </div>

                <div class="form-section">
                  <div class="form-label-row">
                    <label class="form-label">附带「我上传」参考附件</label>
                    <label class="btn btn-xs btn-secondary studio-upload-trigger">
                      + 上传参考文件
                      <input type="file" multiple class="sr-only" data-el="studio-file-input" />
                    </label>
                  </div>
                  <div class="upload-ref-list" data-el="upload-ref-list"></div>
                </div>
              </div>

              <div class="studio-sidebar-footer">
                <button type="button" class="btn btn-ghost" data-action="close">取消</button>
                <button type="button" class="btn btn-primary studio-submit-btn" data-action="submit">提交修改意见</button>
              </div>
            </aside>
          </div>
        </div>
      </div>
    `;

    this.els = {
      canvasArea: this.mountEl.querySelector('[data-el="canvas-area"]'),
      canvasFrame: this.mountEl.querySelector('[data-el="canvas-frame"]'),
      canvas: this.mountEl.querySelector('[data-el="canvas"]'),
      inlinePopover: this.mountEl.querySelector('[data-el="inline-popover"]'),
      popoverBadge: this.mountEl.querySelector('[data-el="popover-badge"]'),
      popoverInput: this.mountEl.querySelector('[data-el="popover-input"]'),
      commentInput: this.mountEl.querySelector('[data-el="comment-input"]'),
      commentHint: this.mountEl.querySelector('[data-el="comment-hint"]'),
      contextInput: this.mountEl.querySelector('[data-el="context-input"]'),
      requiredMark: this.mountEl.querySelector('[data-el="required-mark"]'),
      shapeCount: this.mountEl.querySelector('[data-el="shape-count"]'),
      annotationList: this.mountEl.querySelector('[data-el="annotation-list"]'),
      uploadRefList: this.mountEl.querySelector('[data-el="upload-ref-list"]'),
      studioFileInput: this.mountEl.querySelector('[data-el="studio-file-input"]'),
      strokeSeg: this.mountEl.querySelector('[data-el="stroke-seg"]'),
      undoBtn: this.mountEl.querySelector('[data-action="undo"]'),
      redoBtn: this.mountEl.querySelector('[data-action="redo"]'),
      clearBtn: this.mountEl.querySelector('[data-action="clear"]'),
      submitBtn: this.mountEl.querySelector('[data-action="submit"]'),
    };

    this.els.canvas.width = this.imgWidth;
    this.els.canvas.height = this.imgHeight;
    this.ctx = this.els.canvas.getContext('2d');

    this.renderUploadRefList();
    this.updateActionButtons();
    requestAnimationFrame(() => syncSegmentedIndicator(this.els.strokeSeg, '.active'));
  }

  bindEvents() {
    const root = this.mountEl.firstElementChild;
    if (!root) return;

    root.addEventListener('click', (evt) => {
      if (evt.target === root) {
        this.close();
        return;
      }
      const btn = evt.target.closest('button');
      if (!btn) return;

      if (btn.dataset.tool) {
        this.setTool(btn.dataset.tool);
        return;
      }
      if (btn.dataset.color) {
        this.color = btn.dataset.color;
        root.querySelectorAll('[data-color]').forEach((el) => {
          el.classList.toggle('active', el.dataset.color === this.color);
        });
        return;
      }
      if (btn.dataset.stroke) {
        this.strokeFactor = Number(btn.dataset.stroke) || 1.0;
        root.querySelectorAll('[data-stroke]').forEach((el) => {
          el.classList.toggle('active', Number(el.dataset.stroke) === this.strokeFactor);
        });
        syncSegmentedIndicator(this.els.strokeSeg, '.active');
        return;
      }
      if (btn.dataset.decision) {
        this.decision = btn.dataset.decision;
        root.querySelectorAll('[data-decision]').forEach((el) => {
          el.classList.toggle('active', el.dataset.decision === this.decision);
        });
        const isChanges = this.decision === 'changes_requested';
        this.els.requiredMark.classList.toggle('hidden', !isChanges);
        this.els.submitBtn.textContent = isChanges ? '提交修改意见' : '提交评论';
        return;
      }

      const removeIdx = btn.dataset.removeShape;
      if (removeIdx !== undefined) {
        const idx = Number(removeIdx);
        if (idx >= 0 && idx < this.shapes.length) {
          this.shapes.splice(idx, 1);
          this.renumberPins();
          this.redoStack = [];
          this.redraw();
          this.renderAnnotationList();
          this.updateActionButtons();
        }
        return;
      }

      const action = btn.dataset.action;
      if (action === 'undo') this.undo();
      else if (action === 'redo') this.redo();
      else if (action === 'clear') this.clearAll();
      else if (action === 'cancel-popover') this.hidePopover();
      else if (action === 'close') this.close();
      else if (action === 'submit') this.submit();
    });

    // Inline note edits from annotation list
    this.els.annotationList.addEventListener('input', (evt) => {
      const input = evt.target.closest('input[data-edit-label]');
      if (!input) return;
      const idx = Number(input.dataset.editLabel);
      if (this.shapes[idx]) {
        this.shapes[idx].label = input.value;
        this.redraw();
      }
    });

    // Clear inline validation hint as soon as user starts typing
    this.els.commentInput.addEventListener('input', () => {
      if (this.els.commentHint?.classList.contains('is-error')) {
        this.els.commentHint.textContent = '';
        this.els.commentHint.classList.remove('is-error');
      }
    });

    // Upload ref checkbox toggles
    this.els.uploadRefList.addEventListener('change', (evt) => {
      const cb = evt.target.closest('input[type="checkbox"][data-upload-id]');
      if (!cb) return;
      const id = cb.dataset.uploadId;
      if (cb.checked) this.selectedUploadIds.add(id);
      else this.selectedUploadIds.delete(id);
    });

    // Quick upload right inside Studio
    this.els.studioFileInput.addEventListener('change', async (evt) => {
      const files = Array.from(evt.target.files || []);
      evt.target.value = '';
      if (!files.length || !this.task) return;
      for (const file of files) {
        try {
          const resp = await uploadUserArtifact(this.task.id, file, { round: this.task.currentRound });
          const art = resp.artifact;
          if (art) {
            this.userUploads.unshift(art);
            this.selectedUploadIds.add(art.id);
            this.renderUploadRefList();
            this.onUserUploaded?.(art);
            this.onToast?.(`已上传参考附件「${art.title}」并自动勾选`, 'success');
          }
        } catch (err) {
          this.onToast?.(`上传 ${file.name} 失败：${err.message}`, 'error');
        }
      }
    });

    // Inline pin/text popover submit
    this.els.inlinePopover.addEventListener('submit', (evt) => {
      evt.preventDefault();
      this.commitPopover();
    });

    // Canvas drawing events (Pointer Events handle mouse + touch + trackpad cleanly)
    const canvas = this.els.canvas;
    canvas.addEventListener('pointerdown', (evt) => this.handlePointerDown(evt));
    canvas.addEventListener('pointermove', (evt) => this.handlePointerMove(evt));
  }

  setTool(toolId) {
    this.tool = toolId;
    this.hidePopover();
    this.mountEl.querySelectorAll('[data-tool]').forEach((el) => {
      el.classList.toggle('active', el.dataset.tool === toolId);
    });
  }

  handleGlobalKeyDown(evt) {
    if (!this.isOpen) return;
    const active = document.activeElement;
    const isTyping =
      active && (active.tagName === 'INPUT' || active.tagName === 'TEXTAREA' || active.isContentEditable);

    if ((evt.metaKey || evt.ctrlKey) && evt.key === 'Enter') {
      evt.preventDefault();
      this.submit();
      return;
    }

    if (evt.key === 'Escape') {
      if (this.pendingPopover) {
        evt.preventDefault();
        this.hidePopover();
      } else {
        evt.preventDefault();
        this.close();
      }
      return;
    }

    if (isTyping) return;

    if ((evt.metaKey || evt.ctrlKey) && evt.key.toLowerCase() === 'z') {
      evt.preventDefault();
      if (evt.shiftKey) this.redo();
      else this.undo();
      return;
    }

    const matchTool = TOOLS.find((t) => t.key === evt.key);
    if (matchTool) {
      evt.preventDefault();
      this.setTool(matchTool.id);
    }
  }

  canvasCoords(evt) {
    const rect = this.els.canvas.getBoundingClientRect();
    if (!rect || rect.width <= 0 || rect.height <= 0) return null;
    const nx = clamp01((evt.clientX - rect.left) / rect.width);
    const ny = clamp01((evt.clientY - rect.top) / rect.height);
    return { nx, ny, cssX: evt.clientX - rect.left, cssY: evt.clientY - rect.top, rect };
  }

  handlePointerDown(evt) {
    if (evt.button !== 0) return;
    const pt = this.canvasCoords(evt);
    if (!pt) return;

    if (this.pendingPopover) {
      this.commitPopover();
    }

    if (this.tool === 'pin' || this.tool === 'text') {
      const nextIndex = this.nextPinIndex();
      this.openPopover({
        kind: this.tool,
        nx: round4(pt.nx),
        ny: round4(pt.ny),
        cssX: pt.cssX,
        cssY: pt.cssY,
        rect: pt.rect,
        index: nextIndex,
      });
      return;
    }

    evt.preventDefault();
    this.isDrawing = true;
    const x = round4(pt.nx);
    const y = round4(pt.ny);

    if (this.tool === 'circle' || this.tool === 'rect') {
      this.activeShape = {
        type: this.tool,
        color: this.color,
        strokeFactor: this.strokeFactor,
        startX: x,
        startY: y,
        x,
        y,
        width: 0,
        height: 0,
      };
    } else if (this.tool === 'arrow') {
      this.activeShape = {
        type: 'arrow',
        color: this.color,
        strokeFactor: this.strokeFactor,
        x,
        y,
        x2: x,
        y2: y,
      };
    } else if (this.tool === 'pen') {
      this.activeShape = {
        type: 'pen',
        color: this.color,
        strokeFactor: this.strokeFactor,
        x,
        y,
        points: [[x, y]],
      };
    }
    this.redraw();
  }

  handlePointerMove(evt) {
    if (!this.isDrawing || !this.activeShape) return;
    const pt = this.canvasCoords(evt);
    if (!pt) return;
    const nx = round4(pt.nx);
    const ny = round4(pt.ny);

    if (this.activeShape.type === 'circle' || this.activeShape.type === 'rect') {
      const minX = Math.min(this.activeShape.startX, nx);
      const minY = Math.min(this.activeShape.startY, ny);
      const maxX = Math.max(this.activeShape.startX, nx);
      const maxY = Math.max(this.activeShape.startY, ny);
      this.activeShape.x = round4(minX);
      this.activeShape.y = round4(minY);
      this.activeShape.width = round4(maxX - minX);
      this.activeShape.height = round4(maxY - minY);
    } else if (this.activeShape.type === 'arrow') {
      this.activeShape.x2 = nx;
      this.activeShape.y2 = ny;
    } else if (this.activeShape.type === 'pen') {
      const pts = this.activeShape.points;
      const last = pts[pts.length - 1];
      const dist = Math.hypot(nx - last[0], ny - last[1]);
      if (dist >= 0.0025) {
        pts.push([nx, ny]);
      }
    }
    this.redraw();
  }

  handlePointerUp() {
    if (!this.isDrawing || !this.activeShape) return;
    this.isDrawing = false;
    const shape = this.activeShape;
    this.activeShape = null;

    let valid = false;
    if (shape.type === 'circle' || shape.type === 'rect') {
      valid = shape.width >= 0.006 || shape.height >= 0.006;
    } else if (shape.type === 'arrow') {
      valid = Math.hypot(shape.x2 - shape.x, shape.y2 - shape.y) >= 0.008;
    } else if (shape.type === 'pen') {
      valid = shape.points.length >= 2;
    }

    if (valid) {
      delete shape.startX;
      delete shape.startY;
      this.shapes.push(shape);
      this.redoStack = [];
      this.renderAnnotationList();
      this.updateActionButtons();
    }
    this.redraw();
  }

  openPopover({ kind, nx, ny, cssX, cssY, rect, index }) {
    this.pendingPopover = { kind, nx, ny, index };
    const pop = this.els.inlinePopover;
    this.els.popoverBadge.textContent = kind === 'pin' ? String(index) : 'T';
    this.els.popoverBadge.style.background = this.color;
    this.els.popoverInput.value = '';
    this.els.popoverInput.placeholder =
      kind === 'pin' ? `序号 #${index} 说明（可留空直接回车）` : '输入画布文字说明…';

    pop.classList.remove('hidden');
    const maxLeft = Math.max(8, rect.width - 280);
    const maxTop = Math.max(8, rect.height - 48);
    pop.style.left = `${Math.min(maxLeft, Math.max(8, cssX + 12))}px`;
    pop.style.top = `${Math.min(maxTop, Math.max(8, cssY - 18))}px`;

    setTimeout(() => this.els.popoverInput.focus(), 10);
  }

  hidePopover() {
    this.pendingPopover = null;
    if (this.els?.inlinePopover) {
      this.els.inlinePopover.classList.add('hidden');
    }
  }

  commitPopover() {
    if (!this.pendingPopover) return;
    const { kind, nx, ny, index } = this.pendingPopover;
    const label = this.els.popoverInput.value.trim();
    this.hidePopover();

    if (kind === 'text' && !label) {
      return;
    }

    const shape =
      kind === 'pin'
        ? {
            type: 'pin',
            color: this.color,
            strokeFactor: this.strokeFactor,
            x: nx,
            y: ny,
            index,
            label: label || undefined,
          }
        : {
            type: 'text',
            color: this.color,
            strokeFactor: this.strokeFactor,
            x: nx,
            y: ny,
            label,
          };

    this.shapes.push(shape);
    this.redoStack = [];
    this.redraw();
    this.renderAnnotationList();
    this.updateActionButtons();
  }

  nextPinIndex() {
    let maxIdx = 0;
    for (const s of this.shapes) {
      if (s.type === 'pin' && typeof s.index === 'number') {
        maxIdx = Math.max(maxIdx, s.index);
      }
    }
    return maxIdx + 1;
  }

  renumberPins() {
    let idx = 1;
    for (const s of this.shapes) {
      if (s.type === 'pin') {
        s.index = idx;
        idx += 1;
      }
    }
  }

  undo() {
    if (this.shapes.length === 0) return;
    this.redoStack.push(this.shapes.pop());
    this.renumberPins();
    this.redraw();
    this.renderAnnotationList();
    this.updateActionButtons();
  }

  redo() {
    if (this.redoStack.length === 0) return;
    this.shapes.push(this.redoStack.pop());
    this.renumberPins();
    this.redraw();
    this.renderAnnotationList();
    this.updateActionButtons();
  }

  clearAll() {
    if (this.shapes.length === 0) return;
    this.redoStack = [...this.shapes.reverse()];
    this.shapes = [];
    this.redraw();
    this.renderAnnotationList();
    this.updateActionButtons();
  }

  updateActionButtons() {
    this.els.undoBtn.disabled = this.shapes.length === 0;
    this.els.redoBtn.disabled = this.redoStack.length === 0;
    this.els.clearBtn.disabled = this.shapes.length === 0;
    this.els.shapeCount.textContent = String(this.shapes.length);
  }

  redraw() {
    if (!this.ctx || !this.baseImage) return;
    const ctx = this.ctx;
    const w = this.imgWidth;
    const h = this.imgHeight;

    ctx.clearRect(0, 0, w, h);
    ctx.drawImage(this.baseImage, 0, 0, w, h);

    for (const shape of this.shapes) {
      this.drawShape(ctx, shape, w, h);
    }
    if (this.activeShape) {
      this.drawShape(ctx, this.activeShape, w, h);
    }
  }

  drawShape(ctx, shape, w, h) {
    const baseScale = Math.max(1, Math.min(w, h) / 760);
    const strokeWidth = Math.max(2.5, 4 * baseScale * (shape.strokeFactor || 1));

    ctx.save();
    ctx.strokeStyle = shape.color || '#ef4444';
    ctx.fillStyle = shape.color || '#ef4444';
    ctx.lineWidth = strokeWidth;
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';
    ctx.shadowColor = 'rgba(0, 0, 0, 0.35)';
    ctx.shadowBlur = 4 * baseScale;
    ctx.shadowOffsetY = 1 * baseScale;

    if (shape.type === 'rect') {
      const rx = shape.x * w;
      const ry = shape.y * h;
      const rw = shape.width * w;
      const rh = shape.height * h;
      ctx.strokeRect(rx, ry, rw, rh);
    } else if (shape.type === 'circle') {
      const cx = (shape.x + shape.width / 2) * w;
      const cy = (shape.y + shape.height / 2) * h;
      const rx = Math.max(1, (shape.width * w) / 2);
      const ry = Math.max(1, (shape.height * h) / 2);
      ctx.beginPath();
      ctx.ellipse(cx, cy, rx, ry, 0, 0, Math.PI * 2);
      ctx.stroke();
    } else if (shape.type === 'arrow') {
      const x1 = shape.x * w;
      const y1 = shape.y * h;
      const x2 = shape.x2 * w;
      const y2 = shape.y2 * h;
      const angle = Math.atan2(y2 - y1, x2 - x1);
      const headLen = Math.max(14, strokeWidth * 4.2);

      // Draw shaft slightly short so arrowhead tip is razor sharp
      const sx2 = x2 - Math.cos(angle) * (headLen * 0.55);
      const sy2 = y2 - Math.sin(angle) * (headLen * 0.55);
      ctx.beginPath();
      ctx.moveTo(x1, y1);
      ctx.lineTo(sx2, sy2);
      ctx.stroke();

      // Draw filled arrowhead
      ctx.beginPath();
      ctx.moveTo(x2, y2);
      ctx.lineTo(x2 - headLen * Math.cos(angle - Math.PI / 6.5), y2 - headLen * Math.sin(angle - Math.PI / 6.5));
      ctx.lineTo(x2 - headLen * Math.cos(angle + Math.PI / 6.5), y2 - headLen * Math.sin(angle + Math.PI / 6.5));
      ctx.closePath();
      ctx.fill();
    } else if (shape.type === 'pen' && Array.isArray(shape.points) && shape.points.length > 1) {
      ctx.beginPath();
      ctx.moveTo(shape.points[0][0] * w, shape.points[0][1] * h);
      for (let i = 1; i < shape.points.length; i += 1) {
        ctx.lineTo(shape.points[i][0] * w, shape.points[i][1] * h);
      }
      ctx.stroke();
    } else if (shape.type === 'pin') {
      const px = shape.x * w;
      const py = shape.y * h;
      const radius = Math.max(14, 15 * baseScale);

      // Filled pin circle + crisp white border
      ctx.beginPath();
      ctx.arc(px, py, radius, 0, Math.PI * 2);
      ctx.fill();
      ctx.lineWidth = Math.max(2, 2.5 * baseScale);
      ctx.strokeStyle = '#ffffff';
      ctx.stroke();

      // Number label
      ctx.shadowBlur = 0;
      ctx.shadowOffsetY = 0;
      ctx.fillStyle = '#ffffff';
      ctx.font = `700 ${Math.round(radius * 1.15)}px -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif`;
      ctx.textAlign = 'center';
      ctx.textBaseline = 'middle';
      ctx.fillText(String(shape.index ?? 1), px, py + 0.5);

      // Optional adjacent note pill
      if (shape.label) {
        const fontSize = Math.max(13, Math.round(14 * baseScale));
        ctx.font = `600 ${fontSize}px -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif`;
        const metrics = ctx.measureText(shape.label);
        const padX = 9 * baseScale;
        const pillW = metrics.width + padX * 2;
        const pillH = fontSize + 10 * baseScale;
        let pillX = px + radius + 6 * baseScale;
        if (pillX + pillW > w - 8) {
          pillX = Math.max(8, px - radius - 6 * baseScale - pillW);
        }
        const pillY = Math.min(h - pillH - 6, Math.max(6, py - pillH / 2));

        ctx.fillStyle = 'rgba(15, 17, 23, 0.88)';
        this.drawRoundedRect(ctx, pillX, pillY, pillW, pillH, 6 * baseScale);
        ctx.fill();
        ctx.lineWidth = Math.max(1.5, 1.5 * baseScale);
        ctx.strokeStyle = shape.color || '#ef4444';
        ctx.stroke();

        ctx.fillStyle = '#f8fafc';
        ctx.textAlign = 'left';
        ctx.textBaseline = 'middle';
        ctx.fillText(shape.label, pillX + padX, pillY + pillH / 2 + 0.5);
      }
    } else if (shape.type === 'text' && shape.label) {
      const tx = shape.x * w;
      const ty = shape.y * h;
      const fontSize = Math.max(15, Math.round(16 * baseScale * Math.sqrt(shape.strokeFactor || 1)));
      ctx.font = `700 ${fontSize}px -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif`;
      const metrics = ctx.measureText(shape.label);
      const padX = 10 * baseScale;
      const pillW = metrics.width + padX * 2;
      const pillH = fontSize + 12 * baseScale;
      const bx = Math.min(w - pillW - 6, Math.max(6, tx));
      const by = Math.min(h - pillH - 6, Math.max(6, ty - pillH / 2));

      ctx.fillStyle = 'rgba(15, 17, 23, 0.86)';
      this.drawRoundedRect(ctx, bx, by, pillW, pillH, 6 * baseScale);
      ctx.fill();
      ctx.lineWidth = Math.max(1.8, 2 * baseScale);
      ctx.strokeStyle = shape.color || '#ef4444';
      ctx.stroke();

      ctx.shadowBlur = 0;
      ctx.shadowOffsetY = 0;
      ctx.fillStyle = '#ffffff';
      ctx.textAlign = 'left';
      ctx.textBaseline = 'middle';
      ctx.fillText(shape.label, bx + padX, by + pillH / 2 + 0.5);
    }

    ctx.restore();
  }

  drawRoundedRect(ctx, x, y, width, height, radius) {
    const r = Math.min(radius, width / 2, height / 2);
    ctx.beginPath();
    ctx.moveTo(x + r, y);
    ctx.arcTo(x + width, y, x + width, y + height, r);
    ctx.arcTo(x + width, y + height, x, y + height, r);
    ctx.arcTo(x, y + height, x, y, r);
    ctx.arcTo(x, y, x + width, y, r);
    ctx.closePath();
  }

  renderAnnotationList() {
    if (this.shapes.length === 0) {
      this.els.annotationList.innerHTML =
        '<div class="empty-inline">在左侧画布上圈选或添加序号标注后将显示在此处</div>';
      return;
    }

    this.els.annotationList.innerHTML = this.shapes
      .map((s, idx) => {
        const tag = s.type === 'pin' ? `P${s.index}` : `#${idx + 1}`;
        const pos =
          typeof s.x === 'number' && typeof s.y === 'number'
            ? `${Math.round(s.x * 100)}%, ${Math.round(s.y * 100)}%`
            : '';
        return `
          <div class="annotation-row">
            <span class="ann-dot" style="background:${escapeHtml(s.color)}">${tag}</span>
            <span class="ann-type">${TOOL_LABELS[s.type] || s.type}</span>
            <input
              type="text"
              class="ann-note-input"
              data-edit-label="${idx}"
              value="${escapeHtml(s.label || '')}"
              placeholder="补充标注说明（可选）"
            />
            <span class="ann-pos mono tabular">${pos}</span>
            <button type="button" class="chip-mini-btn is-danger" data-remove-shape="${idx}" data-tip="移除此标注" aria-label="移除此标注">
              <svg viewBox="0 0 14 14" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><path d="M3.5 3.5l7 7M10.5 3.5l-7 7"/></svg>
            </button>
          </div>
        `;
      })
      .join('');
  }

  renderUploadRefList() {
    if (!this.userUploads.length) {
      this.els.uploadRefList.innerHTML =
        '<div class="empty-inline">当前任务尚无「我上传」附件，可点击右上角即时上传参考图或文档</div>';
      return;
    }

    this.els.uploadRefList.innerHTML = this.userUploads
      .map((art) => {
        const checked = this.selectedUploadIds.has(art.id) ? ' checked' : '';
        const kindLabel = ARTIFACT_KIND_META[art.kind]?.short || art.kind;
        return `
          <label class="upload-ref-item">
            <input type="checkbox" data-upload-id="${escapeHtml(art.id)}"${checked} />
            <span class="upload-ref-copy">
              <span class="upload-ref-title">${escapeHtml(art.title)}</span>
              <span class="upload-ref-meta">
                <span class="source-tag-user">我上传</span>
                <span>${escapeHtml(kindLabel)}</span>
                <span class="tabular">第 ${art.round} 轮</span>
                ${art.sizeBytes > 0 ? `<span class="tabular">${formatBytes(art.sizeBytes)}</span>` : ''}
              </span>
            </span>
          </label>
        `;
      })
      .join('');
  }

  exportAnnotationsPayload() {
    return this.shapes.map((s) => {
      const out = {
        type: s.type,
        color: s.color || '#ef4444',
      };
      if (typeof s.x === 'number') out.x = round4(s.x);
      if (typeof s.y === 'number') out.y = round4(s.y);
      if (typeof s.width === 'number') out.width = round4(s.width);
      if (typeof s.height === 'number') out.height = round4(s.height);
      if (typeof s.x2 === 'number') out.x2 = round4(s.x2);
      if (typeof s.y2 === 'number') out.y2 = round4(s.y2);
      if (Array.isArray(s.points)) {
        out.points = s.points.map(([px, py]) => [round4(px), round4(py)]);
      }
      if (s.label && s.label.trim()) out.label = s.label.trim();
      if (typeof s.index === 'number') out.index = s.index;
      return out;
    });
  }

  async submit() {
    if (this.submitting || !this.task) return;
    if (this.pendingPopover) {
      this.commitPopover();
    }

    const comment = this.els.commentInput.value.trim();
    const shapeLabels = this.shapes
      .map((s, idx) => (s.label && s.label.trim() ? `#${s.type === 'pin' && s.index ? s.index : idx + 1} ${s.label.trim()}` : null))
      .filter(Boolean);

    if (this.decision === 'changes_requested' && !comment && shapeLabels.length === 0) {
      if (this.els.commentHint) {
        this.els.commentHint.textContent = '请填写修改意见，或在画布标注中添加文字说明后再提交';
        this.els.commentHint.classList.add('is-error');
      }
      this.els.commentInput.focus();
      return;
    }
    if (this.els.commentHint) {
      this.els.commentHint.textContent = '';
      this.els.commentHint.classList.remove('is-error');
    }

    const finalComment = comment || (shapeLabels.length > 0 ? shapeLabels.join('；') : '（附带标注截图）');

    this.submitting = true;
    const origText = this.els.submitBtn.textContent;
    this.els.submitBtn.disabled = true;
    this.els.submitBtn.textContent = '提交中…';

    try {
      this.redraw();
      const annotatedDataUrl = this.els.canvas.toDataURL('image/png');
      const contextNote = this.els.contextInput.value.trim();

      const payload = {
        round: this.task.currentRound,
        artifactId: this.artifact?.id || null,
        decision: this.decision,
        comment: finalComment,
        annotationMode: 'screenshot',
        annotations: this.exportAnnotationsPayload(),
        annotatedImageBase64: stripDataUrlPrefix(annotatedDataUrl),
        rawImageBase64: stripDataUrlPrefix(this.rawDataUrl),
        attachedArtifactIds: Array.from(this.selectedUploadIds),
        contextNote: contextNote || null,
      };

      const result = await createFeedback(this.task.id, payload);
      const deliveredWait = result?.feedback?.deliveryState === 'delivered_wait';
      this.onToast?.(
        this.decision === 'changes_requested'
          ? (deliveredWait ? '已提交修改意见并实时送达等待中的 Agent' : '已提交修改意见与带标记截图')
          : '已提交截图评论',
        'success'
      );
      this.close();
      this.onSubmitted?.(result);
    } catch (err) {
      this.onToast?.(err.message || '提交反馈失败', 'error');
    } finally {
      this.submitting = false;
      if (this.els?.submitBtn) {
        this.els.submitBtn.disabled = false;
        this.els.submitBtn.textContent = origText;
      }
    }
  }
}
