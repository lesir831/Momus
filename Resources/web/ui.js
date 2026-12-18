// Resources/web/ui.js
// Handcrafted interaction & visual primitives distilled from vibedesign.tips:
// - 008 / 029: Dynamic scroll edge fade masks & middle truncation
// - 009 / 026 / 027: Top-layer Popover / Popconfirm / Native Dialog / Viewport avoidance & elastic trigger-origin entrances
// - 015 / 020: Sliding segmented control indicator
// - 016: Unified Top-Center Toast (Status, Action + Undo countdown ring, in-place Progress -> Result morph)
// - 022: Monochrome wireframe & two-tone SVG empty states
// - 025 / 029: Warm-start Tooltip group (380ms -> 0ms sibling glide) shown only when truncated or icon-only
// - 028: Zero layout-shift width-locked busy button helper
// - 031: Monochrome mathematical Rose-curve agent loader

import { escapeHtml } from './api.js';

const REDUCED_MOTION = () =>
  typeof window !== 'undefined' &&
  window.matchMedia &&
  window.matchMedia('(prefers-reduced-motion: reduce)').matches;

const SUPPORTS_POPOVER =
  typeof HTMLElement !== 'undefined' && 'showPopover' in HTMLElement.prototype;

// MARK: - 029: Grapheme-safe Middle Truncation (keeps prefix + distinguishing suffix)

export function middleTruncate(text, maxChars = 24, tailChars = 10) {
  const str = String(text ?? '');
  const chars = Array.from(str);
  if (chars.length <= maxChars) return str;
  const keepTail = Math.min(tailChars, Math.max(4, Math.floor(maxChars * 0.42)));
  const keepHead = Math.max(4, maxChars - keepTail - 1);
  return `${chars.slice(0, keepHead).join('')}…${chars.slice(-keepTail).join('')}`;
}

export function middleTruncateFilename(name, maxChars = 24) {
  const str = String(name ?? '');
  const chars = Array.from(str);
  if (chars.length <= maxChars) return str;
  const dotIdx = str.lastIndexOf('.');
  if (dotIdx > 0 && str.length - dotIdx <= 8) {
    const ext = str.slice(dotIdx);
    const stemChars = Array.from(str.slice(0, dotIdx));
    const budget = Math.max(6, maxChars - Array.from(ext).length - 1);
    const tail = Math.min(5, Math.max(2, Math.floor(budget * 0.35)));
    const head = Math.max(3, budget - tail);
    if (stemChars.length > budget) {
      return `${stemChars.slice(0, head).join('')}…${stemChars.slice(-tail).join('')}${ext}`;
    }
  }
  return middleTruncate(str, maxChars, 8);
}

// MARK: - 028: Zero Layout-Shift Button Busy Lock

export async function withLockedButton(btn, fn) {
  if (!btn || btn.dataset.busy === '1') return;
  const rect = btn.getBoundingClientRect();
  const prevMinWidth = btn.style.minWidth;
  const prevWidth = btn.style.width;
  const origHtml = btn.innerHTML;

  btn.dataset.busy = '1';
  btn.disabled = true;
  if (rect.width > 0) {
    btn.style.width = `${Math.ceil(rect.width)}px`;
    btn.style.minWidth = `${Math.ceil(rect.width)}px`;
  }
  btn.innerHTML = '<span class="btn-inline-spinner" aria-hidden="true"></span>';

  const startedAt = performance.now();
  try {
    return await fn();
  } finally {
    // 017: once a button spinner shows, let it finish at least ~360ms so it never flickers weirdly
    const elapsed = performance.now() - startedAt;
    if (elapsed < 320 && !REDUCED_MOTION()) {
      await new Promise((r) => setTimeout(r, 320 - elapsed));
    }
    btn.innerHTML = origHtml;
    btn.style.width = prevWidth;
    btn.style.minWidth = prevMinWidth;
    btn.disabled = false;
    delete btn.dataset.busy;
  }
}

// MARK: - 008 & 029: Dynamic Scroll Edge Fade Observer

export function attachScrollEdgeFades(el, { axis = 'y', threshold = 2 } = {}) {
  if (!el) return () => {};
  let rafId = 0;

  const update = () => {
    rafId = 0;
    if (axis === 'x') {
      const moreLeft = el.scrollLeft > threshold;
      const moreRight = el.scrollLeft + el.clientWidth < el.scrollWidth - threshold;
      el.toggleAttribute('data-more-left', moreLeft);
      el.toggleAttribute('data-more-right', moreRight);
    } else {
      const moreAbove = el.scrollTop > threshold;
      const moreBelow = el.scrollTop + el.clientHeight < el.scrollHeight - threshold;
      el.toggleAttribute('data-more-above', moreAbove);
      el.toggleAttribute('data-more-below', moreBelow);
    }
  };

  const schedule = () => {
    if (!rafId) rafId = requestAnimationFrame(update);
  };

  el.addEventListener('scroll', schedule, { passive: true });
  const ro = typeof ResizeObserver !== 'undefined' ? new ResizeObserver(schedule) : null;
  ro?.observe(el);
  const mo = typeof MutationObserver !== 'undefined' ? new MutationObserver(schedule) : null;
  mo?.observe(el, { childList: true, subtree: true });

  schedule();

  return () => {
    el.removeEventListener('scroll', schedule);
    ro?.disconnect();
    mo?.disconnect();
    if (rafId) cancelAnimationFrame(rafId);
  };
}

// MARK: - 015 & 020: Sliding Segmented Control Indicator

export function syncSegmentedIndicator(container, activeSelector = '.is-active') {
  if (!container) return;
  let pill = container.querySelector(':scope > .seg-indicator');
  if (!pill) {
    pill = document.createElement('span');
    pill.className = 'seg-indicator';
    pill.setAttribute('aria-hidden', 'true');
    container.prepend(pill);
  }
  const active = container.querySelector(activeSelector);
  if (!active) {
    pill.style.opacity = '0';
    return;
  }
  const cRect = container.getBoundingClientRect();
  const aRect = active.getBoundingClientRect();
  if (cRect.width === 0 || aRect.width === 0) return;

  const x = aRect.left - cRect.left + container.scrollLeft;
  const y = aRect.top - cRect.top + container.scrollTop;
  pill.style.opacity = '1';
  pill.style.width = `${aRect.width}px`;
  pill.style.height = `${aRect.height}px`;
  pill.style.transform = `translate3d(${x}px, ${y}px, 0)`;
}

// MARK: - 016 & 026: Top-Center Crafted Toast (Status / Action+Undo / Progress->Result)

export class ToastManager {
  constructor() {
    this.host = document.createElement('div');
    this.host.className = 'toast-host';
    if (SUPPORTS_POPOVER) {
      this.host.setAttribute('popover', 'manual');
    }
    document.body.appendChild(this.host);

    // Persistent polite screen-reader live region (016: never create dynamically per toast)
    this.liveRegion = document.createElement('div');
    this.liveRegion.className = 'sr-only';
    this.liveRegion.setAttribute('role', 'status');
    this.liveRegion.setAttribute('aria-live', 'polite');
    this.liveRegion.setAttribute('aria-atomic', 'true');
    document.body.appendChild(this.liveRegion);

    this.current = null;
    this.hideTimer = null;
    this.rafTimer = 0;
    this.paused = false;
    this.remainingMs = 0;
    this.deadline = 0;
    this.durationMs = 0;
  }

  ensureTopLayer() {
    if (SUPPORTS_POPOVER) {
      try {
        if (this.host.matches(':popover-open')) {
          this.host.hidePopover();
        }
        this.host.showPopover();
      } catch {
        // fallback handled by CSS fixed positioning
      }
    }
  }

  hideTopLayer() {
    if (SUPPORTS_POPOVER) {
      try {
        if (this.host.matches(':popover-open')) {
          this.host.hidePopover();
        }
      } catch {
        // ignore
      }
    }
  }

  announce(text) {
    this.liveRegion.textContent = '';
    requestAnimationFrame(() => {
      this.liveRegion.textContent = text;
    });
  }

  clearTimers() {
    if (this.hideTimer) {
      clearTimeout(this.hideTimer);
      this.hideTimer = null;
    }
    if (this.rafTimer) {
      cancelAnimationFrame(this.rafTimer);
      this.rafTimer = 0;
    }
  }

  /**
   * Show a status or action toast.
   * @param {string} message
   * @param {{ tone?: 'info'|'success'|'error', duration?: number, actionLabel?: string, onAction?: Function, countdown?: boolean }} opts
   */
  show(message, opts = {}) {
    const tone = typeof opts === 'string' ? opts : (opts.tone || 'info');
    const options = typeof opts === 'string' ? {} : opts;
    const hasAction = typeof options.onAction === 'function' && Boolean(options.actionLabel);
    const defaultDuration = hasAction ? 5500 : Math.min(5000, Math.max(3000, message.length * 90));
    const duration = options.duration ?? defaultDuration;
    const showSheen = tone === 'success' && !hasAction;

    this.clearTimers();
    this.ensureTopLayer();
    this.announce(message);

    const el = document.createElement('div');
    el.className = `vdt-toast tone-${tone}${showSheen ? ' has-sheen' : ''}`;
    el.innerHTML = this.renderInner({
      message,
      tone,
      kind: hasAction ? 'action' : 'status',
      actionLabel: options.actionLabel,
      countdown: Boolean(options.countdown && hasAction),
      seconds: Math.ceil(duration / 1000),
    });

    this.mountToast(el, {
      duration,
      countdown: Boolean(options.countdown && hasAction),
      onAction: options.onAction,
      doneMessage: options.doneMessage || null,
    });
    return el;
  }

  /**
   * Show an in-place progress toast that morphs into a result without popping a second toast (Tip 016).
   */
  progress(message) {
    this.clearTimers();
    this.ensureTopLayer();
    this.announce(message);

    const el = document.createElement('div');
    el.className = 'vdt-toast tone-info is-progress';
    el.innerHTML = this.renderInner({ message, tone: 'info', kind: 'progress', percent: 0 });
    this.mountToast(el, { duration: 0 });

    const self = this;
    return {
      update(nextMessage, percent = null) {
        if (self.current !== el) return;
        const textEl = el.querySelector('.vdt-toast-text');
        if (textEl && nextMessage) textEl.textContent = nextMessage;
        if (typeof percent === 'number') {
          const iconWrap = el.querySelector('.vdt-toast-icon.is-ring');
          if (iconWrap && percent > 0) {
            iconWrap.classList.add('is-determinate');
          }
          const ring = el.querySelector('.vdt-progress-arc');
          if (ring) {
            const c = 2 * Math.PI * 8;
            ring.style.strokeDashoffset = String(c * (1 - Math.max(0, Math.min(100, percent)) / 100));
          }
        }
      },
      resolve(finalMessage, tone = 'success', duration = 3400) {
        if (self.current !== el) {
          self.show(finalMessage, { tone, duration });
          return;
        }
        el.classList.remove('is-progress', 'tone-info', 'tone-success', 'tone-error', 'has-sheen');
        el.classList.add(`tone-${tone}`);
        if (tone === 'success') el.classList.add('has-sheen');
        self.morphInPlace(el, { message: finalMessage, tone, kind: 'status' });
        self.announce(finalMessage);
        self.startAutoDismiss(el, duration, false);
      },
      dismiss() {
        if (self.current === el) self.dismiss();
      },
    };
  }

  renderInner({ message, tone, kind, actionLabel = '', countdown = false, seconds = 5 }) {
    let iconHtml = '';
    if (kind === 'progress') {
      const c = (2 * Math.PI * 8).toFixed(2);
      iconHtml = `
        <span class="vdt-toast-icon is-ring" aria-hidden="true">
          <svg viewBox="0 0 20 20" width="18" height="18">
            <circle cx="10" cy="10" r="8" fill="none" stroke="currentColor" stroke-opacity="0.18" stroke-width="2" />
            <circle class="vdt-progress-arc" cx="10" cy="10" r="8" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-dasharray="${c}" stroke-dashoffset="${(Number(c) * 0.72).toFixed(2)}" transform="rotate(-90 10 10)" />
          </svg>
        </span>`;
    } else if (countdown) {
      const c = (2 * Math.PI * 8.5).toFixed(2);
      iconHtml = `
        <span class="vdt-toast-icon is-countdown" aria-hidden="true">
          <svg viewBox="0 0 22 22" width="22" height="22">
            <circle cx="11" cy="11" r="8.5" fill="none" stroke="currentColor" stroke-opacity="0.16" stroke-width="1.8" />
            <circle class="vdt-countdown-arc" cx="11" cy="11" r="8.5" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-dasharray="${c}" stroke-dashoffset="0" transform="rotate(-90 11 11)" />
          </svg>
          <span class="vdt-countdown-num tabular">${seconds}</span>
        </span>`;
    } else if (tone === 'success') {
      iconHtml = `
        <span class="vdt-toast-icon tone-success" aria-hidden="true">
          <svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3.5 8.5 6.5 11.5 12.5 5"/></svg>
        </span>`;
    } else if (tone === 'error') {
      iconHtml = `
        <span class="vdt-toast-icon tone-error" aria-hidden="true">
          <svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M8 4.5v4"/><circle cx="8" cy="11.5" r="0.8" fill="currentColor" stroke="none"/></svg>
        </span>`;
    } else {
      iconHtml = `
        <span class="vdt-toast-icon tone-info" aria-hidden="true">
          <svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><circle cx="8" cy="8" r="5.5"/><path d="M8 7.2v3.3"/><circle cx="8" cy="5.2" r="0.7" fill="currentColor" stroke="none"/></svg>
        </span>`;
    }

    return `
      <div class="vdt-toast-inner">
        ${iconHtml}
        <span class="vdt-toast-text">${escapeHtml(message)}</span>
        ${
          actionLabel
            ? `<button type="button" class="vdt-toast-action" data-toast-action>${escapeHtml(actionLabel)}</button>`
            : ''
        }
        ${
          kind === 'action'
            ? `<button type="button" class="vdt-toast-close" data-toast-close aria-label="关闭">
                <svg viewBox="0 0 14 14" width="12" height="12" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"><path d="M3.5 3.5l7 7M10.5 3.5l-7 7"/></svg>
              </button>`
            : ''
        }
      </div>
    `;
  }

  morphInPlace(el, nextSpec) {
    const oldInner = el.querySelector('.vdt-toast-inner');
    const prevWidth = el.getBoundingClientRect().width;
    el.innerHTML = this.renderInner(nextSpec);
    const nextWidth = el.getBoundingClientRect().width;
    if (!REDUCED_MOTION() && prevWidth > 0 && Math.abs(nextWidth - prevWidth) > 1) {
      el.style.width = `${prevWidth}px`;
      void el.offsetWidth;
      el.style.transition = 'width 320ms cubic-bezier(0.32, 0.72, 0, 1)';
      el.style.width = `${nextWidth}px`;
      setTimeout(() => {
        if (el.isConnected) {
          el.style.width = '';
          el.style.transition = '';
        }
      }, 340);
    }
    if (oldInner) {
      const icon = el.querySelector('.vdt-toast-icon');
      icon?.classList.add('is-morph-in');
    }
  }

  mountToast(el, { duration, countdown = false, onAction = null, doneMessage = null }) {
    this.host.innerHTML = '';
    this.host.appendChild(el);
    this.current = el;

    requestAnimationFrame(() => {
      if (this.current === el) el.classList.add('is-visible');
    });

    const actionBtn = el.querySelector('[data-toast-action]');
    if (actionBtn && typeof onAction === 'function') {
      actionBtn.addEventListener('click', async () => {
        this.clearTimers();
        actionBtn.disabled = true;
        try {
          await onAction();
          if (doneMessage && this.current === el) {
            el.classList.remove('tone-info', 'tone-error');
            el.classList.add('tone-success', 'has-sheen');
            this.morphInPlace(el, { message: doneMessage, tone: 'success', kind: 'status' });
            this.announce(doneMessage);
            this.startAutoDismiss(el, 1800, false);
          } else {
            this.dismiss();
          }
        } catch (err) {
          this.show(err?.message || '操作失败', { tone: 'error' });
        }
      });
    }

    const closeBtn = el.querySelector('[data-toast-close]');
    if (closeBtn) {
      closeBtn.addEventListener('click', () => this.dismiss());
    }

    el.addEventListener('mouseenter', () => this.pause());
    el.addEventListener('mouseleave', () => this.resume(el, countdown));
    el.addEventListener('focusin', () => this.pause());
    el.addEventListener('focusout', () => this.resume(el, countdown));

    if (duration > 0) {
      this.startAutoDismiss(el, duration, countdown);
    }
  }

  startAutoDismiss(el, duration, countdown) {
    this.clearTimers();
    this.paused = false;
    this.durationMs = duration;
    this.remainingMs = duration;
    this.deadline = performance.now() + duration;

    const tick = () => {
      if (this.current !== el || this.paused) return;
      const left = Math.max(0, this.deadline - performance.now());
      this.remainingMs = left;
      if (countdown) {
        const arc = el.querySelector('.vdt-countdown-arc');
        const num = el.querySelector('.vdt-countdown-num');
        const ratio = this.durationMs > 0 ? left / this.durationMs : 0;
        const c = 2 * Math.PI * 8.5;
        if (arc) arc.style.strokeDashoffset = String(c * (1 - ratio));
        if (num) num.textContent = String(Math.max(1, Math.ceil(left / 1000)));
      }
      if (left <= 0) {
        this.dismiss();
        return;
      }
      this.rafTimer = requestAnimationFrame(tick);
    };

    if (countdown) {
      this.rafTimer = requestAnimationFrame(tick);
    } else {
      this.hideTimer = setTimeout(() => {
        if (this.current === el && !this.paused) this.dismiss();
      }, duration);
    }
  }

  pause() {
    if (!this.current || this.paused || this.durationMs <= 0) return;
    this.paused = true;
    this.remainingMs = Math.max(400, this.deadline - performance.now());
    this.clearTimers();
  }

  resume(el, countdown) {
    if (this.current !== el || !this.paused || this.durationMs <= 0) return;
    this.paused = false;
    this.deadline = performance.now() + this.remainingMs;
    if (countdown) {
      this.startAutoDismiss(el, this.remainingMs, true);
    } else {
      this.hideTimer = setTimeout(() => {
        if (this.current === el && !this.paused) this.dismiss();
      }, this.remainingMs);
    }
  }

  dismiss() {
    this.clearTimers();
    const el = this.current;
    if (!el) return;
    this.current = null;
    el.classList.remove('is-visible');
    el.classList.add('is-leaving');
    const delay = REDUCED_MOTION() ? 120 : 220;
    setTimeout(() => {
      if (el.parentElement === this.host) {
        el.remove();
      }
      if (!this.host.children.length) {
        this.hideTopLayer();
      }
    }, delay);
  }
}

// MARK: - 025, 026, 029: Warm-Start Viewport-Aware Tooltip (only when truncated or icon-only)

export class TooltipManager {
  constructor() {
    this.el = document.createElement('div');
    this.el.className = 'vdt-tooltip';
    this.el.setAttribute('role', 'tooltip');
    if (SUPPORTS_POPOVER) {
      this.el.setAttribute('popover', 'manual');
    }
    this.el.innerHTML = '<span class="vdt-tooltip-text"></span><span class="vdt-tooltip-arrow" aria-hidden="true"></span>';
    document.body.appendChild(this.el);
    this.textEl = this.el.querySelector('.vdt-tooltip-text');
    this.arrowEl = this.el.querySelector('.vdt-tooltip-arrow');

    this.activeTarget = null;
    this.openTimer = null;
    this.cooldownTimer = null;
    this.warm = false;

    this.bindGlobal();
  }

  bindGlobal() {
    // Only bind hover tips on pointer devices that actually hover (Tip 023)
    const canHover = window.matchMedia('(hover: hover)');

    document.addEventListener(
      'pointerover',
      (evt) => {
        if (evt.pointerType === 'touch' || !canHover.matches) return;
        const target = evt.target instanceof Element ? evt.target.closest('[data-tip], [data-tip-overflow]') : null;
        if (!target || target === this.activeTarget) return;
        this.scheduleShow(target, false);
      },
      { passive: true }
    );

    document.addEventListener(
      'pointerout',
      (evt) => {
        if (!this.activeTarget) return;
        const related = evt.relatedTarget instanceof Element ? evt.relatedTarget : null;
        if (related && this.activeTarget.contains(related)) return;
        this.hide();
      },
      { passive: true }
    );

    document.addEventListener('focusin', (evt) => {
      const target = evt.target instanceof Element ? evt.target.closest('[data-tip], [data-tip-overflow]') : null;
      if (!target) return;
      if (target.matches(':focus-visible')) {
        this.scheduleShow(target, true);
      }
    });

    document.addEventListener('focusout', () => {
      if (this.activeTarget) this.hide();
    });

    document.addEventListener('pointerdown', () => this.hide(), { passive: true });
    window.addEventListener('scroll', () => this.hide(), { passive: true, capture: true });
    window.addEventListener('keydown', (evt) => {
      if (evt.key === 'Escape') this.hide();
    });
  }

  resolveText(target) {
    if (target.hasAttribute('data-tip-overflow')) {
      // Tip 029: show ONLY when genuinely truncated
      const isTruncated = target.scrollWidth > target.clientWidth + 1;
      const custom = target.getAttribute('data-tip-overflow');
      const fullText = custom || target.textContent?.trim() || '';
      const visual = target.textContent?.trim() || '';
      if (!isTruncated && (!custom || custom === visual)) {
        return '';
      }
      return fullText;
    }
    return target.getAttribute('data-tip') || '';
  }

  scheduleShow(target, immediate) {
    clearTimeout(this.openTimer);
    clearTimeout(this.cooldownTimer);
    const text = this.resolveText(target);
    if (!text) {
      this.hide();
      return;
    }
    this.activeTarget = target;
    // Tip 025: 380ms initial hover delay, 0ms instant warm-start across sibling controls
    const delay = immediate || this.warm ? 0 : 380;
    if (delay === 0) {
      this.showNow(target, text);
    } else {
      this.openTimer = setTimeout(() => {
        if (this.activeTarget === target) {
          this.showNow(target, text);
        }
      }, delay);
    }
  }

  showNow(target, text) {
    if (!target.isConnected) return;
    this.warm = true;
    this.textEl.textContent = text;

    if (SUPPORTS_POPOVER) {
      try {
        if (!this.el.matches(':popover-open')) this.el.showPopover();
      } catch {
        // ignore
      }
    }

    this.el.classList.remove('is-visible');
    this.position(target);
    requestAnimationFrame(() => {
      if (this.activeTarget === target) {
        this.el.classList.add('is-visible');
      }
    });
  }

  position(target) {
    const pad = 12;
    const gap = 8;
    const tr = target.getBoundingClientRect();
    const vw = window.innerWidth;
    const vh = window.innerHeight;

    // Measure tooltip
    this.el.style.left = '-9999px';
    this.el.style.top = '-9999px';
    const er = this.el.getBoundingClientRect();
    const tw = er.width;
    const th = er.height;

    // Tip 026 & 029: prefer above target (avoids covering next list row), flip below if near top edge
    const preferBottom = target.dataset.tipPlace === 'bottom';
    const roomAbove = tr.top - pad;
    const roomBelow = vh - tr.bottom - pad;
    const placeBelow = preferBottom ? roomBelow >= th + gap || roomBelow >= roomAbove : roomAbove < th + gap && roomBelow > roomAbove;

    const top = placeBelow ? tr.bottom + gap : tr.top - th - gap;
    const center = tr.left + tr.width / 2;
    const left = Math.max(pad, Math.min(vw - tw - pad, center - tw / 2));

    this.el.dataset.place = placeBelow ? 'bottom' : 'top';
    this.el.style.left = `${Math.round(left)}px`;
    this.el.style.top = `${Math.round(Math.max(pad, Math.min(vh - th - pad, top)))}px`;

    // Keep arrow locked onto trigger center even when tooltip shifts inward from viewport edge
    const arrowX = Math.max(12, Math.min(tw - 12, center - left));
    this.arrowEl.style.left = `${Math.round(arrowX)}px`;
  }

  hide() {
    clearTimeout(this.openTimer);
    this.activeTarget = null;
    this.el.classList.remove('is-visible');
    if (SUPPORTS_POPOVER) {
      try {
        if (this.el.matches(':popover-open')) this.el.hidePopover();
      } catch {
        // ignore
      }
    }
    // Tip 025: 400ms warm-group cooldown after leaving
    clearTimeout(this.cooldownTimer);
    this.cooldownTimer = setTimeout(() => {
      this.warm = false;
    }, 400);
  }
}

// MARK: - 009, 026, 027: Anchored Popover / Popconfirm / Action Menu (Viewport Flip + Trigger Origin)

let activeFloatingMenu = null;

export function closeActivePopover() {
  if (activeFloatingMenu) {
    activeFloatingMenu.close();
    activeFloatingMenu = null;
  }
}

function positionFloatingPanel(panel, anchor, { align = 'end', gap = 8 } = {}) {
  const pad = 16;
  const ar = anchor.getBoundingClientRect();
  const vw = window.innerWidth;
  const vh = window.innerHeight;

  panel.style.maxHeight = `${Math.max(160, vh - pad * 2)}px`;
  panel.style.left = '-9999px';
  panel.style.top = '-9999px';
  const pr = panel.getBoundingClientRect();

  const roomBelow = vh - ar.bottom - pad;
  const roomAbove = ar.top - pad;
  const flipUp = roomBelow < pr.height + gap && roomAbove > roomBelow;

  const top = flipUp
    ? Math.max(pad, ar.top - pr.height - gap)
    : Math.min(vh - pr.height - pad, ar.bottom + gap);

  let left = align === 'start' ? ar.left : align === 'center' ? ar.left + ar.width / 2 - pr.width / 2 : ar.right - pr.width;
  left = Math.max(pad, Math.min(vw - pr.width - pad, left));

  const originX = Math.max(12, Math.min(pr.width - 12, ar.left + ar.width / 2 - left));
  const originY = flipUp ? '100%' : '0%';

  panel.dataset.side = flipUp ? 'top' : 'bottom';
  panel.style.left = `${Math.round(left)}px`;
  panel.style.top = `${Math.round(top)}px`;
  panel.style.transformOrigin = `${Math.round(originX)}px ${originY}`;
}

export function openAnchoredPopover(anchor, { contentHtml, className = '', align = 'end', onMount = null } = {}) {
  closeActivePopover();

  const panel = document.createElement('div');
  panel.className = `vdt-popover ${className}`.trim();
  if (SUPPORTS_POPOVER) {
    panel.setAttribute('popover', 'manual');
  }
  panel.innerHTML = contentHtml;
  document.body.appendChild(panel);

  if (SUPPORTS_POPOVER) {
    try {
      panel.showPopover();
    } catch {
      // ignore
    }
  }

  positionFloatingPanel(panel, anchor, { align });
  requestAnimationFrame(() => panel.classList.add('is-open'));

  let closed = false;
  const close = (restoreFocus = false) => {
    if (closed) return;
    closed = true;
    document.removeEventListener('pointerdown', onOutsideDown, true);
    window.removeEventListener('keydown', onKeyDown, true);
    window.removeEventListener('resize', onResize);
    window.removeEventListener('scroll', onOutsideScroll, true);

    panel.classList.remove('is-open');
    panel.classList.add('is-closing');
    setTimeout(() => {
      if (SUPPORTS_POPOVER) {
        try {
          if (panel.matches(':popover-open')) panel.hidePopover();
        } catch {
          // ignore
        }
      }
      panel.remove();
    }, REDUCED_MOTION() ? 60 : 150);

    if (activeFloatingMenu && activeFloatingMenu.panel === panel) {
      activeFloatingMenu = null;
    }
    if (restoreFocus && anchor?.isConnected) {
      anchor.focus();
    }
  };

  const onOutsideDown = (evt) => {
    const t = evt.target;
    if (panel.contains(t) || anchor.contains(t)) return;
    close(false);
  };
  const onKeyDown = (evt) => {
    if (evt.key === 'Escape') {
      evt.stopPropagation();
      close(true);
    }
  };
  const onResize = () => {
    if (!closed && anchor.isConnected) positionFloatingPanel(panel, anchor, { align });
  };
  const onOutsideScroll = (evt) => {
    // Tip 026: scrolling outside the menu closes it immediately
    if (evt.target instanceof Node && panel.contains(evt.target)) return;
    close(false);
  };

  document.addEventListener('pointerdown', onOutsideDown, true);
  window.addEventListener('keydown', onKeyDown, true);
  window.addEventListener('resize', onResize);
  window.addEventListener('scroll', onOutsideScroll, true);

  const handle = { panel, close };
  activeFloatingMenu = handle;
  onMount?.(panel, close);
  return handle;
}

/**
 * Tip 009: In-place Popconfirm for single-item irreversible actions (never a blocking window.confirm!).
 */
export function openPopconfirm(
  anchor,
  { title, description = '', confirmLabel = '确认删除', cancelLabel = '取消', danger = true, onConfirm }
) {
  return openAnchoredPopover(anchor, {
    className: 'vdt-popconfirm',
    align: 'center',
    contentHtml: `
      <div class="vdt-popconfirm-body">
        <div class="vdt-popconfirm-title">${escapeHtml(title)}</div>
        ${description ? `<div class="vdt-popconfirm-desc">${escapeHtml(description)}</div>` : ''}
      </div>
      <div class="vdt-popconfirm-actions">
        <button type="button" class="btn btn-xs btn-ghost" data-pc-cancel>${escapeHtml(cancelLabel)}</button>
        <button type="button" class="btn btn-xs ${danger ? 'btn-danger-solid' : 'btn-primary'}" data-pc-confirm>${escapeHtml(confirmLabel)}</button>
      </div>
    `,
    onMount(panel, close) {
      const cancelBtn = panel.querySelector('[data-pc-cancel]');
      const confirmBtn = panel.querySelector('[data-pc-confirm]');
      cancelBtn.addEventListener('click', () => close(true));
      confirmBtn.addEventListener('click', async () => {
        await withLockedButton(confirmBtn, async () => {
          await onConfirm?.();
        });
        close(false);
      });
      setTimeout(() => confirmBtn.focus(), 10);
    },
  });
}

/**
 * Tip 009 & 026: Native modal <dialog> for irreversible high-impact actions (e.g. permanently delete task).
 */
export function openConfirmDialog({
  title,
  description,
  confirmLabel = '永久删除',
  cancelLabel = '取消',
  danger = true,
  onConfirm,
}) {
  const dialog = document.createElement('dialog');
  dialog.className = 'vdt-dialog';
  dialog.innerHTML = `
    <div class="vdt-dialog-head">
      <h3 class="vdt-dialog-title">${escapeHtml(title)}</h3>
      <button type="button" class="close-disc close-disc-sm" data-dlg-cancel aria-label="关闭">
        <svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><path d="M4 4l8 8M12 4l-8 8"/></svg>
      </button>
    </div>
    <div class="vdt-dialog-body">
      <p class="vdt-dialog-desc">${escapeHtml(description)}</p>
    </div>
    <div class="vdt-dialog-foot">
      <button type="button" class="btn btn-secondary" data-dlg-cancel>${escapeHtml(cancelLabel)}</button>
      <button type="button" class="btn ${danger ? 'btn-danger-solid' : 'btn-primary'}" data-dlg-confirm>${escapeHtml(confirmLabel)}</button>
    </div>
  `;
  document.body.appendChild(dialog);

  const finish = () => {
    dialog.classList.remove('is-open');
    setTimeout(() => {
      if (dialog.open) dialog.close();
      dialog.remove();
    }, REDUCED_MOTION() ? 40 : 160);
  };

  dialog.addEventListener('click', (evt) => {
    if (evt.target === dialog || evt.target.closest('[data-dlg-cancel]')) {
      finish();
    }
  });
  dialog.addEventListener('cancel', (evt) => {
    evt.preventDefault();
    finish();
  });

  const confirmBtn = dialog.querySelector('[data-dlg-confirm]');
  confirmBtn.addEventListener('click', async () => {
    await withLockedButton(confirmBtn, async () => {
      await onConfirm?.();
    });
    finish();
  });

  dialog.showModal();
  requestAnimationFrame(() => dialog.classList.add('is-open'));
}

// MARK: - 031: Monochrome Mathematical Rose-Curve Agent Loader

export function mountCurveLoader(container, { size = 26, state = 'working' } = {}) {
  if (!container) return () => {};
  const canvas = document.createElement('canvas');
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  canvas.width = Math.round(size * dpr);
  canvas.height = Math.round(size * dpr);
  canvas.style.width = `${size}px`;
  canvas.style.height = `${size}px`;
  canvas.setAttribute('aria-hidden', 'true');
  container.innerHTML = '';
  container.appendChild(canvas);

  const ctx = canvas.getContext('2d');
  const petals = state === 'waiting' ? 4 : state === 'thinking' ? 3 : 5;
  const speed = state === 'waiting' ? 0.55 : state === 'thinking' ? 1.05 : 1.55;
  const samples = 180;
  let phase = 0;
  let rot = 0;
  let rafId = 0;
  let lastTs = performance.now();

  const readInk = () => {
    const cs = getComputedStyle(container);
    return cs.color || '#0b0b0b';
  };

  const sampleCurve = (rMax, rotation) => {
    const pts = [];
    for (let i = 0; i < samples; i += 1) {
      const t = (i / samples) * Math.PI * 2;
      const r = rMax * (0.42 + 0.58 * Math.cos(petals * t));
      const a = t + rotation;
      pts.push([Math.cos(a) * r, Math.sin(a) * r]);
    }
    return pts;
  };

  const draw = (now) => {
    const dt = Math.min(0.05, (now - lastTs) / 1000);
    lastTs = now;
    if (!REDUCED_MOTION()) {
      phase = (phase + dt * speed * 0.42) % 1;
      rot += dt * (state === 'working' ? 0.65 : 0.12);
    }

    ctx.save();
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, size, size);
    ctx.translate(size / 2, size / 2);

    const ink = readInk();
    const rMax = size * 0.41;
    const pts = sampleCurve(rMax, rot);

    // Faint closed orbit track
    ctx.beginPath();
    for (let i = 0; i < samples; i += 1) {
      const [x, y] = pts[i];
      if (i === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    }
    ctx.closePath();
    ctx.strokeStyle = ink;
    ctx.globalAlpha = 0.16;
    ctx.lineWidth = Math.max(1.1, size * 0.05);
    ctx.stroke();

    // Moving head + tapered trail
    const trailLen = Math.round(samples * 0.34);
    const headIdx = Math.floor(phase * samples);
    ctx.lineCap = 'round';
    for (let k = 0; k < trailLen; k += 1) {
      const i0 = (headIdx - k + samples) % samples;
      const i1 = (headIdx - k - 1 + samples) % samples;
      const t = 1 - k / trailLen;
      ctx.beginPath();
      ctx.moveTo(pts[i1][0], pts[i1][1]);
      ctx.lineTo(pts[i0][0], pts[i0][1]);
      ctx.strokeStyle = ink;
      ctx.globalAlpha = 0.14 + 0.86 * t * t;
      ctx.lineWidth = Math.max(1.1, size * (0.045 + 0.055 * t));
      ctx.stroke();
    }
    ctx.restore();

    if (!REDUCED_MOTION() && canvas.isConnected) {
      rafId = requestAnimationFrame(draw);
    }
  };

  draw(lastTs);
  return () => {
    if (rafId) cancelAnimationFrame(rafId);
  };
}

// MARK: - 022: Monochrome Wireframe & Two-Tone Inline SVG Empty States

export function renderWorkspaceWireframeSvg() {
  return `
    <svg class="empty-wireframe" viewBox="0 0 120 90" width="120" height="90" fill="none" aria-hidden="true">
      <g filter="url(#wf-shadow-main)">
        <rect x="14" y="14" width="92" height="62" rx="10" fill="var(--wf-surface)" stroke="var(--wf-line)" stroke-width="1"/>
      </g>
      <rect x="20" y="21" width="22" height="48" rx="6" fill="var(--wf-slot)"/>
      <rect x="24" y="27" width="14" height="4" rx="2" fill="var(--wf-title)"/>
      <rect x="24" y="35" width="12" height="3.5" rx="1.75" fill="var(--wf-bar)"/>
      <rect x="24" y="42" width="14" height="3.5" rx="1.75" fill="var(--wf-bar)"/>
      <rect x="24" y="49" width="10" height="3.5" rx="1.75" fill="var(--wf-bar)"/>
      <rect x="47" y="21" width="53" height="10" rx="4" fill="var(--wf-slot)"/>
      <rect x="51" y="24.5" width="24" height="3.5" rx="1.75" fill="var(--wf-title)"/>
      <rect x="47" y="35" width="53" height="34" rx="6" fill="var(--wf-slot)"/>
      <circle cx="73.5" cy="52" r="9" stroke="var(--wf-accent)" stroke-width="1.6" stroke-dasharray="3 2.5"/>
      <circle cx="88" cy="60" r="6.5" fill="var(--wf-accent)"/>
      <path d="M85.5 60h5M88 57.5v5" stroke="#ffffff" stroke-width="1.5" stroke-linecap="round"/>
      <defs>
        <filter id="wf-shadow-main" x="10" y="12" width="100" height="70" filterUnits="userSpaceOnUse">
          <feOffset dy="2"/>
          <feGaussianBlur stdDeviation="2"/>
          <feColorMatrix values="0 0 0 0 0  0 0 0 0 0  0 0 0 0 0  0 0 0 0.06 0"/>
          <feBlend in="SourceGraphic"/>
        </filter>
      </defs>
    </svg>
  `;
}

export function renderNoResultsSvg() {
  return `
    <svg class="empty-wireframe is-compact" viewBox="0 0 80 60" width="80" height="60" fill="none" aria-hidden="true">
      <rect x="14" y="12" width="52" height="36" rx="8" fill="var(--wf-surface)" stroke="var(--wf-line)" stroke-width="1"/>
      <rect x="22" y="21" width="20" height="4" rx="2" fill="var(--wf-title)"/>
      <rect x="22" y="29" width="32" height="3.5" rx="1.75" fill="var(--wf-bar)"/>
      <rect x="22" y="36" width="24" height="3.5" rx="1.75" fill="var(--wf-bar)"/>
      <circle cx="54" cy="36" r="7.5" fill="var(--wf-surface)" stroke="var(--wf-title)" stroke-width="1.5"/>
      <path d="M59.5 41.5L64 46" stroke="var(--wf-title)" stroke-width="1.6" stroke-linecap="round"/>
    </svg>
  `;
}

export function renderFeedbackEmptyIcon() {
  return `
    <svg class="empty-duotone" viewBox="0 0 40 40" width="36" height="36" fill="none" aria-hidden="true">
      <rect x="6" y="8" width="28" height="21" rx="6" fill="var(--wf-accent-soft)" stroke="var(--wf-accent)" stroke-width="1.5"/>
      <path d="M13 29l-2 5 6-5" fill="var(--wf-accent-soft)" stroke="var(--wf-accent)" stroke-width="1.5" stroke-linejoin="round"/>
      <path d="M13 16h14M13 21.5h9" stroke="var(--wf-accent)" stroke-width="1.5" stroke-linecap="round"/>
    </svg>
  `;
}
