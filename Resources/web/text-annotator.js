// Resources/web/text-annotator.js
// Multi-modal Text, Markdown, Code & PDF Annotation Controllers:
// 1. TextHighlightAnnotator — Notion / Hypothesis style W3C TextQuoteSelector inline highlighting for Markdown rendered view
// 2. CodeLineAnnotator — GitHub PR style line / line-range / inline-quote & suggested-edit annotator for Markdown source & code/text files
// 3. PdfPageAnnotator — Clean PDF embedded preview with page number & quote annotation composer

import { ANNOTATION_CATEGORY_META, escapeHtml } from './api.js';
import { extractTextQuoteFromRange } from './dom-inspector.js';
import { middleTruncate } from './ui.js';

const SUPPORTS_POPOVER =
  typeof HTMLElement !== 'undefined' && 'showPopover' in HTMLElement.prototype;

const TEXT_CATEGORIES = [
  { id: 'copy', label: '文案', color: '#f59e0b' },
  { id: 'logic', label: '逻辑', color: '#ec4899' },
  { id: 'suggestion', label: '建议', color: '#6366f1' },
  { id: 'bug', label: '缺陷', color: '#ef4444' },
];

const HIGHLIGHT_COLORS = [
  { hex: '#f59e0b', name: '琥珀黄' },
  { hex: '#3b82f6', name: '钴蓝' },
  { hex: '#10b981', name: '翡翠绿' },
  { hex: '#ef4444', name: '警示红' },
];

/**
 * Resolves the nearest Markdown heading text preceding a DOM node inside an article container.
 */
function findNearestHeading(rootEl, node) {
  if (!rootEl || !node) return '';
  const headings = Array.from(rootEl.querySelectorAll('h1, h2, h3, h4, h5, h6'));
  if (headings.length === 0) return '';
  let nearest = '';
  for (const h of headings) {
    const pos = h.compareDocumentPosition(node);
    // DOCUMENT_POSITION_FOLLOWING (4) or CONTAINED_BY (16)
    if (pos & 4 || pos & 16 || h === node) {
      nearest = (h.textContent || '').trim();
    } else {
      break;
    }
  }
  return nearest;
}

/**
 * Best-effort maps a rendered Markdown quote back to 1-indexed source line numbers in raw Markdown text.
 */
export function locateQuoteInSourceLines(rawText, quote) {
  if (!rawText || !quote) return { startLine: null, endLine: null };
  const cleanQuote = quote.replace(/\s+/g, ' ').trim();
  if (cleanQuote.length < 2) return { startLine: null, endLine: null };

  const normalizedSource = rawText.replace(/\r\n?/g, '\n');
  const idx = normalizedSource.indexOf(quote.trim());
  if (idx >= 0) {
    const before = normalizedSource.slice(0, idx);
    const matched = normalizedSource.slice(idx, idx + quote.trim().length);
    const startLine = before.split('\n').length;
    const endLine = startLine + matched.split('\n').length - 1;
    return { startLine, endLine };
  }

  // Fallback: strip markdown syntax per line and match a distinctive snippet
  const lines = normalizedSource.split('\n');
  const needle = cleanQuote.slice(0, 28).toLowerCase();
  for (let i = 0; i < lines.length; i += 1) {
    const plain = lines[i]
      .replace(/[`*_~#>]/g, '')
      .replace(/\[([^\]]+)\]\([^)]+\)/g, '$1')
      .replace(/\s+/g, ' ')
      .toLowerCase();
    if (plain.includes(needle)) {
      const spanLines = Math.max(0, quote.trim().split('\n').length - 1);
      return { startLine: i + 1, endLine: Math.min(lines.length, i + 1 + spanLines) };
    }
  }
  return { startLine: null, endLine: null };
}

/**
 * Wraps every text node segment intersecting `range` inside `<mark>` tags safely across inline elements.
 */
function wrapRangeWithMarks(range, { markId, color, index }) {
  const doc = range.startContainer.ownerDocument || document;
  const textNodes = [];

  if (range.startContainer === range.endContainer && range.startContainer.nodeType === Node.TEXT_NODE) {
    textNodes.push(range.startContainer);
  } else {
    const walker = doc.createTreeWalker(range.commonAncestorContainer, NodeFilter.SHOW_TEXT);
    let current = walker.nextNode();
    while (current) {
      if (range.intersectsNode(current) && current.nodeValue && current.nodeValue.length > 0) {
        textNodes.push(current);
      }
      current = walker.nextNode();
    }
  }

  const createdMarks = [];
  for (let i = 0; i < textNodes.length; i += 1) {
    const node = textNodes[i];
    if (node.parentElement?.closest('mark.momus-text-mark')) continue;
    const start = node === range.startContainer ? range.startOffset : 0;
    const end = node === range.endContainer ? range.endOffset : node.nodeValue.length;
    if (end <= start) continue;

    let targetNode = node;
    if (end < targetNode.nodeValue.length) {
      targetNode.splitText(end);
    }
    if (start > 0) {
      targetNode = targetNode.splitText(start);
    }
    if (!targetNode.nodeValue || !targetNode.nodeValue.trim()) continue;

    const mark = doc.createElement('mark');
    mark.className = 'momus-text-mark';
    mark.dataset.markId = markId;
    mark.style.setProperty('--mark-color', color || '#f59e0b');
    targetNode.parentNode.insertBefore(mark, targetNode);
    mark.appendChild(targetNode);
    createdMarks.push(mark);
  }

  if (createdMarks.length > 0) {
    const badge = doc.createElement('sup');
    badge.className = 'momus-mark-badge';
    badge.dataset.markId = markId;
    badge.style.background = color || '#f59e0b';
    badge.textContent = String(index);
    createdMarks[0].prepend(badge);
  }
  return createdMarks;
}

/**
 * Re-locates a text quote inside `rootEl` using TextPositionSelector / TextQuoteSelector fuzzy search.
 */
function findRangeByTextAnchor(rootEl, textAnchor) {
  if (!rootEl || !textAnchor?.quote) return null;
  const fullText = rootEl.textContent || '';
  const quote = textAnchor.quote;
  let startIdx = -1;

  if (typeof textAnchor.startOffset === 'number') {
    const candidate = fullText.slice(textAnchor.startOffset, textAnchor.startOffset + quote.length);
    if (candidate === quote) {
      startIdx = textAnchor.startOffset;
    }
  }
  if (startIdx < 0 && textAnchor.prefix) {
    const combined = `${textAnchor.prefix}${quote}`;
    const idx = fullText.indexOf(combined);
    if (idx >= 0) startIdx = idx + textAnchor.prefix.length;
  }
  if (startIdx < 0) {
    startIdx = fullText.indexOf(quote);
  }
  if (startIdx < 0) return null;

  const endIdx = startIdx + quote.length;
  const walker = document.createTreeWalker(rootEl, NodeFilter.SHOW_TEXT);
  let offset = 0;
  let startNode = null;
  let startOffset = 0;
  let endNode = null;
  let endOffset = 0;
  let node = walker.nextNode();

  while (node) {
    const len = node.nodeValue.length;
    if (!startNode && offset + len >= startIdx) {
      startNode = node;
      startOffset = Math.max(0, startIdx - offset);
    }
    if (startNode && offset + len >= endIdx) {
      endNode = node;
      endOffset = Math.max(0, endIdx - offset);
      break;
    }
    offset += len;
    node = walker.nextNode();
  }

  if (!startNode || !endNode) return null;
  const range = document.createRange();
  range.setStart(startNode, startOffset);
  range.setEnd(endNode, endOffset);
  return range;
}

// MARK: - 1. Notion / Hypothesis Style Markdown Text Highlight Annotator

export class TextHighlightAnnotator {
  constructor({ rootEl, rawText = '', filePath = '', dock, onToast }) {
    this.rootEl = rootEl;
    this.rawText = rawText;
    this.filePath = filePath;
    this.dock = dock;
    this.onToast = onToast;

    this.destroyed = false;
    this.adderEl = null;
    this.composerEl = null;
    this.pendingSelection = null;

    this._onMouseUp = (e) => this.handleSelectionEnd(e);
    this._onClick = (e) => this.handleRootClick(e);
    this._onDocPointerDown = (e) => this.handleDocPointerDown(e);
    this._onKeyDown = (e) => {
      if (e.key === 'Escape') {
        this.hideAdder();
        this.closeComposer();
      }
    };

    this.rootEl.addEventListener('mouseup', this._onMouseUp);
    this.rootEl.addEventListener('click', this._onClick);
    document.addEventListener('pointerdown', this._onDocPointerDown, true);
    window.addEventListener('keydown', this._onKeyDown);

    this.reapplyAllMarks();
  }

  setRawText(rawText) {
    this.rawText = rawText || '';
  }

  handleDocPointerDown(evt) {
    if (this.adderEl && !this.adderEl.contains(evt.target) && !this.rootEl.contains(evt.target)) {
      this.hideAdder();
    }
  }

  handleRootClick(evt) {
    const mark = evt.target.closest('mark.momus-text-mark, .momus-mark-badge');
    if (!mark) return;
    const markId = mark.dataset.markId;
    const item = this.dock?.getItems().find((i) => i.id === markId);
    if (item) {
      evt.stopPropagation();
      this.hideAdder();
      this.openComposer({
        mode: 'edit',
        item,
        anchorRect: mark.getBoundingClientRect(),
      });
    }
  }

  handleSelectionEnd(evt) {
    if (this.destroyed) return;
    if (evt.target.closest('button, input, textarea')) return;

    setTimeout(() => {
      if (this.destroyed) return;
      const sel = window.getSelection();
      if (!sel || sel.isCollapsed || sel.rangeCount === 0) {
        this.hideAdder();
        return;
      }
      const range = sel.getRangeAt(0);
      if (!this.rootEl.contains(range.commonAncestorContainer)) {
        this.hideAdder();
        return;
      }
      const quote = String(range.toString() || '').trim();
      if (quote.length < 1) {
        this.hideAdder();
        return;
      }

      const rect = range.getBoundingClientRect();
      if (rect.width === 0 && rect.height === 0) return;

      const textQuote = extractTextQuoteFromRange(range, this.rootEl);
      const headingPath = findNearestHeading(this.rootEl, range.startContainer);
      const lineInfo = locateQuoteInSourceLines(this.rawText, quote);

      this.pendingSelection = {
        range: range.cloneRange(),
        rect,
        textAnchor: {
          ...textQuote,
          headingPath: headingPath || undefined,
          startLine: lineInfo.startLine ?? undefined,
          endLine: lineInfo.endLine ?? undefined,
          filePath: this.filePath || undefined,
        },
      };
      this.showAdder(rect);
    }, 10);
  }

  showAdder(rect) {
    this.hideAdder();
    const el = document.createElement('div');
    el.className = 'ta-adder';
    if (SUPPORTS_POPOVER) el.setAttribute('popover', 'manual');
    el.innerHTML = `
      <button type="button" class="ta-adder-btn" data-ta-act="annotate">
        <svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M11.2 2.4a1.8 1.8 0 0 1 2.5 2.5L6.1 12.5 2.5 13.5l1-3.6 7.7-7.5Z"/></svg>
        <span>划线批注</span>
      </button>
      <span class="ta-adder-sep"></span>
      ${HIGHLIGHT_COLORS.map(
        (c) =>
          `<button type="button" class="ta-color-dot" data-ta-color="${c.hex}" title="${c.name}" style="background:${c.hex}"></button>`
      ).join('')}
    `;
    document.body.appendChild(el);
    if (SUPPORTS_POPOVER) {
      try {
        el.showPopover();
      } catch {
        // ignore
      }
    }

    const er = el.getBoundingClientRect();
    const pad = 12;
    const left = Math.max(pad, Math.min(window.innerWidth - er.width - pad, rect.left + rect.width / 2 - er.width / 2));
    const top = rect.top > er.height + 16 ? rect.top - er.height - 8 : rect.bottom + 8;
    el.style.left = `${Math.round(left)}px`;
    el.style.top = `${Math.round(top)}px`;
    requestAnimationFrame(() => el.classList.add('is-open'));

    el.addEventListener('pointerdown', (e) => e.preventDefault());
    el.addEventListener('click', (e) => {
      const colorBtn = e.target.closest('[data-ta-color]');
      const actBtn = e.target.closest('[data-ta-act="annotate"]');
      if (!colorBtn && !actBtn) return;
      const chosenColor = colorBtn ? colorBtn.dataset.taColor : '#f59e0b';
      const pending = this.pendingSelection;
      this.hideAdder();
      if (!pending) return;
      this.openComposer({
        mode: 'create',
        selection: pending,
        color: chosenColor,
        anchorRect: pending.rect,
      });
    });

    this.adderEl = el;
  }

  hideAdder() {
    if (!this.adderEl) return;
    const el = this.adderEl;
    this.adderEl = null;
    if (SUPPORTS_POPOVER) {
      try {
        if (el.matches(':popover-open')) el.hidePopover();
      } catch {
        // ignore
      }
    }
    el.remove();
  }

  openComposer({ mode, selection = null, item = null, color = '#f59e0b', anchorRect }) {
    this.closeComposer();
    const isEdit = mode === 'edit' && item;
    const shape = isEdit ? item.shape || item : null;
    const ta = isEdit ? shape.textAnchor || {} : selection?.textAnchor || {};

    const state = {
      mode,
      editId: isEdit ? item.id : null,
      editIndex: isEdit ? item.index : (this.dock?.getItems().length || 0) + 1,
      selection,
      textAnchor: ta,
      color: isEdit ? shape.color || '#f59e0b' : color,
      category: isEdit ? shape.category || '' : 'copy',
      note: isEdit ? shape.label || '' : '',
      suggestedReplacement: ta.suggestedReplacement || '',
      showSuggest: Boolean(ta.suggestedReplacement),
    };

    const el = document.createElement('div');
    el.className = 'wa-composer ta-composer';
    if (SUPPORTS_POPOVER) el.setAttribute('popover', 'manual');
    document.body.appendChild(el);
    if (SUPPORTS_POPOVER) {
      try {
        el.showPopover();
      } catch {
        // ignore
      }
    }
    this.composerEl = el;

    const render = () => {
      const locMeta = [];
      if (state.textAnchor.headingPath) locMeta.push(middleTruncate(state.textAnchor.headingPath, 24, 6));
      if (state.textAnchor.startLine != null) {
        locMeta.push(
          state.textAnchor.endLine && state.textAnchor.endLine > state.textAnchor.startLine
            ? `L${state.textAnchor.startLine}–${state.textAnchor.endLine}`
            : `L${state.textAnchor.startLine}`
        );
      }

      el.innerHTML = `
        <div class="wac-head">
          <div class="wac-head-left">
            <span class="wac-badge" style="background:${escapeHtml(state.color)}">${state.editIndex}</span>
            <span class="wac-title">文本划线批注</span>
            ${locMeta.length ? `<span class="wac-dims mono">${escapeHtml(locMeta.join(' · '))}</span>` : ''}
          </div>
          <button type="button" class="chip-mini-btn" data-tac="close" aria-label="关闭">
            <svg viewBox="0 0 14 14" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><path d="M3.5 3.5l7 7M10.5 3.5l-7 7"/></svg>
          </button>
        </div>

        <div class="wac-quote-box">
          ${state.textAnchor.prefix ? `<span class="wac-quote-ctx">…${escapeHtml(state.textAnchor.prefix)}</span>` : ''}
          <mark class="wac-quote-exact" style="--mark-color:${escapeHtml(state.color)}">${escapeHtml(
            middleTruncate(state.textAnchor.quote || '', 120, 24)
          )}</mark>
          ${state.textAnchor.suffix ? `<span class="wac-quote-ctx">${escapeHtml(state.textAnchor.suffix)}…</span>` : ''}
        </div>

        <div class="wac-cats">
          ${TEXT_CATEGORIES.map(
            (c) =>
              `<button type="button" class="wac-cat-btn${state.category === c.id ? ' is-active' : ''}" data-tac-cat="${
                c.id
              }" style="--cat-color:${c.color}">${c.label}</button>`
          ).join('')}
          <button type="button" class="btn btn-xs btn-ghost" data-tac="toggle-suggest" style="margin-left:auto;">${
            state.showSuggest ? '隐藏建议替换' : '+ 建议替换文案'
          }</button>
        </div>

        <textarea
          class="wac-textarea"
          data-tac="note"
          rows="3"
          placeholder="描述修改意见…（Enter 添加到清单，⇧Enter 换行，⌘Enter 立即提交）"
        >${escapeHtml(state.note)}</textarea>

        ${
          state.showSuggest
            ? `<textarea
                class="wac-textarea wac-suggest-input"
                data-tac="suggest"
                rows="2"
                placeholder="输入建议替换后的文本（可选）…"
              >${escapeHtml(state.suggestedReplacement)}</textarea>`
            : ''
        }

        <div class="wac-foot">
          <div class="wac-foot-left">
            ${
              isEdit
                ? `<button type="button" class="btn btn-xs btn-ghost is-danger-text" data-tac="delete">删除</button>`
                : `<span class="wac-hint">自动携带上下文与源码行号</span>`
            }
          </div>
          <div class="wac-foot-right">
            <button type="button" class="btn btn-xs btn-ghost" data-tac="close">取消</button>
            <button type="button" class="btn btn-xs btn-primary" data-tac="save">${isEdit ? '更新批注' : '添加批注'}</button>
          </div>
        </div>
      `;
    };

    const position = () => {
      const pad = 14;
      const pr = el.getBoundingClientRect();
      const pw = pr.width || 340;
      const ph = pr.height || 220;
      const left = Math.max(pad, Math.min(window.innerWidth - pw - pad, anchorRect.left));
      const roomBelow = window.innerHeight - anchorRect.bottom - pad;
      const top =
        roomBelow >= ph + 10
          ? anchorRect.bottom + 10
          : Math.max(pad, anchorRect.top - ph - 10);
      el.style.left = `${Math.round(left)}px`;
      el.style.top = `${Math.round(top)}px`;
    };

    const save = (submitAfter = false) => {
      const note = (el.querySelector('[data-tac="note"]')?.value || '').trim();
      const suggest = (el.querySelector('[data-tac="suggest"]')?.value || '').trim();
      if (!note && !suggest) {
        this.onToast?.('请输入修改意见或建议替换文案', 'info');
        el.querySelector('[data-tac="note"]')?.focus();
        return;
      }

      const shapePayload = {
        type: 'text_highlight',
        color: state.color,
        label: note || `建议替换为：${suggest}`,
        category: state.category || undefined,
        textAnchor: {
          ...state.textAnchor,
          suggestedReplacement: suggest || undefined,
        },
      };

      if (isEdit && state.editId) {
        this.dock.updateItem(state.editId, { shape: shapePayload });
      } else {
        this.dock.addItem({ shape: shapePayload });
      }

      try {
        window.getSelection()?.removeAllRanges();
      } catch {
        // ignore
      }
      this.closeComposer();
      this.reapplyAllMarks();
      if (submitAfter) this.dock.submit();
    };

    render();
    position();
    requestAnimationFrame(() => {
      el.classList.add('is-open');
      const ta = el.querySelector('[data-tac="note"]');
      if (ta) {
        ta.focus();
        ta.setSelectionRange(ta.value.length, ta.value.length);
      }
    });

    el.addEventListener('click', (evt) => {
      const catBtn = evt.target.closest('[data-tac-cat]');
      if (catBtn) {
        state.note = el.querySelector('[data-tac="note"]')?.value || '';
        state.suggestedReplacement = el.querySelector('[data-tac="suggest"]')?.value || '';
        const cid = catBtn.dataset.tacCat;
        state.category = state.category === cid ? '' : cid;
        render();
        position();
        el.querySelector('[data-tac="note"]')?.focus();
        return;
      }
      const actBtn = evt.target.closest('[data-tac]');
      if (!actBtn) return;
      const act = actBtn.dataset.tac;
      if (act === 'close') {
        this.closeComposer();
      } else if (act === 'toggle-suggest') {
        state.note = el.querySelector('[data-tac="note"]')?.value || '';
        state.showSuggest = !state.showSuggest;
        if (state.showSuggest && !state.suggestedReplacement) {
          state.suggestedReplacement = state.textAnchor.quote || '';
        }
        render();
        position();
        el.querySelector('[data-tac="suggest"]')?.focus();
      } else if (act === 'delete') {
        if (state.editId) {
          this.dock.removeItem(state.editId);
          this.reapplyAllMarks();
        }
        this.closeComposer();
      } else if (act === 'save') {
        save(false);
      }
    });

    el.addEventListener('keydown', (evt) => {
      if (evt.key === 'Escape') {
        evt.preventDefault();
        this.closeComposer();
        return;
      }
      if (evt.isComposing) return;
      if (evt.key === 'Enter' && (evt.metaKey || evt.ctrlKey)) {
        evt.preventDefault();
        save(true);
      } else if (evt.key === 'Enter' && !evt.shiftKey && evt.target.matches('[data-tac="note"]')) {
        evt.preventDefault();
        save(false);
      }
    });
  }

  closeComposer() {
    if (!this.composerEl) return;
    const el = this.composerEl;
    this.composerEl = null;
    if (SUPPORTS_POPOVER) {
      try {
        if (el.matches(':popover-open')) el.hidePopover();
      } catch {
        // ignore
      }
    }
    el.remove();
  }

  clearDomMarks() {
    this.rootEl.querySelectorAll('.momus-mark-badge').forEach((b) => b.remove());
    this.rootEl.querySelectorAll('mark.momus-text-mark').forEach((mark) => {
      const parent = mark.parentNode;
      if (!parent) return;
      while (mark.firstChild) {
        parent.insertBefore(mark.firstChild, mark);
      }
      mark.remove();
      parent.normalize();
    });
  }

  reapplyAllMarks() {
    if (this.destroyed || !this.rootEl?.isConnected || !this.dock) return;
    this.clearDomMarks();
    const items = this.dock.getItems();
    for (const item of items) {
      const s = item.shape || item;
      if (s.type !== 'text_highlight' || !s.textAnchor?.quote) continue;
      const range = findRangeByTextAnchor(this.rootEl, s.textAnchor);
      if (range) {
        wrapRangeWithMarks(range, {
          markId: item.id,
          color: s.color || '#f59e0b',
          index: item.index,
        });
      }
    }
  }

  highlightDraftItem(item) {
    this.rootEl.querySelectorAll('mark.momus-text-mark.is-highlighted').forEach((m) => {
      m.classList.remove('is-highlighted');
    });
    if (!item) return;
    this.rootEl.querySelectorAll(`mark.momus-text-mark[data-mark-id="${CSS.escape(item.id)}"]`).forEach((m) => {
      m.classList.add('is-highlighted');
    });
  }

  focusDraftItem(item) {
    if (!item) return;
    const mark = this.rootEl.querySelector(`mark.momus-text-mark[data-mark-id="${CSS.escape(item.id)}"]`);
    if (mark) {
      mark.scrollIntoView({ behavior: 'smooth', block: 'center' });
      this.openComposer({ mode: 'edit', item, anchorRect: mark.getBoundingClientRect() });
    }
  }

  focusSubmittedAnnotation(ann) {
    if (!ann?.textAnchor?.quote) return;
    const range = findRangeByTextAnchor(this.rootEl, ann.textAnchor);
    if (!range) return;
    const anchorEl =
      range.startContainer.nodeType === 1 ? range.startContainer : range.startContainer.parentElement;
    anchorEl?.scrollIntoView({ behavior: 'smooth', block: 'center' });
    const tempMarks = wrapRangeWithMarks(range, {
      markId: '__pulse__',
      color: '#3b82f6',
      index: ann.index || '•',
    });
    tempMarks.forEach((m) => m.classList.add('is-pulse'));
    setTimeout(() => {
      if (this.destroyed) return;
      this.reapplyAllMarks();
    }, 2400);
  }

  destroy() {
    this.destroyed = true;
    this.hideAdder();
    this.closeComposer();
    this.rootEl.removeEventListener('mouseup', this._onMouseUp);
    this.rootEl.removeEventListener('click', this._onClick);
    document.removeEventListener('pointerdown', this._onDocPointerDown, true);
    window.removeEventListener('keydown', this._onKeyDown);
  }
}

// MARK: - 2. GitHub PR Style Code / Source Line & Range Annotator

export class CodeLineAnnotator {
  constructor({ container, rawText = '', filePath = '', dock, onToast }) {
    this.container = container;
    this.rawText = String(rawText || '').replace(/\r\n?/g, '\n');
    this.lines = this.rawText.split('\n');
    this.filePath = filePath;
    this.dock = dock;
    this.onToast = onToast;

    this.destroyed = false;
    this.selectedStart = null;
    this.selectedEnd = null;
    this.editingItemId = null;
    this.selectedQuote = '';
    this.composerCategory = 'suggestion';
    this.composerShowSuggest = false;
    this.composerNote = '';
    this.composerSuggest = '';
    this.highlightedItemId = null;

    this.render();
    this.bindEvents();
  }

  render() {
    if (this.destroyed) return;
    const items = this.dock?.getItems() || [];
    const byEndLine = new Map();
    const annotatedLines = new Set();

    for (const item of items) {
      const s = item.shape || item;
      if (s.type !== 'code_line' && s.type !== 'text_highlight') continue;
      const start = s.textAnchor?.startLine;
      const end = s.textAnchor?.endLine || start;
      if (!start) continue;
      for (let ln = start; ln <= end; ln += 1) annotatedLines.add(ln);
      if (!byEndLine.has(end)) byEndLine.set(end, []);
      byEndLine.get(end).push(item);
    }

    const selMin = this.selectedStart != null ? Math.min(this.selectedStart, this.selectedEnd ?? this.selectedStart) : null;
    const selMax = this.selectedStart != null ? Math.max(this.selectedStart, this.selectedEnd ?? this.selectedStart) : null;

    const rowsHtml = [];
    for (let i = 0; i < this.lines.length; i += 1) {
      const ln = i + 1;
      const isSelected = selMin != null && ln >= selMin && ln <= selMax;
      const hasAnn = annotatedLines.has(ln);

      rowsHtml.push(`
        <div class="code-line-row${isSelected ? ' is-selected' : ''}${hasAnn ? ' has-ann' : ''}" data-line="${ln}">
          <button
            type="button"
            class="code-line-gutter mono tabular"
            data-gutter-line="${ln}"
            title="点击批注第 ${ln} 行；Shift+点击选择多行区间"
          >
            <span class="code-gutter-plus" aria-hidden="true">+</span>
            <span class="code-gutter-num">${ln}</span>
          </button>
          <span class="code-line-text mono" data-code-line="${ln}">${escapeHtml(this.lines[i]) || ' '}</span>
        </div>
      `);

      // Existing inline comment pills beneath this line
      const lineItems = byEndLine.get(ln) || [];
      for (const item of lineItems) {
        const s = item.shape || item;
        const ta = s.textAnchor || {};
        const rangeLabel =
          ta.endLine && ta.endLine > ta.startLine ? `L${ta.startLine}–L${ta.endLine}` : `L${ta.startLine}`;
        const isHi = this.highlightedItemId === item.id;
        rowsHtml.push(`
          <div class="code-inline-thread${isHi ? ' is-highlighted' : ''}" data-thread-id="${escapeHtml(item.id)}">
            <span class="dock-item-badge" style="background:${escapeHtml(s.color || '#3b82f6')}">${item.index}</span>
            <div class="code-inline-thread-body">
              <div class="code-inline-thread-head">
                <span class="mono code-inline-range">${rangeLabel}</span>
                ${ta.quote ? `<span class="code-inline-quote mono">“${escapeHtml(middleTruncate(ta.quote, 36, 10))}”</span>` : ''}
              </div>
              <div class="code-inline-thread-note">${escapeHtml(s.label || '')}</div>
              ${
                ta.suggestedReplacement
                  ? `<pre class="code-inline-suggest mono">建议替换：\n${escapeHtml(ta.suggestedReplacement)}</pre>`
                  : ''
              }
            </div>
            <div class="code-inline-thread-actions">
              <button type="button" class="btn btn-xs btn-ghost" data-edit-line-item="${escapeHtml(item.id)}">编辑</button>
              <button type="button" class="chip-mini-btn is-danger" data-del-line-item="${escapeHtml(item.id)}" aria-label="删除">×</button>
            </div>
          </div>
        `);
      }

      // Embedded GitHub PR-style inline composer directly under the selected line range!
      if (selMax === ln) {
        const rangeText = selMin === selMax ? `第 ${selMin} 行` : `第 ${selMin}–${selMax} 行`;
        rowsHtml.push(`
          <div class="code-inline-composer" data-el="line-composer">
            <div class="code-ic-head">
              <span class="mono code-ic-range">${escapeHtml(this.filePath || '文件')} · ${rangeText}</span>
              ${
                this.selectedQuote
                  ? `<span class="code-ic-quote mono">选中：${escapeHtml(middleTruncate(this.selectedQuote, 40, 10))}</span>`
                  : ''
              }
              <button type="button" class="btn btn-xs btn-ghost" data-ic-act="toggle-suggest" style="margin-left:auto;">${
                this.composerShowSuggest ? '隐藏建议替换' : '+ 建议替换代码'
              }</button>
            </div>
            <div class="wac-cats">
              ${TEXT_CATEGORIES.map(
                (c) =>
                  `<button type="button" class="wac-cat-btn${this.composerCategory === c.id ? ' is-active' : ''}" data-ic-cat="${
                    c.id
                  }" style="--cat-color:${c.color}">${c.label}</button>`
              ).join('')}
            </div>
            <textarea
              class="wac-textarea"
              data-ic="note"
              rows="3"
              placeholder="输入针对 ${rangeText} 的修改意见…（Enter 添加到清单，⇧Enter 换行，⌘Enter 立即提交）"
            >${escapeHtml(this.composerNote)}</textarea>
            ${
              this.composerShowSuggest
                ? `<textarea
                    class="wac-textarea wac-suggest-input mono"
                    data-ic="suggest"
                    rows="${Math.min(8, Math.max(2, selMax - selMin + 2))}"
                    placeholder="输入建议替换的代码…"
                  >${escapeHtml(this.composerSuggest)}</textarea>`
                : ''
            }
            <div class="wac-foot">
              <span class="wac-hint">Shift+点击其他行号可扩展多行区间</span>
              <div class="wac-foot-right">
                <button type="button" class="btn btn-xs btn-ghost" data-ic-act="cancel">取消</button>
                <button type="button" class="btn btn-xs btn-primary" data-ic-act="save">${
                  this.editingItemId ? '更新批注' : '添加行批注'
                }</button>
              </div>
            </div>
          </div>
        `);
      }
    }

    this.container.innerHTML = `<div class="code-lines-view" data-el="capture-target">${rowsHtml.join('')}</div>`;

    if (selMax != null) {
      const ta = this.container.querySelector('[data-ic="note"]');
      if (ta) {
        ta.focus();
        ta.setSelectionRange(ta.value.length, ta.value.length);
      }
    }
  }

  bindEvents() {
    this.container.addEventListener('click', (evt) => {
      const gutter = evt.target.closest('[data-gutter-line]');
      if (gutter) {
        const ln = Number(gutter.dataset.gutterLine);
        this.editingItemId = null;
        this.selectedQuote = '';
        if (evt.shiftKey && this.selectedStart != null) {
          this.selectedEnd = ln;
        } else if (this.selectedStart === ln && this.selectedEnd === ln) {
          this.selectedStart = null;
          this.selectedEnd = null;
        } else {
          this.selectedStart = ln;
          this.selectedEnd = ln;
        }
        this.composerNote = '';
        this.composerShowSuggest = false;
        this.composerSuggest = '';
        this.render();
        return;
      }

      const editBtn = evt.target.closest('[data-edit-line-item]');
      if (editBtn) {
        const item = this.dock?.getItems().find((i) => i.id === editBtn.dataset.editLineItem);
        if (item) this.openEditItem(item);
        return;
      }

      const delBtn = evt.target.closest('[data-del-line-item]');
      if (delBtn) {
        this.dock?.removeItem(delBtn.dataset.delLineItem);
        this.render();
        return;
      }

      const catBtn = evt.target.closest('[data-ic-cat]');
      if (catBtn) {
        this.captureComposerInputs();
        const cid = catBtn.dataset.icCat;
        this.composerCategory = this.composerCategory === cid ? '' : cid;
        this.render();
        return;
      }

      const actBtn = evt.target.closest('[data-ic-act]');
      if (!actBtn) return;
      const act = actBtn.dataset.icAct;
      if (act === 'cancel') {
        this.closeComposer();
      } else if (act === 'toggle-suggest') {
        this.captureComposerInputs();
        this.composerShowSuggest = !this.composerShowSuggest;
        if (this.composerShowSuggest && !this.composerSuggest) {
          this.composerSuggest = this.extractRawSelectedLines();
        }
        this.render();
      } else if (act === 'save') {
        this.saveComposer(false);
      }
    });

    // Also support dragging to select inline text across code lines!
    this.container.addEventListener('mouseup', (evt) => {
      if (evt.target.closest('.code-inline-composer, .code-inline-thread, button')) return;
      const sel = window.getSelection();
      if (!sel || sel.isCollapsed || sel.rangeCount === 0) return;
      const text = String(sel.toString() || '').trim();
      if (!text) return;
      const range = sel.getRangeAt(0);
      const startRow = (range.startContainer.nodeType === 1 ? range.startContainer : range.startContainer.parentElement)?.closest('[data-line]');
      const endRow = (range.endContainer.nodeType === 1 ? range.endContainer : range.endContainer.parentElement)?.closest('[data-line]');
      if (!startRow || !endRow) return;

      const sLn = Number(startRow.dataset.line);
      const eLn = Number(endRow.dataset.line);
      this.editingItemId = null;
      this.selectedStart = Math.min(sLn, eLn);
      this.selectedEnd = Math.max(sLn, eLn);
      this.selectedQuote = text;
      this.composerNote = '';
      this.composerShowSuggest = false;
      this.composerSuggest = '';
      this.render();
    });

    this.container.addEventListener('keydown', (evt) => {
      if (!evt.target.closest('[data-el="line-composer"]')) return;
      if (evt.key === 'Escape') {
        evt.preventDefault();
        this.closeComposer();
        return;
      }
      if (evt.isComposing) return;
      if (evt.key === 'Enter' && (evt.metaKey || evt.ctrlKey)) {
        evt.preventDefault();
        this.saveComposer(true);
      } else if (evt.key === 'Enter' && !evt.shiftKey && evt.target.matches('[data-ic="note"]')) {
        evt.preventDefault();
        this.saveComposer(false);
      }
    });
  }

  captureComposerInputs() {
    const noteEl = this.container.querySelector('[data-ic="note"]');
    const sugEl = this.container.querySelector('[data-ic="suggest"]');
    if (noteEl) this.composerNote = noteEl.value;
    if (sugEl) this.composerSuggest = sugEl.value;
  }

  extractRawSelectedLines() {
    if (this.selectedStart == null) return '';
    const min = Math.min(this.selectedStart, this.selectedEnd ?? this.selectedStart);
    const max = Math.max(this.selectedStart, this.selectedEnd ?? this.selectedStart);
    return this.lines.slice(min - 1, max).join('\n');
  }

  buildNumberedSnippet(min, max) {
    const slice = this.lines.slice(min - 1, Math.min(max, min + 14));
    const width = String(max).length;
    return slice.map((l, idx) => `${String(min + idx).padStart(width, ' ')} | ${l}`).join('\n');
  }

  openEditItem(item) {
    const s = item.shape || item;
    const ta = s.textAnchor || {};
    this.editingItemId = item.id;
    this.selectedStart = ta.startLine || 1;
    this.selectedEnd = ta.endLine || this.selectedStart;
    this.selectedQuote = ta.quote || '';
    this.composerCategory = s.category || 'suggestion';
    this.composerNote = s.label || '';
    this.composerSuggest = ta.suggestedReplacement || '';
    this.composerShowSuggest = Boolean(this.composerSuggest);
    this.render();
    this.scrollToLine(this.selectedStart);
  }

  closeComposer() {
    this.selectedStart = null;
    this.selectedEnd = null;
    this.editingItemId = null;
    this.selectedQuote = '';
    this.composerNote = '';
    this.composerSuggest = '';
    this.composerShowSuggest = false;
    this.render();
  }

  saveComposer(submitAfter = false) {
    this.captureComposerInputs();
    const note = this.composerNote.trim();
    const suggest = this.composerShowSuggest ? this.composerSuggest.trimEnd() : '';
    if (!note && !suggest) {
      this.onToast?.('请填写修改意见或建议替换代码', 'info');
      this.container.querySelector('[data-ic="note"]')?.focus();
      return;
    }

    const min = Math.min(this.selectedStart, this.selectedEnd ?? this.selectedStart);
    const max = Math.max(this.selectedStart, this.selectedEnd ?? this.selectedStart);
    const catMeta = this.composerCategory ? ANNOTATION_CATEGORY_META[this.composerCategory] : null;

    const shape = {
      type: 'code_line',
      color: catMeta?.color || '#3b82f6',
      label: note || '建议按下方代码替换',
      category: this.composerCategory || undefined,
      textAnchor: {
        filePath: this.filePath || undefined,
        startLine: min,
        endLine: max > min ? max : undefined,
        quote: this.selectedQuote || undefined,
        codeSnippet: this.buildNumberedSnippet(min, max),
        suggestedReplacement: suggest || undefined,
      },
    };

    if (this.editingItemId) {
      this.dock.updateItem(this.editingItemId, { shape });
    } else {
      this.dock.addItem({ shape });
    }
    this.closeComposer();
    if (submitAfter) this.dock.submit();
  }

  highlightDraftItem(item) {
    this.highlightedItemId = item ? item.id : null;
    this.container.querySelectorAll('.code-inline-thread').forEach((el) => {
      el.classList.toggle('is-highlighted', el.dataset.threadId === this.highlightedItemId);
    });
  }

  focusDraftItem(item) {
    if (item) this.openEditItem(item);
  }

  scrollToLine(lineNum) {
    const row = this.container.querySelector(`[data-line="${lineNum}"]`);
    if (row) {
      row.scrollIntoView({ behavior: 'smooth', block: 'center' });
    }
  }

  focusSubmittedAnnotation(ann) {
    const start = ann?.textAnchor?.startLine;
    const end = ann?.textAnchor?.endLine || start;
    if (!start) return;
    this.scrollToLine(start);
    const rows = [];
    for (let ln = start; ln <= end; ln += 1) {
      const r = this.container.querySelector(`[data-line="${ln}"]`);
      if (r) {
        r.classList.add('is-pulse');
        rows.push(r);
      }
    }
    setTimeout(() => rows.forEach((r) => r.classList.remove('is-pulse')), 2400);
  }

  destroy() {
    this.destroyed = true;
  }
}

// MARK: - 3. PDF Page & Quote Annotator Bar

export class PdfPageAnnotator {
  constructor({ barEl, iframeEl, filePath = '', dock, onToast }) {
    this.barEl = barEl;
    this.iframeEl = iframeEl;
    this.filePath = filePath;
    this.dock = dock;
    this.onToast = onToast;

    this.render();
    this.bindEvents();
  }

  render() {
    this.barEl.innerHTML = `
      <form class="pdf-ann-bar" data-el="pdf-form" autocomplete="off">
        <label class="pdf-page-field">
          <span>页码</span>
          <input type="number" min="1" value="1" class="pdf-page-input mono tabular" data-el="pdf-page" aria-label="PDF 页码" />
        </label>
        <input
          type="text"
          class="pdf-quote-input"
          data-el="pdf-quote"
          placeholder="引用原文片段（可选，可直接从 PDF 复制粘贴）…"
        />
        <input
          type="text"
          class="pdf-note-input"
          data-el="pdf-note"
          placeholder="输入针对此页的批注意见…"
        />
        <button type="submit" class="btn btn-sm btn-primary">添加页码批注</button>
      </form>
    `;
  }

  bindEvents() {
    const form = this.barEl.querySelector('[data-el="pdf-form"]');
    const pageInput = this.barEl.querySelector('[data-el="pdf-page"]');
    const quoteInput = this.barEl.querySelector('[data-el="pdf-quote"]');
    const noteInput = this.barEl.querySelector('[data-el="pdf-note"]');

    form.addEventListener('submit', (evt) => {
      evt.preventDefault();
      const pageNum = Math.max(1, Number(pageInput.value) || 1);
      const quote = quoteInput.value.trim();
      const note = noteInput.value.trim();
      if (!note) {
        this.onToast?.('请填写批注意见', 'info');
        noteInput.focus();
        return;
      }
      this.dock.addItem({
        shape: {
          type: 'pdf_page',
          color: '#f59e0b',
          label: note,
          textAnchor: {
            pageNumber: pageNum,
            quote: quote || undefined,
            filePath: this.filePath || undefined,
          },
        },
      });
      quoteInput.value = '';
      noteInput.value = '';
      noteInput.focus();
    });
  }

  jumpToPage(pageNum) {
    if (!this.iframeEl || !pageNum) return;
    const base = this.iframeEl.dataset.baseSrc || this.iframeEl.src.split('#')[0];
    this.iframeEl.src = `${base}#page=${pageNum}`;
    const pageInput = this.barEl.querySelector('[data-el="pdf-page"]');
    if (pageInput) pageInput.value = String(pageNum);
  }
}
