# 设计说明

这份文档记录**为什么是这样做的**。安装、参数、排障见 [manual.md](manual.md)。

## 目标与约束

| 目标 | 约束 |
|---|---|
| 浏览器里能操控桌面 | 不能装客户端；浏览器只认 HTTP/WebSocket |
| 不改动用户已有环境 | 不能碰 XRDP（3389）、`~/.xsession`、`/etc/xrdp` |
| 不引入容器 | 用户明确要求宿主机部署，桌面就用已装的 XFCE |
| 关掉浏览器桌面还在 | 会话必须脱离「某个浏览器连接」独立存活 |
| 与应用中心集成 | 要有 FPK，点图标即开，且能诊断 |

## 组件选择

| 环节 | 选型 | 为什么 |
|---|---|---|
| 虚拟 X server | **TigerVNC (`Xtigervnc`)** | 自带 RFB，无需额外 X 扩展；`-rfbauth`、`-localhost`、黑名单、超时都可控 |
| 浏览器客户端 | **noVNC** | Debian 官方源有包，纯静态文件，不依赖 WebCodecs（老设备也能用） |
| WS↔TCP 桥 | **websockify** | 与 noVNC 同源维护，支持 `--heartbeat`、`--web` 静态托管 |
| 会话 | **XFCE** | 轻量，NAS 上跑得动；用户脚本已经装好 |
| 进程托管 | **systemd** | 崩溃自启、日志进 journal、`User=` 降权 |
| 应用入口 | **Node.js 零依赖反代** | FPK 运行环境自带 node；不用装任何 npm 包 |

**为什么不用 `vncserver` 包装脚本**：TigerVNC 1.12（Debian 12）的 `vncserver` 只认
`~/.vnc/config`，不支持 `-fg`；1.13 又改回命令行参数。跨版本行为不一致，
所以直接 `xinit ... -- Xtigervnc`，参数自己控制。

**为什么不用 Selkies / KasmVNC**：那两个走 WebCodecs，需要 HTTPS 安全上下文，
自签名证书会拦一道，且对浏览器版本敏感。noVNC 走普通 HTTP + canvas，兼容性最好。
（早期版本 `fnwebtop` 用过 Selkies，作为对照保留在 git 历史里。）

## 进程模型

### 单进程（默认）

```
systemd: fnwebdesk-vnc
  └─ xinit /etc/X11/Xsession xfce4-session -- Xtigervnc :1 ...
       ├─ Xtigervnc   ← X server（父）
       └─ xfce4-session ← 会话（xinit 的 client）
```

`xinit` 的语义：**client 退出时杀掉 server**。所以会话结束（崩溃、注销）会导致
整个 X 栈重建，浏览器那条 WebSocket 必然断一次。优点是一个 unit、简单。

### 拆分（`--split`）

```
systemd: fnwebdesk-xvnc      → Xtigervnc :1 -auth /etc/fnwebdesk/Xauthority
systemd: fnwebdesk-session   → /etc/X11/Xsession xfce4-session （DISPLAY=:1）
```

会话崩了只重启 session，**X server 不动，VNC 连接不断**，画面黑一下桌面就回来。
代价是多一个 `Xauthority`（脚本用 `od -An -tx1 -N16 /dev/urandom` 生成 cookie，
`xauth add` 写入，属主是桌面用户，0600）。

> 两种模式的单元不会共存：切换时会 `disable --now` 并删掉另一套，避免两个 X server 抢 `:1`。

### GPU 物理桌面（`--gpu`）

```
startx（用户手工执行，生命周期不归 fnwebdesk 管）
  └─ Xorg :0（GPU → DP 显示器 / DP 诱骗器）
       └─ xfce4-session

systemd: fnwebdesk-x11vnc → X0tigervnc -display :0 -rfbport 5901 -localhost
          （未装 tigervnc-scraping-server 时回落 x11vnc -display :0 -auth <Xauthority>）
systemd: fnwebdesk-web   → websockify 6080 → 127.0.0.1:5901
```

**为什么用 x11vnc 而不是 Xvnc**：Xvnc 自己创建虚拟 framebuffer，拿不到显卡的真实输出；
x11vnc 是“屏幕采集器”，直接读已存在的 Xorg。换成 DP 诱骗器后 Xorg 仍认为有输出，
x11vnc 不需要改参数。

两者都能采集现有 X，差别在于「客户端请求改分辨率」：noVNC 入口带 `resize=remote`，
会发 `SetDesktopSize`。x11vnc 对这个请求是静默忽略的（手册里没有该能力），
X0tigervnc 会真的用 XRandR 改 X 分辨率。因此后端优先选 `X0tigervnc`，没有它再回落 x11vnc。

**为什么不把 Xorg 也交给 systemd**：用户明确要求用 `startx` 管理物理桌面，而且
GPU 驱动/EDID/多屏布局属于宿主机环境，脚本不应该接管。`fnwebdesk-x11vnc` 只做两件事：
等 `/tmp/.X11-unix/X0` 出现、用 `-auth` 连上去。Xorg 退出时 x11vnc 跟着退出，
systemd 2 秒后重试；Xorg 重新 `startx` 后自动接回。

**Xauthority 从哪来**：优先级是 `--xauth` → 从当前 `Xorg` 命令行解析 `-auth`
（startx 常用 `/tmp/serverauth.*`，重启后能自动跟上）→ `deploy.conf` 的 `XAUTH` →
桌面用户 `~/.Xauthority` → `$XAUTHORITY` → `/run/user/<uid>/gdm/Xauthority` →
`-auth guess`。这个路径写进 unit，不会被复制到 `/etc`；unit 启动时如果该路径已不存在
（startx 重启后临时授权文件会变），会自动回退 `-auth guess`。

**切换边界**：`install --gpu` 只停/删 `fnwebdesk-vnc`、`fnwebdesk-xvnc`、
`fnwebdesk-session`，**不碰 Xorg/startx**；`install --single` 反向操作并回到 `:1`。
`cleanup` 只删旧模式残留的单元和 `/etc/fnwebdesk/Xauthority`，不碰用户的
`~/.Xauthority`、`/tmp/serverauth.*`、`~/.vnc/fnwebdesk.passwd`。

## 端口与信任边界

```
公网/局域网 ──▶ 6081 (FPK, Node)  ──▶ 6080 (websockify) ──▶ 5901 (Xvnc, 只监听 127.0.0.1)
```

- **5901 永远 `-localhost`**：Xvnc 不直接对外，只有 websockify 能连。
- **6080 默认只监听 127.0.0.1**：浏览器要经 FPK。`--bind 0.0.0.0` 可放开，但公网必须套 HTTPS 反代。
- **6081 是唯一对外入口**：FPK 负责入口页、状态页、故障引导。
- 三道认证：FPK 本身在飞牛应用体系内；noVNC 需要 VNC 密码；VNC 密码存在 `~/.vnc/fnwebdesk.passwd`（0600）。

**为什么不直接让浏览器连 6080**：`http://NAS:6080/` 在 Debian 的 `novnc` 包里是目录列表
（没有 `index.html`），而且没有地方放「一键进入」和「桌面没起来怎么办」。FPK 把这两件事解决了。

## 配置与持久化

| 路径 | 权限 | 作用 |
|---|---|---|
| `/etc/fnwebdesk/deploy.conf` | 0755 目录 / 文件 0644 | 端口、用户、模式、`AUTOLOGIN`、可选密码。FPK 以普通用户运行，必须可读 |
| `/etc/fnwebdesk/passwd.plain` | 0600 | 明文密码，重装时沿用，避免每次 install 换密码 |
| `/etc/fnwebdesk/Xauthority` | 0600（属主=桌面用户） | 拆分模式 Xvnc 的 X cookie；GPU 模式会删除 |
| `~/.vnc/fnwebdesk.passwd` | 0600 | VNC 实际校验的密码文件（Xvnc / x11vnc 共用） |
| `/tmp/serverauth.*` | Xorg 自己管理 | `startx` 生成的物理 X 授权；脚本只读，不复制不删除 |
| `~/.config/xfce4` | 用户 | 桌面配置，与 XRDP 共用（通常正是期望行为） |

`deploy.conf` 字段：

```ini
VNC_PORT=5901
WEB_PORT=6080
WEB_BIND=127.0.0.1
DESKTOP_USER=root
DISPLAY=:1
RESOLUTION=1920x1080
MODE=single            # single | split | gpu
XAUTH=/tmp/serverauth.XXXX  # 仅 gpu：x11vnc -auth 的值（可能是 guess）
AUTOLOGIN=on           # off 时不写 VNC_PASSWORD，FPK 只做转发
VNC_PASSWORD=...       # 仅 AUTOLOGIN=on
UNIT_VNC=fnwebdesk-x11vnc.service  # gpu 模式下 FPK 状态页要查的单元
```

## FPK 生命周期

```
install_init   → 建目录、检查 node
install_callback → 读 wizard 参数 → 写 settings.conf → render → 起服务
main start/stop/status → 由 ctl_stop / checkport 驱动
config_callback → 合并新参数 → 重渲染 → 重启
uninstall_*    → 停服务、按 --purge 决定是否删配置
```

`ctl_stop = true` 表示应用停止时调 `main stop`；`checkport = true` 让应用中心先确认 6081 空闲。
FPK **不负责启动桌面** —— 桌面归部署脚本的 systemd 单元管，两者解耦，所以升级/重装 FPK
不会把桌面重建掉。

## 为什么不能与 XRDP 共用同一个会话

XRDP 的会话是**按连接临时创建**的：用户登录时才 `Xvnc :10`（或 `Xorg`）起来，登出就销毁。
它不接受「外部已经有一个 X server，你接上去」这种用法。

要让网页和 RDP 看到同一个桌面，只有两条路：

1. **在容器/独立 display 里同时跑 xrdp 与 VNC**，共享同一个 `DISPLAY`；
2. **让 XRDP 连到常驻的 Xvnc**（改 `xrdp.ini` 的 `port=-1` 指向 `:1`），
   但这样 RDP 会话就绑死在这个 display 上，且要处理 Xauth。

两条都超出「非 root 应用能做的事」，也都要求改用户现有 XRDP 配置。本项目选择**不动它**：
另起 `:1`，两套桌面并存。想共享请自行改造，风险自负。

## 已知取舍

| 取舍 | 后果 |
|---|---|
| 单 display | 多人同时连看到同一个桌面（`-AlwaysShared`） |
| HTTP 明文 | 公网必须自己加反代 |
| `resize=remote` | 窗口大小随浏览器变，Xvnc 会重分配帧缓冲（1.12 有轻微内存增长） |
| 依赖 apt | 源不可用时安装失败，无离线包 |
| 锁屏被关掉 | 虚拟屏会话不锁屏（VNC 里锁上就解不开）；XRDP 不受影响 |
| GPU 模式绑定物理屏 | 分辨率随 Xorg/诱骗器 EDID，不随浏览器窗口变化；`startx` 重启后 Xauthority 会变，需要重跑 `install --gpu` |
