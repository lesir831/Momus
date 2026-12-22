// Resources/web/web-annotator.js
// Industry-leading Live Web Element, Multi-Select, Area Drag & Text Highlight Annotator.
// Zero target-DOM pollution: overlays render in Momus's own layer aligned 1:1 with the same-origin preview iframe,
// while the inline composer popover renders unscaled in top-layer screen coordinates with viewport avoidance.

import { ANNOTATION_CATEGORY_META, escapeHtml, stripDataUrlPrefix } from './api.js';
import {
  buildReadableElementName,
  deepElementFromPoint,
  extractElementPayload,
  extractFrameworkInfo,
  extractTextQuoteFromRange,
  findElementsInArea,
  getElementAncestors,
  getElementBoxModel,
  locateElementByTarget,
  resolveBestElement,
} from './dom-inspector.js';
import { captureElementToPngDataUrl } from './markdown.js';
import { middleTruncate } from './ui.js';

const SUPPORTS_POPOVER =
  typeof HTMLElement !== 'undefined' && 'showPopover' in HTMLElement.prototype;

const WEB_CATEGORIES = [
  { id: 'style', label: '样式', color: '#8b5cf6' },
  { id: 'copy', label: '文案', color: '#f59e0b' },
  { id: 'layout', label: '布局', color: '#3b82f6' },
  { id: 'interaction', label: '交互', color: '#10b981' },
  { id: 'bug', label: '缺陷', color: '#ef4444' },
];

const DEFAULT_PIN_COLOR = '#3b82f6';

function clamp01(v) {
  return Math.min(1, Math.max(0, Number(v.toFixed(4))));
}

function isEditableTarget(el) {
  if (!el || el.nodeType !== 1) return false;
  const tag = el.tagName.toLowerCase();
  return tag === 'input' || tag === 'textarea' || tag === 'select' || el.isContentEditable;
}

export class WebAnnotator {
  constructor({
    iframe,
    overlayEl,
    dock,
    getPagePath,
    getViewportInfo,
    onModeChange,
    onToast,
    onNavigateToPath,
  }) {
    this.iframe = iframe;
    this.overlayEl = overlayEl;
    this.dock = dock;
    this.getPagePath = getPagePath || (() => '/');
    this.getViewportInfo = getViewportInfo || (() => ({ label: '自适应', scale: 1 }));
    this.onModeChange = onModeChange || null;
    this.onToast = onToast || null;
    this.onNavigateToPath = onNavigateToPath || null;

    this.destroyed = false;
    this.mode = 'browse'; // 'browse' | 'annotate'
    this.subTool = 'element'; // 'element' | 'text'
    this.pinsVisible = true;
    this.animationsFrozen = false;
    this.altPassThrough = false;

    // Attached iframe references
    this.attachedWin = null;
    this.attachedDoc = null;
    this.mutationObserver = null;
    this.pausedAnimations = [];
    this.pausedVideos = [];

    // Live inspection & interaction state
    this.hoveredEl = null;
    this.stepHistory = []; // Stack of children when stepping up with ArrowUp
    this.dragState = null; // { startX, startY, curX, curY, active: bool }
    this.multiSelectedEls = []; // When Cmd/Ctrl+clicking multiple elements
    this.highlightedItemId = null;
    this.pulseTimer = null;
    this.pulseRect = null;
    this.rafSyncId = 0;

    // Floating unscaled composer state
    this.composerEl = null;
    this.composerSession = null; // { mode: 'create'|'edit', editId?, kind, targetEl, extraEls, areaRect, textAnchor, category, color, note, inspectOpen }

    // Bound iframe listeners
    this._onIframePointerMove = (e) => this.handleIframePointerMove(e);
    this._onIframePointerDown = (e) => this.handleIframePointerDown(e);
    this._onIframePointerUp = (e) => this.handleIframePointerUp(e);
    this._onIframeMouseUp = (e) => this.handleIframeMouseUp(e);
    this._onIframeClick = (e) => this.handleIframeClick(e);
    this._onIframeScroll = () => this.scheduleOverlaySync();
    this._onIframeResize = () => this.scheduleOverlaySync();
    this._onIframeKeyDown = (e) => this.handleKeyDown(e, true);
    this._onIframeKeyUp = (e) => this.handleKeyUp(e);
    this._onIframeMouseLeave = () => this.clearHover();

    // Bound parent window listeners
    this._onParentKeyDown = (e) => this.handleKeyDown(e, false);
    this._onParentKeyUp = (e) => this.handleKeyUp(e);
    this._onParentResize = () => {
      this.scheduleOverlaySync();
      if (this.composerEl) this.repositionComposer();
    };

    window.addEventListener('keydown', this._onParentKeyDown);
    window.addEventListener('keyup', this._onParentKeyUp);
    window.addEventListener('resize', this._onParentResize);

    this.renderOverlayShell();
    this.bindOverlayEvents();
  }

  // MARK: - Overlay DOM Structure (1:1 with iframe viewport inside .preview-frame-shell)

  renderOverlayShell() {
    this.overlayEl.innerHTML = `
      <div class="wa-margin-guide hidden" data-wa="margin"></div>
      <div class="wa-hover-box hidden" data-wa="hover">
        <div class="wa-padding-guide" data-wa="padding"></div>
      </div>
      <div class="wa-hover-hud hidden" data-wa="hud"></div>
      <div class="wa-marquee hidden" data-wa="marquee">
        <span class="wa-marquee-chip mono tabular" data-wa="marquee-chip"></span>
      </div>
      <div class="wa-multi-layer" data-wa="multi"></div>
      <div class="wa-pulse-box hidden" data-wa="pulse"></div>
      <div class="wa-pins-layer" data-wa="pins"></div>
      <div class="wa-alt-pill hidden" data-wa="alt-pill">按住 Option/Alt · 临时透传点击网页</div>
    `;
    this.wa = {
      margin: this.overlayEl.querySelector('[data-wa="margin"]'),
      hover: this.overlayEl.querySelector('[data-wa="hover"]'),
      padding: this.overlayEl.querySelector('[data-wa="padding"]'),
      hud: this.overlayEl.querySelector('[data-wa="hud"]'),
      marquee: this.overlayEl.querySelector('[data-wa="marquee"]'),
      marqueeChip: this.overlayEl.querySelector('[data-wa="marquee-chip"]'),
      multi: this.overlayEl.querySelector('[data-wa="multi"]'),
      pulse: this.overlayEl.querySelector('[data-wa="pulse"]'),
      pins: this.overlayEl.querySelector('[data-wa="pins"]'),
      altPill: this.overlayEl.querySelector('[data-wa="alt-pill"]'),
    };
  }

  bindOverlayEvents() {
    this.wa.pins.addEventListener('click', (evt) => {
      const pin = evt.target.closest('[data-pin-id]');
      if (!pin) return;
      evt.preventDefault();
      evt.stopPropagation();
      const item = this.dock?.getItems().find((i) => i.id === pin.dataset.pinId);
      if (item) this.openEditComposer(item);
    });
  }

  // MARK: - Same-Origin Iframe Lifecycle Binding

  getIframeContext() {
    try {
      const win = this.iframe?.contentWindow;
      const doc = this.iframe?.contentDocument;
      if (!win || !doc || !doc.documentElement) return null;
      // Access location.href to verify same-origin security clearance
      void win.location.href;
      return { win, doc };
    } catch {
      return null;
    }
  }

  attachToIframe() {
    this.detachFromIframe();
    const ctx = this.getIframeContext();
    if (!ctx) return false;

    const { win, doc } = ctx;
    this.attachedWin = win;
    this.attachedDoc = doc;

    win.addEventListener('pointermove', this._onIframePointerMove, true);
    win.addEventListener('pointerdown', this._onIframePointerDown, true);
    win.addEventListener('pointerup', this._onIframePointerUp, true);
    win.addEventListener('mouseup', this._onIframeMouseUp, true);
    win.addEventListener('click', this._onIframeClick, true);
    win.addEventListener('scroll', this._onIframeScroll, true);
    win.addEventListener('resize', this._onIframeResize, true);
    win.addEventListener('keydown', this._onIframeKeyDown, true);
    win.addEventListener('keyup', this._onIframeKeyUp, true);
    doc.addEventListener('mouseleave', this._onIframeMouseLeave, true);

    if (typeof MutationObserver !== 'undefined' && doc.body) {
      this.mutationObserver = new MutationObserver(() => this.scheduleOverlaySync());
      this.mutationObserver.observe(doc.body, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ['class', 'style', 'hidden'],
      });
    }

    this.applyIframeCursorState();
    if (this.animationsFrozen) {
      this.applyAnimationFreeze(true);
    }
    this.scheduleOverlaySync();
    return true;
  }

  detachFromIframe() {
    if (this.mutationObserver) {
      this.mutationObserver.disconnect();
      this.mutationObserver = null;
    }
    if (this.attachedWin) {
      try {
        this.attachedWin.removeEventListener('pointermove', this._onIframePointerMove, true);
        this.attachedWin.removeEventListener('pointerdown', this._onIframePointerDown, true);
        this.attachedWin.removeEventListener('pointerup', this._onIframePointerUp, true);
        this.attachedWin.removeEventListener('mouseup', this._onIframeMouseUp, true);
        this.attachedWin.removeEventListener('click', this._onIframeClick, true);
        this.attachedWin.removeEventListener('scroll', this._onIframeScroll, true);
        this.attachedWin.removeEventListener('resize', this._onIframeResize, true);
        this.attachedWin.removeEventListener('keydown', this._onIframeKeyDown, true);
        this.attachedWin.removeEventListener('keyup', this._onIframeKeyUp, true);
      } catch {
        // ignore detached iframe errors
      }
    }
    if (this.attachedDoc) {
      try {
        this.attachedDoc.removeEventListener('mouseleave', this._onIframeMouseLeave, true);
        this.removeInjectedStyles(this.attachedDoc);
      } catch {
        // ignore
      }
    }
    this.attachedWin = null;
    this.attachedDoc = null;
    this.hoveredEl = null;
    this.stepHistory = [];
  }

  removeInjectedStyles(doc) {
    if (!doc) return;
    doc.querySelectorAll('style[data-momus-wa]').forEach((el) => el.remove());
  }

  applyIframeCursorState() {
    const doc = this.attachedDoc;
    if (!doc || !doc.head) return;
    let style = doc.querySelector('style[data-momus-wa="cursor"]');
    const wantsElementPick = this.mode === 'annotate' && this.subTool === 'element' && !this.altPassThrough;
    if (!wantsElementPick) {
      style?.remove();
      return;
    }
    if (!style) {
      style = doc.createElement('style');
      style.setAttribute('data-momus-wa', 'cursor');
      doc.head.appendChild(style);
    }
    style.textContent = `
      html, body, body * {
        cursor: crosshair !important;
        user-select: none !important;
        -webkit-user-select: none !important;
      }
    `;
  }

  // MARK: - Public Controls (Mode, SubTool, Freeze, Pins)

  setMode(nextMode) {
    const normalized = nextMode === 'annotate' ? 'annotate' : 'browse';
    if (normalized === 'annotate' && !this.attachedDoc) {
      const ok = this.attachToIframe();
      if (!ok) {
        this.onToast?.('当前页面暂不支持直接读取 DOM（可能仍在加载或已跳转至外部跨域地址），可使用「屏幕截取」', 'error');
        return false;
      }
    }
    this.mode = normalized;
    this.altPassThrough = false;
    this.dragState = null;
    this.multiSelectedEls = [];
    if (normalized === 'browse') {
      this.clearHover();
      this.closeComposer();
    }
    this.applyIframeCursorState();
    this.scheduleOverlaySync();
    this.onModeChange?.(this.getState());
    return true;
  }

  setSubTool(tool) {
    this.subTool = tool === 'text' ? 'text' : 'element';
    this.dragState = null;
    this.multiSelectedEls = [];
    this.clearHover();
    this.closeComposer();
    if (this.mode !== 'annotate') {
      this.setMode('annotate');
      return;
    }
    this.applyIframeCursorState();
    this.scheduleOverlaySync();
    this.onModeChange?.(this.getState());
  }

  togglePinsVisible() {
    this.pinsVisible = !this.pinsVisible;
    this.scheduleOverlaySync();
    this.onModeChange?.(this.getState());
    return this.pinsVisible;
  }

  toggleAnimationFreeze() {
    this.animationsFrozen = !this.animationsFrozen;
    this.applyAnimationFreeze(this.animationsFrozen);
    this.onModeChange?.(this.getState());
    this.onToast?.(
      this.animationsFrozen ? '已冻结页面 CSS 动画、过渡与视频播放' : '已恢复页面动画与视频播放',
      'info'
    );
    return this.animationsFrozen;
  }

  applyAnimationFreeze(freeze) {
    const doc = this.attachedDoc;
    if (!doc) return;
    const existing = doc.querySelector('style[data-momus-wa="freeze"]');
    if (freeze) {
      if (!existing && doc.head) {
        const style = doc.createElement('style');
        style.setAttribute('data-momus-wa', 'freeze');
        style.textContent = `
          *, *::before, *::after {
            animation-play-state: paused !important;
            transition: none !important;
            caret-color: transparent !important;
          }
        `;
        doc.head.appendChild(style);
      }
      try {
        if (typeof doc.getAnimations === 'function') {
          this.pausedAnimations = [];
          for (const anim of doc.getAnimations()) {
            if (anim.playState === 'running') {
              anim.pause();
              this.pausedAnimations.push(anim);
            }
          }
        }
        this.pausedVideos = [];
        doc.querySelectorAll('video').forEach((v) => {
          if (!v.paused) {
            v.pause();
            this.pausedVideos.push(v);
          }
        });
      } catch {
        // ignore animation API errors
      }
    } else {
      existing?.remove();
      for (const anim of this.pausedAnimations) {
        try {
          anim.play();
        } catch {
          // ignore
        }
      }
      this.pausedAnimations = [];
      for (const v of this.pausedVideos) {
        try {
          v.play();
        } catch {
          // ignore
        }
      }
      this.pausedVideos = [];
    }
  }

  getState() {
    return {
      mode: this.mode,
      subTool: this.subTool,
      pinsVisible: this.pinsVisible,
      animationsFrozen: this.animationsFrozen,
      canInspect: Boolean(this.attachedDoc || this.getIframeContext()),
    };
  }

  // MARK: - Pointer & Keyboard Event Handling inside Iframe

  isInterceptingElements() {
    return this.mode === 'annotate' && this.subTool === 'element' && !this.altPassThrough;
  }

  handleKeyDown(evt, fromIframe) {
    if (this.destroyed) return;
    if (evt.key === 'Alt' && this.mode === 'annotate' && !this.altPassThrough) {
      this.altPassThrough = true;
      this.clearHover();
      this.applyIframeCursorState();
      this.wa.altPill.classList.remove('hidden');
      return;
    }

    const activeEl = fromIframe ? this.attachedDoc?.activeElement : document.activeElement;
    if (isEditableTarget(activeEl)) {
      if (evt.key === 'Escape' && this.composerEl) {
        evt.preventDefault();
        this.closeComposer();
      }
      return;
    }

    if (evt.key === 'Escape') {
      if (this.composerEl) {
        evt.preventDefault();
        this.closeComposer();
      } else if (this.multiSelectedEls.length > 0) {
        evt.preventDefault();
        this.multiSelectedEls = [];
        this.renderMultiSelectionOutlines();
      } else if (this.mode === 'annotate') {
        evt.preventDefault();
        this.setMode('browse');
      }
      return;
    }

    if (evt.metaKey || evt.ctrlKey) return;

    const lower = evt.key.toLowerCase();
    if (lower === 'a') {
      evt.preventDefault();
      this.setMode(this.mode === 'annotate' ? 'browse' : 'annotate');
    } else if (lower === 'v' && this.mode === 'annotate') {
      evt.preventDefault();
      this.setMode('browse');
    } else if (evt.key === '1' && this.mode === 'annotate') {
      evt.preventDefault();
      this.setSubTool('element');
    } else if (evt.key === '2' && this.mode === 'annotate') {
      evt.preventDefault();
      this.setSubTool('text');
    } else if (lower === 'f' && this.mode === 'annotate') {
      evt.preventDefault();
      this.toggleAnimationFreeze();
    } else if (lower === 'h' && this.mode === 'annotate') {
      evt.preventDefault();
      this.togglePinsVisible();
    } else if (evt.key === 'ArrowUp' && this.isInterceptingElements() && this.hoveredEl) {
      evt.preventDefault();
      const parent = this.hoveredEl.parentElement;
      if (parent && parent.tagName.toLowerCase() !== 'html') {
        this.stepHistory.push(this.hoveredEl);
        this.hoveredEl = parent;
        this.renderHoverGuide();
      }
    } else if (evt.key === 'ArrowDown' && this.isInterceptingElements() && this.stepHistory.length > 0) {
      evt.preventDefault();
      const child = this.stepHistory.pop();
      if (child && child.isConnected) {
        this.hoveredEl = child;
        this.renderHoverGuide();
      }
    }
  }

  handleKeyUp(evt) {
    if (evt.key === 'Alt' && this.altPassThrough) {
      this.altPassThrough = false;
      this.wa.altPill.classList.add('hidden');
      this.applyIframeCursorState();
    }
  }

  handleIframePointerMove(evt) {
    if (!this.isInterceptingElements()) return;
    const doc = this.attachedDoc;
    if (!doc) return;

    if (this.dragState) {
      this.dragState.curX = evt.clientX;
      this.dragState.curY = evt.clientY;
      const dist = Math.hypot(evt.clientX - this.dragState.startX, evt.clientY - this.dragState.startY);
      if (dist >= 10) {
        this.dragState.active = true;
        this.clearHover();
        this.renderAreaMarquee();
      }
      return;
    }

    // Do not jitter hover highlight while composer is open unless user moves meaningfully
    const rawTarget =
      (typeof evt.composedPath === 'function' ? evt.composedPath()[0] : null) ||
      deepElementFromPoint(doc, evt.clientX, evt.clientY) ||
      evt.target;
    const resolved = resolveBestElement(rawTarget);
    if (!resolved || resolved === this.hoveredEl) return;
    if (resolved.tagName.toLowerCase() === 'html') return;

    this.hoveredEl = resolved;
    this.stepHistory = [];
    this.renderHoverGuide();
  }

  handleIframePointerDown(evt) {
    if (!this.isInterceptingElements()) return;
    if (evt.button !== 0) return;

    evt.preventDefault();
    evt.stopImmediatePropagation();

    const doc = this.attachedDoc;
    const rawTarget =
      (typeof evt.composedPath === 'function' ? evt.composedPath()[0] : null) ||
      deepElementFromPoint(doc, evt.clientX, evt.clientY) ||
      evt.target;
    const resolved = this.hoveredEl && this.hoveredEl.isConnected ? this.hoveredEl : resolveBestElement(rawTarget);

    this.dragState = {
      startX: evt.clientX,
      startY: evt.clientY,
      curX: evt.clientX,
      curY: evt.clientY,
      active: false,
      targetEl: resolved,
      isMultiModifier: Boolean(evt.metaKey || evt.ctrlKey || evt.shiftKey),
    };
  }

  handleIframePointerUp(evt) {
    if (!this.isInterceptingElements()) return;
    if (!this.dragState) return;

    evt.preventDefault();
    evt.stopImmediatePropagation();

    const drag = this.dragState;
    this.dragState = null;
    this.wa.marquee.classList.add('hidden');

    if (drag.active) {
      // Completed Area Selection Drag!
      const left = Math.min(drag.startX, drag.curX);
      const top = Math.min(drag.startY, drag.curY);
      const right = Math.max(drag.startX, drag.curX);
      const bottom = Math.max(drag.startY, drag.curY);
      const width = right - left;
      const height = bottom - top;
      if (width >= 12 && height >= 12) {
        this.openAreaComposer({ left, top, right, bottom, width, height });
      }
      return;
    }

    // Single Click or Cmd/Ctrl+Click Multi-Select!
    const el = drag.targetEl;
    if (!el || !el.isConnected) return;

    if (drag.isMultiModifier && this.composerSession && this.composerSession.kind === 'element') {
      // Add/toggle extra element right into the currently open element composer!
      if (el === this.composerSession.targetEl) return;
      const existingIdx = this.composerSession.extraEls.indexOf(el);
      if (existingIdx >= 0) {
        this.composerSession.extraEls.splice(existingIdx, 1);
      } else {
        this.composerSession.extraEls.push(el);
      }
      this.multiSelectedEls = [this.composerSession.targetEl, ...this.composerSession.extraEls];
      this.renderMultiSelectionOutlines();
      this.renderComposerContent();
      return;
    }

    if (drag.isMultiModifier) {
      // Accumulate multi-selection before opening composer, or open right away with indicator
      if (!this.multiSelectedEls.includes(el)) {
        this.multiSelectedEls.push(el);
      }
      this.openElementComposer(this.multiSelectedEls[0], this.multiSelectedEls.slice(1));
      return;
    }

    this.multiSelectedEls = [];
    this.openElementComposer(el, []);
  }

  handleIframeClick(evt) {
    if (!this.isInterceptingElements()) return;
    // Block native link navigations, form submits, React/Vue onClick handlers cleanly!
    evt.preventDefault();
    evt.stopImmediatePropagation();
  }

  handleIframeMouseUp() {
    // Handle webpage text selection when in `text` sub-tool!
    if (this.mode !== 'annotate' || this.subTool !== 'text' || this.altPassThrough) return;
    const win = this.attachedWin;
    const doc = this.attachedDoc;
    if (!win || !doc) return;

    setTimeout(() => {
      if (this.destroyed || this.mode !== 'annotate' || this.subTool !== 'text') return;
      const sel = win.getSelection();
      if (!sel || sel.isCollapsed || sel.rangeCount === 0) return;
      const range = sel.getRangeAt(0);
      const text = String(range.toString() || '').trim();
      if (!text) return;

      const common = range.commonAncestorContainer;
      const hostEl = resolveBestElement(common.nodeType === 1 ? common : common.parentElement);
      const quoteObj = extractTextQuoteFromRange(range, hostEl || doc.body);
      const rect = range.getBoundingClientRect();
      if (!quoteObj || (rect.width === 0 && rect.height === 0)) return;

      this.openWebTextComposer({
        targetEl: hostEl || doc.body,
        textAnchor: quoteObj,
        rangeRect: {
          left: rect.left,
          top: rect.top,
          width: rect.width,
          height: rect.height,
          right: rect.right,
          bottom: rect.bottom,
        },
      });
    }, 10);
  }

  // MARK: - Overlay Rendering (Hover Box-Model, Marquee, Multi-Select, Live Pins)

  clearHover() {
    this.hoveredEl = null;
    this.stepHistory = [];
    this.wa.hover.classList.add('hidden');
    this.wa.margin.classList.add('hidden');
    this.wa.hud.classList.add('hidden');
  }

  renderHoverGuide() {
    const el = this.hoveredEl;
    const win = this.attachedWin;
    if (!el || !el.isConnected || !win || !this.isInterceptingElements()) {
      this.clearHover();
      return;
    }

    const box = getElementBoxModel(el, win);
    if (!box || (box.rect.width === 0 && box.rect.height === 0)) {
      this.clearHover();
      return;
    }

    const { rect, margin, padding } = box;

    // 1. Margin guide (only when non-zero)
    const hasMargin = margin.top + margin.right + margin.bottom + margin.left > 0;
    if (hasMargin) {
      this.wa.margin.classList.remove('hidden');
      this.wa.margin.style.left = `${rect.left - margin.left}px`;
      this.wa.margin.style.top = `${rect.top - margin.top}px`;
      this.wa.margin.style.width = `${rect.width + margin.left + margin.right}px`;
      this.wa.margin.style.height = `${rect.height + margin.top + margin.bottom}px`;
    } else {
      this.wa.margin.classList.add('hidden');
    }

    // 2. Main border-box highlight + inner padding guide
    this.wa.hover.classList.remove('hidden');
    this.wa.hover.style.left = `${rect.left}px`;
    this.wa.hover.style.top = `${rect.top}px`;
    this.wa.hover.style.width = `${rect.width}px`;
    this.wa.hover.style.height = `${rect.height}px`;

    this.wa.padding.style.borderTopWidth = `${padding.top}px`;
    this.wa.padding.style.borderRightWidth = `${padding.right}px`;
    this.wa.padding.style.borderBottomWidth = `${padding.bottom}px`;
    this.wa.padding.style.borderLeftWidth = `${padding.left}px`;

    // 3. Crisp floating Inspector HUD pill
    const fw = extractFrameworkInfo(el);
    const compName = fw.componentStack.length > 0 ? `<${fw.componentStack[fw.componentStack.length - 1]}>` : '';
    const readable = middleTruncate(buildReadableElementName(el), 38, 12);
    const dims = `${Math.round(rect.width)}×${Math.round(rect.height)}`;

    this.wa.hud.innerHTML = `
      <span class="wa-hud-tag mono">${escapeHtml(readable)}</span>
      ${compName ? `<span class="wa-hud-comp mono">${escapeHtml(compName)}</span>` : ''}
      <span class="wa-hud-dims mono tabular">${dims}</span>
    `;
    this.wa.hud.classList.remove('hidden');

    const { scale } = this.getViewportInfo();
    const invScale = scale && scale < 0.999 ? 1 / scale : 1;
    const vw = win.innerWidth || 1000;
    const placeBelow = rect.top < 34 * invScale;
    const hudTop = placeBelow ? rect.bottom + 6 * invScale : Math.max(4, rect.top - 28 * invScale);
    const hudLeft = Math.max(4, Math.min(vw - 220 * invScale, rect.left));
    this.wa.hud.style.left = `${hudLeft}px`;
    this.wa.hud.style.top = `${hudTop}px`;
    this.wa.hud.style.transform = invScale !== 1 ? `scale(${invScale})` : '';
    this.wa.hud.style.transformOrigin = 'top left';
  }

  renderAreaMarquee() {
    if (!this.dragState || !this.dragState.active) {
      this.wa.marquee.classList.add('hidden');
      return;
    }
    const left = Math.min(this.dragState.startX, this.dragState.curX);
    const top = Math.min(this.dragState.startY, this.dragState.curY);
    const width = Math.abs(this.dragState.curX - this.dragState.startX);
    const height = Math.abs(this.dragState.curY - this.dragState.startY);

    this.wa.marquee.classList.remove('hidden');
    this.wa.marquee.style.left = `${left}px`;
    this.wa.marquee.style.top = `${top}px`;
    this.wa.marquee.style.width = `${width}px`;
    this.wa.marquee.style.height = `${height}px`;
    this.wa.marqueeChip.textContent = `${Math.round(width)} × ${Math.round(height)}`;
  }

  renderMultiSelectionOutlines() {
    if (!this.multiSelectedEls.length) {
      this.wa.multi.innerHTML = '';
      return;
    }
    this.wa.multi.innerHTML = this.multiSelectedEls
      .filter((el) => el && el.isConnected)
      .map((el) => {
        const r = el.getBoundingClientRect();
        return `<div class="wa-selected-outline" style="left:${r.left}px;top:${r.top}px;width:${r.width}px;height:${r.height}px;"></div>`;
      })
      .join('');
  }

  scheduleOverlaySync() {
    if (this.rafSyncId || this.destroyed) return;
    this.rafSyncId = requestAnimationFrame(() => {
      this.rafSyncId = 0;
      this.renderPins();
      this.renderMultiSelectionOutlines();
      if (this.hoveredEl && this.hoveredEl.isConnected && this.isInterceptingElements()) {
        this.renderHoverGuide();
      }
      if (this.composerEl && this.composerSession) {
        this.repositionComposer();
      }
    });
  }

  renderPins() {
    if (!this.wa?.pins) return;
    if (!this.pinsVisible || !this.dock) {
      this.wa.pins.innerHTML = '';
      return;
    }
    const doc = this.attachedDoc;
    const win = this.attachedWin;
    const currentPath = this.getPagePath() || '/';
    const items = this.dock.getItems();
    if (!items.length || !doc || !win) {
      this.wa.pins.innerHTML = '';
      return;
    }

    const { scale } = this.getViewportInfo();
    const invScale = scale && scale < 0.999 ? 1 / scale : 1;
    const vw = Math.max(1, win.innerWidth || 1200);
    const vh = Math.max(1, win.innerHeight || 800);

    const htmlParts = [];

    for (const item of items) {
      const s = item.shape || item;
      const itemPath = s.element?.pagePath || '/';
      if (itemPath !== currentPath) continue;

      let rect = null;
      if (s.type === 'web_area' && Array.isArray(s.element?.rectPx) && s.element.rectPx.length >= 4) {
        const [rx, ry, rw, rh] = s.element.rectPx;
        rect = { left: rx, top: ry, width: rw, height: rh, right: rx + rw, bottom: ry + rh };
      } else {
        let liveEl = item._liveEl && item._liveEl.isConnected ? item._liveEl : null;
        if (!liveEl && s.element) {
          liveEl = locateElementByTarget(doc, s.element);
          if (liveEl) item._liveEl = liveEl;
        }
        if (liveEl) {
          const r = liveEl.getBoundingClientRect();
          if (r.width > 0 || r.height > 0) rect = r;
        } else if (typeof s.x === 'number' && typeof s.y === 'number') {
          const w = (s.width || 0) * vw;
          const h = (s.height || 0) * vh;
          rect = {
            left: s.x * vw,
            top: s.y * vh,
            width: w,
            height: h,
            right: s.x * vw + w,
            bottom: s.y * vh + h,
          };
        }
      }

      if (!rect) continue;
      // Hide pin cleanly when target element is scrolled completely outside the visible viewport
      if (rect.bottom < 0 || rect.top > vh || rect.right < 0 || rect.left > vw) continue;

      const isHighlighted = this.highlightedItemId === item.id;
      const color = s.color || DEFAULT_PIN_COLOR;

      // Render subtle outline for area or highlighted element
      if (s.type === 'web_area' || isHighlighted) {
        htmlParts.push(`
          <div class="wa-pin-box${isHighlighted ? ' is-highlighted' : ''}"
               style="left:${rect.left}px;top:${rect.top}px;width:${Math.max(4, rect.width)}px;height:${Math.max(
                 4,
                 rect.height
               )}px;--pin-color:${escapeHtml(color)}"></div>
        `);
      }

      // Position numbered pin cleanly at top-right corner of element (clamped into viewport)
      const pinX = Math.max(12, Math.min(vw - 16, rect.right - 2));
      const pinY = Math.max(12, Math.min(vh - 16, rect.top + 2));
      const tipText = s.label ? `#${item.index} ${s.label}` : `#${item.index} ${s.element?.displayName || '点击编辑'}`;

      htmlParts.push(`
        <button
          type="button"
          class="wa-pin-badge${isHighlighted ? ' is-highlighted' : ''}"
          data-pin-id="${escapeHtml(item.id)}"
          title="${escapeHtml(tipText)}"
          style="left:${pinX}px;top:${pinY}px;--pin-color:${escapeHtml(color)};transform:translate(-50%,-50%)${
            invScale !== 1 ? ` scale(${invScale})` : ''
          }"
        >${item.index}</button>
      `);
    }

    this.wa.pins.innerHTML = htmlParts.join('');
  }

  // MARK: - Top-Layer Unscaled Inline Composer Popover

  openElementComposer(el, extraEls = []) {
    this.clearHover();
    this.multiSelectedEls = [el, ...extraEls];
    this.renderMultiSelectionOutlines();
    this.composerSession = {
      mode: 'create',
      kind: 'element',
      targetEl: el,
      extraEls: [...extraEls],
      category: '',
      color: DEFAULT_PIN_COLOR,
      note: '',
      inspectOpen: false,
    };
    this.mountComposer();
  }

  openWebTextComposer({ targetEl, textAnchor, rangeRect }) {
    this.clearHover();
    this.composerSession = {
      mode: 'create',
      kind: 'web_text',
      targetEl,
      extraEls: [],
      textAnchor,
      rangeRect,
      category: 'copy',
      color: '#f59e0b',
      note: '',
      inspectOpen: false,
    };
    this.mountComposer();
  }

  openAreaComposer(areaRect) {
    this.clearHover();
    const doc = this.attachedDoc;
    const matched = findElementsInArea(doc, areaRect, 6);
    this.composerSession = {
      mode: 'create',
      kind: 'web_area',
      targetEl: null,
      extraEls: [],
      areaRect,
      matchedElements: matched,
      category: 'layout',
      color: '#3b82f6',
      note: '',
      inspectOpen: false,
    };
    this.mountComposer();
  }

  openEditComposer(item) {
    const s = item.shape || item;
    const doc = this.attachedDoc;
    let liveEl = item._liveEl && item._liveEl.isConnected ? item._liveEl : null;
    if (!liveEl && doc && s.element) {
      liveEl = locateElementByTarget(doc, s.element);
      if (liveEl) item._liveEl = liveEl;
    }
    if (liveEl) {
      try {
        liveEl.scrollIntoView({ behavior: 'smooth', block: 'center', inline: 'nearest' });
      } catch {
        // ignore
      }
    }

    const kind =
      s.type === 'web_text' ? 'web_text' : s.type === 'web_area' ? 'web_area' : 'element';

    this.composerSession = {
      mode: 'edit',
      editId: item.id,
      editIndex: item.index,
      kind,
      targetEl: liveEl,
      extraEls: item._extraEls || [],
      storedShape: s,
      areaRect:
        kind === 'web_area' && Array.isArray(s.element?.rectPx)
          ? {
              left: s.element.rectPx[0],
              top: s.element.rectPx[1],
              width: s.element.rectPx[2],
              height: s.element.rectPx[3],
              right: s.element.rectPx[0] + s.element.rectPx[2],
              bottom: s.element.rectPx[1] + s.element.rectPx[3],
            }
          : null,
      textAnchor: s.textAnchor || null,
      category: s.category || '',
      color: s.color || DEFAULT_PIN_COLOR,
      note: s.label || '',
      inspectOpen: false,
    };
    this.multiSelectedEls = liveEl ? [liveEl, ...(item._extraEls || [])] : [];
    this.renderMultiSelectionOutlines();
    this.mountComposer();
  }

  mountComposer() {
    this.closeComposer({ keepMulti: true, keepSession: true });

    const el = document.createElement('div');
    el.className = 'wa-composer';
    if (SUPPORTS_POPOVER) {
      el.setAttribute('popover', 'manual');
    }
    document.body.appendChild(el);
    if (SUPPORTS_POPOVER) {
      try {
        el.showPopover();
      } catch {
        // ignore
      }
    }
    this.composerEl = el;
    this.renderComposerContent();
    this.bindComposerEvents();
    this.repositionComposer();
    requestAnimationFrame(() => {
      el.classList.add('is-open');
      const ta = el.querySelector('[data-wac="note"]');
      if (ta) {
        ta.focus();
        ta.setSelectionRange(ta.value.length, ta.value.length);
      }
    });
  }

  closeComposer({ keepMulti = false, keepSession = false } = {}) {
    if (this.composerEl) {
      const panel = this.composerEl;
      this.composerEl = null;
      if (SUPPORTS_POPOVER) {
        try {
          if (panel.matches(':popover-open')) panel.hidePopover();
        } catch {
          // ignore
        }
      }
      panel.remove();
    }
    if (!keepSession) {
      this.composerSession = null;
    }
    if (!keepMulti) {
      this.multiSelectedEls = [];
      this.renderMultiSelectionOutlines();
    }
  }

  getComposerAnchorScreenRect() {
    const iframeRect = this.iframe.getBoundingClientRect();
    const { scale } = this.getViewportInfo();
    const s = scale || 1;
    const sess = this.composerSession;
    let localRect = null;

    if (sess?.kind === 'web_area' && sess.areaRect) {
      localRect = sess.areaRect;
    } else if (sess?.kind === 'web_text' && sess.rangeRect) {
      localRect = sess.rangeRect;
    } else if (sess?.targetEl && sess.targetEl.isConnected) {
      localRect = sess.targetEl.getBoundingClientRect();
    }

    if (!localRect) {
      return {
        left: iframeRect.left + iframeRect.width / 2 - 20,
        top: iframeRect.top + 80,
        width: 40,
        height: 40,
        right: iframeRect.left + iframeRect.width / 2 + 20,
        bottom: iframeRect.top + 120,
      };
    }

    return {
      left: iframeRect.left + localRect.left * s,
      top: iframeRect.top + localRect.top * s,
      width: localRect.width * s,
      height: localRect.height * s,
      right: iframeRect.left + (localRect.left + localRect.width) * s,
      bottom: iframeRect.top + (localRect.top + localRect.height) * s,
    };
  }

  repositionComposer() {
    if (!this.composerEl || !this.composerSession) return;
    const panel = this.composerEl;
    const anchor = this.getComposerAnchorScreenRect();
    const pad = 14;
    const gap = 10;
    const vw = window.innerWidth;
    const vh = window.innerHeight;

    panel.style.left = '-9999px';
    panel.style.top = '-9999px';
    const pr = panel.getBoundingClientRect();
    const pw = pr.width || 340;
    const ph = pr.height || 240;

    // Prefer right side of element if there's plenty of room, else below, else above, else left
    let left;
    let top;
    if (vw - anchor.right - pad >= pw + gap) {
      left = anchor.right + gap;
      top = Math.max(pad, Math.min(vh - ph - pad, anchor.top));
    } else if (vh - anchor.bottom - pad >= ph + gap) {
      left = Math.max(pad, Math.min(vw - pw - pad, anchor.left));
      top = anchor.bottom + gap;
    } else if (anchor.top - pad >= ph + gap) {
      left = Math.max(pad, Math.min(vw - pw - pad, anchor.left));
      top = anchor.top - ph - gap;
    } else if (anchor.left - pad >= pw + gap) {
      left = anchor.left - pw - gap;
      top = Math.max(pad, Math.min(vh - ph - pad, anchor.top));
    } else {
      left = Math.max(pad, Math.min(vw - pw - pad, anchor.left + anchor.width / 2 - pw / 2));
      top = Math.max(pad, Math.min(vh - ph - pad, anchor.bottom + gap));
    }

    panel.style.left = `${Math.round(left)}px`;
    panel.style.top = `${Math.round(top)}px`;
  }

  renderComposerContent() {
    if (!this.composerEl || !this.composerSession) return;
    const sess = this.composerSession;
    const win = this.attachedWin;
    const vp = this.getViewportInfo();

    let badgeNum = sess.mode === 'edit' ? sess.editIndex : (this.dock?.getItems().length || 0) + 1;
    let title = '页面元素';
    let dimText = '';
    let breadcrumbHtml = '';
    let quoteHtml = '';
    let multiHtml = '';
    let inspectHtml = '';

    if (sess.kind === 'element') {
      const livePayload =
        sess.targetEl && win
          ? extractElementPayload(sess.targetEl, win, {
              pagePath: this.getPagePath(),
              viewportLabel: vp.label,
            })
          : null;
      const elInfo = livePayload?.element || sess.storedShape?.element || {};
      title = elInfo.displayName || elInfo.cssSelector || '页面元素';
      if (Array.isArray(elInfo.rectPx) && elInfo.rectPx.length >= 4) {
        dimText = `${elInfo.rectPx[2]}×${elInfo.rectPx[3]}`;
      }

      // Interactive ancestor breadcrumbs (1-click climb up to parent container!)
      if (sess.targetEl && sess.targetEl.isConnected) {
        const ancestors = getElementAncestors(sess.targetEl, 5);
        sess._ancestors = ancestors;
        breadcrumbHtml = `
          <div class="wac-breadcrumbs" aria-label="元素层级">
            ${ancestors
              .map(
                (item, idx) =>
                  `${idx > 0 ? '<span class="wac-bc-sep">›</span>' : ''}<button type="button" class="wac-bc-chip mono${
                    idx === ancestors.length - 1 ? ' is-current' : ''
                  }" data-wac-ancestor="${idx}">${escapeHtml(item.label)}</button>`
              )
              .join('')}
          </div>
        `;
      }

      if (sess.extraEls && sess.extraEls.length > 0) {
        multiHtml = `
          <div class="wac-multi-chips">
            <span class="wac-multi-label">同时选中 ${sess.extraEls.length + 1} 个元素：</span>
            ${sess.extraEls
              .map(
                (extra, idx) =>
                  `<span class="wac-multi-chip mono">${escapeHtml(
                    middleTruncate(buildReadableElementName(extra), 22, 6)
                  )}<button type="button" data-wac-rm-extra="${idx}" aria-label="移除">×</button></span>`
              )
              .join('')}
          </div>
        `;
      }

      // Inspect details panel (shows exact selector, component, source file & styles sent to AI!)
      const compLine = Array.isArray(elInfo.componentStack) && elInfo.componentStack.length
        ? elInfo.componentStack.map((c) => `<${c}>`).join(' > ')
        : '';
      const srcLine = elInfo.sourceFile
        ? `${elInfo.sourceFile}${elInfo.sourceLine ? `:${elInfo.sourceLine}` : ''}`
        : '';
      const stylePairs = elInfo.computedStyles
        ? Object.entries(elInfo.computedStyles)
            .map(([k, v]) => `${k}: ${v}`)
            .join('; ')
        : '';
      inspectHtml = `
        <div class="wac-inspect${sess.inspectOpen ? '' : ' hidden'}" data-wac="inspect-box">
          ${elInfo.cssSelector ? `<div class="wac-inspect-row"><span>选择器</span><code class="mono">${escapeHtml(elInfo.cssSelector)}</code></div>` : ''}
          ${compLine ? `<div class="wac-inspect-row"><span>组件树</span><code class="mono">${escapeHtml(compLine)}</code></div>` : ''}
          ${srcLine ? `<div class="wac-inspect-row"><span>源码</span><code class="mono">${escapeHtml(srcLine)}</code></div>` : ''}
          ${stylePairs ? `<div class="wac-inspect-row"><span>样式</span><code class="mono">${escapeHtml(stylePairs)}</code></div>` : ''}
        </div>
      `;
    } else if (sess.kind === 'web_text') {
      const q = sess.textAnchor?.quote || '';
      title = '网页划词批注';
      quoteHtml = `
        <div class="wac-quote-box">
          ${sess.textAnchor?.prefix ? `<span class="wac-quote-ctx">…${escapeHtml(sess.textAnchor.prefix)}</span>` : ''}
          <mark class="wac-quote-exact">${escapeHtml(middleTruncate(q, 120, 24))}</mark>
          ${sess.textAnchor?.suffix ? `<span class="wac-quote-ctx">${escapeHtml(sess.textAnchor.suffix)}…</span>` : ''}
        </div>
      `;
    } else if (sess.kind === 'web_area') {
      const r = sess.areaRect;
      title = '网页区域框选';
      dimText = r ? `${Math.round(r.width)}×${Math.round(r.height)}` : '';
      const contained = sess.matchedElements || [];
      if (contained.length > 0) {
        quoteHtml = `
          <div class="wac-area-els">
            <span class="wac-area-els-label">覆盖 ${contained.length} 个元素：</span>
            ${contained
              .slice(0, 4)
              .map((m) => `<code class="mono">${escapeHtml(middleTruncate(m.cssSelector, 26, 8))}</code>`)
              .join('')}
          </div>
        `;
      }
    }

    const catsHtml = WEB_CATEGORIES.map(
      (c) =>
        `<button type="button" class="wac-cat-btn${sess.category === c.id ? ' is-active' : ''}" data-wac-cat="${
          c.id
        }" style="--cat-color:${c.color}">${c.label}</button>`
    ).join('');

    this.composerEl.innerHTML = `
      <div class="wac-head">
        <div class="wac-head-left">
          <span class="wac-badge" style="background:${escapeHtml(sess.color)}">${badgeNum}</span>
          <span class="wac-title mono" title="${escapeHtml(title)}">${escapeHtml(middleTruncate(title, 34, 10))}</span>
          ${dimText ? `<span class="wac-dims mono tabular">${dimText}</span>` : ''}
        </div>
        <div class="wac-head-right">
          ${
            sess.kind === 'element'
              ? `<button type="button" class="btn btn-xs btn-ghost wac-inspect-toggle${
                  sess.inspectOpen ? ' active' : ''
                }" data-wac-act="toggle-inspect" title="预览将带回给模型的精确定位信息">定位详情</button>`
              : ''
          }
          <button type="button" class="chip-mini-btn" data-wac-act="close" aria-label="关闭">
            <svg viewBox="0 0 14 14" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><path d="M3.5 3.5l7 7M10.5 3.5l-7 7"/></svg>
          </button>
        </div>
      </div>

      ${breadcrumbHtml}
      ${multiHtml}
      ${quoteHtml}
      ${inspectHtml}

      <div class="wac-cats" role="group" aria-label="问题分类">
        ${catsHtml}
      </div>

      <textarea
        class="wac-textarea"
        data-wac="note"
        rows="3"
        placeholder="输入修改意见…（Enter 添加到清单，⇧Enter 换行，⌘Enter 立即提交）"
      >${escapeHtml(sess.note || '')}</textarea>

      <div class="wac-foot">
        <div class="wac-foot-left">
          ${
            sess.mode === 'edit'
              ? `<button type="button" class="btn btn-xs btn-ghost is-danger-text" data-wac-act="delete">删除</button>`
              : sess.kind === 'element'
              ? `<span class="wac-hint">⌘+点击可多选元素</span>`
              : `<span class="wac-hint">将附带精确位置回传模型</span>`
          }
        </div>
        <div class="wac-foot-right">
          <button type="button" class="btn btn-xs btn-ghost" data-wac-act="close">取消</button>
          <button type="button" class="btn btn-xs btn-primary" data-wac-act="save">${
            sess.mode === 'edit' ? '更新批注' : '添加批注'
          }</button>
        </div>
      </div>
    `;
  }

  bindComposerEvents() {
    if (!this.composerEl) return;

    this.composerEl.addEventListener('click', (evt) => {
      const ancBtn = evt.target.closest('[data-wac-ancestor]');
      if (ancBtn && this.composerSession?._ancestors) {
        const chosen = this.composerSession._ancestors[Number(ancBtn.dataset.wacAncestor)];
        if (chosen?.el && chosen.el.isConnected) {
          this.composerSession.note = this.composerEl.querySelector('[data-wac="note"]')?.value || '';
          this.composerSession.targetEl = chosen.el;
          this.multiSelectedEls = [chosen.el, ...(this.composerSession.extraEls || [])];
          this.renderMultiSelectionOutlines();
          this.renderComposerContent();
          this.repositionComposer();
          this.composerEl.querySelector('[data-wac="note"]')?.focus();
        }
        return;
      }

      const rmExtra = evt.target.closest('[data-wac-rm-extra]');
      if (rmExtra && this.composerSession?.extraEls) {
        const idx = Number(rmExtra.dataset.wacRmExtra);
        this.composerSession.note = this.composerEl.querySelector('[data-wac="note"]')?.value || '';
        this.composerSession.extraEls.splice(idx, 1);
        this.multiSelectedEls = [this.composerSession.targetEl, ...this.composerSession.extraEls];
        this.renderMultiSelectionOutlines();
        this.renderComposerContent();
        this.repositionComposer();
        return;
      }

      const catBtn = evt.target.closest('[data-wac-cat]');
      if (catBtn && this.composerSession) {
        const catId = catBtn.dataset.wacCat;
        const nextCat = this.composerSession.category === catId ? '' : catId;
        this.composerSession.category = nextCat;
        this.composerSession.color = nextCat
          ? ANNOTATION_CATEGORY_META[nextCat]?.color || DEFAULT_PIN_COLOR
          : DEFAULT_PIN_COLOR;
        this.composerSession.note = this.composerEl.querySelector('[data-wac="note"]')?.value || '';
        this.renderComposerContent();
        this.composerEl.querySelector('[data-wac="note"]')?.focus();
        return;
      }

      const actBtn = evt.target.closest('[data-wac-act]');
      if (!actBtn) return;
      const act = actBtn.dataset.wacAct;
      if (act === 'close') {
        this.closeComposer();
      } else if (act === 'toggle-inspect') {
        this.composerSession.inspectOpen = !this.composerSession.inspectOpen;
        this.composerSession.note = this.composerEl.querySelector('[data-wac="note"]')?.value || '';
        this.renderComposerContent();
        this.repositionComposer();
      } else if (act === 'delete') {
        if (this.composerSession?.editId) {
          this.dock?.removeItem(this.composerSession.editId);
        }
        this.closeComposer();
      } else if (act === 'save') {
        this.commitComposer({ submitAfter: false });
      }
    });

    this.composerEl.addEventListener('keydown', (evt) => {
      if (evt.key === 'Escape') {
        evt.preventDefault();
        this.closeComposer();
        return;
      }
      if (evt.isComposing) return;
      if (evt.key === 'Enter' && (evt.metaKey || evt.ctrlKey)) {
        evt.preventDefault();
        this.commitComposer({ submitAfter: true });
      } else if (evt.key === 'Enter' && !evt.shiftKey && evt.target.matches('[data-wac="note"]')) {
        evt.preventDefault();
        this.commitComposer({ submitAfter: false });
      }
    });
  }

  commitComposer({ submitAfter = false } = {}) {
    const sess = this.composerSession;
    if (!sess || !this.dock) return;

    const note = (this.composerEl?.querySelector('[data-wac="note"]')?.value || '').trim();
    if (!note) {
      const ta = this.composerEl?.querySelector('[data-wac="note"]');
      if (ta) {
        ta.classList.add('is-invalid');
        ta.focus();
        setTimeout(() => ta.classList.remove('is-invalid'), 600);
      }
      this.onToast?.('请填写这条批注的修改意见', 'info');
      return;
    }

    const win = this.attachedWin;
    const doc = this.attachedDoc;
    const vp = this.getViewportInfo();
    const pagePath = this.getPagePath() || '/';

    let shape = null;
    let liveEl = sess.targetEl || null;

    if (sess.kind === 'element') {
      const extracted =
        liveEl && win
          ? extractElementPayload(liveEl, win, { pagePath, viewportLabel: vp.label })
          : null;
      const baseEl = extracted?.element || sess.storedShape?.element || {};
      const extraList = (sess.extraEls || [])
        .filter((e) => e && e.isConnected)
        .map((e) => {
          const p = extractElementPayload(e, win, { pagePath, viewportLabel: vp.label });
          return p
            ? {
                displayName: p.element.displayName,
                cssSelector: p.element.cssSelector,
                domPath: p.element.domPath,
                componentStack: p.element.componentStack,
                sourceFile: p.element.sourceFile,
                sourceLine: p.element.sourceLine,
              }
            : null;
        })
        .filter(Boolean);

      if (extraList.length > 0) {
        baseEl.relatedTargets = extraList;
      }

      shape = {
        type: extraList.length > 0 ? 'web_elements' : 'web_element',
        color: sess.color || DEFAULT_PIN_COLOR,
        x: extracted?.x ?? sess.storedShape?.x,
        y: extracted?.y ?? sess.storedShape?.y,
        width: extracted?.width ?? sess.storedShape?.width,
        height: extracted?.height ?? sess.storedShape?.height,
        label: note,
        category: sess.category || undefined,
        element: baseEl,
      };
    } else if (sess.kind === 'web_text') {
      const extracted =
        liveEl && win
          ? extractElementPayload(liveEl, win, { pagePath, viewportLabel: vp.label })
          : null;
      const vw = Math.max(1, win?.innerWidth || 1200);
      const vh = Math.max(1, win?.innerHeight || 800);
      const rr = sess.rangeRect;
      shape = {
        type: 'web_text',
        color: sess.color || '#f59e0b',
        x: rr ? clamp01(rr.left / vw) : extracted?.x,
        y: rr ? clamp01(rr.top / vh) : extracted?.y,
        width: rr ? clamp01(rr.width / vw) : extracted?.width,
        height: rr ? clamp01(rr.height / vh) : extracted?.height,
        label: note,
        category: sess.category || undefined,
        element: extracted?.element || sess.storedShape?.element,
        textAnchor: sess.textAnchor,
      };
      // Clear browser selection inside iframe after capturing
      try {
        win?.getSelection()?.removeAllRanges();
      } catch {
        // ignore
      }
    } else if (sess.kind === 'web_area') {
      const r = sess.areaRect;
      const vw = Math.max(1, win?.innerWidth || 1200);
      const vh = Math.max(1, win?.innerHeight || 800);
      const contained =
        (sess.matchedElements || []).map((m) => m.cssSelector).filter(Boolean) ||
        sess.storedShape?.element?.containedSelectors;

      shape = {
        type: 'web_area',
        color: sess.color || '#3b82f6',
        x: r ? clamp01(r.left / vw) : sess.storedShape?.x,
        y: r ? clamp01(r.top / vh) : sess.storedShape?.y,
        width: r ? clamp01(r.width / vw) : sess.storedShape?.width,
        height: r ? clamp01(r.height / vh) : sess.storedShape?.height,
        label: note,
        category: sess.category || undefined,
        element: {
          rectPx: r ? [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)] : undefined,
          pagePath,
          viewport: vp.label ? `${vw}×${vh} (${vp.label})` : `${vw}×${vh}`,
          containedSelectors: contained && contained.length > 0 ? contained : undefined,
        },
      };
    }

    if (!shape) return;

    if (sess.mode === 'edit' && sess.editId) {
      this.dock.updateItem(sess.editId, {
        shape,
        _liveEl: liveEl,
        _extraEls: sess.extraEls || [],
      });
    } else {
      this.dock.addItem({
        shape,
        _liveEl: liveEl,
        _extraEls: sess.extraEls || [],
      });
    }

    this.closeComposer();
    this.scheduleOverlaySync();

    if (submitAfter) {
      this.dock.submit();
    }
  }

  // MARK: - Highlight & Bi-directional Jump (from Draft Dock OR Submitted Feedback Panel!)

  highlightDraftItem(item) {
    this.highlightedItemId = item ? item.id : null;
    this.renderPins();
  }

  focusDraftItem(item) {
    if (!item) return;
    const s = item.shape || item;
    const targetPath = s.element?.pagePath;
    const currentPath = this.getPagePath() || '/';
    if (targetPath && targetPath !== currentPath && this.onNavigateToPath) {
      this.onNavigateToPath(targetPath);
      setTimeout(() => this.openEditComposer(item), 350);
      return;
    }
    this.openEditComposer(item);
  }

  /**
   * Pulses & scrolls to a submitted annotation (triggered when clicking an item in the right Feedback Panel).
   */
  focusSubmittedAnnotation(ann) {
    if (!ann) return;
    const targetPath = ann.element?.pagePath;
    const currentPath = this.getPagePath() || '/';
    if (targetPath && targetPath !== currentPath && this.onNavigateToPath) {
      this.onNavigateToPath(targetPath);
      setTimeout(() => this.pulseAnnotationNow(ann), 450);
      return;
    }
    this.pulseAnnotationNow(ann);
  }

  pulseAnnotationNow(ann) {
    const ctx = this.getIframeContext();
    if (!ctx) return;
    const { doc } = ctx;
    let rect = null;
    if (ann.type === 'web_area' && Array.isArray(ann.element?.rectPx) && ann.element.rectPx.length >= 4) {
      const [x, y, w, h] = ann.element.rectPx;
      rect = { left: x, top: y, width: w, height: h };
    } else if (ann.element) {
      const el = locateElementByTarget(doc, ann.element);
      if (el) {
        try {
          el.scrollIntoView({ behavior: 'smooth', block: 'center', inline: 'nearest' });
        } catch {
          // ignore
        }
        setTimeout(() => {
          if (this.destroyed || !el.isConnected) return;
          const r = el.getBoundingClientRect();
          this.showPulseRect(r);
        }, 220);
        return;
      }
    }
    if (rect) this.showPulseRect(rect);
  }

  showPulseRect(rect) {
    clearTimeout(this.pulseTimer);
    this.wa.pulse.style.left = `${rect.left}px`;
    this.wa.pulse.style.top = `${rect.top}px`;
    this.wa.pulse.style.width = `${Math.max(8, rect.width)}px`;
    this.wa.pulse.style.height = `${Math.max(8, rect.height)}px`;
    this.wa.pulse.classList.remove('hidden');
    this.pulseTimer = setTimeout(() => {
      this.wa?.pulse?.classList.add('hidden');
    }, 2400);
  }

  // MARK: - Optional Viewport Snapshot with Burned-In Numbered Pins

  async captureAnnotatedViewport(items) {
    const ctx = this.getIframeContext();
    if (!ctx) return null;
    const { win, doc } = ctx;
    const vw = Math.max(320, Math.round(win.innerWidth || this.iframe.clientWidth));
    const vh = Math.max(240, Math.round(win.innerHeight || this.iframe.clientHeight));

    const rawDataUrl = await captureElementToPngDataUrl(doc.documentElement, {
      ownerWindow: win,
      width: vw,
      height: vh,
      scrollX: win.scrollX || 0,
      scrollY: win.scrollY || 0,
    });

    const img = await new Promise((resolve, reject) => {
      const image = new Image();
      image.onload = () => resolve(image);
      image.onerror = reject;
      image.src = rawDataUrl;
    });

    const canvas = document.createElement('canvas');
    canvas.width = img.naturalWidth || vw;
    canvas.height = img.naturalHeight || vh;
    const c = canvas.getContext('2d');
    c.drawImage(img, 0, 0, canvas.width, canvas.height);

    const sx = canvas.width / vw;
    const sy = canvas.height / vh;
    const currentPath = this.getPagePath() || '/';

    for (const item of items) {
      const s = item.shape || item;
      if ((s.element?.pagePath || '/') !== currentPath) continue;
      let rect = null;
      const liveEl = item._liveEl && item._liveEl.isConnected ? item._liveEl : locateElementByTarget(doc, s.element);
      if (liveEl) {
        rect = liveEl.getBoundingClientRect();
      } else if (Array.isArray(s.element?.rectPx) && s.element.rectPx.length >= 4) {
        const [x, y, w, h] = s.element.rectPx;
        rect = { left: x, top: y, width: w, height: h, right: x + w, bottom: y + h };
      }
      if (!rect) continue;

      const color = s.color || DEFAULT_PIN_COLOR;
      c.save();
      c.strokeStyle = color;
      c.lineWidth = Math.max(2, 2.5 * sx);
      c.strokeRect(rect.left * sx, rect.top * sy, rect.width * sx, rect.height * sy);

      const px = Math.max(16 * sx, Math.min(canvas.width - 16 * sx, (rect.left + rect.width) * sx));
      const py = Math.max(16 * sy, Math.min(canvas.height - 16 * sy, rect.top * sy));
      const r = Math.max(12, 13 * sx);
      c.beginPath();
      c.arc(px, py, r, 0, Math.PI * 2);
      c.fillStyle = color;
      c.fill();
      c.lineWidth = 2 * sx;
      c.strokeStyle = '#ffffff';
      c.stroke();

      c.fillStyle = '#ffffff';
      c.font = `700 ${Math.round(r * 1.15)}px -apple-system, BlinkMacSystemFont, sans-serif`;
      c.textAlign = 'center';
      c.textBaseline = 'middle';
      c.fillText(String(item.index), px, py + 0.5);
      c.restore();
    }

    return {
      annotatedImageBase64: stripDataUrlPrefix(canvas.toDataURL('image/png')),
      rawImageBase64: stripDataUrlPrefix(rawDataUrl),
    };
  }

  destroy() {
    this.destroyed = true;
    clearTimeout(this.pulseTimer);
    if (this.rafSyncId) {
      cancelAnimationFrame(this.rafSyncId);
      this.rafSyncId = 0;
    }
    this.applyAnimationFreeze(false);
    this.closeComposer();
    this.detachFromIframe();
    window.removeEventListener('keydown', this._onParentKeyDown);
    window.removeEventListener('keyup', this._onParentKeyUp);
    window.removeEventListener('resize', this._onParentResize);
  }
}
