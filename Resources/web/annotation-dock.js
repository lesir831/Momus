// Resources/web/annotation-dock.js
// Unified bottom Draft Queue & Batch Submit Dock shared across Web, Markdown, Code/Text, Video, Image Pin & PDF annotators.

import {
  ANNOTATION_CATEGORY_META,
  ANNOTATION_TYPE_META,
  createFeedback,
  escapeHtml,
} from './api.js';
import { middleTruncate, middleTruncateFilename, withLockedButton } from './ui.js';

export class AnnotationDraftDock {
  /**
   * @param {HTMLElement} mountEl
   * @param {{
   *   task: object,
   *   artifact: object,
   *   annotationMode: string,
   *   userUploads?: Array,
   *   extraToggles?: Array<{ id: string, label: string, checked?: boolean, tip?: string }>,
   *   getContextNote?: () => string,
   *   beforeSubmit?: (ctx: { items: Array, decision: string, comment: string, extraState: Object }) => Promise<Object|null>,
   *   onHighlightItem?: (item: Object|null) => void,
   *   onFocusItem?: (item: Object) => void,
   *   onChange?: (items: Array) => void,
   *   onSubmitted?: (result: Object) => void,
   *   onToast?: (msg: string, tone?: string) => void,
   * }} opts
   */
  constructor(mountEl, opts = {}) {
    this.mountEl = mountEl;
    this.task = opts.task || null;
    this.artifact = opts.artifact || null;
    this.annotationMode = opts.annotationMode || 'text_highlight';
    this.userUploads = Array.isArray(opts.userUploads) ? opts.userUploads : [];
    this.extraToggles = Array.isArray(opts.extraToggles) ? opts.extraToggles : [];
    this.getContextNote = opts.getContextNote || (() => '');
    this.beforeSubmit = opts.beforeSubmit || null;
    this.onHighlightItem = opts.onHighlightItem || null;
    this.onFocusItem = opts.onFocusItem || null;
    this.onChange = opts.onChange || null;
    this.onSubmitted = opts.onSubmitted || null;
    this.onToast = opts.onToast || null;

    this.items = [];
    this.expanded = false;
    this.decision = 'changes_requested';
    this.summaryComment = '';
    this.selectedUploadIds = new Set();
    this.extraState = {};
    for (const t of this.extraToggles) {
      this.extraState[t.id] = Boolean(t.checked);
    }
    this.submitting = false;

    this.render();
    this.bindEvents();
  }

  setTaskContext({ task, userUploads }) {
    if (task) this.task = task;
    if (Array.isArray(userUploads)) this.userUploads = userUploads;
    this.render();
  }

  getItems() {
    return this.items;
  }

  addItem(item) {
    const id = item.id || `draft_${Date.now()}_${Math.random().toString(36).slice(2, 7)}`;
    const next = {
      ...item,
      id,
      index: this.items.length + 1,
    };
    this.items.push(next);
    this.renumber();
    this.render();
    this.onChange?.(this.items);
    return next;
  }

  updateItem(id, patch) {
    const idx = this.items.findIndex((i) => i.id === id);
    if (idx < 0) return null;
    this.items[idx] = { ...this.items[idx], ...patch };
    this.renumber();
    this.render();
    this.onChange?.(this.items);
    return this.items[idx];
  }

  removeItem(id) {
    const before = this.items.length;
    this.items = this.items.filter((i) => i.id !== id);
    if (this.items.length !== before) {
      this.renumber();
      if (this.items.length === 0) this.expanded = false;
      this.render();
      this.onChange?.(this.items);
    }
  }

  clear() {
    if (this.items.length === 0) return;
    this.items = [];
    this.summaryComment = '';
    this.expanded = false;
    this.render();
    this.onChange?.(this.items);
  }

  renumber() {
    this.items.forEach((item, idx) => {
      item.index = idx + 1;
    });
  }

  formatItemTarget(item) {
    if (item.targetSummary) return item.targetSummary;
    const s = item.shape || item;
    if (s.type === 'web_element' || s.type === 'web_elements') {
      return s.element?.displayName || s.element?.cssSelector || '页面元素';
    }
    if (s.type === 'web_text' || s.type === 'text_highlight') {
      const q = s.textAnchor?.quote || '';
      return q ? `“${middleTruncate(q, 38, 12)}”` : '划词批注';
    }
    if (s.type === 'web_area') {
      const r = s.element?.rectPx;
      return Array.isArray(r) && r.length >= 4 ? `选区 ${Math.round(r[2])}×${Math.round(r[3])}px` : '页面区域';
    }
    if (s.type === 'code_line') {
      const ta = s.textAnchor;
      if (ta?.startLine != null) {
        return ta.endLine && ta.endLine > ta.startLine
          ? `L${ta.startLine}–L${ta.endLine}`
          : `L${ta.startLine}`;
      }
      return '代码行';
    }
    if (s.type === 'video_timestamp') {
      return s.timeAnchor?.formatted || '时间点';
    }
    if (s.type === 'pdf_page') {
      return s.textAnchor?.pageNumber != null ? `第 ${s.textAnchor.pageNumber} 页` : 'PDF 页码';
    }
    return ANNOTATION_TYPE_META[s.type]?.label || s.type || '批注';
  }

  formatItemMeta(item) {
    const s = item.shape || item;
    const parts = [];
    if (s.element?.pagePath && s.element.pagePath !== '/') {
      parts.push(s.element.pagePath);
    }
    if (Array.isArray(s.element?.componentStack) && s.element.componentStack.length > 0) {
      parts.push(`<${s.element.componentStack[s.element.componentStack.length - 1]}>`);
    } else if (s.element?.cssSelector) {
      parts.push(middleTruncate(s.element.cssSelector, 36, 12));
    }
    if (s.textAnchor?.headingPath) {
      parts.push(middleTruncate(s.textAnchor.headingPath, 26, 8));
    }
    if (s.textAnchor?.startLine != null && s.type !== 'code_line') {
      const lineStr =
        s.textAnchor.endLine && s.textAnchor.endLine > s.textAnchor.startLine
          ? `L${s.textAnchor.startLine}–${s.textAnchor.endLine}`
          : `L${s.textAnchor.startLine}`;
      parts.push(lineStr);
    }
    return parts.join(' · ');
  }

  render() {
    if (!this.mountEl) return;
    if (this.items.length === 0) {
      this.mountEl.innerHTML = '';
      this.mountEl.classList.add('hidden');
      return;
    }

    this.mountEl.classList.remove('hidden');
    const count = this.items.length;

    const extrasHtml = this.extraToggles
      .map(
        (t) => `
        <label class="dock-toggle" ${t.tip ? `data-tip="${escapeHtml(t.tip)}"` : ''}>
          <input type="checkbox" data-dock-extra="${escapeHtml(t.id)}"${this.extraState[t.id] ? ' checked' : ''} />
          <span>${escapeHtml(t.label)}</span>
        </label>`
      )
      .join('');

    const listHtml = this.items
      .map((item) => {
        const s = item.shape || item;
        const typeMeta = ANNOTATION_TYPE_META[s.type] || { short: s.type };
        const catMeta = s.category ? ANNOTATION_CATEGORY_META[s.category] : null;
        const target = this.formatItemTarget(item);
        const meta = this.formatItemMeta(item);
        const note = s.label || '';
        const dotColor = s.color || catMeta?.color || '#3b82f6';

        return `
          <div class="dock-item" data-dock-item="${escapeHtml(item.id)}">
            <span class="dock-item-badge" style="background:${escapeHtml(dotColor)}">${item.index}</span>
            <button type="button" class="dock-item-body" data-dock-focus="${escapeHtml(item.id)}">
              <div class="dock-item-head">
                <span class="dock-type-pill">${escapeHtml(typeMeta.short)}</span>
                ${
                  catMeta
                    ? `<span class="dock-cat-pill" style="--cat-color:${escapeHtml(catMeta.color)}">${escapeHtml(
                        catMeta.label
                      )}</span>`
                    : ''
                }
                <span class="dock-item-target mono">${escapeHtml(target)}</span>
              </div>
              ${note ? `<div class="dock-item-note">${escapeHtml(note)}</div>` : ''}
              ${meta ? `<div class="dock-item-meta mono">${escapeHtml(meta)}</div>` : ''}
            </button>
            <button
              type="button"
              class="chip-mini-btn is-danger"
              data-dock-remove="${escapeHtml(item.id)}"
              data-tip="删除此条批注"
              aria-label="删除此条批注"
            >
              <svg viewBox="0 0 14 14" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><path d="M3.5 3.5l7 7M10.5 3.5l-7 7"/></svg>
            </button>
          </div>
        `;
      })
      .join('');

    const uploadsHtml =
      this.userUploads.length > 0
        ? `<div class="dock-uploads">
            <span class="dock-uploads-label">附带「我上传」：</span>
            ${this.userUploads
              .map(
                (u) => `
              <label class="dock-upload-chip">
                <input type="checkbox" data-dock-upload="${escapeHtml(u.id)}"${
                  this.selectedUploadIds.has(u.id) ? ' checked' : ''
                } />
                <span>${escapeHtml(middleTruncateFilename(u.title, 20))}</span>
              </label>`
              )
              .join('')}
          </div>`
        : '';

    this.mountEl.innerHTML = `
      <div class="ann-dock${this.expanded ? ' is-expanded' : ''}">
        ${
          this.expanded
            ? `<div class="ann-dock-drawer">
                <div class="ann-dock-drawer-head">
                  <span class="ann-dock-drawer-title">待提交批注清单（${count} 处）</span>
                  <button type="button" class="btn btn-xs btn-ghost" data-dock-action="clear">清空全部</button>
                </div>
                <div class="ann-dock-list">${listHtml}</div>
                <div class="ann-dock-summary-row">
                  <input
                    type="text"
                    class="ann-dock-summary-input"
                    data-dock-summary
                    value="${escapeHtml(this.summaryComment)}"
                    placeholder="总体补充说明（可选；不填将自动汇总以上批注）…"
                  />
                </div>
                ${uploadsHtml}
              </div>`
            : ''
        }

        <div class="ann-dock-bar">
          <div class="ann-dock-bar-left">
            <button type="button" class="ann-dock-count-btn" data-dock-action="toggle-expand" aria-expanded="${
              this.expanded ? 'true' : 'false'
            }">
              <span class="ann-dock-pulse" aria-hidden="true"></span>
              <span class="tabular">已批注 ${count} 处</span>
              <svg class="ann-dock-chevron" viewBox="0 0 14 14" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="m3.5 8.5 3.5-3.5 3.5 3.5"/></svg>
            </button>
            ${extrasHtml}
          </div>

          <div class="ann-dock-bar-right">
            <select class="select-compact dock-decision-select" data-dock-decision aria-label="验收结论">
              <option value="changes_requested"${this.decision === 'changes_requested' ? ' selected' : ''}>需要修改</option>
              <option value="comment"${this.decision === 'comment' ? ' selected' : ''}>仅评论</option>
            </select>
            <span class="toolbar-divider" aria-hidden="true"></span>
            <div class="toolbar-cluster">
              <button type="button" class="btn btn-sm btn-ghost" data-dock-action="clear" data-tip="清空待提交批注">清空</button>
              <button type="button" class="btn btn-sm btn-primary" data-dock-action="submit">提交 ${count} 处批注</button>
            </div>
          </div>
        </div>
      </div>
    `;
  }

  bindEvents() {
    this.mountEl.addEventListener('click', (evt) => {
      const removeBtn = evt.target.closest('[data-dock-remove]');
      if (removeBtn) {
        evt.stopPropagation();
        this.removeItem(removeBtn.dataset.dockRemove);
        return;
      }

      const focusBtn = evt.target.closest('[data-dock-focus]');
      if (focusBtn) {
        const item = this.items.find((i) => i.id === focusBtn.dataset.dockFocus);
        if (item) this.onFocusItem?.(item);
        return;
      }

      const actBtn = evt.target.closest('[data-dock-action]');
      if (!actBtn) return;
      const action = actBtn.dataset.dockAction;
      if (action === 'toggle-expand') {
        this.expanded = !this.expanded;
        this.render();
      } else if (action === 'clear') {
        this.clear();
        this.onToast?.('已清空待提交批注', 'info');
      } else if (action === 'submit') {
        this.submit(actBtn);
      }
    });

    this.mountEl.addEventListener('mouseover', (evt) => {
      const row = evt.target.closest('[data-dock-item]');
      if (!row) return;
      const item = this.items.find((i) => i.id === row.dataset.dockItem);
      if (item) this.onHighlightItem?.(item);
    });

    this.mountEl.addEventListener('mouseleave', () => {
      this.onHighlightItem?.(null);
    });

    this.mountEl.addEventListener('change', (evt) => {
      const sel = evt.target.closest('[data-dock-decision]');
      if (sel) {
        this.decision = sel.value;
        return;
      }
      const extra = evt.target.closest('[data-dock-extra]');
      if (extra) {
        this.extraState[extra.dataset.dockExtra] = extra.checked;
        return;
      }
      const up = evt.target.closest('[data-dock-upload]');
      if (up) {
        if (up.checked) this.selectedUploadIds.add(up.dataset.dockUpload);
        else this.selectedUploadIds.delete(up.dataset.dockUpload);
      }
    });

    this.mountEl.addEventListener('input', (evt) => {
      const inp = evt.target.closest('[data-dock-summary]');
      if (inp) {
        this.summaryComment = inp.value;
      }
    });

    this.mountEl.addEventListener('keydown', (evt) => {
      if ((evt.metaKey || evt.ctrlKey) && evt.key === 'Enter') {
        evt.preventDefault();
        const btn = this.mountEl.querySelector('[data-dock-action="submit"]');
        this.submit(btn);
      }
    });
  }

  buildAutoSummary() {
    if (this.items.length === 1) {
      const s = this.items[0].shape || this.items[0];
      if (s.label && s.label.trim()) return s.label.trim();
      return `已标记 1 处批注：${this.formatItemTarget(this.items[0])}`;
    }
    const notes = this.items
      .map((item) => {
        const s = item.shape || item;
        return s.label ? `#${item.index} ${s.label.trim()}` : null;
      })
      .filter(Boolean);
    if (notes.length > 0 && notes.length <= 3) {
      return notes.join('；');
    }
    return `共 ${this.items.length} 处精确批注，请按下方逐条定位修改`;
  }

  async submit(triggerBtn = null) {
    if (this.submitting || !this.task || this.items.length === 0) return;
    this.submitting = true;

    const run = async () => {
      try {
        let extraPayload = {};
        if (typeof this.beforeSubmit === 'function') {
          const res = await this.beforeSubmit({
            items: this.items,
            decision: this.decision,
            comment: this.summaryComment.trim(),
            extraState: { ...this.extraState },
          });
          if (res && typeof res === 'object') {
            extraPayload = res;
          }
        }

        const annotations = this.items.map((item, idx) => {
          const raw = item.shape || item;
          return {
            ...raw,
            index: idx + 1,
          };
        });

        const finalComment = this.summaryComment.trim() || this.buildAutoSummary();
        const contextNote = extraPayload.contextNote ?? (this.getContextNote?.() || null);

        const payload = {
          round: this.task.currentRound,
          artifactId: this.artifact?.id || null,
          decision: this.decision,
          comment: finalComment,
          annotations,
          annotationMode: extraPayload.annotationMode || this.annotationMode,
          annotatedImageBase64: extraPayload.annotatedImageBase64 || null,
          rawImageBase64: extraPayload.rawImageBase64 || null,
          attachedArtifactIds: Array.from(this.selectedUploadIds),
          contextNote: contextNote || null,
        };

        const result = await createFeedback(this.task.id, payload);
        const deliveredWait = result?.feedback?.deliveryState === 'delivered_wait';
        const count = annotations.length;
        this.onToast?.(
          deliveredWait
            ? `已提交 ${count} 处精确批注并实时送达等待中的 Agent`
            : `已提交 ${count} 处精确批注`,
          'success'
        );
        this.clear();
        this.onSubmitted?.(result);
      } catch (err) {
        this.onToast?.(err?.message || '提交批注失败', 'error');
      } finally {
        this.submitting = false;
      }
    };

    if (triggerBtn) {
      await withLockedButton(triggerBtn, run);
    } else {
      await run();
    }
  }
}
