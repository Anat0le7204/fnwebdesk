# Changelog

格式遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [SemVer](https://semver.org/lang/zh-CN/)。

## [1.1.0] - 2026-11-22

首个公开发布版本。**1.0.x 是内部迭代，不建议再使用。**

### Added

- **拆分模式 `--split`**：`Xvnc` 与 `xfce4-session` 分成两个 unit。会话崩溃只重启会话，
  VNC 连接不中断；用 `--single` 显式回退。
- **`diagnose` 命令**：只读体检，输出单元状态（重启次数 / 退出码 / 启动时间）、端口与页面、
  近 N 小时重启记录、最近的「启动前后 20 分钟」精确窗口、关键错误、进程资源、WS 记录、结论。
  支持 `--hours N`（默认 2，事件在更早时不会漏）。
- **WebSocket 连接日志**：FPK 记录每次连接的建立与关闭，含**持续时长与断开方向**
  （`后端断开` / `浏览器断开` / `连接失败 ECONNREFUSED`），供事后定位。
- **`status` 增加「桌面会话」「运行模式」**：`xfce4-session` 运行时长可直接证明
  「关掉浏览器桌面仍在」。
- **免锁屏**：`/etc/X11/Xsession.d/99fnwebdesk-noblank` 关闭屏保/DPMS，并只清理
  **绑定在当前 DISPLAY** 的锁屏进程（`light-locker` / `xfce4-screensaver` / `xscreensaver`），
  XRDP 会话不受影响。
- **安装自检** `verify_units()`：单元缺 `StartLimitIntervalSec`、缺 `--heartbeat`、
  或服务未按新单元重启时直接告警。

### Changed

- **模式记忆**：`deploy.conf` 记录 `MODE=`，不带参数重跑 `install` 会沿用上次模式。
  此前每次 install 都回到单进程，改个密码就会把常驻桌面重建。
- 目录结构调整为 `deploy/` + `fpk/` + `tools/` + `docs/`，构建产物统一输出到 `dist/`。
- `StartLimitIntervalSec=0` + `RestartSec=2`：不再出现「连续失败 5 次后 systemd 放弃重启」。
- `websockify --heartbeat=30`（自动探测版本是否支持）、WS 隧道两端 `TCP keepalive`、
  入口页 `reconnect_delay=5000`、关掉 Node `requestTimeout`。
- Xvnc 放宽黑名单（`-BlacklistThreshold=1000 -BlacklistTimeout=1`）：本机回环场景下
  黑名单只会把一次认证抖动放大成持续不可用。
- `-MaxDisconnectionTime / -MaxConnectionTime / -MaxIdleTime` 显式钉成 `0`。

### Fixed

- **`install --split` 第二次执行被自己的端口挡住**：端口检查跑在停旧单元之前，
  且只停 `fnwebdesk-vnc`，而 split 模式下监听 5901 的是 `fnwebdesk-xvnc`。
  改为先按实际存在的单元全部停掉再判定。
- **`vncpasswd: 未找到命令`**：Debian 12 改名为 `tigervncpasswd` 并移入 `tigervnc-tools`。
  新增 `find_vncpasswd()` 兼容两个名字，该包单独补装且失败不致命。
- **中文被误判成英文**：`locale -a` 输出 `zh_CN.utf8`（无横杠），未归一化导致永不匹配。
- **打开应用显示 `Directory listing for /`**：Debian 的 `novnc` 包不含 `index.html`。
  FPK 根路径改为自己接管（有密码→跳转页，无密码→302 `/vnc.html`），部署脚本补入口页。
- **`/etc/fnwebdesk` 权限 0700 导致 FPK 读不到配置**：改为目录 0755、`deploy.conf` 0644，
  明文密码由 `passwd.plain` 的 0600 保护。
- **打包假成功**：`fnpack` 对 manifest 多行字段报错但退出码为 0，旧包残留导致误判成功。
  `tools/build.sh` 现在先删旧包、捕获输出、再解包比对版本号。
- **内层 `app.tgz` 归一化破坏 PNG**：只对文本文件转换换行，二进制跳过。

### Security

- VNC 始终 `-localhost`，只允许本机 websockify 连接；对外只暴露 FPK 的 6081。
- 密码文件 `0600`；`deploy.conf` 中的密码可用 `--autologin off` 关闭。

## [1.0.1] - 2026-11-15

### Fixed

- 打开应用看到 noVNC 目录列表；`/etc/fnwebdesk` 权限过高导致一键进入失效。

## [1.0.0] - 2026-11-15

### Added

- 首个可用版本：宿主机 noVNC 部署脚本 + 端口映射 FPK（HTTP 6081 → 6080，含 WebSocket）。
