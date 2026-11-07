'use strict';
/* ============================================================
   packages.js — 包管理：Homebrew / npm 全局包监控与升级任务
   ============================================================ */
import { $, el, setText, setChildren, icon, post, act, toast,
  fmtClock, fmtDuration, reconcile } from './core.js';
import { openLogDrawer, openConfirm } from './overlays.js';

/* 扫描可能触发 brew API 数据下载，超时要给足（120s+）；普通请求走 core 的 12s */
const PKG_FETCH_TIMEOUT_MS = 150000;
const PKG_JOBS_POLL_MS = 2500;      // 任务列表轮询（轻量）
const PKG_SCAN_REFRESH_MS = 60000;  // 视图激活期间慢速刷新

const pkg = {
  data: null,        // GET /api/packages 快照
  jobs: [],          // GET /api/packages/jobs 列表
  runningJobs: 0,
  scanning: false,
  active: false,
  seq: 0,            // 防过期响应覆盖新状态
  scanTimer: null,
  jobTimer: null,
};

/* 每个管理器的筛选状态与 DOM 引用 */
const managers = {
  homebrew: { filter: 'outdated', list: null, empty: null, count: null, emptyText: null },
  npm: { filter: 'outdated', list: null, empty: null, count: null, emptyText: null },
};

/* ---------------- 请求 ---------------- */

async function fetchSlow(path, timeoutMs = PKG_FETCH_TIMEOUT_MS) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const r = await fetch(path, { cache: 'no-store', signal: controller.signal });
    if (!r.ok) throw new Error('HTTP ' + r.status);
    return await r.json();
  } finally {
    clearTimeout(timer);
  }
}

/* ---------------- 生命周期 ---------------- */

export function setPackagesActive(active) {
  pkg.active = active;
  if (active) {
    loadSnapshot(false);
    refreshJobs();
    startTimers();
  } else {
    stopTimers();
  }
}

export function runningJobsCount() {
  return pkg.runningJobs;
}

/* 命令面板（palette）需要从外面直接触发包管理动作 */
export function runBrewDoctor()     { return runPackageAction('homebrew', 'doctor'); }
export function runBrewUpdateAll()  { return runPackageAction('homebrew', 'update-all'); }
export function runBrewCleanup()    { return runPackageAction('homebrew', 'cleanup'); }
export function runNpmDoctor()      { return runPackageAction('npm', 'doctor'); }
export function runNpmCacheClean()  { return runPackageAction('npm', 'cache-clean'); }
export function runNpmUpdateAll()   { return runPackageAction('npm', 'update-all'); }

/* 命令面板可切换包管理视图的过滤器 */
export function applyPackagesFilter(managerId, filter) {
  const m = managers[managerId];
  if (!m || m.filter === filter) return;
  m.filter = filter;
  renderChips(managerId);
  renderManagerList(managerId,
    managerId === 'homebrew' ? (pkg.data && pkg.data.homebrew)
                              : (pkg.data && pkg.data.npm));
}

function startTimers() {
  stopTimers();
  pkg.jobTimer = setInterval(refreshJobs, PKG_JOBS_POLL_MS);
  pkg.scanTimer = setInterval(() => {
    if (!pkg.scanning && pkg.data && !pkg.data.stale) loadSnapshot(false);
  }, PKG_SCAN_REFRESH_MS);
}
function stopTimers() {
  clearInterval(pkg.jobTimer); pkg.jobTimer = null;
  clearInterval(pkg.scanTimer); pkg.scanTimer = null;
}

async function loadSnapshot(force) {
  if (pkg.scanning) return;
  pkg.scanning = true;
  const seq = ++pkg.seq;
  setToolbarNote('正在扫描包…');
  try {
    const data = await fetchSlow('/api/packages' + (force ? '?refresh=1' : ''));
    if (seq !== pkg.seq || !pkg.active) return;
    pkg.data = data;
    renderSnapshot();
  } catch (e) {
    if (seq === pkg.seq && pkg.active) {
      setToolbarNote('扫描失败：' + (e.message || '请求超时'));
    }
  } finally {
    if (seq === pkg.seq) pkg.scanning = false;
  }
}

async function refreshJobs() {
  try {
    const r = await fetch('/api/packages/jobs', { cache: 'no-store' });
    if (!r.ok) return;
    const j = await r.json();
    if (!j || !Array.isArray(j.jobs)) return;
    const wasRunning = pkg.runningJobs > 0;
    pkg.runningJobs = j.jobs.filter(x => x.status === 'running').length;
    /* 任务从运行转为结束：扫描结果可能已变化，刷新一次（后端缓存已作废） */
    if (wasRunning && pkg.runningJobs === 0 && pkg.active) loadSnapshot(true);
    pkg.jobs = j.jobs;
    renderJobs();
  } catch (e) { /* 断连横幅已由主轮询处理，这里静默 */ }
}

/* ---------------- 渲染 ---------------- */

function setToolbarNote(text) {
  setText($('#pkgToolbarNote'), text || '');
}

function renderSnapshot() {
  const d = pkg.data || {};
  const hb = d.homebrew || {};
  const npm = d.npm || {};
  const hbCount = hb.available === false ? null : (hb.packages || []).filter(p => p.outdated).length;
  const npmCount = npm.available === false ? null : (npm.packages || []).filter(p => p.outdated).length;

  setText($('#pkgStatBrew'), hbCount === null ? '—' : String(hbCount));
  setText($('#pkgStatBrewSub'), hb.available === false
    ? (hb.error || '不可用') : hbCount ? '可立即升级' : '全部最新');
  setText($('#pkgStatNpm'), npmCount === null ? '—' : String(npmCount));
  setText($('#pkgStatNpmSub'), npm.available === false
    ? (npm.error || '不可用') : npmCount ? '可立即升级' : '全部最新');

  setText($('#pkgStatJobs'), String(pkg.runningJobs));
  setText($('#pkgStatJobsSub'), pkg.runningJobs ? '正在运行' : '无进行中任务');

  const scanned = d.scannedAt ? new Date(d.scannedAt * 1000) : null;
  setText($('#pkgStatTime'), scanned ? fmtClock(scanned) : '--:--:--');
  setText($('#pkgStatScanSub'), d.stale ? '扫描已暂停' : '缓存 90 秒');

  setText($('#pkgStatBrewVer'), hb.available === false
    ? '—' : String(hb.version || '—').replace(/^Homebrew\s*/i, ''));
  setText($('#pkgStatBrewVerSub'), hb.available === false ? '不可用' : 'Homebrew');
  setText($('#pkgStatNpmVer'), npm.available === false ? '—' : (npm.version || '—'));
  setText($('#pkgStatNpmVerSub'), npm.available === false ? '不可用' : 'npm');

  setToolbarNote(d.stale ? d.staleReason : '');
  renderManagerList('homebrew', hb);
  renderManagerList('npm', npm);
}

function renderChips(managerId) {
  const row = managerId === 'homebrew' ? $('#brewFilter') : $('#npmFilter');
  const m = managers[managerId];
  const mk = (label, value) => {
    const b = el('button', 'fchip' + (m.filter === value ? ' active' : ''));
    b.type = 'button';
    b.textContent = label;
    b.addEventListener('click', () => {
      if (m.filter === value) return;
      m.filter = value;
      renderChips(managerId);
      renderManagerList(managerId, managerId === 'homebrew'
        ? (pkg.data && pkg.data.homebrew) : (pkg.data && pkg.data.npm));
    });
    return b;
  };
  setChildren(row, mk('可更新', 'outdated'), mk('全部', 'all'));
}

function renderManagerList(managerId, info) {
  const m = managers[managerId];
  const list = m.list;
  const packages = (info && info.packages) || [];
  const available = !info || info.available !== false;
  const showAll = m.filter === 'all';
  const items = showAll
    ? packages
    : packages.filter(p => p.outdated);
  /* 可更新在前，其余按名称排序 */
  items.sort((a, b) => (b.outdated - a.outdated)
    || a.kind.localeCompare(b.kind) || a.name.localeCompare(b.name, 'zh'));

  setText(m.count, available ? String(packages.length) : '—');
  m.empty.hidden = !(available && items.length === 0);
  m.emptyText.textContent = available
    ? (m.filter === 'all' ? '未安装任何包'
      : (managerId === 'homebrew' ? '所有 Homebrew 包均为最新版本' : '所有 npm 全局包均为最新版本'))
    : (info.error || '不可用');
  if (!available) {
    setChildren(list);
    return;
  }
  reconcile(list, items, p => p.kind + ':' + p.name, createPkgRow, updatePkgRow);
}

function createPkgRow(item) {
  const row = el('div', 'pkg-row' + (item.outdated ? ' outdated' : ''));
  row.setAttribute('role', 'listitem');

  const kind = el('span', 'pkg-kind' + (item.kind === 'cask' ? ' cask' : ''));
  kind.textContent = item.kind === 'cask' ? 'cask'
    : item.kind === 'formula' ? 'formula' : 'global';

  const name = el('span', 'pkg-name');
  name.textContent = item.name;
  const title = el('span', 'pkg-title');
  title.append(kind, name);
  if (item.pinned) {
    const pin = el('span', 'pkg-pin');
    pin.textContent = '已锁定';
    pin.title = '该包已被 brew pin，升级会自动跳过';
    title.append(pin);
  }

  const ver = el('span', 'pkg-ver');
  const cur = el('span', 'pkg-ver-cur');
  cur.textContent = item.current;
  ver.append(cur);
  const arrow = el('span', 'pkg-arrow');
  arrow.setAttribute('aria-hidden', 'true');
  arrow.textContent = '→';
  const latest = el('span', 'pkg-ver-latest');
  latest.textContent = item.latest || '?';
  ver.append(arrow, latest);

  const actCell = el('span', 'pkg-act');
  const upgradeBtn = el('button', 'btn btn-sm pkg-upgrade');
  upgradeBtn.type = 'button';
  upgradeBtn.textContent = '升级';
  upgradeBtn.setAttribute('aria-label', '升级 ' + item.name);
  actCell.append(upgradeBtn);

  row.append(title, ver, actCell);
  row._r = { upgradeBtn, latest, actCell, name };
  return row;
}

function updatePkgRow(node, item) {
  const r = node._r;
  node.classList.toggle('outdated', !!item.outdated);
  r.latest.textContent = item.latest || '?';
  if (item.outdated && !item.pinned) {
    r.upgradeBtn.hidden = false;
    r.upgradeBtn.disabled = false;
  } else {
    r.upgradeBtn.hidden = true;
  }
  const managerId = item.manager;
  r.upgradeBtn.onclick = () => upgradeOne(managerId, item);
}

/* ---------------- 升级任务 ---------------- */

function upgradeOne(managerId, item) {
  const r = act(post('/api/packages/upgrade', {
    manager: managerId,
    name: item.name,
    cask: item.kind === 'cask',
  }));
  r.then(res => {
    if (res && res.ok === false) return;
    toast('已开始升级 ' + item.name);
    loadSnapshot(true);
    refreshJobs();
  });
  return r;
}

function upgradeAll(managerId) {
  const label = managerId === 'homebrew' ? 'Homebrew' : 'npm 全局';
  openConfirm({
    title: '升级全部 ' + label + ' 包',
    bodyHtml: '将按顺序升级当前可更新的全部 ' + label + ' 包。' +
      '<div class="confirm-detail">升级作为批处理任务在后台运行，耗时可能较长，可随时中止；日志可在任务行查看。Homebrew 升级期间包扫描会暂停。</div>',
    okText: '开始升级',
    onOk: async () => {
      const res = await act(post('/api/packages/upgrade', { manager: managerId }));
      if (res && res.ok === false) return;
      toast('已开始升级全部 ' + label + ' 包');
      loadSnapshot(true);
      refreshJobs();
    },
  });
}

function updateBrewIndex() {
  const res = act(post('/api/packages/update-index', { manager: 'homebrew' }));
  res.then(r => {
    if (r && r.ok === false) return;
    toast('已开始更新 Homebrew 索引');
    loadSnapshot(true);
    refreshJobs();
  });
  return res;
}

/* 由于 brew update 在前，brew upgrade 期间 brew 锁会被占用，扫描会自动暂停 */

function runPackageAction(manager, action, opts = {}) {
  const toastText = ({ 'update-all': '一键更新+升级', 'doctor': '诊断',
                       'cleanup': '清理', 'cache-clean': '清理缓存' })[action]
                    || '命令';
  return act(post('/api/packages/run', {
    manager: manager, action: action, ...opts,
  })).then(res => {
    if (res && res.ok === false) return;
    toast('已开始' + (manager === 'homebrew' ? ' Homebrew' : ' npm') + ' ' + toastText);
    if (action === 'update-all' || action === 'doctor' || action === 'cleanup') {
      loadSnapshot(true);
    }
    refreshJobs();
    return res;
  });
}

/* 下面六个 export function 已分别包装 brew/npm 各类动作；外部通过 palette 调用 */

/* ---------------- 任务列表 ---------------- */

const JOB_STATUS_TEXT = {
  running: '运行中', succeeded: '成功', failed: '失败',
  canceled: '已取消', stopped: '已中止',
};

const JOB_ACTION_TEXT = {
  'upgrade':       '升级',
  'update-index':  '更新 Homebrew 索引',
  'update-all':    '一键更新+升级',
  'doctor':        '诊断',
  'cleanup':       '清理旧包',
  'cache-clean':   '清理缓存',
};

function createJobRow(job) {
  const row = el('div', 'tr');
  row.setAttribute('role', 'row');

  const cDot = el('span', 'c-dot');
  cDot.setAttribute('role', 'cell');
  const dot = el('span', 'status-dot' + (job.status === 'running' ? ' running' : ''));
  dot.setAttribute('aria-hidden', 'true');
  cDot.append(dot);

  const cTitle = el('span', 'c-title');
  cTitle.setAttribute('role', 'cell');
  const tMain = el('span', 't-main');
  const tName = el('span', 't-name');
  tMain.append(tName);
  const sub = el('span', 't-sub');
  const subText = el('span', 't-sub-text');
  sub.append(subText);
  cTitle.append(tMain, sub);

  const cPid = el('span', 'c-pid');
  cPid.setAttribute('role', 'cell');
  const cLoad = el('span', 'c-load');
  cLoad.setAttribute('role', 'cell');
  const cUp = el('span', 'c-up');
  cUp.setAttribute('role', 'cell');
  const cStatus = el('span', 'c-status');
  cStatus.setAttribute('role', 'cell');
  const statusPill = el('span', 'status-pill');
  cStatus.append(statusPill);

  const cAct = el('span', 'c-act');
  cAct.setAttribute('role', 'cell');
  cAct.setAttribute('aria-label', '操作');
  const logBtn = el('button', 'ibtn');
  logBtn.type = 'button';
  logBtn.title = '查看日志';
  logBtn.setAttribute('aria-label', '查看日志');
  logBtn.appendChild(icon('file-text', 15));
  const stopBtn = el('button', 'ibtn danger');
  stopBtn.type = 'button';
  stopBtn.title = '中止任务';
  stopBtn.setAttribute('aria-label', '中止任务');
  stopBtn.appendChild(icon('square', 14));
  cAct.append(logBtn, stopBtn);

  row.append(cDot, cTitle, cPid, cLoad, cUp, cStatus, cAct);
  row._r = { tName, subText, pid: cPid, load: cLoad, up: cUp,
    statusPill, logBtn, stopBtn };
  return row;
}

function updateJobRow(node, job) {
  const r = node._r;
  const running = job.status === 'running';
  const actionLabel = JOB_ACTION_TEXT[job.action] || job.action;
  const label = (job.action === 'upgrade' && job.target !== '全部')
    ? ('升级 ' + job.target)
    : (actionLabel + ' · ' + (job.manager === 'homebrew' ? 'Homebrew' : 'npm 全局'));
  r.tName.textContent = label;
  r.subText.textContent = (job.manager === 'homebrew' ? 'Homebrew' : 'npm')
    + (job.cask ? ' · cask' : '');
  r.pid.textContent = job.pid || '—';
  r.load.textContent = running && job.durationSec == null
    ? '运行中' : (job.durationSec != null ? fmtDuration(job.durationSec) : '—');
  r.up.textContent = job.startedAt ? fmtClock(new Date(job.startedAt * 1000)) : '—';
  r.statusPill.textContent = JOB_STATUS_TEXT[job.status] || job.status;
  r.statusPill.className = 'status-pill'
    + (job.status === 'running' ? ' on'
      : job.status === 'succeeded' ? ' ok'
      : job.status === 'failed' ? ' bad' : '');
  r.logBtn.onclick = () => openLogDrawer(job.id, label + ' · 日志');
  r.stopBtn.hidden = !running;
  r.stopBtn.onclick = async () => {
    const res = await act(post('/api/packages/jobs/' + job.id + '/stop'));
    if (res && res.ok === false) return;
    toast('已请求中止任务');
    refreshJobs();
  };
}

function renderJobs() {
  setText($('#jobsSecCount'), String(pkg.jobs.length));
  $('#pkgJobsEmpty').hidden = pkg.jobs.length > 0;
  reconcile($('#pkgJobsList'), pkg.jobs, j => j.id, createJobRow, updateJobRow);
}

/* ---------------- 初始化 ---------------- */

function initQuickActions() {
  document.querySelectorAll('#sidePkg .quick-item[data-pkg]').forEach(btn => {
    btn.addEventListener('click', () => {
      const action = btn.dataset.pkg;
      if (action === 'scan') loadSnapshot(true);
      else if (action === 'upgrade-brew') upgradeAll('homebrew');
      else if (action === 'upgrade-npm') upgradeAll('npm');
      else if (action === 'update-index') updateBrewIndex();
    });
  });
}

export function initPackages() {
  managers.homebrew.list = $('#brewList');
  managers.homebrew.empty = $('#brewEmpty');
  managers.homebrew.count = $('#brewSecCount');
  managers.homebrew.emptyText = $('#brewEmptyText');
  managers.npm.list = $('#npmList');
  managers.npm.empty = $('#npmEmpty');
  managers.npm.count = $('#npmSecCount');
  managers.npm.emptyText = $('#npmEmptyText');

  $('#pkgScanBtn').addEventListener('click', () => loadSnapshot(true));
  $('#pkgUpdateIndexBtn').addEventListener('click', updateBrewIndex);

  renderChips('homebrew');
  renderChips('npm');
  initQuickActions();
  /* 包管理任务日志端点钩子：pkg-xxxxxxxx 走任务日志接口 */
  window.__logEndpointHook = id =>
    (/^pkg-[0-9a-f]{8}$/.test(id)
      ? '/api/packages/jobs/' + id + '/logs?tail=300' : null);
}
