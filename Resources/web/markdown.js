// Resources/web/markdown.js
// Zero-dependency, XSS-safe GitHub Flavored Markdown (GFM) renderer + DOM element snapshot helper.

import { escapeHtml } from './api.js';

function sanitizeUrl(rawUrl, allowDataImage = false) {
  const trimmed = String(rawUrl || '').trim();
  if (!trimmed) return '';
  // Strip whitespace/control chars used in protocol obfuscation
  const cleaned = trimmed.replace(/[\u0000-\u001F\u007F]/g, '');
  if (/^(https?:|mailto:|tel:)/i.test(cleaned)) {
    return cleaned;
  }
  if (/^(\/|#|\.\/|\.\.\/)/.test(cleaned)) {
    return cleaned;
  }
  if (allowDataImage && /^data:image\/(png|jpeg|jpg|gif|webp|svg\+xml);base64,/i.test(cleaned)) {
    return cleaned;
  }
  // Relative path without protocol colon
  if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(cleaned)) {
    return cleaned;
  }
  return '';
}

function renderInline(rawText) {
  // 1. Protect inline code spans first so contents are never parsed as markdown.
  const codeTokens = [];
  let text = String(rawText || '').replace(/`([^`\n]+)`/g, (_, code) => {
    const idx = codeTokens.length;
    codeTokens.push(`<code>${escapeHtml(code)}</code>`);
    return `\u0000CODE${idx}\u0000`;
  });

  // 2. Escape remaining raw HTML completely for XSS safety.
  text = escapeHtml(text);

  // 3. Images: ![alt](url "title")
  text = text.replace(/!\[([^\]]*)\]\(([^)\s]+)(?:\s+&quot;([^&]*)&quot;)?\)/g, (_, alt, url, title) => {
    const safe = sanitizeUrl(url, true);
    if (!safe) return escapeHtml(alt);
    const titleAttr = title ? ` title="${title}"` : '';
    return `<img src="${escapeHtml(safe)}" alt="${alt}"${titleAttr} loading="lazy">`;
  });

  // 4. Links: [label](url "title")
  text = text.replace(/\[([^\]]+)\]\(([^)\s]+)(?:\s+&quot;([^&]*)&quot;)?\)/g, (_, label, url, title) => {
    const safe = sanitizeUrl(url, false);
    if (!safe) return label;
    const titleAttr = title ? ` title="${title}"` : '';
    const external = /^https?:/i.test(safe) ? ' target="_blank" rel="noopener noreferrer"' : '';
    return `<a href="${escapeHtml(safe)}"${titleAttr}${external}>${label}</a>`;
  });

  // 5. Bare auto-links
  text = text.replace(/(^|[\s(>])(https?:\/\/[^\s<)]+)/g, (_, prefix, url) => {
    const cleanUrl = url.replace(/[.,;!?]+$/, '');
    const trailing = url.slice(cleanUrl.length);
    return `${prefix}<a href="${cleanUrl}" target="_blank" rel="noopener noreferrer">${cleanUrl}</a>${trailing}`;
  });

  // 6. Bold + Italic, Bold, Italic, Strikethrough
  text = text.replace(/\*\*\*([^\s*](?:.*?[^\s*])?)\*\*\*/g, '<strong><em>$1</em></strong>');
  text = text.replace(/\*\*([^\s*](?:.*?[^\s*])?)\*\*/g, '<strong>$1</strong>');
  text = text.replace(/(^|[^\w])__([^\s_](?:.*?[^\s_])?)__(?=[^\w]|$)/g, '$1<strong>$2</strong>');
  text = text.replace(/\*([^\s*](?:.*?[^\s*])?)\*/g, '<em>$1</em>');
  text = text.replace(/(^|[^\w])_([^\s_](?:.*?[^\s_])?)_(?=[^\w]|$)/g, '$1<em>$2</em>');
  text = text.replace(/~~([^~]+)~~/g, '<del>$1</del>');

  // 7. Restore protected inline code spans
  text = text.replace(/\u0000CODE(\d+)\u0000/g, (_, idx) => codeTokens[Number(idx)] || '');

  return text;
}

function splitTableRow(line) {
  let trimmed = line.trim();
  if (trimmed.startsWith('|')) trimmed = trimmed.slice(1);
  if (trimmed.endsWith('|')) trimmed = trimmed.slice(0, -1);
  const cells = [];
  let current = '';
  let escaped = false;
  for (let i = 0; i < trimmed.length; i += 1) {
    const ch = trimmed[i];
    if (escaped) {
      current += ch;
      escaped = false;
    } else if (ch === '\\') {
      escaped = true;
    } else if (ch === '|') {
      cells.push(current.trim());
      current = '';
    } else {
      current += ch;
    }
  }
  cells.push(current.trim());
  return cells;
}

function isTableSeparator(line) {
  if (!line || !line.includes('-')) return false;
  const cells = splitTableRow(line);
  if (cells.length === 0) return false;
  return cells.every((cell) => /^:?-{3,}:?$/.test(cell));
}

function parseTableAlignments(line) {
  return splitTableRow(line).map((cell) => {
    const left = cell.startsWith(':');
    const right = cell.endsWith(':');
    if (left && right) return 'center';
    if (right) return 'right';
    if (left) return 'left';
    return '';
  });
}

function isBlockStart(line, nextLine) {
  if (!line || !line.trim()) return true;
  if (/^\s*(`{3,}|~{3,})/.test(line)) return true;
  if (/^\s{0,3}#{1,6}\s+/.test(line)) return true;
  if (/^\s{0,3}([-*_])(?:\s*\1){2,}\s*$/.test(line)) return true;
  if (/^\s{0,3}>/.test(line)) return true;
  if (/^\s*[-*+]\s+/.test(line)) return true;
  if (/^\s*\d+\.\s+/.test(line)) return true;
  if (line.includes('|') && nextLine && isTableSeparator(nextLine)) return true;
  return false;
}

const ALERT_LABELS = {
  NOTE: { title: '说明', cls: 'md-alert-note' },
  TIP: { title: '提示', cls: 'md-alert-tip' },
  IMPORTANT: { title: '重要', cls: 'md-alert-important' },
  WARNING: { title: '注意', cls: 'md-alert-warning' },
  CAUTION: { title: '警告', cls: 'md-alert-caution' },
};

export function renderMarkdown(source) {
  const normalized = String(source || '').replace(/\r\n?/g, '\n');
  const lines = normalized.split('\n');
  const out = [];
  let i = 0;

  while (i < lines.length) {
    const line = lines[i];

    // Empty line
    if (!line.trim()) {
      i += 1;
      continue;
    }

    // Fenced code block
    const fenceMatch = line.match(/^\s*(`{3,}|~{3,})\s*([^\s`~]*)/);
    if (fenceMatch) {
      const fenceChar = fenceMatch[1][0];
      const fenceLen = fenceMatch[1].length;
      const lang = (fenceMatch[2] || '').trim();
      const codeLines = [];
      i += 1;
      const closeRe = new RegExp(`^\\s*${fenceChar}{${fenceLen},}\\s*$`);
      while (i < lines.length && !closeRe.test(lines[i])) {
        codeLines.push(lines[i]);
        i += 1;
      }
      if (i < lines.length) i += 1;
      const codeText = codeLines.join('\n');
      const langBadge = lang ? `<span class="md-code-lang">${escapeHtml(lang)}</span>` : '<span class="md-code-lang">text</span>';
      out.push(
        `<div class="md-code-block"><div class="md-code-header">${langBadge}<button type="button" class="md-code-copy" data-copy-code="1">复制</button></div><pre><code>${escapeHtml(codeText)}</code></pre></div>`
      );
      continue;
    }

    // ATX Heading
    const headingMatch = line.match(/^\s{0,3}(#{1,6})\s+(.+?)\s*#*\s*$/);
    if (headingMatch) {
      const level = headingMatch[1].length;
      out.push(`<h${level}>${renderInline(headingMatch[2])}</h${level}>`);
      i += 1;
      continue;
    }

    // Horizontal rule
    if (/^\s{0,3}([-*_])(?:\s*\1){2,}\s*$/.test(line)) {
      out.push('<hr>');
      i += 1;
      continue;
    }

    // GFM Table
    if (line.includes('|') && i + 1 < lines.length && isTableSeparator(lines[i + 1])) {
      const headers = splitTableRow(line);
      const aligns = parseTableAlignments(lines[i + 1]);
      i += 2;
      const rows = [];
      while (i < lines.length && lines[i].trim() && lines[i].includes('|')) {
        rows.push(splitTableRow(lines[i]));
        i += 1;
      }
      const theadCells = headers
        .map((h, idx) => {
          const align = aligns[idx] ? ` style="text-align:${aligns[idx]}"` : '';
          return `<th${align}>${renderInline(h)}</th>`;
        })
        .join('');
      const tbodyRows = rows
        .map((row) => {
          const tds = headers
            .map((_, idx) => {
              const align = aligns[idx] ? ` style="text-align:${aligns[idx]}"` : '';
              return `<td${align}>${renderInline(row[idx] || '')}</td>`;
            })
            .join('');
          return `<tr>${tds}</tr>`;
        })
        .join('');
      out.push(`<div class="md-table-wrap"><table><thead><tr>${theadCells}</tr></thead><tbody>${tbodyRows}</tbody></table></div>`);
      continue;
    }

    // Blockquote / GitHub Alert
    if (/^\s{0,3}>/.test(line)) {
      const quoteLines = [];
      while (i < lines.length && /^\s{0,3}>/.test(lines[i])) {
        quoteLines.push(lines[i].replace(/^\s{0,3}>\s?/, ''));
        i += 1;
      }
      const firstAlert = quoteLines[0]?.match(/^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*$/i);
      if (firstAlert) {
        const key = firstAlert[1].toUpperCase();
        const meta = ALERT_LABELS[key];
        const inner = renderMarkdown(quoteLines.slice(1).join('\n'));
        out.push(`<div class="md-alert ${meta.cls}"><div class="md-alert-title">${meta.title}</div>${inner}</div>`);
      } else {
        out.push(`<blockquote>${renderMarkdown(quoteLines.join('\n'))}</blockquote>`);
      }
      continue;
    }

    // Unordered or Task List
    if (/^\s*[-*+]\s+/.test(line)) {
      const items = [];
      let isTaskList = false;
      while (i < lines.length && /^\s*[-*+]\s+/.test(lines[i])) {
        const rawItem = lines[i].replace(/^\s*[-*+]\s+/, '');
        const taskMatch = rawItem.match(/^\[( |x|X)\]\s+(.*)$/);
        if (taskMatch) {
          isTaskList = true;
          const checked = taskMatch[1].toLowerCase() === 'x';
          items.push(
            `<li class="md-task-item"><input type="checkbox" disabled${checked ? ' checked' : ''}><span>${renderInline(taskMatch[2])}</span></li>`
          );
        } else {
          items.push(`<li>${renderInline(rawItem)}</li>`);
        }
        i += 1;
      }
      out.push(`<ul${isTaskList ? ' class="md-task-list"' : ''}>${items.join('')}</ul>`);
      continue;
    }

    // Ordered List
    if (/^\s*\d+\.\s+/.test(line)) {
      const items = [];
      while (i < lines.length && /^\s*\d+\.\s+/.test(lines[i])) {
        const rawItem = lines[i].replace(/^\s*\d+\.\s+/, '');
        items.push(`<li>${renderInline(rawItem)}</li>`);
        i += 1;
      }
      out.push(`<ol>${items.join('')}</ol>`);
      continue;
    }

    // Paragraph (collect contiguous non-block lines)
    const paraLines = [];
    while (i < lines.length && !isBlockStart(lines[i], lines[i + 1])) {
      paraLines.push(lines[i]);
      i += 1;
    }
    if (paraLines.length > 0) {
      const html = paraLines.map((l) => renderInline(l)).join('<br>');
      out.push(`<p>${html}</p>`);
    } else {
      // Fallback single line progress guarantee
      out.push(`<p>${renderInline(lines[i])}</p>`);
      i += 1;
    }
  }

  return out.join('\n');
}

// MARK: - Shared DOM Element Snapshot Utility (Used by Markdown & Same-Origin Web Preview)

const SNAPSHOT_STYLE_PROPS = [
  'display',
  'position',
  'top',
  'right',
  'bottom',
  'left',
  'z-index',
  'box-sizing',
  'width',
  'height',
  'min-width',
  'max-width',
  'min-height',
  'max-height',
  'margin',
  'padding',
  'border',
  'border-radius',
  'outline',
  'background',
  'background-color',
  'background-image',
  'background-size',
  'background-position',
  'background-repeat',
  'color',
  'font-family',
  'font-size',
  'font-weight',
  'font-style',
  'line-height',
  'letter-spacing',
  'text-align',
  'text-decoration',
  'text-transform',
  'white-space',
  'word-break',
  'overflow',
  'overflow-x',
  'overflow-y',
  'opacity',
  'box-shadow',
  'transform',
  'flex',
  'flex-direction',
  'flex-wrap',
  'justify-content',
  'align-items',
  'align-content',
  'align-self',
  'gap',
  'row-gap',
  'column-gap',
  'grid-template-columns',
  'grid-template-rows',
  'grid-column',
  'grid-row',
  'vertical-align',
  'list-style',
  'border-collapse',
  'border-spacing',
  'object-fit',
  'object-position',
];

function inlineNodeStyles(sourceNode, cloneNode, win, depth = 0) {
  if (!sourceNode || !cloneNode || sourceNode.nodeType !== Node.ELEMENT_NODE) return;
  if (depth > 40) return;

  const tag = sourceNode.tagName.toLowerCase();
  if (
    tag === 'script' ||
    tag === 'noscript' ||
    tag === 'iframe' ||
    tag === 'head' ||
    tag === 'link' ||
    tag === 'meta' ||
    tag === 'style' ||
    tag === 'title' ||
    tag === 'base'
  ) {
    cloneNode.remove();
    return;
  }

  try {
    const computed = win.getComputedStyle(sourceNode);
    let cssText = '';
    for (let i = 0; i < SNAPSHOT_STYLE_PROPS.length; i += 1) {
      const prop = SNAPSHOT_STYLE_PROPS[i];
      const val = computed.getPropertyValue(prop);
      if (val && val !== 'initial' && val !== 'normal' && val !== 'none' && val !== 'auto' && val !== '0px') {
        cssText += `${prop}:${val};`;
      } else if (prop === 'display' || prop === 'box-sizing' || prop === 'position' || prop === 'margin' || prop === 'padding') {
        if (val) cssText += `${prop}:${val};`;
      }
    }
    cloneNode.setAttribute('style', cssText);
  } catch {
    // ignore style inspection errors
  }

  // Preserve form values visually
  if (tag === 'input') {
    const type = (sourceNode.getAttribute('type') || 'text').toLowerCase();
    if (type === 'checkbox' || type === 'radio') {
      if (sourceNode.checked) cloneNode.setAttribute('checked', 'checked');
      else cloneNode.removeAttribute('checked');
    } else {
      cloneNode.setAttribute('value', sourceNode.value || '');
    }
  } else if (tag === 'textarea') {
    cloneNode.textContent = sourceNode.value || '';
  } else if (tag === 'canvas') {
    try {
      const dataUrl = sourceNode.toDataURL('image/png');
      const img = cloneNode.ownerDocument.createElement('img');
      img.setAttribute('src', dataUrl);
      img.setAttribute('style', cloneNode.getAttribute('style') || '');
      img.setAttribute('width', String(sourceNode.clientWidth || sourceNode.width));
      img.setAttribute('height', String(sourceNode.clientHeight || sourceNode.height));
      cloneNode.replaceWith(img);
      return;
    } catch {
      // tainted canvas
    }
  } else if (tag === 'img' && sourceNode.complete && sourceNode.naturalWidth > 0) {
    try {
      const temp = document.createElement('canvas');
      temp.width = sourceNode.naturalWidth;
      temp.height = sourceNode.naturalHeight;
      const ctx = temp.getContext('2d');
      ctx.drawImage(sourceNode, 0, 0);
      cloneNode.setAttribute('src', temp.toDataURL('image/png'));
    } catch {
      // cross-origin image cannot be inlined; keep src or skip silently
    }
  }

  const srcChildren = Array.from(sourceNode.children);
  const cloneChildren = Array.from(cloneNode.children);
  const count = Math.min(srcChildren.length, cloneChildren.length);
  for (let i = 0; i < count; i += 1) {
    inlineNodeStyles(srcChildren[i], cloneChildren[i], win, depth + 1);
  }
}

/**
 * Captures a DOM element (either in the main document or inside a same-origin iframe)
 * into a crisp PNG data URL via SVG foreignObject -> Canvas.
 */
export async function captureElementToPngDataUrl(
  element,
  {
    ownerWindow = window,
    width = null,
    height = null,
    scrollX = 0,
    scrollY = 0,
    backgroundColor = null,
  } = {}
) {
  const rect = element.getBoundingClientRect();
  const captureWidth = Math.max(1, Math.round(width || rect.width || 800));
  const captureHeight = Math.max(1, Math.round(height || rect.height || 600));

  const clone = element.cloneNode(true);
  inlineNodeStyles(element, clone, ownerWindow, 0);

  const computedBg =
    backgroundColor ||
    (() => {
      try {
        const bg = ownerWindow.getComputedStyle(element).backgroundColor;
        if (bg && bg !== 'rgba(0, 0, 0, 0)' && bg !== 'transparent') return bg;
        const bodyBg = ownerWindow.document.body
          ? ownerWindow.getComputedStyle(ownerWindow.document.body).backgroundColor
          : '';
        if (bodyBg && bodyBg !== 'rgba(0, 0, 0, 0)' && bodyBg !== 'transparent') return bodyBg;
      } catch {
        // ignore
      }
      return document.documentElement?.dataset?.theme === 'dark' ? '#0c0c0d' : '#ffffff';
    })();

  // Ensure XHTML serialization compatibility
  clone.setAttribute('xmlns', 'http://www.w3.org/1999/xhtml');
  const existingStyle = clone.getAttribute('style') || '';
  clone.setAttribute(
    'style',
    `${existingStyle};margin:0;width:${captureWidth}px;min-height:${captureHeight}px;transform:translate(${-scrollX}px, ${-scrollY}px);transform-origin:0 0;`
  );

  const serialized = new XMLSerializer().serializeToString(clone);
  const svgMarkup = [
    `<svg xmlns="http://www.w3.org/2000/svg" width="${captureWidth}" height="${captureHeight}" viewBox="0 0 ${captureWidth} ${captureHeight}">`,
    `<rect width="100%" height="100%" fill="${escapeHtml(computedBg)}"/>`,
    `<foreignObject x="0" y="0" width="${captureWidth}" height="${captureHeight}">`,
    serialized,
    `</foreignObject>`,
    `</svg>`,
  ].join('');

  const svgUrl = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svgMarkup)}`;

  const img = await new Promise((resolve, reject) => {
    const image = new Image();
    image.decoding = 'async';
    image.onload = () => resolve(image);
    image.onerror = () => reject(new Error('SVG DOM 渲染失败，可能存在跨域资源限制'));
    image.src = svgUrl;
  });

  const scale = Math.min(window.devicePixelRatio || 1, 2);
  const canvas = document.createElement('canvas');
  canvas.width = Math.round(captureWidth * scale);
  canvas.height = Math.round(captureHeight * scale);
  const ctx = canvas.getContext('2d');
  ctx.scale(scale, scale);
  ctx.fillStyle = computedBg;
  ctx.fillRect(0, 0, captureWidth, captureHeight);
  ctx.drawImage(img, 0, 0, captureWidth, captureHeight);
  return canvas.toDataURL('image/png');
}
