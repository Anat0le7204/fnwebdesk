'use strict';
/**
 * test-server.js —— 在没有 NAS 的情况下验证 app/server/server.js 的转发能力
 *
 * 造一个假后端（HTTP + 原始 WebSocket 握手回声），把 server.js 起在另一个端口，
 * 逐项验证：HTTP 转发、状态页、状态接口、WebSocket 隧道、一键进入页、后端挂掉时的 502 页。
 *
 * 用法：node tools/test-server.js
 */

const http = require('http');
const net = require('net');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');

const BACKEND_PORT = 16080;
const PROXY_PORT = 16081;
const DEAD_PORT = 16099;          // 没有服务监听，用来测 502
const PASSWORD = 'TestPass1';

let pass = 0, fail = 0;
const proxyLogs = [];   // 收集反代进程输出，用来验证 WS 日志
const ok = (m) => { console.log('  ✓ ' + m); pass++; };
const bad = (m) => { console.log('  ✗ ' + m); fail++; };
const check = (cond, m) => (cond ? ok(m) : bad(m));

function get(port, urlPath) {
  return new Promise((resolve) => {
    const req = http.request({ host: '127.0.0.1', port, path: urlPath, method: 'GET' }, (res) => {
      let body = '';
      res.on('data', (d) => { body += d; });
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body }));
    });
    req.on('error', (e) => resolve({ status: 0, headers: {}, body: String(e.code || e.message) }));
    req.setTimeout(5000, () => req.destroy(new Error('timeout')));
    req.end();
  });
}

/** 走代理做一次原始 WebSocket 握手，返回 { status, echoed } */
function wsEcho(port, urlPath, payload) {
  return new Promise((resolve) => {
    const sock = net.connect(port, '127.0.0.1', () => {
      sock.write(
        `GET ${urlPath} HTTP/1.1\r\n` +
        `Host: 127.0.0.1:${port}\r\n` +
        'Upgrade: websocket\r\nConnection: Upgrade\r\n' +
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'
      );
    });
    let buf = Buffer.alloc(0);
    let upgraded = false;
    const timer = setTimeout(() => { sock.destroy(); resolve({ status: 0, echoed: '' }); }, 5000);
    sock.on('data', (d) => {
      buf = Buffer.concat([buf, d]);
      if (!upgraded) {
        const s = buf.toString('latin1');
        const idx = s.indexOf('\r\n\r\n');
        if (idx < 0) return;
        upgraded = true;
        const status = Number((s.match(/^HTTP\/1\.1 (\d+)/) || [])[1] || 0);
        if (status !== 101) { clearTimeout(timer); sock.destroy(); resolve({ status, echoed: '' }); return; }
        sock.write(payload);
        return;
      }
      const text = buf.toString('utf8');
      if (text.includes(payload)) {
        clearTimeout(timer);
        sock.destroy();
        resolve({ status: 101, echoed: text });
      }
    });
    sock.on('error', () => { clearTimeout(timer); resolve({ status: 0, echoed: '' }); });
  });
}

function waitPort(port, tries) {
  return new Promise((resolve) => {
    let n = 0;
    const tick = () => {
      const s = net.connect(port, '127.0.0.1');
      s.once('connect', () => { s.destroy(); resolve(true); });
      s.once('error', () => {
        s.destroy();
        if (++n >= tries) resolve(false); else setTimeout(tick, 150);
      });
    };
    tick();
  });
}

// 测试只在 HTTP 下跑：免得本机 /etc/fnwebdesk/tls 有真实证书时被 TLS 接管
process.env.FNWEBDESK_TLS_CERT = '/nonexistent/cert.pem';
process.env.FNWEBDESK_TLS_KEY = '/nonexistent/key.pem';

function startProxy(env) {
  const child = spawn(process.execPath, [path.join(__dirname, '..', 'fpk', 'app', 'server', 'server.js')], {
    env: Object.assign({}, process.env, { PORT: String(PROXY_PORT) }, env),
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  child.stdout.on('data', (d) => {
    proxyLogs.push(String(d));
    if (process.env.VERBOSE) process.stdout.write('[proxy] ' + d);
  });
  child.stderr.on('data', (d) => process.env.VERBOSE && process.stderr.write('[proxy] ' + d));
  return child;
}

(async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'fnwebdesk-'));
  const deployConf = path.join(tmp, 'deploy.conf');
  // 先写一个「没有密码」的部署信息，测纯转发
  fs.writeFileSync(deployConf, 'WEB_PORT=16080\nVNC_PORT=5901\nAUTOLOGIN=on\nRESOLUTION=1920x1080\nDESKTOP_USER=root\n');
  const settings = path.join(tmp, 'settings.conf');
  fs.writeFileSync(settings, 'TARGET_HOST=127.0.0.1\nTARGET_PORT=16080\n');

  // ---- 假后端：HTTP + 原始 upgrade 回声 ----
  const backend = http.createServer((req, res) => {
    if (req.url === '/') { res.writeHead(200, { 'Content-Type': 'text/html' }); res.end('BACKEND-INDEX'); return; }
    if (req.url === '/vnc.html') { res.writeHead(200, { 'Content-Type': 'text/html' }); res.end('NOVNC-PAGE'); return; }
    res.writeHead(404); res.end('nope');
  });
  backend.on('upgrade', (req, socket) => {
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n');
    socket.on('data', (d) => socket.write(d));
    socket.on('error', () => socket.destroy());
  });
  await new Promise((r) => backend.listen(BACKEND_PORT, '127.0.0.1', r));

  let proxy = startProxy({ FNWEBDESK_DEPLOY_CONF: deployConf, FNWEBDESK_SETTINGS: settings });
  if (!await waitPort(PROXY_PORT, 40)) { bad('代理没起来'); process.exit(1); }

  console.log('1) HTTP 转发');
  let r = await get(PROXY_PORT, '/');
check(r.status === 302 && (r.headers.location || '').startsWith('/vnc.html?'), 'GET / 直接 302 到 noVNC（不透传目录页）');
  r = await get(PROXY_PORT, '/vnc.html');
  check(r.status === 200 && r.body === 'NOVNC-PAGE', 'GET /vnc.html 透传');
  r = await get(PROXY_PORT, '/app/ui.js');
  check(r.status === 404, '其它路径照常透传（后端 404 就 404）');
  check(!/x-frame-options/i.test(JSON.stringify(r.headers)), '去掉了 X-Frame-Options（可被 fnOS 内嵌）');

  console.log('2) 应用自己的页面');
  r = await get(PROXY_PORT, '/_/');
  check(r.status === 200 && r.body.includes('网页桌面'), '状态页可打开');
  r = await get(PROXY_PORT, '/_/api/state');
  let st = {};
  try { st = JSON.parse(r.body); } catch (e) { /* ignore */ }
  check(r.status === 200 && st.ok === true, '/_/api/state 返回 JSON');
  check(st.target === '127.0.0.1:16080', '状态里目标地址正确：' + st.target);
  check(st.up === true, '状态里显示后端可达');
  check(st.deploy && st.deploy.deployed === true, '读到了 deploy.conf');
check(st.autologin === undefined, 'API 不再暴露 autologin 字段（密码不预填）');
  r = await get(PROXY_PORT, '/_');
  check(r.status === 302, '/_ 跳转到 /_/');

  console.log('3) WebSocket 隧道');
  const ws = await wsEcho(PROXY_PORT, '/websockify', 'PING-12345');
  check(ws.status === 101, '升级握手返回 101');
  check(ws.echoed.includes('PING-12345'), '双向数据能透传（noVNC 画面就靠这个）');
  await new Promise((rb) => setTimeout(rb, 300));
  const wlog = proxyLogs.join('');
  check(wlog.includes('WS 建立'), '建连有日志（WS 建立）');
  check(wlog.includes('WS 关闭'), '断连有日志（WS 关闭，含持续时长）');

  console.log('3.1) 桌面重启后仍能重新连上（模拟 Xvnc 崩溃重启）');
  // 关掉旧后端：先掐断残留连接（close 会一直等连接结束，容易卡住），再释放监听
  try { backend.closeAllConnections && backend.closeAllConnections(); } catch (e) { /* ignore */ }
  backend.close();
  await new Promise((r4) => setTimeout(r4, 300));
  const backend2 = http.createServer((req, res) => { res.writeHead(200); res.end('BACKEND-2'); });
  backend2.on('upgrade', (req, socket) => {
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n');
    socket.on('data', (d) => socket.write(d));
    socket.on('error', () => socket.destroy());
  });
  // 端口刚释放时可能还在 TIME_WAIT，重试几次再判定失败
  let listened = false;
  for (let i = 0; i < 10 && !listened; i++) {
    try {
      await new Promise((r5, rj) => {
        const onErr = (e) => { backend2.removeListener('error', onErr); rj(e); };
        backend2.once('error', onErr);
        backend2.listen(BACKEND_PORT, '127.0.0.1', () => { backend2.removeListener('error', onErr); r5(); });
      });
      listened = true;
    } catch (e) {
      await new Promise((r6) => setTimeout(r6, 200));
    }
  }
  check(listened, '模拟重启：后端重新监听成功');
  const ws2 = await wsEcho(PROXY_PORT, '/websockify', 'AFTER-RESTART');
  check(ws2.status === 101, '代理在后端消失又回来后仍能建立新连接');
  check(ws2.echoed.includes('AFTER-RESTART'), '新连接的数据照常透传');

  console.log('4) 一键进入（deploy.conf 里有密码时）');
  fs.writeFileSync(deployConf, 'WEB_PORT=16080\nVNC_PORT=5901\nAUTOLOGIN=on\nVNC_PASSWORD=' + PASSWORD + '\n');
  r = await get(PROXY_PORT, '/');
check(!r.body.includes('正在进入桌面'), '根路径不再返回跳转页，直接 302');
check(!(r.headers.location || '').includes('password'), '重定向 URL 不带密码');
check((r.headers.location || '').includes('reconnect_delay=5000'), '重连间隔仍是 5 秒');
  r = await get(PROXY_PORT, '/_/api/state');
  st = JSON.parse(r.body);
check(!r.body.includes('一键进入'), '状态页不再显示一键进入');

  console.log('5) 根路径永远不暴露目录列表');
  fs.writeFileSync(deployConf, 'WEB_PORT=16080\nVNC_PORT=5901\nAUTOLOGIN=off\nVNC_PASSWORD=' + PASSWORD + '\n');
  r = await get(PROXY_PORT, '/');
  check(r.status === 302, 'AUTOLOGIN=off 时 / 返回 302（不是后端的目录页）');
check((r.headers.location || '').startsWith('/vnc.html?resize=remote'), '重定向到带参数的 /vnc.html：' + r.headers.location);
  check(r.body !== 'BACKEND-INDEX', '没有再透传后端根路径');

  console.log('5.1) 没有 deploy.conf（FPK 先装、还没部署脚本）时同样不裸奔');
  const noConf = startProxy({ FNWEBDESK_DEPLOY_CONF: path.join(tmp, 'not-exist.conf'), FNWEBDESK_SETTINGS: settings });
  proxy.kill('SIGTERM');
  await new Promise((r0) => setTimeout(r0, 300));
  proxy = noConf;
  await waitPort(PROXY_PORT, 40);
  r = await get(PROXY_PORT, '/');
check(r.status === 302 && (r.headers.location || '').startsWith('/vnc.html?'), '无部署信息也 302 到 /vnc.html');
  r = await get(PROXY_PORT, '/_/api/state');
  st = JSON.parse(r.body);
  check(st.deploy.deployed === false, '状态里如实显示未部署');
check(!(r.headers.location || '').includes('password'), '无密码时也不预填');

  console.log('6) 后端挂掉时给引导页');
  proxy.kill('SIGTERM');
  await new Promise((r2) => setTimeout(r2, 300));
  proxy = startProxy({ FNWEBDESK_DEPLOY_CONF: deployConf, FNWEBDESK_SETTINGS: path.join(tmp, 'dead.conf') });
  fs.writeFileSync(path.join(tmp, 'dead.conf'), 'TARGET_HOST=127.0.0.1\nTARGET_PORT=' + DEAD_PORT + '\n');
  await waitPort(PROXY_PORT, 40);
  // 根路径现在固定 302 到 /vnc.html，所以故障页要在 /vnc.html 上验证
  r = await get(PROXY_PORT, '/vnc.html');
  check(r.status === 502, '返回 502');
  check(r.body.includes('fnwebdesk-deploy.sh'), '页面里有修复命令');
  check(r.body.includes(String(DEAD_PORT)), '页面里显示了目标端口');

  proxy.kill('SIGTERM');
  try { backend.close(); } catch (e) { /* 可能已经关过 */ }
  try { backend2.close(); } catch (e) { /* ignore */ }
  await new Promise((r3) => setTimeout(r3, 200));
  try { fs.rmSync(tmp, { recursive: true, force: true }); } catch (e) { /* ignore */ }

  console.log('');
  console.log(`结果：通过 ${pass} 项，失败 ${fail} 项`);
  process.exit(fail === 0 ? 0 : 1);
})().catch((e) => {
  console.error('测试异常：', e);
  process.exit(1);
});
