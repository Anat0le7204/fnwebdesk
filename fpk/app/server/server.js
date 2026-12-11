'use strict';
/**
 * fnwebdesk — 网页桌面入口（专职端口映射）
 *
 * 链路：
 *   浏览器 → 本进程 :6081 ──HTTP/WS──▶ 127.0.0.1:6080（websockify + noVNC）
 *                                              └─▶ 127.0.0.1:5901 (Xvnc / x11vnc) ─▶ XFCE
 *
 * 它只做三件事：
 *   1. 把 noVNC 完整代理出去（含 WebSocket，noVNC 的画面就走这条）；
 *   2. 目标机器上跑过 fnwebdesk-deploy.sh 时，把 /etc/fnwebdesk/deploy.conf
 *      里的密码用来做「点图标直进桌面」；
 *   3. 后端没起来时给一张能照着修的页面，而不是只报 502。
 *
 * 零外部依赖，仅用 Node 内置模块。
 */

const http = require('http');
const net = require('net');
const fs = require('fs');
const path = require('path');
const { execFile } = require('child_process');

const APP_NAME = process.env.TRIM_APPNAME || 'fnwebdesk';
const VERSION = '1.2.1';
const WWW_DIR = path.join(__dirname, '..', 'www');
const LISTEN_PORT = Number(process.env.PORT || process.env.TRIM_SERVICE_PORT || 6081);
const DEPLOY_CONF = process.env.FNWEBDESK_DEPLOY_CONF || '/etc/fnwebdesk/deploy.conf';
const DEFAULT_TARGET = { host: '127.0.0.1', port: 6080 };

// ───────────────────────────── 基础工具 ─────────────────────────────
const RING = [];
function log(level, msg) {
  const line = `${new Date().toISOString()} [${level}] ${msg}`;
  if (level === 'error') console.error(line); else console.log(line);
  RING.push({ t: Date.now(), level, msg });
  if (RING.length > 200) RING.shift();
}

function escapeHtml(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, (c) => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
  }[c]));
}

// ───────────────────────────── 配置 ─────────────────────────────
function parseConf(raw) {
  const out = {};
  String(raw).split('\n').forEach((line) => {
    const s = line.trim();
    if (!s || s.startsWith('#')) return;
    const i = s.indexOf('=');
    if (i <= 0) return;
    let v = s.slice(i + 1).trim();
    if ((v.startsWith('"') && v.endsWith('"')) || (v.startsWith("'") && v.endsWith("'"))) {
      v = v.slice(1, -1);
    }
    out[s.slice(0, i).trim()] = v;
  });
  return out;
}

/** 从 target/server 向上找 @appconf/<app>/settings.conf */
function findSettingsConf() {
  let dir = __dirname;
  for (let i = 0; i < 6; i++) {
    dir = path.dirname(dir);
    const p = path.join(dir, '@appconf', APP_NAME, 'settings.conf');
    try { if (fs.existsSync(p)) return p; } catch (e) { /* ignore */ }
    if (dir === path.dirname(dir)) break;
  }
  const envPath = process.env.FNWEBDESK_SETTINGS;
  if (envPath && fs.existsSync(envPath)) return envPath;
  return '';
}

function readConfFile(file) {
  try { return parseConf(fs.readFileSync(file, 'utf8')); } catch (e) { return {}; }
}

let confCache = { mtime: -1, data: {} };
function readSettings() {
  const file = findSettingsConf();
  if (!file) return {};
  try {
    const st = fs.statSync(file);
    if (st.mtimeMs !== confCache.mtime) {
      confCache = { mtime: st.mtimeMs, data: parseConf(fs.readFileSync(file, 'utf8')) };
      log('info', '已读取应用设置: ' + JSON.stringify(confCache.data));
    }
  } catch (e) { /* 暂时不可读就沿用上一份 */ }
  return confCache.data;
}

function deployInfo() {
  const d = readConfFile(DEPLOY_CONF);
  return {
    deployed: Object.keys(d).length > 0,
    webPort: Number(d.WEB_PORT) || 0,
    vncPort: Number(d.VNC_PORT) || 0,
    bind: d.WEB_BIND || '',
    resolution: d.RESOLUTION || '',
    display: d.DISPLAY || '',
    user: d.DESKTOP_USER || '',
    locale: d.LOCALE || '',
    mode: d.MODE || '',
    xauth: d.XAUTH || '',
    autologin: d.AUTOLOGIN || '',
    password: d.VNC_PASSWORD || '',
    deployedAt: d.DEPLOYED_AT || '',
    unitVnc: d.UNIT_VNC || 'fnwebdesk-vnc.service',
    unitWeb: d.UNIT_WEB || 'fnwebdesk-web.service',
  };
}

/** 生效目标：应用设置 > 部署脚本写的信息 > 默认 127.0.0.1:6080 */
function getTarget() {
  const c = readSettings();
  const d = deployInfo();
  const host = String(c.TARGET_HOST || '').trim() || DEFAULT_TARGET.host;
  let port = Number(c.TARGET_PORT) || 0;
  if (!(port > 0 && port < 65536)) port = d.webPort || DEFAULT_TARGET.port;
  return { host, port };
}

// ───────────────────────────── 响应工具 ─────────────────────────────
function sendJson(res, code, obj) {
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  res.writeHead(code, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': body.length,
    'Cache-Control': 'no-store',
  });
  res.end(body);
}

function sendText(res, code, text, type) {
  const body = Buffer.from(text, 'utf8');
  res.writeHead(code, {
    'Content-Type': (type || 'text/plain') + '; charset=utf-8',
    'Content-Length': body.length,
    'Cache-Control': 'no-store',
  });
  res.end(body);
}

const PAGE_CSS = `
:root{color-scheme:light dark}
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;
background:#f5f7fb;color:#0f172a;font:15px/1.7 -apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif}
@media (prefers-color-scheme:dark){body{background:#0b1120;color:#e2e8f0}}
.card{max-width:640px;margin:24px;padding:28px 30px;border-radius:16px;background:#fff;
box-shadow:0 12px 40px rgba(15,23,42,.08);border:1px solid rgba(15,23,42,.06)}
@media (prefers-color-scheme:dark){.card{background:#111a2e;border-color:rgba(148,163,184,.16);box-shadow:none}}
.code{font-size:13px;letter-spacing:.14em;text-transform:uppercase;color:#0d9488;font-weight:600}
h1{font-size:20px;margin:8px 0 12px}
h2{font-size:15px;margin:22px 0 8px;color:#0f172a}
@media (prefers-color-scheme:dark){h2{color:#e2e8f0}}
p{color:#475569;margin:6px 0}
@media (prefers-color-scheme:dark){p{color:#94a3b8}}
code{background:rgba(13,148,136,.1);color:#0f766e;padding:2px 6px;border-radius:6px;font-size:13px}
@media (prefers-color-scheme:dark){code{color:#5eead4;background:rgba(45,212,191,.12)}}
pre{background:#0f172a;color:#e2e8f0;padding:12px 14px;border-radius:10px;overflow:auto;font-size:13px;line-height:1.6}
a{color:#0d9488}
table{width:100%;border-collapse:collapse;font-size:14px}
td{padding:5px 0;border-bottom:1px dashed rgba(148,163,184,.28);vertical-align:top}
td:first-child{width:132px;color:#64748b}
`;

function pageShell(title, body) {
  return `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>${escapeHtml(title)}</title><style>${PAGE_CSS}</style></head>
<body><div class="card">${body}</div></body></html>`;
}

function errorPage(code, title, detailHtml) {
  return pageShell(`${code} · ${title}`,
    `<div class="code">${code}</div><h1>${escapeHtml(title)}</h1>${detailHtml}`);
}

// ───────────────────────────── 代理 ─────────────────────────────
const HOP_HEADERS = new Set([
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailer', 'transfer-encoding', 'upgrade', 'proxy-connection',
]);

function filterRequestHeaders(req, t) {
  const headers = {};
  for (const [k, v] of Object.entries(req.headers)) {
    const key = k.toLowerCase();
    if (HOP_HEADERS.has(key) || key === 'host' || key.startsWith('x-trim-')) continue;
    headers[key] = v;
  }
  // 根路径挂载：透传浏览器看到的 Host，noVNC 生成的链接才不会指向内网端口
  headers.host = req.headers.host || `${t.host}:${t.port}`;
  headers['x-forwarded-for'] = req.headers['x-forwarded-for'] || (req.socket && req.socket.remoteAddress) || '';
  headers['x-forwarded-proto'] = req.headers['x-forwarded-proto'] || 'http';
  headers['x-forwarded-host'] = req.headers['x-forwarded-host'] || req.headers.host || '';
  return headers;
}

function backendHint(t) {
  return `目标：<code>${escapeHtml(t.host + ':' + t.port)}</code>`;
}

function fixHint(unitVnc) {
  const u = escapeHtml(unitVnc || 'fnwebdesk-vnc.service');
  return `
<h2>怎么修</h2>
<pre>systemctl status ${u} fnwebdesk-web
journalctl -u ${u} -n 50 --no-pager
# 重新部署（沿用原密码与模式）
bash fnwebdesk-deploy.sh install
# GPU 物理桌面（startx + x11vnc）
bash fnwebdesk-deploy.sh install --gpu --display :0
# 只看状态
bash fnwebdesk-deploy.sh status</pre>
<p>如果还没跑过部署脚本，先在 NAS 上用 root 执行 <code>fnwebdesk-deploy.sh install</code>。</p>`;
}

function proxyHttp(req, res, t, upstreamPath) {
  const up = http.request({
    host: t.host,
    port: t.port,
    method: req.method,
    path: upstreamPath,
    headers: filterRequestHeaders(req, t),
  }, (ur) => {
    const headers = {};
    for (const [k, v] of Object.entries(ur.headers)) {
      const key = k.toLowerCase();
      if (HOP_HEADERS.has(key)) continue;
      headers[key] = v;
    }
    // 允许被 fnOS 桌面以 iframe 方式嵌入
    delete headers['x-frame-options'];
    if (headers['content-security-policy']) {
      headers['content-security-policy'] = String(headers['content-security-policy'])
        .replace(/frame-ancestors[^;]*(;|$)/gi, '');
    }
    res.writeHead(ur.statusCode || 502, headers);
    ur.pipe(res);
    ur.on('error', () => { try { res.destroy(); } catch (e) { /* ignore */ } });
  });

  up.setTimeout(60000, () => up.destroy(new Error('上游响应超时')));
  up.on('error', (err) => {
    log('error', `代理失败 → ${t.host}:${t.port} ${err.code || err.message}`);
    if (res.headersSent) { try { res.destroy(); } catch (e) { /* ignore */ } return; }
    const code = err.code || '';
    const hint = code === 'ECONNREFUSED'
      ? '目标端口没有服务在监听：noVNC / 后端 VNC（Xvnc 或 x11vnc）可能没启动。'
      : code === 'EHOSTUNREACH' || code === 'ETIMEDOUT'
        ? '目标主机不可达。'
        : '请检查部署脚本是否跑过、端口是否对得上。';
    res.writeHead(502, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
    res.end(errorPage(502, '桌面服务没起来',
      `<p>${escapeHtml(hint)}</p><p>${backendHint(t)}</p>
       <p>错误码：<code>${escapeHtml(code || err.message)}</code></p>${fixHint(deployInfo().unitVnc)}`));
  });

  req.pipe(up);
}

function proxyUpgrade(req, socket, head, t, upstreamPath) {
  const headers = filterRequestHeaders(req, t);
  headers.connection = 'Upgrade';
  headers.upgrade = req.headers.upgrade || 'websocket';

  // 关键：WS 连接可能空闲很久（桌面没人动）。不设 keepalive 时，中间的
  // NAT / 反向代理 / 防火墙会把"长时间没有包"的连接直接丢掉，表现就是
  // noVNC 顶部突然变成断开、而且刷新才能恢复。
  try {
    socket.setKeepAlive(true, 30000);
    socket.setNoDelay(true);
  } catch (e) { /* ignore */ }

  // 每一次 WS 的建立/关闭都留一行日志：间歇性断连时，这是唯一能事后对时间线的证据
  const clientIp = (req.socket && req.socket.remoteAddress) || '-';
  const startedAt = Date.now();
  let logged = false;
  const logClose = (why) => {
    if (logged) return;
    logged = true;
    const secs = ((Date.now() - startedAt) / 1000).toFixed(1);
    log('info', `WS 关闭 ← ${clientIp}｜持续 ${secs}s｜${why}`);
  };

  const up = net.connect(t.port, t.host, () => {
    try {
      up.setKeepAlive(true, 30000);
      up.setNoDelay(true);
    } catch (e) { /* ignore */ }
    log('info', `WS 建立 ← ${clientIp} → ${t.host}:${t.port}`);
    const lines = [`${req.method} ${upstreamPath} HTTP/1.1`];
    for (const [k, v] of Object.entries(headers)) {
      if (v === undefined || v === '') continue;
      if (Array.isArray(v)) v.forEach((item) => lines.push(`${k}: ${item}`));
      else lines.push(`${k}: ${v}`);
    }
    up.write(lines.join('\r\n') + '\r\n\r\n');
    if (head && head.length) up.write(head);
    up.pipe(socket);
    socket.pipe(up);
    // 注意 'end' 与 'close' 都要听：对端半关闭时只有 'end' 会立刻触发，
    // 而 'close' 要等两个方向都结束（有时会拖很久），只等 close 会漏记。
    up.on('end', () => logClose('后端断开（VNC/websockify 侧）'));
    up.on('close', () => logClose('后端关闭（VNC/websockify 侧）'));
    socket.on('end', () => logClose('浏览器断开（FIN / 关标签页）'));
    socket.on('close', () => logClose('浏览器关闭（FIN / 关标签页）'));
    up.on('error', (e) => { logClose('后端错误 ' + (e.code || e.message)); try { socket.destroy(); } catch (err) { /* ignore */ } });
    socket.on('error', (e) => { logClose('浏览器侧错误 ' + (e.code || e.message)); try { up.destroy(); } catch (err) { /* ignore */ } });
  });
  up.on('error', (err) => {
    log('error', `WebSocket 转发失败 → ${t.host}:${t.port} ${err.code || err.message}`);
    logClose('连接失败 ' + (err.code || err.message));
    try { socket.destroy(); } catch (e) { /* ignore */ }
  });
  up.setTimeout(0);
}

// ───────────────────────────── 入口页 / 状态页 ─────────────────────────────
function launcherPage(t, d) {
  const target = `/vnc.html?resize=remote&reconnect=1&reconnect_delay=5000`
    + `&autoconnect=1&password=${encodeURIComponent(d.password)}`;
  return `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>正在进入桌面…</title>
<style>
html,body{margin:0;height:100%;background:#0f172a;color:#e2e8f0;
font-family:-apple-system,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif}
.wrap{height:100%;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:20px}
.ring{width:36px;height:36px;border-radius:50%;border:3px solid rgba(148,163,184,.22);
border-top-color:#38bdf8;animation:spin .9s linear infinite}
@keyframes spin{to{transform:rotate(360deg)}}
.tip{font-size:15px;color:#94a3b8;letter-spacing:.4px}
a{color:#38bdf8;text-decoration:none;font-size:14px}
a:hover{text-decoration:underline}
</style><noscript><meta http-equiv="refresh" content="0; url=/vnc.html"></noscript>
</head><body><div class="wrap">
<div class="ring"></div><div class="tip">正在进入桌面…</div>
<a id="m" href="/vnc.html">没有自动跳转？点这里</a>
</div>
<script>
var url = ${JSON.stringify(target)};
document.getElementById('m').href = url;
window.location.replace(url);
</script>
</body></html>`;
}

function statusPage(state) {
  const row = (k, v) => `<tr><td>${escapeHtml(k)}</td><td>${v}</td></tr>`;
  const badge = (ok, on, off) => ok
    ? `<span style="color:#0d9488;font-weight:600">${on}</span>`
    : `<span style="color:#dc2626;font-weight:600">${off}</span>`;
  return pageShell('网页桌面 · 状态',
    `<div class="code">fnwebdesk</div><h1>网页桌面</h1>
     <table>
       ${row('目标地址', `<code>${escapeHtml(state.target)}</code> ${badge(state.up, '可达', '不可达')}`)}
       ${row('部署脚本', state.deploy.deployed
          ? badge(true, '已部署', '') + `　<code>${escapeHtml(state.deploy.deployedAt)}</code>`
          : badge(false, '', '未检测到 /etc/fnwebdesk/deploy.conf'))}
       ${row('VNC / noVNC 端口', state.deploy.deployed
          ? `VNC <code>${state.deploy.vncPort}</code>　noVNC <code>${state.deploy.webPort}</code>（${escapeHtml(state.deploy.bind || '-')}）`
          : '-')}
       ${row('桌面模式', state.deploy.deployed
          ? (state.deploy.mode === 'gpu'
              ? `GPU 物理桌面 <code>${escapeHtml(state.deploy.display || ':0')}</code>（x11vnc）`
              : `${escapeHtml(state.deploy.mode || 'single')}（虚拟屏 Xvnc）`)
          : '-')}
       ${row('显示', state.deploy.deployed
          ? `${escapeHtml(state.deploy.resolution || '-')}　用户 <code>${escapeHtml(state.deploy.user || '-')}</code>`
          : '-')}
       ${row('服务状态', `vnc: ${badge(state.unitVnc === 'active', state.unitVnc, state.unitVnc || 'unknown')}　` +
          `web: ${badge(state.unitWeb === 'active', state.unitWeb, state.unitWeb || 'unknown')}`)}
       ${row('一键进入', state.autologin ? '已开启（入口页带密码跳转）' : '未开启（进 noVNC 连接面板手填密码）')}
       ${row('版本', `v${escapeHtml(state.version)}　端口 <code>${state.listenPort}</code>`)}
     </table>
     ${state.up ? '' : fixHint(state.deploy.unitVnc)}
     <h2>其它入口</h2>
     <p>直接打开 noVNC：<a href="/vnc.html">/vnc.html</a>　·
        接口：<a href="/_/api/state">/_/api/state</a></p>`
  );
}

function probe(t) {
  return new Promise((resolve) => {
    const started = Date.now();
    const sock = new net.Socket();
    let done = false;
    const finish = (ok, error) => {
      if (done) return;
      done = true;
      sock.destroy();
      resolve({ ok, ms: Date.now() - started, error: error || '' });
    };
    sock.setTimeout(2000);
    sock.once('connect', () => finish(true));
    sock.once('timeout', () => finish(false, '连接超时'));
    sock.once('error', (e) => finish(false, e.code || e.message));
    sock.connect(t.port, t.host);
  });
}

function unitState(unit) {
  return new Promise((resolve) => {
    if (!unit || process.platform === 'win32') return resolve('');
    execFile('systemctl', ['is-active', unit], { timeout: 1500 }, (err, stdout) => {
      resolve(String(stdout || '').trim() || (err && err.code === 'ENOENT' ? '' : 'unknown'));
    });
  });
}

// ───────────────────────────── 路由 ─────────────────────────────
async function handleUi(req, res, sub) {
  if (sub === '/healthz') { sendJson(res, 200, { ok: true, version: VERSION }); return; }

  if (sub === '/api/state') {
    const t = getTarget();
    const d = deployInfo();
    const [p, uv, uw] = await Promise.all([probe(t), unitState(d.unitVnc), unitState(d.unitWeb)]);
    sendJson(res, 200, {
      ok: true,
      version: VERSION,
      target: `${t.host}:${t.port}`,
      host: t.host,
      port: t.port,
      up: p.ok,
      latency: p.ms,
      error: p.error,
      autologin: !!d.password && d.autologin !== 'off',
      deploy: {
        deployed: d.deployed, webPort: d.webPort, vncPort: d.vncPort, bind: d.bind,
        resolution: d.resolution, user: d.user, locale: d.locale,
        deployedAt: d.deployedAt,
      },
      unitVnc: uv,
      unitWeb: uw,
      listenPort: LISTEN_PORT,
    });
    return;
  }

  if (sub === '/api/logs') { sendJson(res, 200, { ok: true, logs: RING.slice(-80) }); return; }

  // 静态资源（app/www）
  const rel = sub === '/' || sub === '' ? '/index.html' : sub;
  const safe = path.normalize(rel).replace(/^(\.\.[/\\])+/, '');
  const file = path.join(WWW_DIR, safe);
  if (!file.startsWith(WWW_DIR)) { sendText(res, 403, 'Forbidden'); return; }
  fs.readFile(file, (err, buf) => {
    if (err) { sendText(res, 404, 'Not Found'); return; }
    res.writeHead(200, {
      'Content-Type': file.endsWith('.html') ? 'text/html; charset=utf-8' : 'application/octet-stream',
      'Content-Length': buf.length,
      'Cache-Control': 'no-cache',
    });
    res.end(buf);
  });
}

async function handleRequest(req, res) {
  const url = req.url || '/';
  const sub = url.split('?')[0];

  if (sub === '/_') { res.writeHead(302, { Location: '/_/' }); res.end(); return; }

  if (sub === '/_/') {
    const t = getTarget();
    const d = deployInfo();
    const [p, uv, uw] = await Promise.all([probe(t), unitState(d.unitVnc), unitState(d.unitWeb)]);
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
    res.end(statusPage({
      version: VERSION, listenPort: LISTEN_PORT, target: `${t.host}:${t.port}`, up: p.ok,
      autologin: !!d.password && d.autologin !== 'off',
      deploy: d, unitVnc: uv, unitWeb: uw,
    }));
    return;
  }

  if (sub.startsWith('/_/')) { handleUi(req, res, sub.slice(2)); return; }

  const t = getTarget();
  const d = deployInfo();

  // 根路径永远由我们接管：
  //   有密码 + 一键进入 → 跳转页；否则 → 302 到 noVNC 客户端。
  // 绝不能直接透传给后端 —— Debian 的 novnc 包里没有 index.html，
  // 透传的结果是浏览器看到 websockify 的目录列表（Directory listing for /）。
  if (sub === '/' || sub === '/index.html') {
    if (d.password && d.autologin !== 'off') {
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' });
      res.end(launcherPage(t, d));
      return;
    }
    const q = url.indexOf('?') >= 0 ? url.slice(url.indexOf('?')) : '';
    res.writeHead(302, { Location: '/vnc.html' + q, 'Cache-Control': 'no-store' });
    res.end();
    return;
  }

  proxyHttp(req, res, t, url);
}

const server = http.createServer((req, res) => {
  handleRequest(req, res).catch((err) => {
    log('error', '请求处理异常: ' + (err && err.stack ? err.stack : err));
    if (!res.headersSent) sendText(res, 500, 'Internal Error');
    else { try { res.destroy(); } catch (e) { /* ignore */ } }
  });
});

server.on('upgrade', (req, socket, head) => {
  const sub = (req.url || '/').split('?')[0];
  if (sub.startsWith('/_/')) { socket.write('HTTP/1.1 404 Not Found\r\n\r\n'); socket.destroy(); return; }
  const t = getTarget();
  if (!t.port) { socket.write('HTTP/1.1 503 Service Unavailable\r\n\r\n'); socket.destroy(); return; }
  proxyUpgrade(req, socket, head, t, req.url);
});

// Node 18+ 默认 requestTimeout=300s；升级成 WebSocket 的 socket 虽然不受它管，
// 但 noVNC 之外的静态资源偶尔有慢请求，直接关掉更省心。
server.requestTimeout = 0;
server.headersTimeout = 0;

server.on('clientError', (err, socket) => {
  try { socket.end('HTTP/1.1 400 Bad Request\r\n\r\n'); } catch (e) { /* ignore */ }
});

// 监听地址：默认 ::（IPv6 通配，Linux 上同时接受 IPv4 映射连接，即双栈），
// 这样浏览器用 IPv4 或 IPv6 都能进；需要强制 IPv4-only 时设 FNWEBDESK_LISTEN_HOST=0.0.0.0。
const LISTEN_HOST = process.env.FNWEBDESK_LISTEN_HOST || '::';
let hostFallback = false;

server.on('error', (e) => {
  // 内核/容器禁用 IPv6 时 :: 会报 EAFNOSUPPORT；回退到 IPv4，别让整个应用起不来
  if (!hostFallback && LISTEN_HOST === '::' &&
      (e.code === 'EAFNOSUPPORT' || e.code === 'EADDRNOTAVAIL')) {
    hostFallback = true;
    log('warn', `监听 ${LISTEN_HOST} 失败（${e.code}），回退到 0.0.0.0（仅 IPv4）`);
    server.listen(LISTEN_PORT, '0.0.0.0', onListening);
    return;
  }
  log('error', `监听 ${LISTEN_PORT} 失败: ${e.message}`);
  process.exit(1);
});

function onListening() {
  const t = getTarget();
  const d = deployInfo();
  const a = server.address();
  const fam = a && a.family === 'IPv6' ? 'IPv6/IPv4 双栈' : '仅 IPv4';
  log('info', `fnwebdesk v${VERSION} 监听 ${LISTEN_HOST}:${LISTEN_PORT}（${fam}）`);
  log('info', `目标 ${t.host}:${t.port}｜部署信息 ${d.deployed ? '已读取' : '未找到'}｜一键进入 ${d.password && d.autologin !== 'off' ? '开' : '关'}`);
}

server.listen(LISTEN_PORT, LISTEN_HOST, onListening);

const shutdown = (sig) => {
  log('info', `收到 ${sig}，退出`);
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 1500).unref();
};
process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
