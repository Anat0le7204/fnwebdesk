<div align="center">

<img src="docs/icon-preview.png" width="96" alt="fnwebdesk">

# fnwebdesk

**把你的飞牛 NAS 变成一台「打开浏览器就能用」的桌面**

在应用中心点一下，新标签页里就是完整的 XFCE 桌面 —— 鼠标、键盘、剪贴板、中文输入都能用。<br>
不用装 VNC / RDP 客户端，不用 Docker，不碰你现有的 XRDP。

[![License](https://img.shields.io/badge/license-MIT-059669.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-fnOS%20%7C%20Debian%2012-0891b2.svg)](#兼容性)
[![Shell](https://img.shields.io/badge/shell-bash%204%2B-4EAA25.svg)](deploy/fnwebdesk-deploy.sh)
[![Tests](https://img.shields.io/badge/tests-129%20assertions-blue.svg)](tools/)
[![Version](https://img.shields.io/badge/version-1.3.0-orange.svg)](CHANGELOG.md)

[快速开始](#快速开始) · [架构](#架构) · [配置](#配置项) · [排障](docs/manual.md#5-断连排查novnc-顶部显示无法连接到服务器) · [常见问题](#常见问题) · [English](README.en.md)

</div>

---

## 这是什么

飞牛 fnOS 上常见的远程桌面做法是装 **XRDP**（3389）。它的问题是：**RDP 是二进制协议，浏览器打不开**，外网一般也不通 3389，必须装客户端。

`fnwebdesk` 换了一条路：在 NAS 上起一个 VNC 后端，再用 noVNC 把画面转成 **WebSocket** 推到浏览器。于是：

- 应用中心里出现「网页桌面」图标，点开就是桌面（`type: url`，新标签页）；
- 端口只有 **6081**，**HTTPS**（证书放进 `/etc/fnwebdesk/tls/` 即自动启用，读不到则回退 HTTP），
  手机、iPad、任何浏览器都能连；**IPv4/IPv6 双栈**，IPv6 用 `https://[<ipv6>]:6081/`；
  想强制 IPv4-only：设 `FNWEBDESK_LISTEN_HOST=0.0.0.0`；
- **关掉浏览器，桌面还留在 NAS 上** —— 下次打开还是原来那个，窗口都在。

它支持两种桌面来源：

| 模式 | 桌面从哪来 | 适合 |
|---|---|---|
| 默认（`single` / `--split`） | 虚拟屏 `Xvnc :1` | 没有接显示器，纯远程使用 |
| **GPU 物理桌面（`--gpu`）** | 显卡上的 `Xorg :0`，由 `startx` 拉起 | 本机 DP 接显示器，或接 **DP 诱骗器** 让 GPU 持续渲染 |

```
虚拟屏：浏览器 ──HTTP/WS──▶ fnwebdesk.fpk:6081 ──WS──▶ websockify:6080 ──TCP──▶ Xvnc :1 ──▶ XFCE
GPU   ：浏览器 ──HTTP/WS──▶ fnwebdesk.fpk:6081 ──WS──▶ websockify:6080 ──TCP──▶ x11vnc :0 ──▶ Xorg（GPU）──▶ XFCE
```

![架构图](docs/images/architecture.svg)

## 特性

| | |
|---|---|
| **零客户端** | 浏览器直接开，无需 VNC Viewer / Remote Desktop |
| **不用 Docker** | 部署脚本直接用宿主机的 XFCE，服务由 systemd 托管 |
| **会话常驻** | Xvnc / x11vnc 不会因为「最后一个客户端离开」而退出；关标签页、换设备都接同一个桌面 |
| **GPU 物理桌面** | `--gpu` 接管 `startx` 的 `:0`，显示器换成 DP 诱骗器也能继续渲染；装了 `tigervnc-scraping-server` 时后端换成 `X0tigervnc`，分辨率能随浏览器窗口自适应 |
| **与 XRDP 共存** | 不修改 `~/.xsession`、`/etc/xrdp`、3389，两套桌面互不干扰 |
| **应用中心入口** | 附带 FPK，装完在应用中心点图标即可；带状态页 `/_/` 与故障引导 |
| **中文开箱可用** | 自动探测 `zh_CN.UTF-8` 并挂载宿主 CJK 字体，中文界面不变方块 |
| **可诊断** | `diagnose` 一条命令收集单元状态、端口、重启记录、OOM、WS 断连方向 |

## 快速开始

> 前置：飞牛 fnOS（Debian 12 底）、已装 XFCE（没有的话加 `--with-desktop`）、root 权限。

**1. 部署服务**（在 NAS 上）

```bash
git clone https://github.com/Anat0le7204/fnwebdesk.git
cd fnwebdesk
sudo bash deploy/fnwebdesk-deploy.sh install
```

脚本会：`apt-get` 装 `tigervnc-standalone-server / novnc / websockify / xinit / dbus-x11` → 写两个 systemd 单元 → 启动 → 自检 → 打印密码。预期结尾：

```
============================================================
 访问地址 : http://127.0.0.1:6080/vnc.html
 桌面用户 : root   显示 :1   分辨率 1920x1080
 访问密码 : xxxxxxxxx
============================================================
```

**1.1 用本机显卡的物理桌面（可选）**

如果你已经在物理终端执行过 `startx`，桌面由显卡输出（DP 接显示器或诱骗器），
让 fnwebdesk 接管这个 `:0` 即可：

```bash
# 先在物理终端 startx，确认已经有 /tmp/.X11-unix/X0
sudo bash deploy/fnwebdesk-deploy.sh install --gpu --display :0 --user 你的桌面用户
```

脚本只会停掉旧的 `fnwebdesk-vnc` / `fnwebdesk-xvnc` 单元，**不会停止或重启你的 Xorg**。
切换、回滚与残留清理见 [手册 2.7](docs/manual.md#gpu-mode)。

**2. 装应用入口**

把 `dist/fnwebdesk.fpk` 传到 NAS，应用中心 → 手动安装。没有现成的包就自己打：

```bash
make build        # 产物在 dist/fnwebdesk.fpk
```

**3. 打开**

应用中心点「网页桌面」→ 直接进桌面（入口页会把密码带给 noVNC）。

想先在电脑上验证服务本身：

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:6080/vnc.html   # 200
```

## 常用命令

```bash
sudo bash deploy/fnwebdesk-deploy.sh status [--show-password]   # 状态 / 端口 / 会话时长 / 密码
sudo bash deploy/fnwebdesk-deploy.sh install --gpu              # 切到 GPU 物理桌面（默认 :0）
sudo bash deploy/fnwebdesk-deploy.sh install --single           # 从 GPU 回滚到虚拟屏
sudo bash deploy/fnwebdesk-deploy.sh passwd 新密码               # 改密码（不断开桌面）
sudo bash deploy/fnwebdesk-deploy.sh restart                    # 重启服务（桌面会重建）
sudo bash deploy/fnwebdesk-deploy.sh logs                       # 最近日志
sudo bash deploy/fnwebdesk-deploy.sh cleanup                    # 清理旧模式残留文件
sudo bash deploy/fnwebdesk-deploy.sh diagnose --hours 12         # 断连排查（只读）
sudo bash deploy/fnwebdesk-deploy.sh uninstall [--purge]        # 卸载
```

## 配置项

| 选项 | 默认 | 说明 |
|---|---|---|
| `--resolution 1920x1080` | `1920x1080` | 虚拟屏分辨率；`--gpu` 下由 Xorg/显示器决定 |
| `--user root` | `root` | 桌面以哪个系统用户运行；不写时沿用上次部署的用户 |
| `--vnc-port 5901` | `5901` | VNC 端口，**始终只监听 127.0.0.1** |
| `--web-port 6080` | `6080` | noVNC 端口；FPK 默认反代到它 |
| `--bind 127.0.0.1` | `127.0.0.1` | 设成 `0.0.0.0` 可局域网直连 6080（不建议公网） |
| `--password xxx` | 沿用上次 / 随机 | VNC 密码，只允许字母数字与 `_ . ! @ -` |
| `--display :1` | `:1` | 使用哪个 X display；`--gpu` 默认 `:0` |
| `--xauth 文件` | 自动探测 | `--gpu` 模式下 x11vnc 使用的 Xauthority（startx 常在 `/tmp/serverauth.*`） |
| **`--gpu`** | 关 | **GPU 物理桌面：接管 startx 起的 `:0`，适合显示器/DP 诱骗器** |
| **`--gpu-autostart`** | 关 | **配合 `--gpu`：额外生成 `fnwebdesk-xorg.service`，由 systemd 在 tty2 拉起 startx，开机即有桌面** |
| `--no-gpu-autostart` | — | 关掉上次的自动启动（开关记在 `deploy.conf` 的 `GPU_AUTOSTART=`） |
| `--split` | 关 | 拆分模式：Xvnc 常驻、会话独立重启（会话崩了连接不断） |
| `--single` | — | 显式回退到单进程虚拟屏模式 |
| `--with-desktop` | 关 | 没装 XFCE 时顺手装上 |

密码**不写入** `deploy.conf`、也**不预填**进入口 URL：注册完点图标进桌面时，由 noVNC
自己弹框问一次（`--autologin` 已废弃）。入口可能公网可达，密码不该进浏览器历史和代理日志。

模式会记在 `deploy.conf` 的 `MODE=` 里：**之后不带参数重跑 `install` 会沿用上次的模式**，不会因为改密码把常驻桌面重建掉。

## GPU 物理桌面 / DP 诱骗器

`--gpu` 不启动虚拟屏，而是接管 `startx` 已经在显卡上拉起的 `Xorg :0`（默认用 **x11vnc**；装了 `tigervnc-scraping-server` 时优先用 TigerVNC 的 **`X0tigervnc`**，见下方「分辨率自适应」）：

```
startx → Xorg :0（GPU → DP 显示器 / 诱骗器）→ XFCE
                          ▲
                 x11vnc :5901 ── websockify :6080 ── FPK :6081
```

- **显示器和诱骗器不需要改任何代码**：只要 Xorg 认为 DP 有输出，x11vnc 就能采集画面；
  换诱骗器后如果 Xorg 没自动识别，重启一次 `startx` 即可。
- **分辨率自适应**：noVNC 入口带 `resize=remote`，会把浏览器窗口尺寸作为 `SetDesktopSize`
  发给服务端。`x11vnc` 对这个请求是静默忽略的，`X0tigervnc` 会用 XRandR 真的改分辨率——
  所以装了 `tigervnc-scraping-server` 时会自动优先用它，没装则保持原行为。
- **不支持剪贴板（这是取舍，不是 bug）**：GPU 后端 `X0tigervnc`（TigerVNC 1.12 的 x0vncserver）
  不实现 VNC 剪贴板（cut text），所以浏览器与远端之间**无法复制粘贴**。官方的 `vncconfig` 也救不了：
  它依赖 X 服务器上的 VNC 扩展，而该扩展只有 TigerVNC 自己的 `Xvnc` 才提供，GPU 模式接管的是真实 Xorg。
  需要剪贴板只能把后端换回 `x11vnc`（自带双向同步），代价是失去真正的 `SetDesktopSize`。
- **不会动你的 Xorg**：脚本只管理 `fnwebdesk-x11vnc.service`，`install --gpu` 不会停止/重启
  `startx` 或 `Xorg`。
- **开机自启（可选）**：加 `--gpu-autostart` 会额外生成 `fnwebdesk-xorg.service`，由 systemd 在
  `tty2` 上用 logind 登录会话执行 `startx`，开机就有桌面，不用登录后手敲；物理屏回控制台按
  `Ctrl+Alt+F1`。关掉：`install --gpu --no-gpu-autostart`。
- **会话不会被冻住**：`install --gpu` 会检查 `~/.xinitrc`，把会话启动的 `exec <命令>` 改写成
  `setsid --wait <命令>`（原文件备份为 `~/.xinitrc.fnwebdesk-orig`，`uninstall` 时还原）。
  这样桌面会话不再持有控制终端——否则会话里任何后台进程去读 tty（典型如某个应用 spawn 了
  `bash -i`），内核就会向整个进程组发 `SIGTTIN`，整个桌面进入 stopped，表现为「Xorg 还活着、
  网页还连着，但画面彻底冻住」，而且 `kill -CONT` 恢复后立刻又被冻住。
- **安全回滚**：`install --single` 会停掉 x11vnc、恢复虚拟屏 Xvnc，并自动把 display 切回 `:1`，
  不会去抢物理 `:0`。
- **清残留**：`cleanup` 只删除本应用旧模式生成的单元、`/etc/fnwebdesk/Xauthority` 和
  虚拟屏免黑屏片段，不碰 `~/.Xauthority`、`~/.vnc/fnwebdesk.passwd` 和正在运行的 Xorg。

完整的切换前检查、验证命令和诱骗器更换步骤见
[手册 2.7](docs/manual.md#gpu-mode)。

## 和你原来的 XRDP 是什么关系

**两套独立会话，互不影响。** 本项目的桌面是 display `:1`，XRDP 的会话按连接临时创建，两者不共享窗口；脚本不碰 `/etc/xrdp`、`~/.xsession`、3389。

想「同一个桌面既能 RDP 又能网页」需要额外改造（非 root 进程接管不了别人已有的 X 会话），思路见 [docs/architecture.md](docs/architecture.md#为什么不能与-xrdp-共用同一个会话)。

## 常见问题

<details>
<summary><b>打开应用看到 <code>Directory listing for /</code>？</b></summary>

Debian 的 `novnc` 包里**没有 `index.html`**。1.0.1 起两侧都处理了：FPK 的根路径自己接管（有密码走跳转页、没密码 302 到 `/vnc.html`），部署脚本也会补一个带标记的入口页。
</details>

<details>
<summary><b>报 <code>vncpasswd: 未找到命令</code>？</b></summary>

Debian 12 把它改名成 `tigervncpasswd` 并拆进了 `tigervnc-tools`。脚本会自动补装并同时识别两个名字；手工修：

```bash
apt-get install -y tigervnc-tools && ls -l /usr/bin/tigervncpasswd
```
</details>

<details>
<summary><b>用一阵子页面显示「无法连接到服务器」？</b></summary>

那是 RFB/WebSocket 断了，不是浏览器问题。先跑 `diagnose --hours 12` 看第 6 段「WS 记录」，`后端断开` = 桌面侧先挂，`浏览器断开` = 网络/标签页先断。完整成因与处理见 [手册第 5 节](docs/manual.md#5-断连排查novnc-顶部显示无法连接到服务器)。
</details>

<details>
<summary><b>GPU 模式下换诱骗器/重启 startx 后连不上？</b></summary>

`startx` 的 Xauthority 常在 `/tmp/serverauth.*`，重启后会换文件。x11vnc 单元在记录的
文件失效时会自动回退 `-auth guess`；如果仍连不上，重新跑一次 `install --gpu`
（会重新探测并重启 x11vnc），或在部署时用 `--xauth` 固定一个 `XAUTHORITY` 文件。
`status` / `diagnose` 会显示物理 X socket 和授权文件。
</details>

<details>
<summary><b>关掉浏览器，桌面会丢吗？</b></summary>

不会。Xvnc 的三个超时（`MaxDisconnectionTime / MaxConnectionTime / MaxIdleTime`）显式钉成 `0`，会话在 systemd 里跑。用 `status` 看「桌面会话」那行，关掉浏览器后运行时长应继续增长。
</details>

<details>
<summary><b>能被公网访问吗？</b></summary>

能，但**必须走 HTTPS**：把证书放进 `/etc/fnwebdesk/tls/`（`fullchain.pem` + `privkey.pem`），
应用会自己以 TLS 监听 6081；证书缺失时它退回 HTTP，那种状态别暴露到公网（密码和画面都是明文）。
WebSocket 由应用自己转发，不用再套反代。详见[手册 3.4](docs/manual.md#34-用-https-打开证书放置与续期)。
</details>

## 目录结构

```
.
├── deploy/
│   └── fnwebdesk-deploy.sh      # root 部署脚本（唯一需要传到 NAS 的文件）
├── fpk/                         # 飞牛应用包工程
│   ├── manifest                 # 应用元信息、端口、入口
│   ├── app/                     # server.js（反代）、UI 配置、图标
│   ├── cmd/                     # 9 个生命周期脚本
│   ├── config/                  # privilege / resource
│   └── wizard/                  # 安装与设置向导
├── tools/
│   ├── build.sh                 # 打包 + 全部自测
│   ├── test-deploy.sh           # 部署脚本沙箱测试（98 项）
│   ├── test-server.js           # 反代功能测试（31 项）
│   ├── make_icons.py            # 生成图标
│   └── fix_package.py           # 归一化权限/换行（Windows 打包必需）
├── docs/
│   ├── manual.md                # 完整手册（安装、参数、排障、FAQ）
│   ├── architecture.md          # 设计决策与数据结构
│   └── images/architecture.svg
├── Makefile
└── .github/workflows/ci.yml
```

## 兼容性

| 项 | 要求 / 已验证 |
|---|---|
| 系统 | Debian 12 (bookworm)，飞牛 fnOS 1.x |
| 桌面 | XFCE 4.18（`xfce4-session`），其它 X 会话理论上可用但未验证 |
| TigerVNC | 1.12（Debian 12 仓库版）；1.13 亦可，参数兼容 |
| x11vnc | Debian 12 仓库版（**可选**：`--gpu` 模式优先用 `tigervnc-scraping-server` 的 `X0tigervnc`，没装才回落它） |
| tigervnc-scraping-server | Debian 12 仓库版（可选；`--gpu` 模式下提供 `X0tigervnc`，支持分辨率自适应） |
| 架构 | x86_64 已验证；arm64 理论上可用（依赖同源包） |
| Node.js | 仅打包/自测需要，**运行时不依赖** |
| 端口 | 5901（仅本机）、6080（默认仅本机）、6081（FPK 入口，HTTPS，IPv4/IPv6 双栈） |

## 开发

```bash
make test     # 语法检查 + 两套功能测试（不需要 NAS）
make build    # 打包 dist/fnwebdesk.fpk（会先跑测试）
make icons    # 重新生成图标（需要 Pillow）
```

测试都是在沙箱里跑的：桩程序替换 `systemctl / apt-get / id / getent`，用 Node 真监听端口冒充 VNC 与 noVNC，因此 **Windows / macOS 也能验证 Linux 上的主流程**。

## 已知限制

- **单用户**：一个 display、一套会话；多人同时连会看到同一个桌面（`-AlwaysShared`）。
- **无 TLS**：`http://` 明文。公网部署请自己套反向代理。
- **依赖 apt 源**：装依赖失败多半是源不可用，先换源再重试。
- **桌面与 XRDP 不共享**（见上文）。
- **剪贴板**在部分浏览器需要用户手势后才同步（浏览器安全策略，非本项目可控）。

## Roadmap

- [ ] 子路径部署（`/desktop/` 挂在现有反代下）
- [ ] 多用户 / 多 display 管理
- [ ] 一键 HTTPS（内置 Caddy 反代模板）
- [ ] 桌面会话快照与恢复

## 致谢

- [TigerVNC](https://tigervnc.org/) —— 虚拟 X server
- [noVNC](https://novnc.com/) / [websockify](https://github.com/novnc/websockify) —— 浏览器里的 RFB
- [XFCE](https://xfce.org/) —— 轻量桌面
- [飞牛 fnOS](https://www.fnnas.com/) —— FPK 应用规范

## License

[MIT](LICENSE)。运行时依赖通过 apt 安装，各自遵循上游许可证。
