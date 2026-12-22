// Resources/web/api.js
// Momus REST API client, streaming XHR upload, SSE event stream, and shared formatting utilities.

const TOKEN_STORAGE_KEY = 'momus_auth_token';

export function getAuthToken() {
  try {
    const params = new URLSearchParams(window.location.search);
    const urlToken = params.get('token');
    if (urlToken) {
      localStorage.setItem(TOKEN_STORAGE_KEY, urlToken);
      return urlToken;
    }
    return localStorage.getItem(TOKEN_STORAGE_KEY) || '';
  } catch {
    return '';
  }
}

export function setAuthToken(token) {
  try {
    if (token) {
      localStorage.setItem(TOKEN_STORAGE_KEY, token);
    } else {
      localStorage.removeItem(TOKEN_STORAGE_KEY);
    }
  } catch {
    // ignore storage errors
  }
}

function authHeaders(extra = {}) {
  const headers = { ...extra };
  const token = getAuthToken();
  if (token) {
    headers['Authorization'] = `Bearer ${token}`;
  }
  return headers;
}

export function withTokenQuery(url) {
  const token = getAuthToken();
  if (!token) return url;
  const sep = url.includes('?') ? '&' : '?';
  return `${url}${sep}token=${encodeURIComponent(token)}`;
}

async function requestJson(url, options = {}) {
  const headers = authHeaders({
    Accept: 'application/json',
    ...(options.headers || {}),
  });
  const response = await fetch(url, { ...options, headers });
  const text = await response.text();
  let data = null;
  if (text) {
    try {
      data = JSON.parse(text);
    } catch {
      data = { ok: false, error: text };
    }
  }
  if (!response.ok || (data && data.ok === false)) {
    const message = (data && (data.error || data.message)) || `请求失败 (${response.status})`;
    const err = new Error(message);
    err.status = response.status;
    err.code = data && data.code;
    throw err;
  }
  return data;
}

// MARK: - Health & Discovery

export async function fetchHealth() {
  return requestJson('/api/health');
}

export async function fetchTargets() {
  return requestJson('/api/targets');
}

// MARK: - Tasks

export async function fetchTasks({ status = '', project = '', agent = '', q = '' } = {}) {
  const params = new URLSearchParams();
  if (status) params.set('status', status);
  if (project) params.set('project', project);
  if (agent) params.set('agent', agent);
  if (q) params.set('q', q);
  const qs = params.toString();
  return requestJson(`/api/tasks${qs ? `?${qs}` : ''}`);
}

export async function fetchTaskDetail(taskId) {
  return requestJson(`/api/tasks/${encodeURIComponent(taskId)}`);
}

export async function updateTaskStatus(taskId, status) {
  return requestJson(`/api/tasks/${encodeURIComponent(taskId)}`, {
    method: 'PATCH',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ status }),
  });
}

export async function deleteTask(taskId) {
  return requestJson(`/api/tasks/${encodeURIComponent(taskId)}`, {
    method: 'DELETE',
  });
}

// MARK: - Artifacts & Streaming User Upload (「我上传」)

export function artifactContentUrl(artifactId, { download = false } = {}) {
  const base = `/api/artifacts/${encodeURIComponent(artifactId)}/content${download ? '?download=1' : ''}`;
  return withTokenQuery(base);
}

export function feedbackImageUrl(feedbackId, { raw = false } = {}) {
  const base = `/api/feedback/${encodeURIComponent(feedbackId)}/image${raw ? '?raw=1' : ''}`;
  return withTokenQuery(base);
}

export function liveSnapshotUrl(artifactId) {
  return withTokenQuery(`/api/live/${encodeURIComponent(artifactId)}/snapshot.png?t=${Date.now()}`);
}

export function uploadUserArtifact(taskId, file, { round = null, title = null, onProgress = null } = {}) {
  return new Promise((resolve, reject) => {
    const params = new URLSearchParams();
    params.set('filename', file.name || 'attachment.bin');
    params.set('source', 'user');
    if (title) params.set('title', title);
    if (round !== null && round !== undefined) params.set('round', String(round));

    const url = `/api/tasks/${encodeURIComponent(taskId)}/upload?${params.toString()}`;
    const xhr = new XMLHttpRequest();
    xhr.open('POST', url, true);

    const token = getAuthToken();
    if (token) {
      xhr.setRequestHeader('Authorization', `Bearer ${token}`);
    }
    xhr.setRequestHeader('X-Momus-Filename', encodeURIComponent(file.name || 'attachment.bin'));
    xhr.setRequestHeader('Content-Type', file.type || 'application/octet-stream');

    xhr.upload.onprogress = (evt) => {
      if (typeof onProgress === 'function') {
        const total = evt.lengthComputable && evt.total > 0 ? evt.total : file.size || 1;
        const loaded = evt.loaded || 0;
        onProgress({
          loaded,
          total,
          percent: Math.min(100, Math.round((loaded / total) * 100)),
        });
      }
    };

    xhr.onload = () => {
      let data = null;
      try {
        data = xhr.responseText ? JSON.parse(xhr.responseText) : null;
      } catch {
        data = null;
      }
      if (xhr.status >= 200 && xhr.status < 300 && data && data.ok !== false) {
        resolve(data);
      } else {
        reject(new Error((data && data.error) || `上传失败 (${xhr.status})`));
      }
    };

    xhr.onerror = () => reject(new Error('网络连接中断，上传失败'));
    xhr.onabort = () => reject(new Error('上传已取消'));

    // Stream raw File body directly with zero base64 bloat
    xhr.send(file);
  });
}

export async function deleteArtifact(artifactId) {
  return requestJson(`/api/artifacts/${encodeURIComponent(artifactId)}`, {
    method: 'DELETE',
  });
}

export async function fetchArtifactText(artifactId) {
  const response = await fetch(artifactContentUrl(artifactId), {
    headers: authHeaders(),
  });
  if (!response.ok) {
    throw new Error(`无法读取文件内容 (${response.status})`);
  }
  return response.text();
}

// MARK: - Interactive Web Previews

export async function fetchPreviewStatus(artifactId) {
  return requestJson(`/api/previews/${encodeURIComponent(artifactId)}/status`);
}

export async function startPreview(artifactId) {
  return requestJson(`/api/previews/${encodeURIComponent(artifactId)}/start`, {
    method: 'POST',
  });
}

export async function stopPreview(artifactId) {
  return requestJson(`/api/previews/${encodeURIComponent(artifactId)}/stop`, {
    method: 'POST',
  });
}

// MARK: - Feedback & Dispatch

export async function createFeedback(taskId, payload) {
  return requestJson(`/api/tasks/${encodeURIComponent(taskId)}/feedback`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(payload),
  });
}

export async function fetchTaskFeedback(taskId) {
  return requestJson(`/api/tasks/${encodeURIComponent(taskId)}/feedback?ack=0`);
}

// MARK: - Real-Time SSE Client with Exponential Backoff

const SSE_EVENT_TYPES = [
  'task_created',
  'task_updated',
  'task_deleted',
  'artifact_added',
  'artifact_deleted',
  'feedback_created',
  'feedback_updated',
];

export class MomusEventStream {
  constructor({ onEvent, onStateChange }) {
    this.onEvent = onEvent;
    this.onStateChange = onStateChange;
    this.source = null;
    this.retryDelay = 1000;
    this.reconnectTimer = null;
    this.stopped = false;
    this.hasConnectedOnce = false;
  }

  start() {
    this.stopped = false;
    this.connect();
  }

  stop() {
    this.stopped = true;
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.source) {
      this.source.close();
      this.source = null;
    }
  }

  connect() {
    if (this.stopped) return;
    if (this.source) {
      this.source.close();
      this.source = null;
    }

    this.onStateChange?.('connecting');
    const es = new EventSource(withTokenQuery('/api/events'));
    this.source = es;

    es.onopen = () => {
      const reconnected = this.hasConnectedOnce;
      this.hasConnectedOnce = true;
      this.retryDelay = 1000;
      this.onStateChange?.('connected', { reconnected });
    };

    const handleIncoming = (type, evt) => {
      let parsed = null;
      if (evt.data) {
        try {
          parsed = JSON.parse(evt.data);
        } catch {
          parsed = { raw: evt.data };
        }
      }
      this.onEvent?.(type, parsed);
    };

    for (const type of SSE_EVENT_TYPES) {
      es.addEventListener(type, (evt) => handleIncoming(type, evt));
    }

    es.onmessage = (evt) => {
      let parsed = null;
      try {
        parsed = JSON.parse(evt.data);
      } catch {
        return;
      }
      const inferredType = parsed?.event || parsed?.type || 'message';
      this.onEvent?.(inferredType, parsed);
    };

    es.onerror = () => {
      if (this.stopped) return;
      es.close();
      this.source = null;
      this.onStateChange?.('reconnecting');
      const delay = this.retryDelay;
      this.retryDelay = Math.min(this.retryDelay * 1.8, 15000);
      this.reconnectTimer = setTimeout(() => this.connect(), delay);
    };
  }
}

// MARK: - Formatting, Agent Styling & Clipboard Utilities

export function escapeHtml(str) {
  return String(str ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

export function formatBytes(bytes) {
  const n = Number(bytes);
  if (!Number.isFinite(n) || n <= 0) return '0 B';
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  if (n < 1024 * 1024 * 1024) return `${(n / (1024 * 1024)).toFixed(1)} MB`;
  return `${(n / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

export function formatMemoryMB(bytes) {
  const n = Number(bytes);
  if (!Number.isFinite(n) || n <= 0) return '0.0 MB';
  return `${(n / (1024 * 1024)).toFixed(1)} MB`;
}

export function formatRelativeTime(isoString) {
  if (!isoString) return '';
  const date = new Date(isoString);
  const ts = date.getTime();
  if (Number.isNaN(ts)) return isoString;
  const diffSec = Math.floor((Date.now() - ts) / 1000);
  if (diffSec < 15) return '刚刚';
  if (diffSec < 60) return `${diffSec} 秒前`;
  const diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) return `${diffMin} 分钟前`;
  const diffHour = Math.floor(diffMin / 60);
  if (diffHour < 24) return `${diffHour} 小时前`;
  const diffDay = Math.floor(diffHour / 24);
  if (diffDay < 7) return `${diffDay} 天前`;
  return date.toLocaleDateString('zh-CN', { month: '2-digit', day: '2-digit' });
}

export function formatFullTime(isoString) {
  if (!isoString) return '';
  const date = new Date(isoString);
  if (Number.isNaN(date.getTime())) return isoString;
  return date.toLocaleString('zh-CN', {
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
    hour12: false,
  });
}

export function shortenSessionId(sessionId) {
  if (!sessionId) return '-';
  if (sessionId.length <= 14) return sessionId;
  return `${sessionId.slice(0, 8)}…${sessionId.slice(-4)}`;
}

export function formatVideoTimestamp(seconds) {
  const s = Math.max(0, Number(seconds) || 0);
  const mins = Math.floor(s / 60);
  const secs = Math.floor(s % 60);
  const tenths = Math.floor((s - Math.floor(s)) * 10);
  const mm = String(mins).padStart(2, '0');
  const ss = String(secs).padStart(2, '0');
  return `视频位置 ${mm}:${ss}.${tenths}`;
}

export function formatTimecode(seconds) {
  const s = Math.max(0, Number(seconds) || 0);
  const mins = Math.floor(s / 60);
  const secs = Math.floor(s % 60);
  const tenths = Math.floor((s - Math.floor(s)) * 10);
  return `${String(mins).padStart(2, '0')}:${String(secs).padStart(2, '0')}.${tenths}`;
}

export const ANNOTATION_MODE_META = {
  web_dom: { label: '网页元素批注', short: '网页元素', tone: 'indigo' },
  text_highlight: { label: '文本划线批注', short: '文本划线', tone: 'pending' },
  code_line: { label: '代码行批注', short: '代码行', tone: 'indigo' },
  video_timeline: { label: '视频时间轴批注', short: '时间轴', tone: 'changes' },
  pdf_page: { label: 'PDF 页码批注', short: 'PDF 页码', tone: 'pending' },
  image_pin: { label: '图片钉标批注', short: '图片钉标', tone: 'changes' },
  screenshot: { label: '截图画布批注', short: '截图画布', tone: 'neutral' },
};

export const ANNOTATION_CATEGORY_META = {
  style: { label: '样式', color: '#8b5cf6' },
  copy: { label: '文案', color: '#f59e0b' },
  layout: { label: '布局', color: '#3b82f6' },
  interaction: { label: '交互', color: '#10b981' },
  bug: { label: '缺陷', color: '#ef4444' },
  suggestion: { label: '建议', color: '#6366f1' },
  logic: { label: '逻辑', color: '#ec4899' },
};

export const ANNOTATION_TYPE_META = {
  web_element: { label: '网页元素', short: '元素' },
  web_elements: { label: '多元素', short: '多元素' },
  web_text: { label: '网页划词', short: '划词' },
  web_area: { label: '网页区域', short: '区域' },
  text_highlight: { label: '文本划线', short: '划线' },
  code_line: { label: '代码行', short: '行批注' },
  video_timestamp: { label: '时间点', short: '时间点' },
  pdf_page: { label: 'PDF 页码', short: '页码' },
  circle: { label: '圈选', short: '圈选' },
  rect: { label: '矩形', short: '矩形' },
  arrow: { label: '箭头', short: '箭头' },
  pen: { label: '画笔', short: '画笔' },
  pin: { label: '序号', short: '序号' },
  text: { label: '文字', short: '文字' },
};

export function inferAnnotationMode(feedback) {
  if (!feedback) return null;
  if (feedback.annotationMode) return feedback.annotationMode;
  const anns = Array.isArray(feedback.annotations) ? feedback.annotations : [];
  if (anns.length === 0) return feedback.annotatedImagePath ? 'screenshot' : null;
  const types = new Set(anns.map((a) => a.type));
  if (
    types.has('web_element') ||
    types.has('web_elements') ||
    types.has('web_text') ||
    types.has('web_area')
  ) {
    return 'web_dom';
  }
  if (types.has('code_line')) return 'code_line';
  if (types.has('text_highlight')) return 'text_highlight';
  if (types.has('video_timestamp')) return 'video_timeline';
  if (types.has('pdf_page')) return 'pdf_page';
  return feedback.annotatedImagePath ? 'screenshot' : 'canvas';
}

export function isPdfArtifact(artifact) {
  if (!artifact) return false;
  const mime = (artifact.mimeType || '').toLowerCase();
  if (mime.includes('application/pdf')) return true;
  const name = (artifact.filename || artifact.title || '').toLowerCase();
  return name.endsWith('.pdf');
}

export function getAgentTone(agentName) {
  const lower = String(agentName || '').trim().toLowerCase();
  if (lower.includes('claude')) return 'claude';
  if (lower.includes('codex')) return 'codex';
  if (lower === 'agy' || lower.includes('antigravity')) return 'agy';
  if (lower.includes('gemini')) return 'gemini';
  if (lower.includes('cursor')) return 'cursor';
  return 'default';
}

export const STATUS_META = {
  pending_review: { label: '待验收', tone: 'pending' },
  changes_requested: { label: '需修改', tone: 'changes' },
  approved: { label: '已通过', tone: 'approved' },
  archived: { label: '已归档', tone: 'archived' },
};

export const ARTIFACT_KIND_META = {
  ios_simulator: { label: 'iOS 模拟器', short: 'iOS', icon: 'iphone' },
  macos_app: { label: 'macOS 应用', short: 'macOS', icon: 'desktop' },
  web_source: { label: '网页预览', short: '网页', icon: 'globe' },
  web_url: { label: '网页预览', short: 'URL', icon: 'globe' },
  image: { label: '图片', short: '图片', icon: 'image' },
  video: { label: '视频', short: '视频', icon: 'video' },
  markdown: { label: 'Markdown', short: 'MD', icon: 'markdown' },
  file: { label: '文件', short: '文件', icon: 'file' },
};

export const DECISION_META = {
  changes_requested: { label: '需修改', tone: 'changes' },
  approved: { label: '验收通过', tone: 'approved' },
  comment: { label: '评论', tone: 'comment' },
};

export const DELIVERY_META = {
  delivered_wait: { label: 'Agent 已读', tone: 'success' },
  delivered_pull: { label: 'Agent 已读', tone: 'success' },
  dispatched_session: { label: 'Agent 已读', tone: 'success' },
  dispatch_failed: { label: 'Agent 未读', tone: 'danger' },
  pending: { label: 'Agent 未读', tone: 'pending' },
  manual_copy: { label: 'Agent 未读', tone: 'pending' },
};

export function stripDataUrlPrefix(dataUrl) {
  if (!dataUrl) return '';
  const idx = dataUrl.indexOf(',');
  return idx >= 0 ? dataUrl.slice(idx + 1) : dataUrl;
}

export function isDownloadableKind(kind) {
  return kind === 'image' || kind === 'video' || kind === 'markdown' || kind === 'file';
}

export function isTextPreviewableArtifact(artifact) {
  if (!artifact) return false;
  if (artifact.sizeBytes > 512 * 1024) return false;
  const mime = (artifact.mimeType || '').toLowerCase();
  if (
    mime.startsWith('text/') ||
    mime.includes('json') ||
    mime.includes('xml') ||
    mime.includes('javascript') ||
    mime.includes('yaml')
  ) {
    return true;
  }
  const name = (artifact.filename || artifact.title || '').toLowerCase();
  return /\.(txt|log|json|yaml|yml|toml|csv|xml|sh|zsh|bash|swift|ts|tsx|js|jsx|mjs|cjs|py|rs|go|c|h|m|mm|css|scss|less|html|htm|vue|svelte|astro|sql|ini|conf|env|plist|gradle|rb|java|kt|dockerfile|makefile|md|markdown)$/i.test(
    name
  );
}

function isRichSemanticAnnotation(ann) {
  if (!ann) return false;
  return (
    [
      'web_element',
      'web_elements',
      'web_text',
      'web_area',
      'text_highlight',
      'code_line',
      'video_timestamp',
      'pdf_page',
    ].includes(ann.type) ||
    Boolean(ann.element || ann.textAnchor || ann.timeAnchor)
  );
}

function appendWebElementLines(block, el, ann, compact = false) {
  if (el.pagePath) {
    const vp = el.viewport ? ` · 视口 \`${el.viewport}\`` : '';
    block.push(`- **页面**：\`${el.pagePath}\`${vp}`);
  }
  if (el.cssSelector) {
    const pathNote = el.domPath && el.domPath !== el.cssSelector ? `（路径：\`${el.domPath}\`）` : '';
    block.push(`- **选择器**：\`${el.cssSelector}\`${pathNote}`);
  } else if (el.domPath) {
    block.push(`- **DOM 路径**：\`${el.domPath}\``);
  }

  const compParts = [];
  if (Array.isArray(el.componentStack) && el.componentStack.length > 0) {
    compParts.push(el.componentStack.map((c) => `<${c}>`).join(' > '));
  }
  if (el.sourceFile) {
    const loc = el.sourceLine
      ? `${el.sourceFile}:${el.sourceLine}${el.sourceColumn ? `:${el.sourceColumn}` : ''}`
      : el.sourceFile;
    compParts.push(`\`${loc}\``);
  }
  if (compParts.length > 0) {
    block.push(`- **组件 / 源码**：${compParts.join(' · ')}`);
  }

  if (Array.isArray(el.relatedTargets) && el.relatedTargets.length > 0) {
    const refs = el.relatedTargets
      .map((r) => {
        const label = r.displayName || r.cssSelector || r.domPath;
        if (!label) return null;
        return r.cssSelector && r.cssSelector !== label ? `\`${label}\` (\`${r.cssSelector}\`)` : `\`${label}\``;
      })
      .filter(Boolean);
    if (refs.length > 0) {
      block.push(`- **同时选中元素**：${refs.join('、')}`);
    }
  }

  if (compact) return;

  if (Array.isArray(el.rectPx) && el.rectPx.length >= 4) {
    let pos = `\`(${Math.round(el.rectPx[0])}px, ${Math.round(el.rectPx[1])}px) · ${Math.round(
      el.rectPx[2]
    )}×${Math.round(el.rectPx[3])}px\``;
    if (typeof ann.x === 'number' && typeof ann.y === 'number') {
      pos += `（视口 \`x=${Math.round(ann.x * 100)}%, y=${Math.round(ann.y * 100)}%\`）`;
    }
    block.push(`- **位置尺寸**：${pos}`);
  } else if (typeof ann.x === 'number' && typeof ann.y === 'number') {
    block.push(`- **视口位置**：\`x=${Math.round(ann.x * 100)}%, y=${Math.round(ann.y * 100)}%\``);
  }

  if (el.attributes && typeof el.attributes === 'object') {
    const attrs = Object.keys(el.attributes)
      .sort()
      .map((k) => (el.attributes[k] ? `\`${k}="${el.attributes[k]}"\`` : null))
      .filter(Boolean);
    if (attrs.length > 0) {
      block.push(`- **关键属性**：${attrs.join(', ')}`);
    }
  }

  if (el.computedStyles && typeof el.computedStyles === 'object') {
    const pairs = Object.entries(el.computedStyles)
      .filter(([, v]) => Boolean(v))
      .map(([k, v]) => `${k}: ${v}`);
    if (pairs.length > 0) {
      block.push(`- **计算样式**：\`${pairs.join('; ')}\``);
    }
  }

  if (el.outerHtmlSnippet) {
    block.push(`- **元素片段**：\`${el.outerHtmlSnippet}\``);
  }
}

function appendQuoteLines(block, ta) {
  if (!ta?.quote) return;
  const prefix = String(ta.prefix || '').replace(/\r?\n/g, ' ').trim();
  const suffix = String(ta.suffix || '').replace(/\r?\n/g, ' ').trim();
  if (prefix || suffix) {
    const p = prefix ? `…${prefix}` : '';
    const s = suffix ? `${suffix}…` : '';
    block.push(`- **上下文**：\`${p}\`「**${ta.quote}**」\`${s}\``);
  }
}

function formatRichAnnotationBlock(ann, idx, targetArtifact) {
  const block = [];
  const tag = ann.index != null ? `#${ann.index}` : `#${idx}`;
  const catLabel = ann.category ? ANNOTATION_CATEGORY_META[ann.category]?.label || ann.category : '';
  const catSuffix = catLabel ? ` · ${catLabel}` : '';

  if (ann.type === 'web_element' || ann.type === 'web_elements') {
    const kindLabel = ann.type === 'web_elements' ? '多元素批注' : '网页元素';
    const title = ann.element?.displayName || ann.element?.cssSelector || ann.element?.tagName || '页面元素';
    block.push(`#### ${tag} [${kindLabel}${catSuffix}] \`${title}\``);
    if (ann.label) block.push(`- **修改意见**：${ann.label}`);
    if (ann.element) appendWebElementLines(block, ann.element, ann, false);
  } else if (ann.type === 'web_text') {
    const quote = ann.textAnchor?.quote || ann.element?.textExcerpt || '';
    const shortQuote = quote.length > 80 ? `${quote.slice(0, 80)}…` : quote;
    block.push(`#### ${tag} [网页划词${catSuffix}] "${shortQuote}"`);
    if (ann.label) block.push(`- **修改意见**：${ann.label}`);
    if (ann.textAnchor) appendQuoteLines(block, ann.textAnchor);
    if (ann.element) appendWebElementLines(block, ann.element, ann, true);
  } else if (ann.type === 'web_area') {
    const r = ann.element?.rectPx;
    const areaTitle =
      Array.isArray(r) && r.length >= 4
        ? `选区 (${Math.round(r[0])}px, ${Math.round(r[1])}px) · ${Math.round(r[2])}×${Math.round(r[3])}px`
        : typeof ann.x === 'number' && typeof ann.y === 'number'
        ? `选区 (x=${Math.round(ann.x * 100)}%, y=${Math.round(ann.y * 100)}%)`
        : '页面区域';
    block.push(`#### ${tag} [网页区域${catSuffix}] ${areaTitle}`);
    if (ann.label) block.push(`- **修改意见**：${ann.label}`);
    if (ann.element?.pagePath) {
      const vp = ann.element.viewport ? ` · 视口 \`${ann.element.viewport}\`` : '';
      block.push(`- **页面**：\`${ann.element.pagePath}\`${vp}`);
    }
    if (Array.isArray(ann.element?.containedSelectors) && ann.element.containedSelectors.length > 0) {
      block.push(`- **区域内覆盖元素**：${ann.element.containedSelectors.map((s) => `\`${s}\``).join(', ')}`);
    }
  } else if (ann.type === 'text_highlight') {
    const quote = ann.textAnchor?.quote || '';
    const shortQuote = quote.length > 80 ? `${quote.slice(0, 80)}…` : quote;
    block.push(`#### ${tag} [文本划线${catSuffix}] "${shortQuote}"`);
    if (ann.label) block.push(`- **修改意见**：${ann.label}`);
    const ta = ann.textAnchor;
    if (ta) {
      const locParts = [];
      if (ta.headingPath) locParts.push(`章节 \`${ta.headingPath}\``);
      if (ta.startLine != null) {
        locParts.push(
          ta.endLine != null && ta.endLine > ta.startLine
            ? `第 ${ta.startLine}–${ta.endLine} 行`
            : `第 ${ta.startLine} 行`
        );
      }
      if (ta.startOffset != null && ta.endOffset != null) {
        locParts.push(`字符偏移 ${ta.startOffset}–${ta.endOffset}`);
      }
      if (locParts.length > 0) block.push(`- **文档位置**：${locParts.join(' · ')}`);
      appendQuoteLines(block, ta);
      if (ta.suggestedReplacement) block.push(`- **建议替换为**：${ta.suggestedReplacement}`);
    }
  } else if (ann.type === 'code_line') {
    const ta = ann.textAnchor || {};
    const fileLabel = ta.filePath || targetArtifact?.filename || targetArtifact?.title || '文件';
    const lineRef =
      ta.startLine != null
        ? ta.endLine != null && ta.endLine > ta.startLine
          ? `${fileLabel}:L${ta.startLine}-L${ta.endLine}`
          : `${fileLabel}:L${ta.startLine}`
        : fileLabel;
    block.push(`#### ${tag} [代码行批注${catSuffix}] \`${lineRef}\``);
    if (ann.label) block.push(`- **修改意见**：${ann.label}`);
    if (ta.quote) block.push(`- **选中片段**：\`${ta.quote}\``);
    if (ta.codeSnippet) {
      block.push('- **原文代码**：');
      block.push('```');
      block.push(ta.codeSnippet);
      block.push('```');
    }
    if (ta.suggestedReplacement) {
      block.push('- **建议替换为**：');
      block.push('```');
      block.push(ta.suggestedReplacement);
      block.push('```');
    }
  } else if (ann.type === 'video_timestamp') {
    const t = ann.timeAnchor;
    const isRange = t && typeof t.endSeconds === 'number' && t.endSeconds > t.startSeconds + 0.05;
    const timeStr =
      t?.formatted ||
      (t
        ? isRange
          ? `${formatTimecode(t.startSeconds)} – ${formatTimecode(t.endSeconds)}`
          : formatTimecode(t.startSeconds)
        : '未知时间点');
    block.push(`#### ${tag} [${isRange ? '视频区间' : '视频时间点'}${catSuffix}] \`${timeStr}\``);
    if (ann.label) block.push(`- **修改意见**：${ann.label}`);
  } else if (ann.type === 'pdf_page') {
    const pageStr = ann.textAnchor?.pageNumber != null ? `第 ${ann.textAnchor.pageNumber} 页` : 'PDF 页面';
    block.push(`#### ${tag} [PDF 批注${catSuffix}] ${pageStr}`);
    if (ann.label) block.push(`- **修改意见**：${ann.label}`);
    if (ann.textAnchor?.quote) block.push(`- **引用原文**："${ann.textAnchor.quote}"`);
  } else {
    const pos =
      typeof ann.x === 'number' && typeof ann.y === 'number'
        ? ` (x=${Math.round(ann.x * 100)}%, y=${Math.round(ann.y * 100)}%)`
        : '';
    block.push(`#### ${tag} [${ann.type}${catSuffix}]${pos}`);
    if (ann.label) block.push(`- **说明**：${ann.label}`);
  }
  return block;
}

/**
 * Formats a structured Chinese prompt mirroring MomusStore.formatPromptSummary
 * for one-click "复制反馈给 Agent".
 */
export function buildAgentFeedbackPrompt(task, feedback, artifacts = []) {
  const lines = [];
  const decisionMap = {
    changes_requested: '需要修改 (changes_requested)',
    approved: '验收通过 (approved)',
    comment: '补充评论 (comment)',
  };
  const resolvedMode = inferAnnotationMode(feedback);
  const modeMeta = resolvedMode ? ANNOTATION_MODE_META[resolvedMode] : null;
  const anns = Array.isArray(feedback.annotations) ? feedback.annotations : [];

  lines.push(`[Momus 验收反馈] 任务：${task.taskName}（${task.id}，第 ${feedback.round} 轮）`);
  lines.push(`- 项目：${task.projectName}（${task.projectPath}）`);
  lines.push(`- 智能体：${task.agentName} | Session：${task.sessionId}`);
  lines.push(`- 结论：${decisionMap[feedback.decision] || feedback.decision}`);

  const targetArtifact = feedback.artifactId
    ? artifacts.find((a) => a.id === feedback.artifactId)
    : null;
  if (targetArtifact) {
    const path =
      targetArtifact.storagePath ||
      targetArtifact.metadata?.originalPath ||
      targetArtifact.metadata?.sourceDir ||
      '';
    lines.push(
      `- 验收对象：${targetArtifact.title}（${targetArtifact.kind}）${path ? `，路径：${path}` : ''}`
    );
  }
  if (modeMeta) {
    lines.push(`- 批注方式：${modeMeta.label}${anns.length ? `（共 ${anns.length} 处）` : ''}`);
  }
  if (feedback.contextNote) {
    lines.push(`- 上下文位置：${feedback.contextNote}`);
  }
  if (feedback.comment && feedback.comment.trim()) {
    lines.push(`- 用户总体意见：${feedback.comment.trim()}`);
  }

  const hasRich = anns.some(isRichSemanticAnnotation);
  if (anns.length > 0) {
    if (hasRich) {
      lines.push('');
      lines.push(`### 批注详情（共 ${anns.length} 处）`);
      anns.forEach((ann, idx) => {
        lines.push('');
        lines.push(...formatRichAnnotationBlock(ann, idx + 1, targetArtifact));
      });
      lines.push('');
    } else {
      lines.push(`- 画面标注（共 ${anns.length} 处）：`);
      anns.forEach((ann, idx) => {
        const tag = ann.index != null ? `#${ann.index}` : `#${idx + 1}`;
        const note = ann.label ? ` — ${ann.label}` : '';
        const pos =
          typeof ann.x === 'number' && typeof ann.y === 'number'
            ? ` (x=${Math.round(ann.x * 100)}%, y=${Math.round(ann.y * 100)}%)`
            : '';
        lines.push(`  ${tag} [${ann.type}]${pos}${note}`);
      });
    }
  }

  if (feedback.annotatedImagePath) {
    lines.push(`- 带标记截图（请直接查看此图）：${feedback.annotatedImagePath}`);
  }
  if (feedback.rawImagePath) {
    lines.push(`- 原始未标注截图：${feedback.rawImagePath}`);
  }

  const attachedSet = new Set(feedback.attachedArtifactIds || []);
  const userUploads = artifacts.filter((a) => attachedSet.has(a.id) || a.source === 'user');
  if (userUploads.length > 0) {
    lines.push('- 用户手动上传的参考附件（「我上传」）：');
    userUploads.forEach((u) => {
      lines.push(`  * ${u.title} [${u.kind}] -> ${u.storagePath || '(无本地路径)'}`);
    });
  }

  if (feedback.decision === 'changes_requested') {
    const basis =
      feedback.annotatedImagePath && hasRich
        ? '以上精确批注定位、带标记截图与修改意见'
        : hasRich
        ? '以上精确批注定位与修改意见'
        : feedback.annotatedImagePath
        ? '以上带标记截图与修改意见'
        : '以上修改意见';
    lines.push(
      `请根据${basis}完成优化，然后运行 \`momus submit --task-id ${task.id} ...\` 提交新一轮验收。`
    );
  }
  return lines.join('\n');
}

/**
 * Clipboard copy that works reliably on both HTTPS/localhost AND LAN/Tailscale plain HTTP.
 */
export async function copyToClipboard(text) {
  const value = String(text ?? '');
  if (navigator.clipboard && window.isSecureContext) {
    try {
      await navigator.clipboard.writeText(value);
      return true;
    } catch {
      // fall through to execCommand fallback
    }
  }
  try {
    const textarea = document.createElement('textarea');
    textarea.value = value;
    textarea.setAttribute('readonly', '');
    textarea.style.position = 'fixed';
    textarea.style.top = '-9999px';
    textarea.style.left = '-9999px';
    document.body.appendChild(textarea);
    textarea.focus();
    textarea.select();
    const ok = document.execCommand('copy');
    document.body.removeChild(textarea);
    return ok;
  } catch {
    return false;
  }
}
