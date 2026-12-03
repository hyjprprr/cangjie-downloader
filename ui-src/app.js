'use strict';

/* ---------- 工具 ---------- */
const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
const MB = 1e6;
const GB = 1e9;
const clamp = (v, a, b) => Math.min(b, Math.max(a, v));
const rand = (a, b) => a + Math.random() * (b - a);
const dayKeyOf = (d) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

/* 构建时由 scripts/build-ui.js 替换为内嵌的 WAV data URI */
const DING_SRC = '__DING_DATA_URI__';

const STATUS_TEXT = { downloading: '下载中', paused: '已暂停', completed: '已完成', error: '出错' };
const FILTER_TITLES = {
  all: '全部任务', downloading: '下载中', completed: '已完成', paused: '已暂停',
  magnet: '磁力链接', http: 'HTTP 下载', ftp: 'FTP 下载',
};

/* ---------- 图标 ---------- */
const svg = (inner, extra = '') =>
  `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" ${extra}>${inner}</svg>`;

const ICON = {
  magnet: svg('<path d="M6 4.5v6.5a6 6 0 0 0 12 0V4.5h-4V11a2 2 0 0 1-4 0V4.5H6Z"/><path d="M6 8.5h4M14 8.5h4"/>'),
  http: svg('<circle cx="12" cy="12" r="8.5"/><path d="M3.5 12h17M12 3.5c2.5 2.3 3.9 5.3 3.9 8.5s-1.4 6.2-3.9 8.5c-2.5-2.3-3.9-5.3-3.9-8.5s1.4-6.2 3.9-8.5Z"/>'),
  ftp: svg('<rect x="3.5" y="4" width="17" height="7" rx="2"/><rect x="3.5" y="13" width="17" height="7" rx="2"/><path d="M7 7.5h.01M7 16.5h.01M11 7.5h5M11 16.5h5"/>'),
  pause: '<svg viewBox="0 0 24 24" fill="currentColor"><rect x="7" y="5" width="3.4" height="14" rx="1.2"/><rect x="13.6" y="5" width="3.4" height="14" rx="1.2"/></svg>',
  play: '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M8 5.4c0-.8.9-1.3 1.6-.9l10 5.6c.7.4.7 1.4 0 1.8l-10 5.6c-.7.4-1.6-.1-1.6-.9V5.4Z"/></svg>',
  folder: svg('<path d="M3.5 7.5c0-1.1.9-2 2-2h3.8l2 2h7.2c1.1 0 2 .9 2 2v8.5c0 1.1-.9 2-2 2h-13c-1.1 0-2-.9-2-2V7.5Z"/>'),
  trash: svg('<path d="M4 7h16M9.5 7V4.8c0-.4.4-.8.8-.8h3.4c.4 0 .8.4.8.8V7M6.5 7l.8 12.2c0 .5.4.8.9.8h7.6c.5 0 .9-.3.9-.8L18.5 7"/>'),
  check: svg('<path d="m5 12.5 4.2 4.2L19 6.6" stroke-width="2.6"/>'),
  list: svg('<path d="M4 6.5h16M4 12h16M4 17.5h10"/>'),
  close: svg('<path d="M6 6l12 12M18 6 6 18" stroke-width="2"/>'),
};

const WIN_ICON = {
  maximize: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><rect x="3.9" y="3.9" width="8.2" height="8.2" rx="1.1"/></svg>',
  restore: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4"><rect x="5.6" y="3.5" width="6.9" height="6.9" rx="1"/><path d="M3.5 5.8v5c0 .9.7 1.6 1.6 1.6h5" stroke-linecap="round"/></svg>',
};

const TYPE_META = {
  magnet: { label: '磁力链接' },
  http: { label: 'HTTP' },
  ftp: { label: 'FTP' },
};

/* ---------- 数据 ---------- */
let tasks = [
  {
    id: 't1',
    name: 'ubuntu-24.04.1-desktop-amd64.iso',
    type: 'http',
    size: Math.round(6.1 * GB),
    progress: 43.2,
    speed: 8.4,
    base: 8.4,
    threads: 16,
    status: 'downloading',
    path: 'D:\\Downloads\\ubuntu-24.04.1-desktop-amd64.iso',
    url: 'https://mirrors.aliyun.com/ubuntu-releases/24.04.1/ubuntu-24.04.1-desktop-amd64.iso',
    seed: 1.3,
  },
  {
    id: 't2',
    name: 'Big Buck Bunny 4K (2160p 60fps)',
    type: 'magnet',
    size: Math.round(1.74 * GB),
    progress: 76.8,
    speed: 3.1,
    base: 3.1,
    threads: 24,
    status: 'downloading',
    path: 'D:\\Downloads\\Big Buck Bunny 4K',
    url: 'magnet:?xt=urn:btih:9f2c4a1e7b3d5c6f8a0b2d4e6f8a1c3b5d7e9f01&dn=Big%20Buck%20Bunny%204K',
    seed: 2.7,
  },
  {
    id: 't3',
    name: 'Fedora-Workstation-Live-x86_64-41.iso',
    type: 'ftp',
    size: Math.round(2.32 * GB),
    progress: 100,
    speed: 0,
    base: 0,
    threads: 8,
    status: 'completed',
    path: 'D:\\Downloads\\Fedora-Workstation-Live-x86_64-41.iso',
    url: 'ftp://mirrors.tuna.tsinghua.edu.cn/fedora/releases/41/Workstation/x86_64/Fedora-Workstation-Live-x86_64-41-1.4.iso',
    seed: 3.9,
  },
  {
    id: 't4',
    name: 'cangjie-sdk-windows-x64-1.0.0.zip',
    type: 'http',
    size: Math.round(812 * MB),
    progress: 12.4,
    speed: 0,
    base: 5.6,
    threads: 32,
    status: 'paused',
    path: 'D:\\Downloads\\cangjie-sdk-windows-x64-1.0.0.zip',
    url: 'https://cangjie-lang.cn/downloads/cangjie-sdk-windows-x64-1.0.0.zip',
    seed: 4.4,
  },
];

const state = { page: 'tasks', filter: 'all', search: '', sort: 'time', selectedId: 't1' };
const STATUS_FILTERS = new Set(['downloading', 'paused', 'completed']);

let history = Array.from({ length: 60 }, (_, i) => 8.6 + Math.sin(i / 6) * 2.2 + Math.cos(i / 3.1) * 1.1 + Math.random() * 1.4);
let lastTick = Date.now();
let toastTimer = 0;

/* 今日已下载字节数：桥接模式由后端快照提供（stats.json 按日累计）；演示模式本地累加 */
let todayBytes = 0;
let mockStatsDay = dayKeyOf(new Date());

let bridgeApi = null;
let bridgeMode = false;

const DEFAULT_SNIFF_EXTENSIONS = [
  'mp4', 'mkv', 'avi', 'mov', 'wmv', 'flv', 'webm', 'm4v', 'mpg', 'mpeg',
  'mp3', 'flac', 'wav', 'aac', 'm4a', 'ogg', 'opus',
  'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'iso', 'img', 'dmg',
  'pdf', 'epub', 'mobi', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx',
  'apk', 'exe', 'msi', 'msix', 'appx', 'deb', 'rpm', 'pkg', 'bin',
  'torrent', 'crx', 'xpi',
];

let appSettings = {
  downloadDir: 'D:\\Downloads',
  limitMbps: 0,
  closeAction: 'ask',
  autoStart: false,
  sniffEnabled: true,
  sniffExtensions: DEFAULT_SNIFF_EXTENSIONS.slice(),
};
let sniffExtDraft = DEFAULT_SNIFF_EXTENSIONS.slice();
let sniffItems = [];
let sniffSeen = new Set();
let sniffRunning = false;
let sniffTimer = 0;
let mockStarted = false;

/* ---------- 格式化 ---------- */
function fmtSize(bytes) {
  if (!Number.isFinite(bytes) || bytes <= 0) return '未知大小';
  if (bytes >= GB) return `${(bytes / GB).toFixed(bytes >= 10 * GB ? 1 : 2)} GB`;
  return `${(bytes / MB).toFixed(0)} MB`;
}

function taskPct(t) {
  return t.size > 0 ? pctText(t.progress) : '—';
}

function fmtETA(sec) {
  if (!isFinite(sec) || sec <= 0) return '—';
  if (sec < 60) return `${Math.ceil(sec)} 秒`;
  const m = Math.floor(sec / 60);
  if (m < 60) return `${m} 分 ${Math.round(sec % 60)} 秒`;
  const h = Math.floor(m / 60);
  return `${h} 小时 ${m % 60} 分`;
}

function pctText(p) {
  return p >= 100 ? '100%' : `${p.toFixed(1)}%`;
}

function speedText(t) {
  if (t.status === 'completed') return '已完成';
  if (t.status === 'paused') return '已暂停';
  return `${t.speed.toFixed(1)} MB/s`;
}

function etaValue(t) {
  if (t.status === 'completed') return '已完成';
  if (t.status === 'paused') return '等待继续';
  return fmtETA((t.size * (1 - t.progress / 100)) / (Math.max(t.speed, 0.05) * MB));
}

function etaText(t) {
  if (t.status === 'completed') return '已完成';
  if (t.status === 'paused') return '等待继续';
  return `剩余 ${etaValue(t)}`;
}

/* ---------- 分片进度 ---------- */
function segmentPcts(task, n) {
  if (task.status === 'completed') return Array(n).fill(100);
  // 优先用后端快照里的真实分段（HTTP Range 每段对应一个下载线程）
  if (Array.isArray(task.segments) && task.segments.length) {
    return task.segments.map((s) => {
      const len = Number(s.end) - Number(s.start) + 1;
      if (!(len > 0)) return 0;
      const got = Number(s.downloaded) || 0;
      return clamp((got / len) * 100, 0, 100);
    });
  }
  const p = task.progress;
  if (p <= 0) return Array(n).fill(0);
  const spread = task.status === 'paused' ? 2.4 : Math.min(8, 1 + p * 0.12);
  // 无真实分段时估值上限 99%：只有拿到确切数据（或任务完成）才允许显示满格
  return Array.from({ length: n }, (_, i) =>
    clamp(p + Math.sin(i * 2.3 + task.seed * 3) * spread + Math.cos(i * 1.1 + task.seed) * spread * 0.55, 0, 99)
  );
}

/* 单个分片的着色：完成 ≥99.5% 才算绿，避免四舍五入显示 100% 却仍为蓝色 */
function chunkClass(task, v) {
  if (v >= 99.5) return 'done';
  if (task.status === 'paused' || v <= 0.5) return 'idle';
  return 'live';
}

function rowSegCount(t) {
  return clamp(Math.min(t.threads, 24), 8, 24);
}

/* ---------- 过滤与列表 ---------- */
function filteredTasks() {
  let list = tasks;
  if (STATUS_FILTERS.has(state.filter)) list = list.filter((t) => t.status === state.filter);
  else if (state.filter !== 'all') list = list.filter((t) => t.type === state.filter);

  if (state.search) {
    const q = state.search.toLowerCase();
    list = list.filter((t) => t.name.toLowerCase().includes(q));
  }
  if (state.sort === 'progress') list = [...list].sort((a, b) => b.progress - a.progress);
  return list;
}

function rowHTML(t) {
  const isSel = t.id === state.selectedId;
  const canPause = t.status === 'downloading';
  const canPlay = t.status === 'paused';
  const segs = segmentPcts(t, rowSegCount(t));

  return `
  <article class="task status-${t.status}${isSel ? ' selected' : ''}" data-id="${t.id}">
    <div class="t-icon t-${t.type}${t.status === 'completed' ? ' is-done' : ''}">
      ${ICON[t.type]}
      ${t.status === 'completed' ? `<span class="ok-dot">${ICON.check}</span>` : ''}
    </div>
    <div class="t-main">
      <div class="t-top">
        <span class="t-name" title="${esc(t.name)}">${esc(t.name)}</span>
        <span class="status-chip ${t.status}">${STATUS_TEXT[t.status]}</span>
      </div>
      <div class="t-bar">
        ${segs.map((v) => `<i class="seg"><b style="transform:scaleX(${(v / 100).toFixed(4)})"></b></i>`).join('')}
      </div>
      <div class="t-meta">
        <span class="t-size">${fmtSize(t.size)}</span>
        <span>${t.threads} 线程</span>
        <span class="eta">${etaText(t)}</span>
        <span class="path" title="${esc(t.path)}">${esc(t.path)}</span>
      </div>
    </div>
    <div class="t-right">
      <div class="t-speed">${speedText(t)}</div>
      <div class="t-pct">${taskPct(t)}</div>
    </div>
    <div class="t-actions">
      ${canPause ? `<button class="icon-btn" data-act="toggle" aria-label="暂停">${ICON.pause}</button>` : ''}
      ${canPlay ? `<button class="icon-btn" data-act="toggle" aria-label="继续">${ICON.play}</button>` : ''}
      <button class="icon-btn" data-act="folder" aria-label="打开所在文件夹">${ICON.folder}</button>
      <button class="icon-btn danger" data-act="delete" aria-label="删除任务">${ICON.trash}</button>
    </div>
  </article>`;
}

function renderList() {
  const list = $('#taskList');
  const items = filteredTasks();
  if (!items.length) {
    list.innerHTML = `
      <div class="empty">
        ${ICON.list}
        <p>${state.search ? '没有匹配的任务' : '这里还没有任务'}</p>
        <span>${state.search ? '换个关键词试试' : '点击右上角「新建任务」开始下载'}</span>
      </div>`;
    return;
  }
  list.innerHTML = items.map(rowHTML).join('');
}

function renderCounts() {
  const counts = {
    all: tasks.length,
    downloading: tasks.filter((t) => t.status === 'downloading').length,
    completed: tasks.filter((t) => t.status === 'completed').length,
    paused: tasks.filter((t) => t.status === 'paused').length,
    magnet: tasks.filter((t) => t.type === 'magnet').length,
    http: tasks.filter((t) => t.type === 'http').length,
    ftp: tasks.filter((t) => t.type === 'ftp').length,
  };
  $$('.nav-count').forEach((el) => {
    const key = el.dataset.count;
    if (key in counts) el.textContent = counts[key];
  });

  $('#pageTitle').textContent = FILTER_TITLES[state.filter] || '全部任务';
  if (state.page === 'sniff') {
    $('#pageTitle').textContent = '资源嗅探';
    $('#pageSummary').textContent = '按文件格式池筛选网页资源';
    return;
  }
  const visible = filteredTasks().length;
  $('#pageSummary').textContent = `${visible} 个任务 · ${counts.downloading} 个下载中`;
}

/* ---------- 详情 ---------- */
function connectionRows(t) {
  if (t.status !== 'downloading' || t.speed <= 0) {
    return '<p class="conn-empty">当前没有活动的连接</p>';
  }
  const n = Math.min(t.threads, 5);
  const weights = Array.from({ length: n }, (_, i) => 0.6 + Math.abs(Math.sin(i * 1.9 + t.seed)));
  const sum = weights.reduce((a, b) => a + b, 0);

  return weights
    .map((w, i) => {
      const share = w / sum;
      return `
      <div class="conn">
        <span class="conn-id">#${String(i + 1).padStart(2, '0')}</span>
        <span class="conn-bar"><i style="width:${(share * 100).toFixed(0)}%"></i></span>
        <span class="conn-speed">${(t.speed * share).toFixed(1)} MB/s</span>
      </div>`;
    })
    .join('');
}

function renderDetail() {
  const panel = $('#detailPanel');
  const t = tasks.find((x) => x.id === state.selectedId);

  if (!t) {
    panel.dataset.taskId = '';
    panel.innerHTML = `
      <div class="detail-empty">
        ${ICON.list}
        <p>选择一个任务<br/>查看分片与连接详情</p>
      </div>`;
    return;
  }

  const prevScroll = panel.dataset.taskId === t.id
    ? (panel.querySelector('.detail-inner')?.scrollTop ?? 0)
    : 0;
  panel.dataset.taskId = t.id;

  const p = t.progress;
  const C = 2 * Math.PI * 42;
  const offset = C * (1 - p / 100);
  // 有真实分段就按实际段数展示，否则退回线程数
  const n = Array.isArray(t.segments) && t.segments.length ? t.segments.length : clamp(t.threads, 8, 32);
  const pcts = segmentPcts(t, n);

  const chunks = pcts
    .map(
      (v, i) =>
        `<div class="chunk ${chunkClass(t, v)}" title="分片 ${i + 1} · ${v.toFixed(0)}%"><i style="transform:scaleX(${(v / 100).toFixed(4)})"></i></div>`
    )
    .join('');

  const ringStroke = t.status === 'completed' ? 'var(--green)' : 'url(#ringGrad)';

  panel.innerHTML = `
  <div class="detail-inner">
    <div class="detail-head">
      <h2>任务详情</h2>
      <button class="icon-btn" id="closeDetail" aria-label="关闭详情">${ICON.close}</button>
    </div>

    <div class="detail-hero">
      <div class="donut">
        <svg viewBox="0 0 100 100">
          <defs>
            <linearGradient id="ringGrad" x1="0" y1="0" x2="1" y2="1">
              <stop offset="0" stop-color="#5B8CFF"/>
              <stop offset="1" stop-color="#8B7CFF"/>
            </linearGradient>
          </defs>
          <circle cx="50" cy="50" r="42" fill="none" stroke="var(--track)" stroke-width="7"/>
          <circle cx="50" cy="50" r="42" fill="none" stroke="${ringStroke}" stroke-width="7"
            stroke-linecap="round" stroke-dasharray="${C.toFixed(1)}"
            stroke-dashoffset="${offset.toFixed(1)}" transform="rotate(-90 50 50)"/>
        </svg>
        <div class="donut-center">
          <b>${p.toFixed(0)}<small>%</small></b>
          <span>${STATUS_TEXT[t.status]}</span>
        </div>
      </div>
      <div class="hero-info">
        <h3>${esc(t.name)}</h3>
        <div class="mini-chips">
          <span class="mini-chip type-${t.type}">${TYPE_META[t.type].label}</span>
          <span class="mini-chip status-${t.status}">${STATUS_TEXT[t.status]}</span>
          <span class="mini-chip">${t.threads} 线程</span>
        </div>
      </div>
    </div>

    <div class="detail-section">
      <h4>分片线程 · ${n}</h4>
      <div class="chunk-grid">${chunks}</div>
      <div class="chunk-legend">
        <span><i class="lg live"></i>传输中</span>
        <span><i class="lg done"></i>已完成</span>
        <span><i class="lg idle"></i>等待</span>
      </div>
    </div>

    <div class="detail-section">
      <h4>活动连接</h4>
      <div class="conn-list">${connectionRows(t)}</div>
    </div>

    <div class="detail-section">
      <h4>任务信息</h4>
      <div class="info-rows">
        <div class="info-row"><span>文件大小</span><b>${fmtSize(t.size)}</b></div>
        <div class="info-row"><span>已下载</span><b>${fmtSize(Number.isFinite(t.downloaded) ? t.downloaded : (t.size * p) / 100)} · ${t.size > 0 ? pctText(p) : '—'}</b></div>
        <div class="info-row"><span>剩余时间</span><b>${etaValue(t)}</b></div>
        <div class="info-row"><span>保存位置</span><b class="mono" title="${esc(t.path)}">${esc(t.path)}</b></div>
        <div class="info-row"><span>来源</span><b class="mono link" title="${esc(t.url)}">${esc(t.url)}</b></div>
      </div>
    </div>
  </div>`;

  const inner = panel.querySelector('.detail-inner');
  if (inner && prevScroll) inner.scrollTop = prevScroll;

  const closeBtn = $('#closeDetail');
  if (closeBtn) {
    closeBtn.addEventListener('click', () => {
      state.selectedId = null;
      renderList();
      renderDetail();
    });
  }
}

/* ---------- 全局数值 ---------- */
function updateGlobals() {
  const downloading = tasks.filter((t) => t.status === 'downloading');
  const down = downloading.reduce((s, t) => s + t.speed, 0);
  const up = rand(0.18, 0.42);

  $('#topDown').textContent = down.toFixed(1);
  $('#topUp').textContent = up.toFixed(1);
  $('#chartSpeed').textContent = down.toFixed(1);

  const activeThreads = downloading.reduce((s, t) => s + t.threads, 0);
  $('#statConns').textContent = `${activeThreads} / 128`;
  $('#statConnsBar').style.width = `${clamp((activeThreads / 128) * 100, 0, 100).toFixed(0)}%`;

  $('#statToday').textContent = todayBytes > 0 ? fmtSize(todayBytes) : '0 MB';
  $('#statDone').textContent = tasks.filter((t) => t.status === 'completed').length;
}

/* ---------- 速度曲线 ---------- */
function hexToRgba(hex, alpha) {
  let h = hex.replace('#', '').trim();
  if (h.length === 3) h = h.split('').map((c) => c + c).join('');
  if (h.length !== 6 || /[^0-9a-f]/i.test(h)) return `rgba(91,140,255,${alpha})`;
  const num = parseInt(h, 16);
  return `rgba(${(num >> 16) & 255},${(num >> 8) & 255},${num & 255},${alpha})`;
}

function drawChart() {
  const cv = $('#speedChart');
  if (!cv) return;
  const dpr = window.devicePixelRatio || 1;
  const w = cv.clientWidth;
  const h = cv.clientHeight;
  if (!w || !h) return;

  cv.width = Math.round(w * dpr);
  cv.height = Math.round(h * dpr);
  const ctx = cv.getContext('2d');
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, w, h);

  const style = getComputedStyle(document.documentElement);
  const accent = style.getPropertyValue('--accent').trim() || '#5B8CFF';
  const accent2 = style.getPropertyValue('--accent-2').trim() || '#8B7CFF';
  const gridColor = style.getPropertyValue('--track').trim() || 'rgba(255,255,255,.06)';

  const max = Math.max(...history, 8) * 1.25;

  ctx.strokeStyle = gridColor;
  ctx.lineWidth = 1;
  for (let g = 1; g <= 3; g++) {
    const y = h - 6 - ((h - 16) * g) / 3;
    ctx.beginPath();
    ctx.moveTo(0, y);
    ctx.lineTo(w, y);
    ctx.stroke();
  }

  const pts = history.map((v, i) => [
    (i / (history.length - 1)) * w,
    h - 6 - (v / max) * (h - 16),
  ]);

  const grad = ctx.createLinearGradient(0, 0, 0, h);
  grad.addColorStop(0, hexToRgba(accent, 0.28));
  grad.addColorStop(1, hexToRgba(accent, 0));
  ctx.beginPath();
  ctx.moveTo(0, h);
  pts.forEach(([x, y]) => ctx.lineTo(x, y));
  ctx.lineTo(w, h);
  ctx.closePath();
  ctx.fillStyle = grad;
  ctx.fill();

  const lineGrad = ctx.createLinearGradient(0, 0, w, 0);
  lineGrad.addColorStop(0, accent);
  lineGrad.addColorStop(1, accent2);
  ctx.beginPath();
  pts.forEach(([x, y], i) => (i ? ctx.lineTo(x, y) : ctx.moveTo(x, y)));
  ctx.strokeStyle = lineGrad;
  ctx.lineWidth = 2;
  ctx.lineJoin = 'round';
  ctx.lineCap = 'round';
  ctx.stroke();

  const [lx, ly] = pts[pts.length - 1];
  ctx.beginPath();
  ctx.arc(lx - 1, ly, 7, 0, Math.PI * 2);
  ctx.fillStyle = hexToRgba(accent, 0.16);
  ctx.fill();
  ctx.beginPath();
  ctx.arc(lx - 1, ly, 3, 0, Math.PI * 2);
  ctx.fillStyle = accent;
  ctx.fill();
}

/* ---------- 实时刷新 ---------- */
function updateLiveRows() {
  $$('#taskList .task').forEach((row) => {
    const t = tasks.find((x) => x.id === row.dataset.id);
    if (!t) return;

    row.classList.toggle('status-paused', t.status === 'paused');
    row.classList.toggle('status-completed', t.status === 'completed');
    row.classList.toggle('status-downloading', t.status === 'downloading');
    row.classList.toggle('selected', t.id === state.selectedId);

    const chip = row.querySelector('.status-chip');
    if (chip) {
      chip.textContent = STATUS_TEXT[t.status];
      chip.className = `status-chip ${t.status}`;
    }
    const speed = row.querySelector('.t-speed');
    if (speed) speed.textContent = speedText(t);
    const size = row.querySelector('.t-size');
    if (size) size.textContent = fmtSize(t.size);
    const pct = row.querySelector('.t-pct');
    if (pct) pct.textContent = taskPct(t);
    const eta = row.querySelector('.eta');
    if (eta) eta.textContent = etaText(t);

    const segs = row.querySelectorAll('.seg > b');
    if (segs.length) {
      const pcts = segmentPcts(t, segs.length);
      segs.forEach((b, i) => {
        b.style.transform = `scaleX(${(pcts[i] / 100).toFixed(4)})`;
      });
    }
  });
}

function tick() {
  if (bridgeMode) return;
  const now = Date.now();
  const dt = clamp((now - lastTick) / 1000, 0.2, 3);
  lastTick = now;

  let total = 0;
  const completedNow = [];

  for (const t of tasks) {
    if (t.status !== 'downloading') continue;
    t.speed = clamp(t.base * rand(0.74, 1.22), 0.3, t.base * 1.4);
    t.progress = clamp(t.progress + (t.speed * MB * dt) / t.size * 100, 0, 100);
    if (t.progress >= 100) {
      t.progress = 100;
      t.status = 'completed';
      t.speed = 0;
      completedNow.push(t);
    } else {
      total += t.speed;
    }
  }

  history.push(total);
  history.shift();

  // 演示模式：按当前速度累加今日流量，跨日归零
  const dk = dayKeyOf(new Date());
  if (dk !== mockStatsDay) {
    mockStatsDay = dk;
    todayBytes = 0;
  }
  todayBytes += total * MB * dt;

  if (completedNow.length) {
    renderList();
    renderCounts();
    completedNow.forEach((t) => toast(`下载完成：${t.name}`));
  } else {
    updateLiveRows();
    renderCounts();
  }

  if (state.selectedId) renderDetail();

  updateGlobals();
  drawChart();
}

/* ---------- 交互 ---------- */
function selectTask(id) {
  if (state.selectedId === id) return;
  state.selectedId = id;
  $$('#taskList .task').forEach((r) => r.classList.toggle('selected', r.dataset.id === id));
  renderDetail();
}

/* 取路径所在目录：Windows 与 POSIX 分隔符都认；本身就是目录（无扩展名片段）时原样返回 */
function dirOf(p) {
  const s = String(p || '').replace(/[\\/]+$/, '');
  if (!s) return '';
  const i = Math.max(s.lastIndexOf('\\'), s.lastIndexOf('/'));
  return i > 0 ? s.slice(0, i) : s;
}

async function handleAction(act, id) {
  const t = tasks.find((x) => x.id === id);
  if (!t) return;

  if (bridgeMode) {
    if (act === 'folder') {
      const dir = dirOf(t.path);
      if (!dir) {
        toast('该任务还没有保存到本地');
        return;
      }
      try {
        await bridgeApi.invoke('shell:open', { target: dir });
      } catch (err) {
        toast('打开文件夹失败：' + (err && err.message ? err.message : err));
      }
      return;
    }
    try {
      const snap = act === 'delete'
        ? await bridgeApi.invoke('tasks:delete', { id })
        : await bridgeApi.invoke('tasks:toggle', { id });
      if (act === 'delete' && state.selectedId === id) {
        const list = snap && Array.isArray(snap.tasks) ? snap.tasks : [];
        state.selectedId = list.length ? list[0].id : null;
      }
      applySnapshot(snap);
      toast(act === 'delete' ? '任务已删除' : '任务状态已更新');
    } catch (err) {
      toast('操作失败：' + (err && err.message ? err.message : err));
    }
    return;
  }

  if (act === 'delete') {
    tasks = tasks.filter((x) => x.id !== id);
    if (state.selectedId === id) {
      const next = filteredTasks()[0];
      state.selectedId = next ? next.id : null;
    }
    renderList();
    renderCounts();
    renderDetail();
    toast('任务已删除');
    return;
  }

  if (act === 'folder') {
    toast('预览模式下不会真正打开文件夹');
    return;
  }

  if (act === 'toggle') {
    if (t.status === 'downloading') {
      t.status = 'paused';
      t.speed = 0;
      toast('任务已暂停');
    } else if (t.status === 'paused') {
      t.status = 'downloading';
      t.speed = t.base || 4;
      toast('任务继续下载');
    }
    renderList();
    renderCounts();
    renderDetail();
  }
}

function toast(msg) {
  const el = $('#toast');
  el.textContent = msg;
  el.classList.add('show');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.classList.remove('show'), 2200);
}

let dingAudio = null;
function playDing() {
  if (!DING_SRC || DING_SRC.charAt(0) === '_') return;
  try {
    if (!dingAudio) {
      dingAudio = new Audio(DING_SRC);
      dingAudio.preload = 'auto';
    }
    dingAudio.currentTime = 0;
    const p = dingAudio.play();
    if (p && p.catch) p.catch(() => {});
  } catch (e) {}
}

/* ---------- 新建任务 ---------- */
function openModal() {
  $('#modal').hidden = false;
  setTimeout(() => $('#linksInput').focus(), 60);
}

function closeModal() {
  $('#modal').hidden = true;
}

/* ---------- 关闭行为 / 设置 ---------- */
function openSettings(tab = 'general') {
  applySettingsToForm();
  switchSettingsTab(tab);
  $('#settingsModal').hidden = false;
}

function closeSettings() {
  $('#settingsModal').hidden = true;
}

function switchSettingsTab(tab) {
  $$('.settings-tab').forEach((b) => b.classList.toggle('active', b.dataset.settingsTab === tab));
  $$('.settings-pane').forEach((p) => { p.hidden = p.dataset.settingsPane !== tab; });
}

function applySettingsToForm() {
  $('#settingsDownloadDir').value = appSettings.downloadDir;
  $('#settingsLimit').value = appSettings.limitMbps > 0 ? appSettings.limitMbps : 0;
  $('#settingsCloseAction').value = appSettings.closeAction;
  $('#settingsAutoStart').checked = !!appSettings.autoStart;
  $('#settingsSniffEnabled').checked = appSettings.sniffEnabled !== false;
  sniffExtDraft = appSettings.sniffExtensions.slice();
  $('#sniffExtInput').value = '';
  renderSniffExtChips();
}

function applySettingsToDefaults() {
  const savePath = $('#savePath');
  if (savePath && savePath.dataset.auto !== 'off') {
    savePath.value = appSettings.downloadDir;
  }
}

async function loadSettings() {
  const res = await windowInvoke('settings:get');
  if (res && typeof res === 'object') {
    appSettings = {
      downloadDir: typeof res.downloadDir === 'string' && res.downloadDir ? res.downloadDir : appSettings.downloadDir,
      limitMbps: Number(res.limitMbps) || 0,
      closeAction: ['ask', 'tray', 'exit'].includes(res.closeAction) ? res.closeAction : 'ask',
      autoStart: res.autoStart === true,
      sniffEnabled: res.sniffEnabled !== false,
      sniffExtensions: Array.isArray(res.sniffExtensions)
        ? res.sniffExtensions.map(normalizeExtInput).filter((e) => /^[a-z0-9]{1,16}$/.test(e))
        : appSettings.sniffExtensions,
    };
  }
  applySettingsToDefaults();
}

async function saveSettings() {
  const dir = $('#settingsDownloadDir').value.trim() || appSettings.downloadDir;
  const limit = Math.max(0, Number($('#settingsLimit').value) || 0);
  const closeAction = $('#settingsCloseAction').value;
  const autoStart = $('#settingsAutoStart').checked;
  const pendingExt = $('#sniffExtInput').value.trim();
  if (pendingExt) {
    addSniffExt(pendingExt);
    $('#sniffExtInput').value = '';
  }
  const sniffEnabled = $('#settingsSniffEnabled').checked;
  const sniffExtensions = sniffExtDraft.slice();
  let res = null;
  try {
    res = bridgeMode && bridgeApi
      ? await bridgeApi.invoke('settings:set', {
        downloadDir: dir, limitMbps: limit, closeAction, autoStart, sniffEnabled, sniffExtensions,
      })
      : null;
  } catch (err) {
    toast('保存失败：' + (err && err.message ? err.message : err));
    return;
  }
  let startApplied = true;
  if (res) {
    appSettings = {
      downloadDir: res.downloadDir || dir,
      limitMbps: Number(res.limitMbps) || 0,
      closeAction: res.closeAction || closeAction,
      autoStart: res.autoStart === true,
      sniffEnabled: res.sniffEnabled !== false,
      sniffExtensions: Array.isArray(res.sniffExtensions)
        ? res.sniffExtensions.map(normalizeExtInput).filter((e) => /^[a-z0-9]{1,16}$/.test(e))
        : sniffExtensions,
    };
    startApplied = appSettings.autoStart === autoStart;
  } else {
    appSettings = { downloadDir: dir, limitMbps: limit, closeAction, autoStart, sniffEnabled, sniffExtensions };
  }
  if (!appSettings.sniffEnabled) stopSniff();
  applySettingsToDefaults();
  closeSettings();
  syncLimitLabel();
  toast(startApplied ? '设置已保存' : '设置已保存，但开机启动未能写入系统');
}

async function pickDownloadDir() {
  const res = await windowInvoke('settings:pickDir');
  if (res && typeof res.path === 'string' && res.path) {
    $('#settingsDownloadDir').value = res.path;
  }
}

function syncLimitLabel() {
  const el = $('#statLimit');
  if (el) el.textContent = appSettings.limitMbps > 0 ? `${appSettings.limitMbps} MB/s` : '不限制';
}

/* ---------- 资源嗅探 ---------- */
function switchPage(page) {
  state.page = page;
  const sniff = page === 'sniff';
  $('.overview').hidden = sniff;
  $('.task-list-head').hidden = sniff;
  $('#taskList').hidden = sniff;
  $('#sniffPanel').hidden = !sniff;
  $('#sniffNav').classList.toggle('active', sniff);
  if (sniff) {
    $$('.nav-item[data-filter]').forEach((b) => b.classList.remove('active'));
  } else {
    const btn = $$('.nav-item[data-filter]').find((b) => b.dataset.filter === state.filter);
    if (btn) btn.classList.add('active');
  }
  renderCounts();
}

function setSniffStatus(text) {
  $('#sniffStatus').textContent = text;
}

function updateSniffBadge() {
  const el = $('#sniffCount');
  el.textContent = String(sniffItems.length);
  el.hidden = sniffItems.length === 0;
}

function sniffExtOf(raw) {
  try {
    const u = new URL(raw);
    const name = decodeURIComponent((u.pathname.split('/').pop() || '').trim()) || 'resource';
    const dot = name.lastIndexOf('.');
    return { url: raw, name, host: u.host, ext: dot >= 0 ? name.slice(dot + 1).toLowerCase() : '' };
  } catch (e) {
    return null;
  }
}

function onSniffResource(payload) {
  if (!sniffRunning) return;
  const url = payload && typeof payload === 'object' ? payload.url : '';
  if (!url) return;
  const info = sniffExtOf(url);
  if (!info || !info.ext) return;
  if (!appSettings.sniffExtensions.includes(info.ext)) return;
  if (sniffSeen.has(url) || sniffItems.length >= 300) return;
  sniffSeen.add(url);
  sniffItems.push(info);
  updateSniffBadge();
  renderSniffResults();
  setSniffStatus(`正在监听 · 已发现 ${sniffItems.length} 个资源`);
}

function renderSniffResults() {
  const box = $('#sniffResults');
  if (!sniffItems.length) {
    box.innerHTML = '<div class="sniff-empty"><p>还没有嗅探到资源</p><small>资源格式可在「设置 → 资源嗅探」中调整</small></div>';
    return;
  }
  box.innerHTML = sniffItems.map((it, i) => `
    <div class="sniff-row">
      <span class="sniff-ext">${esc(it.ext)}</span>
      <div class="sniff-info">
        <span class="sniff-name" title="${esc(it.name)}">${esc(it.name)}</span>
        <span class="sniff-host" title="${esc(it.url)}">${esc(it.host)} · ${esc(it.url)}</span>
      </div>
      <button class="btn ghost" type="button" data-sniff-download="${i}">下载</button>
    </div>`).join('');
}

async function startSniff() {
  if (!appSettings.sniffEnabled) {
    toast('资源嗅探已关闭，请先在设置中启用');
    openSettings('sniff');
    return;
  }
  if (!bridgeMode) {
    toast('资源嗅探需要在桌面应用中使用');
    return;
  }
  let raw = $('#sniffUrl').value.trim();
  if (!raw) {
    toast('请输入网页地址');
    return;
  }
  if (!/^https?:\/\//i.test(raw)) raw = 'https://' + raw;

  sniffItems = [];
  sniffSeen.clear();
  renderSniffResults();
  updateSniffBadge();
  setSniffStatus('正在加载页面…');
  const btn = $('#sniffStartBtn');
  btn.disabled = true;
  btn.textContent = '加载中…';
  try {
    const res = await bridgeApi.invoke('sniff:start', { url: raw });
    if (!res || res.ok !== true) {
      const err = res && res.error;
      if (err === 'disabled') {
        toast('资源嗅探已关闭，请先在设置中启用');
        openSettings('sniff');
      } else if (err === 'invalid-url') {
        toast('请输入有效的 HTTP / HTTPS 地址');
      } else {
        toast('无法启动嗅探，请稍后重试');
      }
      setSniffStatus('等待开始');
      return;
    }
    sniffRunning = true;
    $('#sniffUrl').value = raw;
    $('#sniffStopBtn').hidden = false;
    setSniffStatus(`正在监听 ${new URL(raw).host} · 已发现 0 个资源`);
    clearTimeout(sniffTimer);
    sniffTimer = setTimeout(() => {
      if (sniffRunning && sniffItems.length === 0) {
        setSniffStatus('页面已加载，暂未发现匹配资源；可更换地址或调整格式池');
      }
    }, 12000);
  } catch (err) {
    toast('嗅探失败：' + (err && err.message ? err.message : err));
    setSniffStatus('等待开始');
  } finally {
    btn.disabled = false;
    btn.textContent = '开始嗅探';
  }
}

async function stopSniff() {
  if (!sniffRunning) return;
  sniffRunning = false;
  clearTimeout(sniffTimer);
  $('#sniffStopBtn').hidden = true;
  try {
    if (bridgeMode) await bridgeApi.invoke('sniff:stop');
  } catch (e) {}
  setSniffStatus(`已停止 · 共发现 ${sniffItems.length} 个资源`);
}

function downloadSniffed(urls) {
  const list = urls.filter(Boolean);
  if (!list.length) {
    toast('没有可下载的资源');
    return;
  }
  $('#linksInput').value = list.join('\n');
  updateDetect();
  openModal();
}

function normalizeExtInput(raw) {
  return String(raw).trim().toLowerCase().replace(/^\.+/, '');
}

function addSniffExt(raw) {
  const e = normalizeExtInput(raw);
  if (!/^[a-z0-9]{1,16}$/.test(e)) {
    toast('扩展名只能包含字母和数字，长度 1-16');
    return false;
  }
  if (sniffExtDraft.includes(e)) {
    toast('该格式已在资源池中');
    return false;
  }
  if (sniffExtDraft.length >= 200) {
    toast('格式数量已达上限（200）');
    return false;
  }
  sniffExtDraft.push(e);
  renderSniffExtChips();
  return true;
}

function renderSniffExtChips() {
  const box = $('#sniffExtChips');
  if (!sniffExtDraft.length) {
    box.innerHTML = '<span class="muted">未配置格式，嗅探将不会返回结果</span>';
    return;
  }
  box.innerHTML = sniffExtDraft.map((e) => `
    <span class="ext-chip">${esc(e)}<button type="button" data-ext-remove="${esc(e)}" aria-label="移除 ${esc(e)}">×</button></span>`).join('');
}

function requestClose() {
  if (!bridgeMode) return;
  if (appSettings.closeAction === 'tray') {
    windowInvoke('window:hide');
  } else if (appSettings.closeAction === 'exit') {
    windowInvoke('app:quit');
  } else {
    $('#closePrompt').hidden = false;
  }
}

function bindClosePrompt() {
  $('#closeToTray').addEventListener('click', () => {
    $('#closePrompt').hidden = true;
    windowInvoke('window:hide');
  });
  $('#closeExit').addEventListener('click', () => {
    $('#closePrompt').hidden = true;
    windowInvoke('app:quit');
  });
  $('#closeCancel').addEventListener('click', () => {
    $('#closePrompt').hidden = true;
  });
  $('#closePrompt').addEventListener('click', (e) => {
    if (e.target === $('#closePrompt')) $('#closePrompt').hidden = true;
  });
}

function parseLinks(text) {
  return text.split(/[\s\r\n]+/).map((s) => s.trim()).filter(Boolean);
}

function detectType(url) {
  if (/^magnet:/i.test(url)) return 'magnet';
  if (/^ftp:/i.test(url)) return 'ftp';
  if (/^https?:/i.test(url)) return 'http';
  return null;
}

function nameFromUrl(url, type) {
  try {
    if (type === 'magnet') {
      const q = new URLSearchParams(url.slice(url.indexOf('?') + 1));
      return q.get('dn') || `磁力任务 ${String(Date.now()).slice(-4)}`;
    }
    const u = new URL(url);
    const seg = u.pathname.split('/').filter(Boolean).pop() || u.hostname;
    return decodeURIComponent(seg) || '未命名任务';
  } catch {
    return '未命名任务';
  }
}

function safeFileName(name) {
  return name.replace(/[\\/:*?"<>|]/g, '_').trim() || '未命名任务';
}

function updateDetect() {
  const links = parseLinks($('#linksInput').value);
  const counts = { magnet: 0, http: 0, ftp: 0 };
  let bad = 0;
  links.forEach((l) => {
    const ty = detectType(l);
    if (ty) counts[ty] += 1;
    else bad += 1;
  });

  const chips = [];
  if (counts.magnet) chips.push(`<span class="detect-chip magnet">磁力 × ${counts.magnet}</span>`);
  if (counts.http) chips.push(`<span class="detect-chip http">HTTP × ${counts.http}</span>`);
  if (counts.ftp) chips.push(`<span class="detect-chip ftp">FTP × ${counts.ftp}</span>`);
  if (bad) chips.push(`<span class="detect-chip bad">无法识别 × ${bad}</span>`);

  $('#detect').innerHTML = chips.join('') || '<span class="detect-empty">粘贴链接后将自动识别协议</span>';
}

async function submitNewTasks() {
  const raw = parseLinks($('#linksInput').value);
  const valid = raw.filter((l) => detectType(l));

  if (!valid.length) {
    toast('请至少输入一条有效链接');
    const ta = $('#linksInput');
    ta.classList.remove('shake');
    void ta.offsetWidth;
    ta.classList.add('shake');
    return;
  }

  const threads = Number($('#threadsRange').value);
  const basePath = ($('#savePath').value.trim() || 'D:\\Downloads').replace(/[\\/]+$/, '');

  if (bridgeMode) {
    const items = valid.map((url) => {
      const type = detectType(url);
      return { url, type, name: safeFileName(nameFromUrl(url, type)) };
    });
    try {
      const snap = await bridgeApi.invoke('tasks:add', { items, threads, savePath: basePath });
      const list = snap && Array.isArray(snap.tasks) ? snap.tasks : [];
      state.selectedId = list.length ? list[0].id : null;
      state.filter = 'all';
      state.search = '';
      $('#searchInput').value = '';
      $$('.nav-item[data-filter]').forEach((b) => b.classList.toggle('active', b.dataset.filter === 'all'));
      closeModal();
      $('#linksInput').value = '';
      updateDetect();
      applySnapshot(snap);
      if (state.page === 'sniff') switchPage('tasks');
      toast(`已添加 ${items.length} 个任务`);
    } catch (err) {
      toast('添加失败：' + (err && err.message ? err.message : err));
    }
    return;
  }

  const created = [];

  valid.forEach((url, i) => {
    const type = detectType(url);
    const name = safeFileName(nameFromUrl(url, type));
    const task = {
      id: `t${Date.now()}${i}`,
      name,
      type,
      size: Math.round(rand(0.35, 3.2) * GB),
      progress: 0,
      speed: 0,
      base: rand(2.2, 7.5),
      threads,
      status: 'downloading',
      path: `${basePath}\\${name}`,
      url,
      seed: rand(0, 10),
    };
    task.speed = task.base;
    created.push(task);
  });

  tasks = created.concat(tasks);
  state.selectedId = created[0].id;
  state.filter = 'all';
  state.search = '';
  $('#searchInput').value = '';
  $$('.nav-item[data-filter]').forEach((b) => b.classList.toggle('active', b.dataset.filter === 'all'));

  closeModal();
  $('#linksInput').value = '';
  updateDetect();
  renderList();
  renderCounts();
  renderDetail();
  updateGlobals();
  toast(`已添加 ${created.length} 个任务`);
}

/* ---------- 事件绑定 ---------- */
/* ---------- 自绘标题栏 ---------- */
function windowInvoke(cmd, args = {}) {
  if (!bridgeMode || !bridgeApi) return Promise.resolve(null);
  return bridgeApi.invoke(cmd, args).catch((err) => {
    console.warn(cmd, 'failed', err);
    return null;
  });
}

async function syncWindowState() {
  if (!bridgeMode) return;
  const res = await windowInvoke('window:state');
  const maximized = !!(res && res.maximized);
  document.body.classList.toggle('is-maximized', maximized);
  const btn = $('#winMax');
  if (btn) {
    btn.innerHTML = maximized ? WIN_ICON.restore : WIN_ICON.maximize;
    btn.title = maximized ? '还原' : '最大化';
    btn.setAttribute('aria-label', btn.title);
  }
}

let maxStateTimer = 0;
function bindWindowChrome() {
  const bar = $('#titlebar');
  if (!bar) return;
  const inControls = (target) => !!target.closest('.win-controls');

  bar.addEventListener('mousedown', (e) => {
    if (e.button !== 0 || inControls(e.target) || !bridgeMode) return;
    e.preventDefault();
    if (e.detail >= 2) {
      windowInvoke('window:maximize').then(() => setTimeout(syncWindowState, 90));
      return;
    }
    windowInvoke('window:drag');
  });

  $('#winMin')?.addEventListener('click', (e) => {
    e.stopPropagation();
    windowInvoke('window:minimize');
  });
  $('#winMax')?.addEventListener('click', (e) => {
    e.stopPropagation();
    windowInvoke('window:maximize').then(() => setTimeout(syncWindowState, 90));
  });
  $('#winClose')?.addEventListener('click', (e) => {
    e.stopPropagation();
    requestClose();
  });

  $$('.rz').forEach((el) => {
    el.addEventListener('mousedown', (e) => {
      if (e.button !== 0 || !bridgeMode) return;
      e.preventDefault();
      e.stopPropagation();
      windowInvoke('window:resize', { edge: el.dataset.edge });
    });
  });

  window.addEventListener('resize', () => {
    clearTimeout(maxStateTimer);
    maxStateTimer = setTimeout(syncWindowState, 120);
  });
}

function bindEvents() {
  bindWindowChrome();
  $$('.nav-item[data-filter]').forEach((btn) => {
    btn.addEventListener('click', () => {
      switchPage('tasks');
      state.filter = btn.dataset.filter;
      $$('.nav-item[data-filter]').forEach((b) => b.classList.toggle('active', b === btn));
      renderList();
      renderCounts();
    });
  });

  $('#sniffNav').addEventListener('click', () => switchPage('sniff'));
  $('#sniffStartBtn').addEventListener('click', startSniff);
  $('#sniffStopBtn').addEventListener('click', stopSniff);
  $('#sniffClearBtn').addEventListener('click', () => {
    sniffItems = [];
    sniffSeen.clear();
    renderSniffResults();
    updateSniffBadge();
    setSniffStatus(sniffRunning ? '正在监听 · 已发现 0 个资源' : '等待开始');
  });
  $('#sniffDownloadAll').addEventListener('click', () => downloadSniffed(sniffItems.map((it) => it.url)));
  $('#sniffResults').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-sniff-download]');
    if (!btn) return;
    const item = sniffItems[Number(btn.dataset.sniffDownload)];
    if (item) downloadSniffed([item.url]);
  });

  $('#sniffExtAdd').addEventListener('click', () => {
    const input = $('#sniffExtInput');
    if (input.value.trim() && addSniffExt(input.value)) input.value = '';
  });
  $('#sniffExtInput').addEventListener('keydown', (e) => {
    if (e.key === 'Enter' || e.key === ',') {
      e.preventDefault();
      if ($('#sniffExtInput').value.trim() && addSniffExt($('#sniffExtInput').value)) {
        $('#sniffExtInput').value = '';
      }
    }
  });
  $('#sniffExtChips').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-ext-remove]');
    if (!btn) return;
    sniffExtDraft = sniffExtDraft.filter((x) => x !== btn.dataset.extRemove);
    renderSniffExtChips();
  });
  $('#sniffExtReset').addEventListener('click', () => {
    sniffExtDraft = DEFAULT_SNIFF_EXTENSIONS.slice();
    renderSniffExtChips();
    toast('已恢复默认格式池，保存后生效');
  });

  $('#searchInput').addEventListener('input', (e) => {
    state.search = e.target.value.trim();
    renderList();
    renderCounts();
  });

  $$('.sort .chip').forEach((chip) => {
    chip.addEventListener('click', () => {
      $$('.sort .chip').forEach((c) => c.classList.remove('active'));
      chip.classList.add('active');
      state.sort = chip.dataset.sort;
      renderList();
    });
  });

  $('#taskList').addEventListener('click', (e) => {
    const row = e.target.closest('.task');
    if (!row) return;
    const btn = e.target.closest('[data-act]');
    if (btn) {
      e.stopPropagation();
      handleAction(btn.dataset.act, row.dataset.id);
      return;
    }
    selectTask(row.dataset.id);
  });

  $('#newTaskBtn').addEventListener('click', openModal);
  $('#closeModal').addEventListener('click', closeModal);
  $('#cancelBtn').addEventListener('click', closeModal);
  $('#startBtn').addEventListener('click', submitNewTasks);
  $('#linksInput').addEventListener('input', updateDetect);

  $('#modal').addEventListener('click', (e) => {
    if (e.target === $('#modal')) closeModal();
  });

  $('#threadsRange').addEventListener('input', (e) => {
    $('#threadsVal').textContent = e.target.value;
  });

  $('#themeToggle').addEventListener('click', () => {
    const html = document.documentElement;
    html.dataset.theme = html.dataset.theme === 'dark' ? 'light' : 'dark';
    drawChart();
  });

  $('#settingsBtn').addEventListener('click', () => openSettings('general'));
  $$('.settings-tab').forEach((btn) => {
    btn.addEventListener('click', () => switchSettingsTab(btn.dataset.settingsTab));
  });
  $('#closeSettings').addEventListener('click', closeSettings);
  $('#settingsCancel').addEventListener('click', closeSettings);
  $('#settingsSave').addEventListener('click', saveSettings);
  $('#pickDownloadDir').addEventListener('click', pickDownloadDir);
  $('#projectLink').addEventListener('click', (e) => {
    e.preventDefault();
    const url = e.currentTarget.href;
    if (bridgeMode) {
      windowInvoke('shell:open', { target: url });
    } else {
      window.open(url, '_blank', 'noopener');
    }
  });
  $('#settingsModal').addEventListener('click', (e) => {
    if (e.target === $('#settingsModal')) closeSettings();
  });
  bindClosePrompt();

  $('#savePath').addEventListener('input', (e) => { e.target.dataset.auto = 'off'; });

  document.addEventListener('keydown', (e) => {
    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'k') {
      e.preventDefault();
      $('#searchInput').focus();
    }
    if (e.key === 'Escape') {
      $$('.modal-backdrop').forEach((m) => { m.hidden = true; });
      return;
    }
    if ((e.ctrlKey || e.metaKey) && e.key === 'Enter' && !$('#modal').hidden) submitNewTasks();
  });

  window.addEventListener('resize', drawChart);
}

/* ---------- 启动 ---------- */
function startMock() {
  if (mockStarted) return;
  mockStarted = true;
  lastTick = Date.now();
  setInterval(tick, 1000);
}

function mergeTasks(next) {
  const prev = new Map(tasks.map((t) => [t.id, t]));
  const merged = next.map((n) => {
    const old = prev.get(n.id);
    return old ? Object.assign(old, n) : n;
  });
  tasks.length = 0;
  merged.forEach((t) => tasks.push(t));
}

function notifyCompleted(list) {
  const names = list.map((t) => t.name);
  const body = names.length === 1 ? names[0] : `${names[0]} 等 ${names.length} 个任务`;
  playDing();
  if (bridgeMode) {
    windowInvoke('app:completed', { title: '下载完成', body });
  }
  toast(`下载完成：${body}`);
}

function applySnapshot(payload) {
  const next = payload && Array.isArray(payload.tasks) ? payload.tasks : [];
  // 今日已下载以 aria2c 无关的后端统计为准（tasks.json 同目录 stats.json 按日累计）
  if (payload && payload.todayBytes !== undefined) {
    const v = Number(payload.todayBytes);
    todayBytes = Number.isFinite(v) && v > 0 ? v : 0;
  }
  const prevStatus = new Map(tasks.map((t) => [t.id, t.status]));
  const prevSig = tasks.map((t) => `${t.id}:${t.status}`).join('|');
  mergeTasks(next);
  const nextSig = tasks.map((t) => `${t.id}:${t.status}`).join('|');
  const completedNow = tasks.filter((t) => {
    const before = prevStatus.get(t.id);
    return t.status === 'completed' && before !== undefined && before !== 'completed';
  });

  if (state.selectedId && !tasks.some((t) => t.id === state.selectedId)) {
    state.selectedId = tasks.length ? tasks[0].id : null;
  }
  if (prevSig !== nextSig) {
    renderList();
    renderDetail();
  } else {
    updateLiveRows();
    if (state.selectedId) renderDetail();
  }
  renderCounts();
  updateGlobals();
  if (completedNow.length) notifyCompleted(completedNow);

  const down = tasks.filter((t) => t.status === 'downloading').reduce((s, t) => s + t.speed, 0);
  history.push(down);
  history.shift();
  drawChart();
}

function initBridge() {
  const probe = () => {
    if (window.__CJ_TAURI__) {
      bridgeMode = true;
      bridgeApi = window.__CJ_TAURI__;
      document.body.classList.add('frameless');
      syncWindowState();
      try {
        bridgeApi.listen('tasks:update', (payload) => applySnapshot(payload));
      } catch (err) {
        console.warn('listen tasks:update failed', err);
      }
      try {
        bridgeApi.listen('tray:click', (payload) => {
          const id = payload && typeof payload === 'object' ? payload.id : payload;
          if (id === 'show') {
            windowInvoke('window:show').then(() => setTimeout(syncWindowState, 90));
          } else if (id === 'quit') {
            windowInvoke('app:quit');
          }
        });
      } catch (err) {
        console.warn('listen tray:click failed', err);
      }
      try {
        bridgeApi.listen('sniff:resource', onSniffResource);
      } catch (err) {
        console.warn('listen sniff:resource failed', err);
      }
      loadSettings().then(syncLimitLabel);
      bridgeApi.invoke('tasks:list', {})
        .then((snap) => applySnapshot(snap))
        .catch((err) => {
          console.warn('tasks:list failed', err);
          bridgeMode = false;
          startMock();
        });
      return;
    }
    startMock();
  };
  setTimeout(probe, 150);
}

function init() {
  if (location.hash === '#light') document.documentElement.dataset.theme = 'light';
  bindEvents();
  updateDetect();
  renderList();
  renderCounts();
  renderDetail();
  renderSniffResults();
  renderSniffExtChips();
  updateGlobals();
  drawChart();
  if (location.hash === '#new') openModal();
  initBridge();
}

init();