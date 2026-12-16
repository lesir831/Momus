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

export async function dispatchFeedback(feedbackId) {
  return requestJson(`/api/feedback/${encodeURIComponent(feedbackId)}/dispatch`, {
    method: 'POST',
  });
}

export async function fetchTaskFeedback(taskId) {
  return requestJson(`/api/tasks/${encodeURIComponent(taskId)}/feedback`);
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
  delivered_wait: { label: '已送达等待中 Agent', tone: 'success' },
  dispatched_session: { label: '已回传原会话', tone: 'indigo' },
  dispatch_failed: { label: '回传失败', tone: 'danger' },
  pending: { label: '待 Agent 拉取', tone: 'pending' },
  manual_copy: { label: '已手动复制', tone: 'neutral' },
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
  if (artifact.sizeBytes > 128 * 1024) return false;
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
  return /\.(txt|log|json|yaml|yml|toml|csv|xml|sh|zsh|bash|swift|ts|tsx|js|jsx|mjs|cjs|py|rs|go|c|h|m|mm|css|scss|sql|ini|conf|env|plist|gradle|rb|java|kt)$/.test(
    name
  );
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
  if (feedback.contextNote) {
    lines.push(`- 上下文位置：${feedback.contextNote}`);
  }
  lines.push(`- 用户修改意见：${feedback.comment || '（无文字说明）'}`);

  if (Array.isArray(feedback.annotations) && feedback.annotations.length > 0) {
    lines.push(`- 画面标注（共 ${feedback.annotations.length} 处）：`);
    feedback.annotations.forEach((ann, idx) => {
      const tag = ann.index != null ? `#${ann.index}` : `#${idx + 1}`;
      const note = ann.label ? ` — ${ann.label}` : '';
      const pos =
        typeof ann.x === 'number' && typeof ann.y === 'number'
          ? ` (x=${Math.round(ann.x * 100)}%, y=${Math.round(ann.y * 100)}%)`
          : '';
      lines.push(`  ${tag} [${ann.type}]${pos}${note}`);
    });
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
    lines.push(
      `请根据以上带标记截图与修改意见完成优化，然后运行 \`momus submit --task-id ${task.id} ...\` 提交新一轮验收。`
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
