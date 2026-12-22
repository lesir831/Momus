// Resources/web/dom-inspector.js
// Zero-dependency DOM intelligence engine for Momus Web Annotation:
// - Smart element normalization (SVG sub-primitives -> <svg>, ancestor stepping)
// - Grep-friendly, unique CSS Selector + concise DOM path + compact XPath
// - Framework component tree & source file:line detection (React 17/18/19 Fiber, Vue 2/3, Svelte, Astro/dev attrs)
// - High-signal, zero-noise computed style extraction (hex colors, non-default layout/typography/surface)
// - W3C TextQuoteSelector + TextPositionSelector extraction for webpage text highlights
// - Area marquee element discovery & resilient element re-anchoring across renders

const SVG_PRIMITIVE_TAGS = new Set([
  'path',
  'circle',
  'rect',
  'ellipse',
  'line',
  'polyline',
  'polygon',
  'use',
  'g',
  'defs',
  'clippath',
  'lineargradient',
  'radialgradient',
  'stop',
  'tspan',
]);

const SKIP_CLASS_PREFIXES = ['hover:', 'focus:', 'active:', 'dark:', 'sm:', 'md:', 'lg:', 'xl:', '2xl:', 'group-'];
const DYNAMIC_CLASS_SET = new Set([
  'active',
  'is-active',
  'is-open',
  'is-hover',
  'is-focused',
  'focused',
  'selected',
  'hover',
  'open',
  'show',
  'visible',
  'ng-valid',
  'ng-invalid',
  'ng-touched',
  'ng-untouched',
  'ng-dirty',
  'ng-pristine',
]);

const REACT_INTERNAL_NAMES = new Set([
  'Fragment',
  'Suspense',
  'StrictMode',
  'Profiler',
  'Provider',
  'Consumer',
  'Context',
  'ContextProvider',
  'ContextConsumer',
  'InnerLayoutRouter',
  'OuterLayoutRouter',
  'RenderFromTemplateContext',
  'ScrollAndFocusHandler',
  'InnerScrollAndFocusHandler',
  'RedirectErrorBoundary',
  'RedirectBoundary',
  'NotFoundErrorBoundary',
  'NotFoundBoundary',
  'LoadingBoundary',
  'ErrorBoundary',
  'ErrorBoundaryHandler',
  'ClientPageRoot',
  'ServerRoot',
  'AppRouter',
  'Router',
  'HotReload',
  'Root',
  'Anonymous',
  '_c',
]);

const TEST_ID_ATTRS = ['data-testid', 'data-test', 'data-cy', 'data-qa', 'data-test-id'];
const KEY_ATTRS = [
  'data-testid',
  'data-slot',
  'role',
  'aria-label',
  'name',
  'type',
  'placeholder',
  'href',
  'src',
  'alt',
  'title',
  'aria-expanded',
  'aria-selected',
];

const LANDMARK_TAGS = new Set(['main', 'header', 'nav', 'aside', 'footer', 'dialog', 'form', 'section', 'article']);

function escapeCssIdent(str) {
  if (typeof CSS !== 'undefined' && typeof CSS.escape === 'function') {
    return CSS.escape(str);
  }
  return String(str).replace(/([!"#$%&'()*+,./:;<=>?@[\\\]^`{|}~\s])/g, '\\$1');
}

function escapeAttrValue(val) {
  return String(val).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function isElementNode(node) {
  return Boolean(node && node.nodeType === 1 && typeof node.tagName === 'string');
}

export function getElementClasses(el) {
  if (!isElementNode(el)) return [];
  if (el.classList && typeof el.classList.length === 'number') {
    return Array.from(el.classList);
  }
  const raw = el.getAttribute('class') || '';
  return raw.trim().split(/\s+/).filter(Boolean);
}

function isStableId(id) {
  if (!id || id.length > 64) return false;
  if (/^:r[0-9a-z]+:$/i.test(id)) return false;
  if (/^(radix|headlessui|react-aria|mui|chakra|ant|el-id|v-|ember|svelte|reach|downshift|tippy)-/i.test(id)) {
    return false;
  }
  if (/^[0-9]+$/.test(id)) return false;
  if (/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}/i.test(id)) return false;
  if (/^[a-z0-9_-]*[0-9a-f]{10,}$/i.test(id)) return false;
  return true;
}

function isTailwindUtilityLike(cls) {
  if (!cls) return true;
  if (cls.includes(':') || cls.includes('[') || cls.includes('/')) return true;
  if (/^(p|px|py|pt|pr|pb|pl|m|mx|my|mt|mr|mb|ml|w|h|min-w|max-w|min-h|max-h|gap|space-x|space-y|top|right|bottom|left|inset|z)-/.test(cls)) {
    return true;
  }
  if (/^(flex|grid|block|inline|hidden|relative|absolute|fixed|sticky|items-|justify-|content-|self-|col-|row-|text-|font-|leading-|tracking-|bg-|border|rounded|shadow|opacity-|transition|duration-|ease-|cursor-|overflow-|select-|pointer-events-)/.test(cls)) {
    return true;
  }
  return false;
}

function isCssModuleHash(cls) {
  // e.g. Button_root__x9a2K or styles_card_a1b2c3
  return /__[A-Za-z0-9_-]{4,}$/.test(cls) || /^[A-Za-z]+_[A-Za-z0-9-]+_[a-f0-9]{5,}$/.test(cls);
}

function pickSemanticClasses(el, limit = 2) {
  const all = getElementClasses(el).filter((cls) => {
    if (!cls || cls.length > 48) return false;
    if (DYNAMIC_CLASS_SET.has(cls)) return false;
    if (SKIP_CLASS_PREFIXES.some((p) => cls.startsWith(p))) return false;
    if (cls.startsWith('momus-')) return false;
    return true;
  });

  const semantic = [];
  const hashed = [];
  const utilities = [];

  for (const cls of all) {
    if (isCssModuleHash(cls)) hashed.push(cls);
    else if (isTailwindUtilityLike(cls)) utilities.push(cls);
    else semantic.push(cls);
  }

  if (semantic.length > 0) return semantic.slice(0, limit);
  if (hashed.length > 0) return hashed.slice(0, 1);
  return utilities.slice(0, Math.min(1, limit));
}

function trimCollapse(str, maxLen = 80) {
  const cleaned = String(str || '').replace(/\s+/g, ' ').trim();
  if (!cleaned) return '';
  if (cleaned.length <= maxLen) return cleaned;
  return `${cleaned.slice(0, maxLen - 1)}…`;
}

/**
 * Normalizes click targets so clicking inside an SVG icon snaps cleanly to <svg>
 * instead of an internal <path> primitive.
 */
export function resolveBestElement(rawEl) {
  if (!isElementNode(rawEl)) return null;
  let el = rawEl;
  const tag = el.tagName.toLowerCase();
  if (SVG_PRIMITIVE_TAGS.has(tag)) {
    const svg = el.closest('svg');
    if (svg) el = svg;
  }
  return el;
}

/**
 * Returns compact ancestor chain from root-most context down to `el` (for interactive breadcrumbs).
 */
export function getElementAncestors(el, maxItems = 6) {
  if (!isElementNode(el)) return [];
  const chain = [];
  let cur = el;
  while (isElementNode(cur) && chain.length < maxItems + 2) {
    const tag = cur.tagName.toLowerCase();
    if (tag === 'html') break;
    chain.push({
      el: cur,
      label: buildShortChipLabel(cur),
    });
    if (tag === 'body') break;
    cur = cur.parentElement;
  }
  return chain.reverse().slice(-maxItems);
}

export function buildShortChipLabel(el) {
  if (!isElementNode(el)) return 'element';
  const tag = el.tagName.toLowerCase();
  const id = el.getAttribute('id');
  if (id && isStableId(id)) return `${tag}#${id}`;
  const testId = TEST_ID_ATTRS.map((a) => el.getAttribute(a)).find(Boolean);
  if (testId) return `${tag}[${testId}]`;
  const classes = pickSemanticClasses(el, 1);
  if (classes.length > 0) return `${tag}.${classes[0]}`;
  return tag;
}

/**
 * Generates a readable human + AI display name, e.g.:
 * `button.primary "立即支付"`, `input[name="email"]`, `h2 "定价方案"`.
 */
export function buildReadableElementName(el) {
  if (!isElementNode(el)) return '页面元素';
  const tag = el.tagName.toLowerCase();
  const id = el.getAttribute('id');
  const classes = pickSemanticClasses(el, 2);

  let base = tag;
  if (id && isStableId(id)) {
    base = `${tag}#${id}`;
  } else if (classes.length > 0) {
    base = `${tag}.${classes.join('.')}`;
  } else {
    const nameAttr = el.getAttribute('name');
    const roleAttr = el.getAttribute('role');
    if (nameAttr) base = `${tag}[name="${nameAttr}"]`;
    else if (roleAttr) base = `${tag}[role="${roleAttr}"]`;
  }

  if (tag === 'input' || tag === 'textarea' || tag === 'select') {
    const ph = el.getAttribute('placeholder') || el.getAttribute('aria-label') || el.getAttribute('name');
    if (ph) return `${base} (${trimCollapse(ph, 28)})`;
    return base;
  }
  if (tag === 'img') {
    const alt = el.getAttribute('alt');
    return alt ? `${base} [alt="${trimCollapse(alt, 28)}"]` : base;
  }

  const aria = el.getAttribute('aria-label');
  const directText = trimCollapse(el.innerText || el.textContent || '', 34);
  const labelText = aria && (!directText || directText.length > 34) ? trimCollapse(aria, 30) : directText;
  if (labelText && !['body', 'main', 'section', 'article', 'div', 'ul', 'ol', 'table'].includes(tag)) {
    return `${base} "${labelText}"`;
  }
  if (labelText && labelText.length <= 24) {
    return `${base} "${labelText}"`;
  }
  return base;
}

function isUniqueSelector(doc, selector) {
  if (!doc || !selector) return false;
  try {
    return doc.querySelectorAll(selector).length === 1;
  } catch {
    return false;
  }
}

function buildElementSegment(el, { includeNth = false } = {}) {
  const tag = el.tagName.toLowerCase();
  for (const attr of TEST_ID_ATTRS) {
    const val = el.getAttribute(attr);
    if (val) return `[${attr}="${escapeAttrValue(val)}"]`;
  }
  const id = el.getAttribute('id');
  if (id && isStableId(id)) {
    return `#${escapeCssIdent(id)}`;
  }

  let seg = tag;
  const classes = pickSemanticClasses(el, 2);
  if (classes.length > 0) {
    seg += classes.map((c) => `.${escapeCssIdent(c)}`).join('');
  } else if (tag === 'input' || tag === 'button' || tag === 'a') {
    const name = el.getAttribute('name');
    const aria = el.getAttribute('aria-label');
    if (name && name.length <= 32) seg += `[name="${escapeAttrValue(name)}"]`;
    else if (aria && aria.length <= 36) seg += `[aria-label="${escapeAttrValue(aria)}"]`;
  }

  if (includeNth && el.parentElement) {
    const siblings = Array.from(el.parentElement.children).filter(
      (sib) => sib.tagName === el.tagName
    );
    if (siblings.length > 1) {
      const idx = siblings.indexOf(el) + 1;
      if (idx > 0) seg += `:nth-of-type(${idx})`;
    }
  }
  return seg;
}

/**
 * Generates a clean, grep-friendly, verified-unique CSS selector for `el`.
 */
export function buildUniqueCssSelector(el, doc) {
  if (!isElementNode(el)) return '';
  const rootDoc = doc || el.ownerDocument;
  const tag = el.tagName.toLowerCase();
  if (tag === 'html' || tag === 'body') return tag;

  // 1. Direct unique testid or stable ID
  for (const attr of TEST_ID_ATTRS) {
    const val = el.getAttribute(attr);
    if (val) {
      const cand = `[${attr}="${escapeAttrValue(val)}"]`;
      if (isUniqueSelector(rootDoc, cand)) return cand;
    }
  }
  const id = el.getAttribute('id');
  if (id && isStableId(id)) {
    const cand = `#${escapeCssIdent(id)}`;
    if (isUniqueSelector(rootDoc, cand)) return cand;
  }

  // 2. Semantic self segment alone (if unique)
  const selfPlain = buildElementSegment(el, { includeNth: false });
  if (selfPlain !== tag && isUniqueSelector(rootDoc, selfPlain)) {
    return selfPlain;
  }

  // 3. Walk ancestors until unique (prefer concise path)
  const parts = [];
  let cur = el;
  let depth = 0;
  while (isElementNode(cur) && depth < 7) {
    const curTag = cur.tagName.toLowerCase();
    if (curTag === 'html') break;

    // First try without :nth-of-type
    const plainSeg = buildElementSegment(cur, { includeNth: false });
    parts.unshift(plainSeg);
    const candidatePlain = parts.join(' > ');
    if (isUniqueSelector(rootDoc, candidatePlain)) {
      return candidatePlain;
    }

    // Try with :nth-of-type on current segment
    const nthSeg = buildElementSegment(cur, { includeNth: true });
    if (nthSeg !== plainSeg) {
      parts[0] = nthSeg;
      const candidateNth = parts.join(' > ');
      if (isUniqueSelector(rootDoc, candidateNth)) {
        return candidateNth;
      }
    }

    // Stop if we hit a unique anchor ID/testid
    if (plainSeg.startsWith('#') || plainSeg.startsWith('[data-test')) {
      break;
    }
    if (curTag === 'body') break;
    cur = cur.parentElement;
    depth += 1;
  }

  return parts.join(' > ');
}

/**
 * Generates a concise 4-5 level human-readable DOM path (e.g. `main > .pricing > .card:nth-of-type(2) > button.cta`).
 */
export function buildConciseDomPath(el, maxLevels = 5) {
  if (!isElementNode(el)) return '';
  const parts = [];
  let cur = el;
  while (isElementNode(cur) && parts.length < maxLevels) {
    const tag = cur.tagName.toLowerCase();
    if (tag === 'html') break;
    const isSelf = parts.length === 0;
    const seg = buildElementSegment(cur, { includeNth: parts.length < 2 });
    parts.unshift(seg);
    if (!isSelf && (seg.startsWith('#') || seg.startsWith('[data-test') || LANDMARK_TAGS.has(tag) || tag === 'body')) {
      break;
    }
    cur = cur.parentElement;
  }
  return parts.join(' > ');
}

/**
 * Generates a compact XPath anchored at the nearest stable ID/testid when available.
 */
export function buildCompactXPath(el) {
  if (!isElementNode(el)) return '';
  const parts = [];
  let cur = el;
  let guard = 0;
  while (isElementNode(cur) && guard < 12) {
    const tag = cur.tagName.toLowerCase();
    const testId = cur.getAttribute('data-testid');
    if (testId) {
      parts.unshift(`//*[@data-testid="${escapeAttrValue(testId)}"]`);
      return parts.join('/');
    }
    const id = cur.getAttribute('id');
    if (id && isStableId(id)) {
      parts.unshift(`//*[@id="${escapeAttrValue(id)}"]`);
      return parts.join('/');
    }
    let idx = 1;
    let sib = cur.previousElementSibling;
    while (sib) {
      if (sib.tagName === cur.tagName) idx += 1;
      sib = sib.previousElementSibling;
    }
    const hasSameTagSib =
      idx > 1 ||
      (() => {
        let next = cur.nextElementSibling;
        while (next) {
          if (next.tagName === cur.tagName) return true;
          next = next.nextElementSibling;
        }
        return false;
      })();
    parts.unshift(hasSameTagSib ? `${tag}[${idx}]` : tag);
    if (tag === 'body' || tag === 'html') break;
    cur = cur.parentElement;
    guard += 1;
  }
  return `//${parts.join('/')}`;
}

function cleanSourcePath(rawPath) {
  if (!rawPath) return null;
  let p = String(rawPath).trim();
  // Strip webpack/vite/http URL prefixes cleanly
  p = p.replace(/^webpack-internal:\/\/\/(\([^)]+\)\/)?/, '');
  p = p.replace(/^https?:\/\/[^/]+(\/p\/[^/]+)?\/(@fs\/)?/, '');
  p = p.replace(/\?.*$/, '');
  // Shorten absolute macOS paths to project-relative if containing /src/, /app/, /components/, /pages/
  const marker = p.match(/\/(src|app|pages|components|views|routes|lib|packages|Resources)\/.+$/);
  if (marker) {
    p = marker[0].slice(1);
  }
  return p || null;
}

function parseSourceFromStack(stackText) {
  if (!stackText || typeof stackText !== 'string') return null;
  const lines = stackText.split('\n');
  for (const line of lines) {
    if (line.includes('node_modules') || line.includes('react-dom') || line.includes('chunk-')) continue;
    const match = line.match(/\(?((?:https?:\/\/|\/|[A-Za-z]:\\|src\/|app\/)[^():\s]+):(\d+):(\d+)\)?/);
    if (match) {
      const cleaned = cleanSourcePath(match[1]);
      if (cleaned && !cleaned.endsWith('.min.js')) {
        return {
          sourceFile: cleaned,
          sourceLine: Number(match[2]) || null,
          sourceColumn: Number(match[3]) || null,
        };
      }
    }
  }
  return null;
}

function getReactFiberName(fiber) {
  if (!fiber || !fiber.type) return null;
  const t = fiber.type;
  if (typeof t === 'string') return null;
  if (typeof t === 'function') {
    return t.displayName || t.name || null;
  }
  if (typeof t === 'object') {
    if (t.displayName) return t.displayName;
    if (t.render && (t.render.displayName || t.render.name)) {
      return t.render.displayName || t.render.name;
    }
    if (t.type && (t.type.displayName || t.type.name)) {
      return t.type.displayName || t.type.name;
    }
  }
  return null;
}

/**
 * Extracts framework component stack & source file:line from React (17/18/19), Vue (2/3), Svelte, or dev attributes.
 */
export function extractFrameworkInfo(el) {
  if (!isElementNode(el)) return { componentStack: [], sourceFile: null, sourceLine: null, sourceColumn: null };

  const stack = [];
  let sourceFile = null;
  let sourceLine = null;
  let sourceColumn = null;

  // 1. Check React Fiber on el or nearest ancestor
  try {
    let curEl = el;
    let fiber = null;
    for (let i = 0; i < 4 && isElementNode(curEl) && !fiber; i += 1) {
      const keys = Object.keys(curEl);
      const fiberKey = keys.find(
        (k) => k.startsWith('__reactFiber$') || k.startsWith('__reactInternalInstance$')
      );
      if (fiberKey) {
        fiber = curEl[fiberKey];
      }
      curEl = curEl.parentElement;
    }

    if (fiber) {
      let node = fiber;
      let steps = 0;
      while (node && steps < 40) {
        if (!sourceFile) {
          const dbg = node._debugSource || node.alternate?._debugSource;
          if (dbg && dbg.fileName) {
            sourceFile = cleanSourcePath(dbg.fileName);
            sourceLine = typeof dbg.lineNumber === 'number' ? dbg.lineNumber : null;
            sourceColumn = typeof dbg.columnNumber === 'number' ? dbg.columnNumber : null;
          } else if (node._debugStack && typeof node._debugStack.stack === 'string') {
            const parsed = parseSourceFromStack(node._debugStack.stack);
            if (parsed) {
              sourceFile = parsed.sourceFile;
              sourceLine = parsed.sourceLine;
              sourceColumn = parsed.sourceColumn;
            }
          }
        }
        const name = getReactFiberName(node);
        if (name && !REACT_INTERNAL_NAMES.has(name) && !name.startsWith('_') && stack[stack.length - 1] !== name) {
          stack.push(name);
        }
        node = node.return;
        steps += 1;
      }
      if (stack.length > 0) {
        return {
          componentStack: stack.reverse().slice(-6),
          sourceFile,
          sourceLine,
          sourceColumn,
        };
      }
    }
  } catch {
    // ignore React fiber inspection errors
  }

  // 2. Check Vue 3 / Vue 2
  try {
    let cur = el;
    let vueInst = null;
    for (let i = 0; i < 6 && isElementNode(cur) && !vueInst; i += 1) {
      vueInst = cur.__vueParentComponent || cur.__vue__ || null;
      cur = cur.parentElement;
    }
    if (vueInst) {
      let comp = vueInst;
      let steps = 0;
      while (comp && steps < 16) {
        const type = comp.type || comp.$options || {};
        const name = type.name || type.__name || null;
        if (!sourceFile && type.__file) {
          sourceFile = cleanSourcePath(type.__file);
        }
        if (name && stack[stack.length - 1] !== name) {
          stack.push(name);
        }
        comp = comp.parent || comp.$parent || null;
        steps += 1;
      }
      if (stack.length > 0 || sourceFile) {
        return {
          componentStack: stack.reverse().slice(-6),
          sourceFile,
          sourceLine,
          sourceColumn,
        };
      }
    }
  } catch {
    // ignore Vue inspection errors
  }

  // 3. Check Svelte __svelte_meta
  try {
    let cur = el;
    for (let i = 0; i < 5 && isElementNode(cur); i += 1) {
      if (cur.__svelte_meta?.loc?.file) {
        sourceFile = cleanSourcePath(cur.__svelte_meta.loc.file);
        sourceLine = typeof cur.__svelte_meta.loc.line === 'number' ? cur.__svelte_meta.loc.line + 1 : null;
        sourceColumn = typeof cur.__svelte_meta.loc.char === 'number' ? cur.__svelte_meta.loc.char + 1 : null;
        break;
      }
      cur = cur.parentElement;
    }
  } catch {
    // ignore
  }

  // 4. Universal dev attributes (Astro, Vite inspector, custom data-source / data-component)
  let cur = el;
  for (let i = 0; i < 6 && isElementNode(cur); i += 1) {
    const compAttr = cur.getAttribute('data-component') || cur.getAttribute('data-slot');
    if (compAttr && !stack.includes(compAttr)) stack.push(compAttr);
    if (!sourceFile) {
      const rawLoc =
        cur.getAttribute('data-source') ||
        cur.getAttribute('data-loc') ||
        cur.getAttribute('data-v-inspector') ||
        cur.getAttribute('data-astro-source-file');
      if (rawLoc) {
        const parts = rawLoc.split(':');
        sourceFile = cleanSourcePath(parts[0]);
        if (parts[1] && /^\d+$/.test(parts[1])) sourceLine = Number(parts[1]);
        if (parts[2] && /^\d+$/.test(parts[2])) sourceColumn = Number(parts[2]);
        const astroLoc = cur.getAttribute('data-astro-source-loc');
        if (!sourceLine && astroLoc) {
          const [l, c] = astroLoc.split(':');
          if (/^\d+$/.test(l)) sourceLine = Number(l);
          if (c && /^\d+$/.test(c)) sourceColumn = Number(c);
        }
      }
    }
    cur = cur.parentElement;
  }

  return {
    componentStack: stack.reverse().slice(-6),
    sourceFile,
    sourceLine,
    sourceColumn,
  };
}

function rgbToHexIfOpaque(val) {
  if (!val) return val;
  const m = val.match(/^rgba?\(\s*(\d+),\s*(\d+),\s*(\d+)(?:,\s*([\d.]+))?\s*\)$/);
  if (!m) return val;
  const r = Number(m[1]);
  const g = Number(m[2]);
  const b = Number(m[3]);
  const a = m[4] !== undefined ? Number(m[4]) : 1;
  if (a === 0) return 'transparent';
  if (a < 0.999) return `rgba(${r}, ${g}, ${b}, ${Number(a.toFixed(2))})`;
  const hex = (n) => n.toString(16).padStart(2, '0');
  return `#${hex(r)}${hex(g)}${hex(b)}`;
}

function isZeroBox(val) {
  if (!val) return true;
  return /^(0px\s*)+$/.test(val.trim());
}

/**
 * Extracts high-signal, non-default computed styles so AI agents see exact layout/typography/colors without bloat.
 */
export function extractKeyComputedStyles(el, win) {
  if (!isElementNode(el) || !win) return {};
  const out = {};
  try {
    const cs = win.getComputedStyle(el);
    const display = cs.display;
    if (display && !['block', 'inline'].includes(display)) {
      out.display = display;
    }
    if (cs.position && cs.position !== 'static') {
      out.position = cs.position;
    }
    if (display.includes('flex') || display.includes('grid')) {
      if (display.includes('flex') && cs.flexDirection && cs.flexDirection !== 'row') {
        out['flex-direction'] = cs.flexDirection;
      }
      if (cs.justifyContent && cs.justifyContent !== 'normal' && cs.justifyContent !== 'flex-start') {
        out['justify-content'] = cs.justifyContent;
      }
      if (cs.alignItems && cs.alignItems !== 'normal' && cs.alignItems !== 'stretch') {
        out['align-items'] = cs.alignItems;
      }
      if (cs.gap && cs.gap !== 'normal' && !isZeroBox(cs.gap)) {
        out.gap = cs.gap;
      }
    }
    if (!isZeroBox(cs.padding)) out.padding = cs.padding;
    if (!isZeroBox(cs.margin)) out.margin = cs.margin;

    const hasText = Boolean(trimCollapse(el.textContent || '', 4));
    if (hasText) {
      if (cs.fontSize) out['font-size'] = cs.fontSize;
      if (cs.fontWeight && cs.fontWeight !== '400' && cs.fontWeight !== 'normal') {
        out['font-weight'] = cs.fontWeight;
      }
      if (cs.lineHeight && cs.lineHeight !== 'normal') {
        out['line-height'] = cs.lineHeight;
      }
      if (cs.textAlign && !['start', 'left'].includes(cs.textAlign)) {
        out['text-align'] = cs.textAlign;
      }
      const color = rgbToHexIfOpaque(cs.color);
      if (color) out.color = color;
    }

    const bg = rgbToHexIfOpaque(cs.backgroundColor);
    if (bg && bg !== 'transparent') {
      out['background-color'] = bg;
    }
    if (cs.borderTopWidth && cs.borderTopWidth !== '0px' && cs.borderTopStyle !== 'none') {
      const bc = rgbToHexIfOpaque(cs.borderTopColor);
      out.border = `${cs.borderTopWidth} ${cs.borderTopStyle} ${bc}`;
    }
    if (cs.borderRadius && !isZeroBox(cs.borderRadius)) {
      out['border-radius'] = cs.borderRadius;
    }
    if (cs.opacity && cs.opacity !== '1') {
      out.opacity = cs.opacity;
    }
    if (cs.zIndex && cs.zIndex !== 'auto') {
      out['z-index'] = cs.zIndex;
    }
  } catch {
    // ignore style inspection errors
  }
  return out;
}

export function extractKeyAttributes(el) {
  if (!isElementNode(el)) return {};
  const attrs = {};
  for (const name of KEY_ATTRS) {
    const val = el.getAttribute(name);
    if (val !== null && val.trim() !== '') {
      attrs[name] = trimCollapse(val, 80);
    }
  }
  return attrs;
}

export function buildOuterHtmlSnippet(el) {
  if (!isElementNode(el)) return '';
  const tag = el.tagName.toLowerCase();
  const attrParts = [];
  const id = el.getAttribute('id');
  if (id && isStableId(id)) attrParts.push(`id="${id}"`);
  const cls = getElementClasses(el).slice(0, 4).join(' ');
  if (cls) attrParts.push(`class="${trimCollapse(cls, 56)}"`);
  for (const name of ['data-testid', 'type', 'name', 'role', 'aria-label', 'href']) {
    const v = el.getAttribute(name);
    if (v) attrParts.push(`${name}="${trimCollapse(v, 42)}"`);
  }
  const openTag = `<${tag}${attrParts.length ? ` ${attrParts.join(' ')}` : ''}>`;
  if (['input', 'img', 'br', 'hr'].includes(tag)) return openTag;
  const text = trimCollapse(el.innerText || el.textContent || '', 64);
  if (!text) return `${openTag}</${tag}>`;
  const combined = `${openTag}${text}</${tag}>`;
  return combined.length <= 190 ? combined : `${combined.slice(0, 189)}…`;
}

/**
 * Extracts W3C TextQuoteSelector + TextPositionSelector from a DOM Range relative to `rootEl`.
 */
export function extractTextQuoteFromRange(range, rootEl) {
  if (!range || !rootEl) return null;
  const quote = String(range.toString() || '').trim();
  if (!quote) return null;

  const doc = rootEl.ownerDocument || document;
  let startOffset = null;
  let endOffset = null;
  let prefix = '';
  let suffix = '';

  try {
    const fullText = rootEl.textContent || '';
    const preRange = doc.createRange();
    preRange.selectNodeContents(rootEl);
    preRange.setEnd(range.startContainer, range.startOffset);
    const rawStart = preRange.toString().length;
    const rawSelection = range.toString();
    const leadTrim = rawSelection.length - rawSelection.trimStart().length;
    startOffset = rawStart + leadTrim;
    endOffset = startOffset + quote.length;

    prefix = fullText.slice(Math.max(0, startOffset - 36), startOffset).replace(/\s+/g, ' ');
    suffix = fullText.slice(endOffset, Math.min(fullText.length, endOffset + 36)).replace(/\s+/g, ' ');
  } catch {
    // fallback if range boundaries cannot be measured against root
  }

  return {
    quote,
    prefix: prefix || undefined,
    suffix: suffix || undefined,
    startOffset,
    endOffset,
  };
}

/**
 * Discovers key visible semantic elements intersecting a dragged viewport rectangle.
 */
export function findElementsInArea(doc, rectInViewport, maxCount = 6) {
  if (!doc || !rectInViewport) return [];
  const win = doc.defaultView;
  const { left, top, right, bottom } = rectInViewport;
  const areaW = Math.max(1, right - left);
  const areaH = Math.max(1, bottom - top);
  const vpArea = Math.max(1, (win?.innerWidth || 1280) * (win?.innerHeight || 720));

  const selector =
    'button, a, input, textarea, select, img, h1, h2, h3, h4, p, li, label, [role], [data-testid], article, section, nav, header, footer, table, .card';
  const candidates = Array.from(doc.querySelectorAll(selector));
  const matched = [];
  const seenSelectors = new Set();

  for (const rawEl of candidates) {
    if (!isElementNode(rawEl)) continue;
    const r = rawEl.getBoundingClientRect();
    if (r.width < 4 || r.height < 4) continue;
    if (r.right < left || r.left > right || r.bottom < top || r.top > bottom) continue;
    // Skip giant page wrappers
    if (r.width * r.height > vpArea * 0.72) continue;

    const ix = Math.max(0, Math.min(r.right, right) - Math.max(r.left, left));
    const iy = Math.max(0, Math.min(r.bottom, bottom) - Math.max(r.top, top));
    const overlap = ix * iy;
    const elArea = r.width * r.height;
    if (overlap / Math.min(elArea, areaW * areaH) < 0.2) continue;

    const cssSel = buildUniqueCssSelector(rawEl, doc);
    if (!cssSel || seenSelectors.has(cssSel)) continue;
    seenSelectors.add(cssSel);

    matched.push({
      el: rawEl,
      top: r.top,
      left: r.left,
      area: elArea,
      label: buildReadableElementName(rawEl),
      cssSelector: cssSel,
    });
  }

  // Prefer more specific (smaller) elements when nested, then reading order
  matched.sort((a, b) => a.top - b.top || a.left - b.left || a.area - b.area);
  return matched.slice(0, maxCount);
}

/**
 * Extracts box-model metrics (margin/padding/border) in px for DevTools-grade hover visualization.
 */
export function getElementBoxModel(el, win) {
  if (!isElementNode(el) || !win) return null;
  try {
    const rect = el.getBoundingClientRect();
    const cs = win.getComputedStyle(el);
    const px = (v) => Math.max(0, parseFloat(v) || 0);
    return {
      rect,
      margin: {
        top: px(cs.marginTop),
        right: px(cs.marginRight),
        bottom: px(cs.marginBottom),
        left: px(cs.marginLeft),
      },
      padding: {
        top: px(cs.paddingTop),
        right: px(cs.paddingRight),
        bottom: px(cs.paddingBottom),
        left: px(cs.paddingLeft),
      },
    };
  } catch {
    return null;
  }
}

/**
 * Builds the complete structured AnnotationElementTarget + normalized viewport coordinates for an element.
 */
export function extractElementPayload(el, win, { pagePath = '/', viewportLabel = '' } = {}) {
  const doc = el?.ownerDocument || win?.document;
  if (!isElementNode(el) || !doc || !win) return null;

  const rect = el.getBoundingClientRect();
  const vw = Math.max(1, win.innerWidth || doc.documentElement?.clientWidth || 1);
  const vh = Math.max(1, win.innerHeight || doc.documentElement?.clientHeight || 1);

  const cssSelector = buildUniqueCssSelector(el, doc);
  const domPath = buildConciseDomPath(el);
  const xpath = buildCompactXPath(el);
  const framework = extractFrameworkInfo(el);
  const computedStyles = extractKeyComputedStyles(el, win);
  const attributes = extractKeyAttributes(el);
  const classes = getElementClasses(el).filter((c) => !c.startsWith('momus-')).slice(0, 12);
  const idAttr = el.getAttribute('id');
  const textExcerpt = trimCollapse(el.innerText || el.textContent || '', 120);

  const clamp01 = (v) => Math.min(1, Math.max(0, Number(v.toFixed(4))));

  return {
    x: clamp01(rect.left / vw),
    y: clamp01(rect.top / vh),
    width: clamp01(rect.width / vw),
    height: clamp01(rect.height / vh),
    element: {
      tagName: el.tagName.toLowerCase(),
      displayName: buildReadableElementName(el),
      cssSelector,
      domPath,
      xpath,
      idAttr: idAttr && isStableId(idAttr) ? idAttr : undefined,
      classes: classes.length > 0 ? classes : undefined,
      attributes: Object.keys(attributes).length > 0 ? attributes : undefined,
      textExcerpt: textExcerpt || undefined,
      outerHtmlSnippet: buildOuterHtmlSnippet(el),
      componentStack: framework.componentStack.length > 0 ? framework.componentStack : undefined,
      sourceFile: framework.sourceFile || undefined,
      sourceLine: framework.sourceLine || undefined,
      sourceColumn: framework.sourceColumn || undefined,
      computedStyles: Object.keys(computedStyles).length > 0 ? computedStyles : undefined,
      rectPx: [
        Math.round(rect.left),
        Math.round(rect.top),
        Math.round(rect.width),
        Math.round(rect.height),
      ],
      pagePath: pagePath || '/',
      viewport: viewportLabel ? `${vw}×${vh} (${viewportLabel})` : `${vw}×${vh}`,
    },
  };
}

/**
 * Resiliently re-locates a DOM element inside `doc` from a stored AnnotationElementTarget.
 */
export function locateElementByTarget(doc, target) {
  if (!doc || !target) return null;
  // 1. Exact CSS selector
  if (target.cssSelector) {
    try {
      const found = doc.querySelector(target.cssSelector);
      if (found) return found;
    } catch {
      // invalid selector fallback
    }
  }
  // 2. Concise DOM path
  if (target.domPath && target.domPath !== target.cssSelector) {
    try {
      const found = doc.querySelector(target.domPath);
      if (found) return found;
    } catch {
      // ignore
    }
  }
  // 3. data-testid or stable id
  const testId = target.attributes?.['data-testid'];
  if (testId) {
    try {
      const found = doc.querySelector(`[data-testid="${escapeAttrValue(testId)}"]`);
      if (found) return found;
    } catch {
      // ignore
    }
  }
  if (target.idAttr) {
    const found = doc.getElementById(target.idAttr);
    if (found) return found;
  }
  // 4. XPath fallback
  if (target.xpath && typeof doc.evaluate === 'function') {
    try {
      const res = doc.evaluate(target.xpath, doc, null, 9, null); // FIRST_ORDERED_NODE_TYPE
      if (isElementNode(res.singleNodeValue)) return res.singleNodeValue;
    } catch {
      // ignore
    }
  }
  // 5. Tag + text excerpt fuzzy match
  if (target.tagName && target.textExcerpt) {
    try {
      const needle = target.textExcerpt.slice(0, 48).toLowerCase();
      const els = doc.querySelectorAll(target.tagName);
      for (const el of els) {
        const txt = trimCollapse(el.innerText || el.textContent || '', 80).toLowerCase();
        if (txt && (txt === needle || txt.includes(needle))) {
          return el;
        }
      }
    } catch {
      // ignore
    }
  }
  return null;
}

/**
 * Walks shadow roots / composedPath to find the deepest hovered element at viewport (x, y).
 */
export function deepElementFromPoint(doc, x, y) {
  if (!doc || typeof doc.elementFromPoint !== 'function') return null;
  let el = doc.elementFromPoint(x, y);
  let guard = 0;
  while (el && el.shadowRoot && typeof el.shadowRoot.elementFromPoint === 'function' && guard < 8) {
    const inner = el.shadowRoot.elementFromPoint(x, y);
    if (!inner || inner === el) break;
    el = inner;
    guard += 1;
  }
  return el;
}
