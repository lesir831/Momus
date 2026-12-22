// Resources/web/video-annotator.js
// Frame.io / Loom inspired Video Timeline Timestamp & In/Out Range Marker Annotator.

import { ANNOTATION_CATEGORY_META, escapeHtml, formatTimecode } from './api.js';

const VIDEO_CATEGORIES = [
  { id: 'interaction', label: '交互', color: '#10b981' },
  { id: 'bug', label: '缺陷', color: '#ef4444' },
  { id: 'style', label: '视觉', color: '#8b5cf6' },
  { id: 'layout', label: '布局', color: '#3b82f6' },
  { id: 'copy', label: '文案', color: '#f59e0b' },
];

export class VideoTimelineAnnotator {
  constructor({ videoEl, mountEl, dock, onToast }) {
    this.videoEl = videoEl;
    this.mountEl = mountEl;
    this.dock = dock;
    this.onToast = onToast;

    this.destroyed = false;
    this.duration = 0;
    this.rangeIn = null;
    this.rangeOut = null;
    this.composerOpen = false;
    this.editingId = null;
    this.composerStart = 0;
    this.composerEnd = null;
    this.composerCategory = '';
    this.composerNote = '';
    this.highlightedId = null;

    this._onTimeUpdate = () => this.syncPlayhead();
    this._onLoadedMeta = () => {
      this.duration = Number(this.videoEl.duration) || 0;
      this.renderTrack();
    };
    this._onKeyDown = (e) => this.handleKeyDown(e);

    this.videoEl.addEventListener('timeupdate', this._onTimeUpdate);
    this.videoEl.addEventListener('loadedmetadata', this._onLoadedMeta);
    this.videoEl.addEventListener('durationchange', this._onLoadedMeta);
    window.addEventListener('keydown', this._onKeyDown);

    this.render();
    this.bindEvents();
  }

  render() {
    this.mountEl.innerHTML = `
      <div class="vt-shell">
        <div class="vt-track-row">
          <div class="vt-track" data-vt="track" role="slider" aria-label="视频时间轴标记轨道" tabindex="0">
            <div class="vt-track-rail"></div>
            <div class="vt-track-range-draft hidden" data-vt="range-draft"></div>
            <div class="vt-track-markers" data-vt="markers"></div>
            <div class="vt-track-playhead" data-vt="playhead"></div>
          </div>
        </div>

        <div class="vt-bar">
          <div class="vt-bar-left">
            <button type="button" class="btn btn-xs btn-secondary" data-vt-act="mark-now" data-tip="在当前播放时间点添加时间轴批注（快捷键 M）">
              + 标记当前时间点
            </button>
            <button type="button" class="btn btn-xs btn-ghost" data-vt-act="set-in" data-tip="设为问题区间起点（快捷键 I）">
              设起点 <span class="mono tabular" data-vt="in-val"></span>
            </button>
            <button type="button" class="btn btn-xs btn-ghost" data-vt-act="set-out" data-tip="设为问题区间终点并批注（快捷键 O）">
              设终点 <span class="mono tabular" data-vt="out-val"></span>
            </button>
            <button type="button" class="btn btn-xs btn-ghost hidden" data-vt-act="clear-range">清除区间</button>
          </div>
          <span class="vt-hint">M 标记时间点 · I / O 标记问题时间区间 · 点击轨道圆点跳转帧</span>
        </div>

        <div class="vt-composer hidden" data-vt="composer"></div>
      </div>
    `;

    this.els = {
      track: this.mountEl.querySelector('[data-vt="track"]'),
      rangeDraft: this.mountEl.querySelector('[data-vt="range-draft"]'),
      markers: this.mountEl.querySelector('[data-vt="markers"]'),
      playhead: this.mountEl.querySelector('[data-vt="playhead"]'),
      inVal: this.mountEl.querySelector('[data-vt="in-val"]'),
      outVal: this.mountEl.querySelector('[data-vt="out-val"]'),
      clearRangeBtn: this.mountEl.querySelector('[data-vt-act="clear-range"]'),
      composer: this.mountEl.querySelector('[data-vt="composer"]'),
    };
    this.renderTrack();
  }

  bindEvents() {
    this.mountEl.addEventListener('click', (evt) => {
      const markerBtn = evt.target.closest('[data-vt-marker]');
      if (markerBtn) {
        evt.stopPropagation();
        const item = this.dock?.getItems().find((i) => i.id === markerBtn.dataset.vtMarker);
        if (item) this.focusDraftItem(item);
        return;
      }

      const track = evt.target.closest('[data-vt="track"]');
      if (track && this.duration > 0) {
        const rect = track.getBoundingClientRect();
        const ratio = Math.min(1, Math.max(0, (evt.clientX - rect.left) / Math.max(1, rect.width)));
        this.videoEl.currentTime = ratio * this.duration;
        this.syncPlayhead();
        return;
      }

      const catBtn = evt.target.closest('[data-vt-cat]');
      if (catBtn) {
        this.captureNote();
        const cid = catBtn.dataset.vtCat;
        this.composerCategory = this.composerCategory === cid ? '' : cid;
        this.renderComposer();
        return;
      }

      const actBtn = evt.target.closest('[data-vt-act]');
      if (!actBtn) return;
      const act = actBtn.dataset.vtAct;

      if (act === 'mark-now') {
        this.openPointComposer(this.videoEl.currentTime || 0);
      } else if (act === 'set-in') {
        this.rangeIn = Number((this.videoEl.currentTime || 0).toFixed(2));
        if (this.rangeOut != null && this.rangeOut < this.rangeIn) this.rangeOut = null;
        this.syncRangeChrome();
        this.onToast?.(`已设区间起点 ${formatTimecode(this.rangeIn)}，播放至终点后按 O 或点击「设终点」`, 'info');
      } else if (act === 'set-out') {
        const now = Number((this.videoEl.currentTime || 0).toFixed(2));
        if (this.rangeIn == null) {
          this.rangeIn = Math.max(0, Number((now - 2).toFixed(2)));
        }
        const start = Math.min(this.rangeIn, now);
        const end = Math.max(this.rangeIn, now);
        this.rangeIn = start;
        this.rangeOut = end;
        this.syncRangeChrome();
        this.openRangeComposer(start, end);
      } else if (act === 'clear-range') {
        this.rangeIn = null;
        this.rangeOut = null;
        this.syncRangeChrome();
      } else if (act === 'cancel-composer') {
        this.closeComposer();
      } else if (act === 'save-composer') {
        this.saveComposer(false);
      }
    });

    this.mountEl.addEventListener('keydown', (evt) => {
      if (!evt.target.closest('[data-vt="composer"]')) return;
      if (evt.key === 'Escape') {
        evt.preventDefault();
        this.closeComposer();
        return;
      }
      if (evt.isComposing) return;
      if (evt.key === 'Enter' && (evt.metaKey || evt.ctrlKey)) {
        evt.preventDefault();
        this.saveComposer(true);
      } else if (evt.key === 'Enter' && !evt.shiftKey && evt.target.matches('[data-vt="note"]')) {
        evt.preventDefault();
        this.saveComposer(false);
      }
    });
  }

  handleKeyDown(evt) {
    if (this.destroyed) return;
    const active = document.activeElement;
    if (active && (active.tagName === 'INPUT' || active.tagName === 'TEXTAREA' || active.tagName === 'SELECT' || active.isContentEditable)) {
      return;
    }
    if (evt.metaKey || evt.ctrlKey || evt.altKey) return;
    const lower = evt.key.toLowerCase();
    if (lower === 'm') {
      evt.preventDefault();
      this.openPointComposer(this.videoEl.currentTime || 0);
    } else if (lower === 'i') {
      evt.preventDefault();
      this.rangeIn = Number((this.videoEl.currentTime || 0).toFixed(2));
      if (this.rangeOut != null && this.rangeOut < this.rangeIn) this.rangeOut = null;
      this.syncRangeChrome();
      this.onToast?.(`已设区间起点 ${formatTimecode(this.rangeIn)}`, 'info');
    } else if (lower === 'o') {
      evt.preventDefault();
      const now = Number((this.videoEl.currentTime || 0).toFixed(2));
      if (this.rangeIn == null) this.rangeIn = Math.max(0, Number((now - 2).toFixed(2)));
      const start = Math.min(this.rangeIn, now);
      const end = Math.max(this.rangeIn, now);
      this.rangeIn = start;
      this.rangeOut = end;
      this.syncRangeChrome();
      this.openRangeComposer(start, end);
    }
  }

  openPointComposer(sec) {
    this.videoEl.pause();
    this.editingId = null;
    this.composerStart = Number(Math.max(0, sec).toFixed(2));
    this.composerEnd = null;
    this.composerCategory = '';
    this.composerNote = '';
    this.composerOpen = true;
    this.renderComposer();
  }

  openRangeComposer(start, end) {
    this.videoEl.pause();
    this.editingId = null;
    this.composerStart = Number(Math.max(0, start).toFixed(2));
    this.composerEnd = end > start + 0.05 ? Number(end.toFixed(2)) : null;
    this.composerCategory = '';
    this.composerNote = '';
    this.composerOpen = true;
    this.renderComposer();
  }

  closeComposer() {
    this.composerOpen = false;
    this.editingId = null;
    this.els.composer.classList.add('hidden');
    this.els.composer.innerHTML = '';
  }

  captureNote() {
    const inp = this.els.composer.querySelector('[data-vt="note"]');
    if (inp) this.composerNote = inp.value;
  }

  renderComposer() {
    if (!this.composerOpen) {
      this.els.composer.classList.add('hidden');
      return;
    }
    const timeLabel =
      this.composerEnd != null && this.composerEnd > this.composerStart + 0.05
        ? `${formatTimecode(this.composerStart)} – ${formatTimecode(this.composerEnd)}`
        : formatTimecode(this.composerStart);

    this.els.composer.classList.remove('hidden');
    this.els.composer.innerHTML = `
      <div class="vt-composer-inner">
        <div class="vt-composer-head">
          <span class="vt-time-badge mono tabular">${timeLabel}</span>
          <div class="wac-cats">
            ${VIDEO_CATEGORIES.map(
              (c) =>
                `<button type="button" class="wac-cat-btn${this.composerCategory === c.id ? ' is-active' : ''}" data-vt-cat="${
                  c.id
                }" style="--cat-color:${c.color}">${c.label}</button>`
            ).join('')}
          </div>
        </div>
        <div class="vt-composer-input-row">
          <input
            type="text"
            class="vt-note-input"
            data-vt="note"
            value="${escapeHtml(this.composerNote)}"
            placeholder="描述 ${timeLabel} 处的问题或优化建议…（Enter 添加，⌘Enter 立即提交）"
          />
          <button type="button" class="btn btn-xs btn-ghost" data-vt-act="cancel-composer">取消</button>
          <button type="button" class="btn btn-xs btn-primary" data-vt-act="save-composer">${
            this.editingId ? '更新' : '添加标记'
          }</button>
        </div>
      </div>
    `;

    const input = this.els.composer.querySelector('[data-vt="note"]');
    if (input) {
      input.focus();
      input.setSelectionRange(input.value.length, input.value.length);
    }
  }

  saveComposer(submitAfter = false) {
    this.captureNote();
    const note = this.composerNote.trim();
    if (!note) {
      this.onToast?.('请填写此时间点的修改意见', 'info');
      this.els.composer.querySelector('[data-vt="note"]')?.focus();
      return;
    }

    const hasEnd = this.composerEnd != null && this.composerEnd > this.composerStart + 0.05;
    const formatted = hasEnd
      ? `${formatTimecode(this.composerStart)} – ${formatTimecode(this.composerEnd)}`
      : formatTimecode(this.composerStart);
    const catMeta = this.composerCategory ? ANNOTATION_CATEGORY_META[this.composerCategory] : null;

    const shape = {
      type: 'video_timestamp',
      color: catMeta?.color || '#ef4444',
      label: note,
      category: this.composerCategory || undefined,
      timeAnchor: {
        startSeconds: this.composerStart,
        endSeconds: hasEnd ? this.composerEnd : undefined,
        formatted,
      },
    };

    if (this.editingId) {
      this.dock.updateItem(this.editingId, { shape });
    } else {
      this.dock.addItem({ shape });
    }

    this.rangeIn = null;
    this.rangeOut = null;
    this.syncRangeChrome();
    this.closeComposer();
    this.renderTrack();
    if (submitAfter) this.dock.submit();
  }

  syncRangeChrome() {
    this.els.inVal.textContent = this.rangeIn != null ? formatTimecode(this.rangeIn) : '';
    this.els.outVal.textContent = this.rangeOut != null ? formatTimecode(this.rangeOut) : '';
    const hasRange = this.rangeIn != null || this.rangeOut != null;
    this.els.clearRangeBtn.classList.toggle('hidden', !hasRange);

    if (this.duration > 0 && this.rangeIn != null) {
      const startPct = Math.min(100, Math.max(0, (this.rangeIn / this.duration) * 100));
      const endSec = this.rangeOut != null ? this.rangeOut : this.videoEl.currentTime || this.rangeIn;
      const endPct = Math.min(100, Math.max(startPct + 0.6, (Math.max(this.rangeIn, endSec) / this.duration) * 100));
      this.els.rangeDraft.classList.remove('hidden');
      this.els.rangeDraft.style.left = `${startPct}%`;
      this.els.rangeDraft.style.width = `${endPct - startPct}%`;
    } else {
      this.els.rangeDraft.classList.add('hidden');
    }
  }

  syncPlayhead() {
    if (!this.els?.playhead || this.duration <= 0) return;
    const pct = Math.min(100, Math.max(0, ((this.videoEl.currentTime || 0) / this.duration) * 100));
    this.els.playhead.style.left = `${pct}%`;
    if (this.rangeIn != null && this.rangeOut == null) {
      this.syncRangeChrome();
    }
  }

  renderTrack() {
    if (!this.els?.markers || !this.dock) return;
    const items = this.dock.getItems();
    const dur = this.duration > 0 ? this.duration : Math.max(1, ...items.map((i) => i.shape?.timeAnchor?.endSeconds || i.shape?.timeAnchor?.startSeconds || 1));

    this.els.markers.innerHTML = items
      .map((item) => {
        const s = item.shape || item;
        const ta = s.timeAnchor;
        if (!ta) return '';
        const startPct = Math.min(100, Math.max(0, (ta.startSeconds / dur) * 100));
        const hasEnd = typeof ta.endSeconds === 'number' && ta.endSeconds > ta.startSeconds + 0.05;
        const color = s.color || '#ef4444';
        const isHi = this.highlightedId === item.id;
        const tip = `#${item.index} ${ta.formatted || formatTimecode(ta.startSeconds)} — ${s.label || ''}`;

        let spanHtml = '';
        if (hasEnd) {
          const widthPct = Math.max(0.8, Math.min(100 - startPct, ((ta.endSeconds - ta.startSeconds) / dur) * 100));
          spanHtml = `<div class="vt-marker-span${isHi ? ' is-highlighted' : ''}" style="left:${startPct}%;width:${widthPct}%;--m-color:${escapeHtml(color)}"></div>`;
        }

        return `
          ${spanHtml}
          <button
            type="button"
            class="vt-marker-dot${isHi ? ' is-highlighted' : ''}"
            data-vt-marker="${escapeHtml(item.id)}"
            title="${escapeHtml(tip)}"
            style="left:${startPct}%;--m-color:${escapeHtml(color)}"
          >${item.index}</button>
        `;
      })
      .join('');

    this.syncPlayhead();
    this.syncRangeChrome();
  }

  highlightDraftItem(item) {
    this.highlightedId = item ? item.id : null;
    this.renderTrack();
  }

  focusDraftItem(item) {
    if (!item) return;
    const s = item.shape || item;
    const ta = s.timeAnchor;
    if (ta && typeof ta.startSeconds === 'number') {
      this.videoEl.currentTime = ta.startSeconds;
      this.videoEl.pause();
      this.syncPlayhead();
    }
    this.editingId = item.id;
    this.composerStart = ta?.startSeconds ?? 0;
    this.composerEnd = ta?.endSeconds ?? null;
    this.composerCategory = s.category || '';
    this.composerNote = s.label || '';
    this.composerOpen = true;
    this.renderComposer();
  }

  focusSubmittedAnnotation(ann) {
    const start = ann?.timeAnchor?.startSeconds;
    if (typeof start !== 'number') return;
    this.videoEl.currentTime = start;
    this.videoEl.pause();
    this.syncPlayhead();
    this.onToast?.(`已跳转至 ${ann.timeAnchor.formatted || formatTimecode(start)}`, 'info');
  }

  destroy() {
    this.destroyed = true;
    this.videoEl.removeEventListener('timeupdate', this._onTimeUpdate);
    this.videoEl.removeEventListener('loadedmetadata', this._onLoadedMeta);
    this.videoEl.removeEventListener('durationchange', this._onLoadedMeta);
    window.removeEventListener('keydown', this._onKeyDown);
  }
}
