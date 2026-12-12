# Changelog

格式遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [SemVer](https://semver.org/lang/zh-CN/)。

## [1.3.0] - 2026-12-12

### Added

- 支持直接以 HTTPS 监听 6081：证书放到 `/etc/fnwebdesk/tls/{fullchain.pem,privkey.pem}` 即自动启用，
  读不到时回退 HTTP（不会让应用起不来）；路径可用 `FNWEBDESK_TLS_CERT` / `FNWEBDESK_TLS_KEY` 覆盖。
  noVNC 走 https 后浏览器才提供安全上下文能力（如 `navigator.clipboard`），密码与画面也不再明文过公网。

### Changed

- 应用入口 `ui/config` 的 `protocol` 改为 `https`。

## [1.2.2] - 2026-12-11

### Security

- 入口不再把 VNC 密码拼进 URL：`/` 统一 302 到 noVNC，由它自己弹密码框。
  入口可能公网可达，密码不应进浏览器历史、反向代理日志与分享链接。
- `deploy.conf` 不再写入 `VNC_PASSWORD`。此前该文件是 0644，等于同机任何用户都能读到密码。
  `passwd.plain`（0600）仍是唯一明文存放点，`status --show-password` 改为从它取。
  `--autologin` 废弃：传了会告警并忽略。

### Removed

- 移除依赖密码的入口跳转页（`launcherPage`）。

## [1.2.1] - 2026-12-11

### Added

- FPK 入口改为双栈监听（默认 `::`）：有 IPv6 的机器可直接用 `http://[<ipv6>]:6081/` 访问；
  IPv6 不可用时自动回退 `0.0.0.0`，也可用 `FNWEBDESK_LISTEN_HOST` 强制 IPv4-only。

## [1.2.0] - 2026-12-04

### Added

- **GPU 物理桌面模式 `--gpu`**：用 `x11vnc` 接管 `startx` 已在显卡上拉起的 `Xorg :0`，
  适合 DP 接显示器或 **DP 诱骗器**。Xorg 生命周期完全由用户控制，脚本不停止/重启它。
- **Xauthority 自动探测**：`--xauth` → 从当前 `Xorg` 命令行解析 `-auth`
  （startx 的 `/tmp/serverauth.*`）→ 上次 `deploy.conf` → `~/.Xauthority` → `$XAUTHORITY`
  → GDM → `-auth guess`。unit 在记录的授权文件失效时也会自动回退 `guess`，
  startx 重启后通常不需要重跑 install。
- **`cleanup` 命令**：只清当前模式用不到的旧单元、`/etc/fnwebdesk/Xauthority` 和
  虚拟屏免黑屏片段；不碰用户 `~/.Xauthority`、`/tmp/serverauth.*`、密码文件或运行中的 Xorg。
- **模式/用户记忆增强**：不带 `--user` 重跑 `install` 会沿用上次部署的桌面用户；
  `--display` 也会按模式继承，`--gpu` 默认 `:0`，切回虚拟屏默认 `:1`。
- **`status` / `diagnose` 增加 GPU 段**：物理 X socket、Xauthority、Xorg/x11vnc 进程、
  `xrandr` 输出，方便判断诱骗器是否被识别。
- **GPU 模式的分辨率自适应**：noVNC 入口带 `resize=remote`，会请求服务端 `SetDesktopSize`。
  虚拟屏的 `Xvnc` 原生支持；`x11vnc` 会静默忽略，所以 GPU 模式改为优先使用 TigerVNC 的
  `X0tigervnc`（`tigervnc-scraping-server`），它用 XRandR 真正改分辨率，未安装时自动回落。
- **`--gpu-autostart`（GPU 模式下自启桌面）**：额外生成 `fnwebdesk-xorg.service`，由 systemd
  在 `tty2` 上用 logind 登录会话执行 `startx`，开机即有桌面，不必登录后手敲；
  `--no-gpu-autostart` 关闭，开关记在 `deploy.conf` 的 `GPU_AUTOSTART=`，`uninstall` 会一并清掉。

### Changed

- FPK 状态页显示「桌面模式」和物理 display；故障引导页按 `deploy.conf` 的
  `UNIT_VNC` 显示正确的单元名（`fnwebdesk-x11vnc` 或 `fnwebdesk-vnc`）。
- 测试改用非默认端口（15901/16080），避免在已部署本项目的机器上跑测试时和真实
  5901/6080 抢端口。
- 构建/图标脚本改用 `python3`（Debian 12 默认没有 `python` 命令）。
- 部署测试从 72 项增加到 98 项。
- GPU 模式不再强依赖 `x11vnc`：优先用 `tigervnc-scraping-server` 的 `X0tigervnc`，`x11vnc` 改为可选回落；
  `install --gpu` 只在两者都缺失时报错，GPU 依赖清单也不再默认安装 `x11vnc`。
- GPU 模式 `install` 会接管 `~/.xinitrc`：把会话启动的 `exec <命令>` 改写成 `setsid --wait <命令>`
  （原文件备份为 `~/.xinitrc.fnwebdesk-orig`，`uninstall` 时还原），让桌面会话脱离控制终端，
  避免后台进程读 tty 触发 `SIGTTIN` 把整个会话停住。

### Fixed

- GPU 模式下 noVNC「网页能打开、桌面连不上」：TigerVNC 的 `X0tigervnc` 默认开黑名单，
  本机固定间隔的裸 TCP 探活（连上即断、不做 RFB 握手）会被算作未认证连接，累计到
  `BlacklistThreshold`（默认 5）就把 `127.0.0.1` 拉黑，此后一律回 `RFB 3.3 + connection failed`。
  端口只监听 `127.0.0.1`，黑名单没有防爆破价值，单元里加 `-UseBlacklist=0`。

### Security

- GPU 模式继续使用 `x11vnc -localhost` + VNC 密码，对外仍只暴露 FPK 的 6081。
- `x11vnc` 只读现有 Xauthority，不复制、不修改、不删除用户的授权文件。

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
