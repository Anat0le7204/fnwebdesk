# 完整手册

> 安装、参数、排障、FAQ 都在这里。想先了解整体设计，看 [architecture.md](architecture.md)；
> 想快速跑起来，看 [README](../README.md)。

两个东西配合使用，**全程不用 Docker**：

| 交付物 | 作用 | 跑在哪 | 权限 |
|---|---|---|---|
| `deploy/fnwebdesk-deploy.sh` | 起一个虚拟屏 + XFCE + TigerVNC + noVNC，注册成 systemd 服务 | 宿主机 | **root** |
| `dist/fnwebdesk.fpk` | 把上面那个 noVNC 端口映射成应用中心里的入口（含 WebSocket 转发、状态页；密码由 noVNC 连接面板输入） | 应用中心 | 普通应用用户 |

```
浏览器 ──HTTP/WS──▶ dist/fnwebdesk.fpk :6081 ──▶ 127.0.0.1:6080 (websockify + noVNC)
                                                   └──▶ 127.0.0.1:5901 (Xvnc) ──▶ XFCE
```

---

## 1. 为什么这么拆

多数人在飞牛上装远程桌面走的是 **XFCE + XRDP（3389）**。XRDP 是二进制 RDP 协议，
浏览器说不了；要「浏览器里看桌面」，得换成 VNC 的 HTML5 客户端（noVNC）。

> 本项目不要求你先装过任何东西 —— 只要系统里有 XFCE 就行（`--with-desktop` 可代装）。
> 如果你已经用脚本装了 XRDP，那正好：它不受影响，两套桌面并存。

两条硬约束决定了拆法：

1. **装 X server / 起 systemd 服务需要 root。** FPK 的普通应用（`run-as: package`）
   拿不到这种权限，所以「部署」只能是 root 脚本，不能塞进应用。
2. **飞牛的应用入口必须由一个「属于该应用的端口」提供。** 如果 noVNC 直接监听
   `0.0.0.0:6080`，谁都能连、也没有应用中心里的图标和登录态。所以让一个轻量反代
   （本 FPK）占住 6081，把请求转给只监听本机的 6080。

这样还有个附带好处：**桌面服务永远只暴露在 127.0.0.1**，外网只能从应用入口进。

---

## 2. 部署脚本

### 2.1 用法

```bash
# 传到 NAS 上，用 root 跑
bash deploy/fnwebdesk-deploy.sh install

# 常用变体
bash deploy/fnwebdesk-deploy.sh install --resolution 2560x1440
bash deploy/fnwebdesk-deploy.sh install --bind 0.0.0.0          # 允许局域网直连 6080
bash deploy/fnwebdesk-deploy.sh install --user nasadmin          # 桌面以自己的账号跑（共享它的家目录）
bash deploy/fnwebdesk-deploy.sh install --password Abc12345      # 改 VNC 密码（入口不预填，进桌面手输）
bash deploy/fnwebdesk-deploy.sh install --with-desktop           # 没装 XFCE 时顺手装
bash deploy/fnwebdesk-deploy.sh install --gpu --display :0       # GPU 物理桌面（startx 已拉起 :0）
bash deploy/fnwebdesk-deploy.sh status --show-password
bash deploy/fnwebdesk-deploy.sh passwd 新的八位密码
bash deploy/fnwebdesk-deploy.sh cleanup
bash deploy/fnwebdesk-deploy.sh logs
bash deploy/fnwebdesk-deploy.sh uninstall --purge
```

| 参数 | 默认 | 说明 |
|---|---|---|
| `--resolution` | `1920x1080` | 虚拟屏分辨率（`--gpu` 下由 Xorg/显示器决定） |
| `--vnc-port` | `5901` | VNC 端口，**始终只监听 127.0.0.1** |
| `--web-port` | `6080` | noVNC 网页端口 |
| `--bind` | `127.0.0.1` | 网页监听地址；`0.0.0.0` 才能局域网直连 |
| `--user` | `root` | 桌面以哪个系统用户跑；不写时沿用上次部署的用户 |
| `--password` | 沿用上次 / 随机 8 位 | VNC 协议只认前 8 位 |
| `--autologin` | — | **已废弃**：入口不再预填密码，传了会告警并忽略 |
| `--display` | `:1`（`--gpu` 为 `:0`） | X display 号，和 XRDP 用的不冲突 |
| `--xauth` | 自动探测 | `--gpu` 模式使用的 Xauthority；startx 常在 `/tmp/serverauth.*` |
| `--gpu` | 关 | GPU 物理桌面：接管已存在的 Xorg `:0`，支持 DP 诱骗器 |
| `--gpu-autostart` | 关 | 配合 `--gpu`：systemd 在 tty2 上拉起 `startx`，开机即有桌面 |
| `--no-gpu-autostart` | — | 关掉自动启动（开关记在 `deploy.conf`） |
| `--split` | 关 | Xvnc 常驻、会话独立重启 |
| `--single` | — | 从 GPU/拆分模式回退到单进程虚拟屏 |

### 2.2 它到底做了什么

1. `apt-get install`：`tigervnc-standalone-server`、`tigervnc-common`、`novnc`、
   `websockify`、`xinit`、`xauth`、`dbus-x11`、`xfonts-base`（**用 Debian 仓库的包，
   不去 GitHub 下载**，国内网络更稳）。
   另外单独补 `tigervnc-tools`：Debian 12 把 `vncpasswd` 改名成 `tigervncpasswd`
   并拆进了这个包（`tigervnc-common` 里只有 `tigervncconfig`）。这步失败不致命，
   脚本会再按两个名字找一遍。
2. 检查 `xfce4-session` 是否存在（没有就报错，`--with-desktop` 才会装桌面）。
3. 生成 VNC 密码文件 `<家目录>/.vnc/fnwebdesk.passwd`（`vncpasswd -f`，0600），
   明文另存 `/etc/fnwebdesk/passwd.plain`（0600，重装时沿用，避免每次换密码）。
4. 写两个 unit 并 `enable --now`：

```ini
# fnwebdesk-vnc.service
ExecStartPre=-/bin/sh -c 'rm -f /tmp/.X1-lock /tmp/.X11-unix/X1'
ExecStart=/usr/bin/xinit /etc/X11/Xsession xfce4-session -- /usr/bin/Xtigervnc :1 \
    -geometry 1920x1080 -depth 24 -rfbport 5901 -localhost \
    -SecurityTypes VncAuth -rfbauth /root/.vnc/fnwebdesk.passwd -AlwaysShared -desktop "Web Desk"

# fnwebdesk-web.service
ExecStart=/usr/bin/websockify --web=/usr/share/novnc 127.0.0.1:6080 127.0.0.1:5901
```

> 用 `xinit + Xtigervnc` 而不是 `vncserver`：TigerVNC 1.12（Debian 12 自带）的
> `vncserver` 只认 `~/.vnc/config`、不支持命令行传 `-fg`，而 1.13 又改回命令行语义。
> 直接调 `xinit`/`Xtigervnc` 两个版本行为一致，也不在 `~/.vnc` 里留一堆状态文件。

5. 写 `/etc/fnwebdesk/deploy.conf`（0644，FPK 会读）：

```ini
DISPLAY=:1
VNC_PORT=5901
WEB_PORT=6080
WEB_BIND=127.0.0.1
RESOLUTION=1920x1080
DESKTOP_USER=root
LOCALE=zh_CN.UTF-8
AUTOLOGIN=on
VNC_PASSWORD=ab12cd34
```

6. 健康检查：等 5901 / 6080 起来，再 `GET /vnc.html` 看是否 200，失败会直接打印
   `journalctl` 尾部，不用自己翻日志。

### 2.3 用普通用户跑桌面（不用 root）

默认 `--user root`，图省事但权限最大。换成普通账号只要重跑一次 install：

```bash
# 换成你自己的飞牛账号（家目录、权限都照它的来）
bash deploy/fnwebdesk-deploy.sh install --user 你的用户名

# 或者专门建一个干净账号（推荐）
useradd -m -s /bin/bash webdesk
bash deploy/fnwebdesk-deploy.sh install --user webdesk
```

脚本会做这几件事，不用手工改：

| 位置 | 变化 |
|---|---|
| `fnwebdesk-vnc.service` | `User=` / `Environment=HOME=` 换成新用户的 |
| `<新家目录>/.vnc/fnwebdesk.passwd` | 密码文件改写到新用户家目录，属主是它 |
| `/etc/fnwebdesk/deploy.conf` | 记下 `DESKTOP_USER=新用户`，`status` / `passwd` / `uninstall` 都跟着用它 |
| 密码 | **沿用原来的**（明文备份在 `/etc/fnwebdesk/passwd.plain`），不会因为换用户变掉 |

验证：

```bash
bash deploy/fnwebdesk-deploy.sh status --show-password      # 看 DESKTOP_USER
systemctl show -p User -p Environment fnwebdesk-vnc  # 看实际生效的 User/HOME
ps -o user,cmd -C Xtigervnc                          # 进程属主应是新用户
```

要注意的几点：

- **家目录必须存在且可写**，否则脚本直接报错（`getent passwd <user>` 取不到或目录不在）。
- 桌面里能看到什么文件，取决于这个用户的权限 —— NAS 共享目录也按它的身份访问。
- XFCE 的配置存在该用户家目录的 `~/.config/xfce4`。如果这个账号平时也用 XRDP
  登录桌面，两边共用同一份配置（这通常是好事）。
- root 那次的 `/root/.vnc/fnwebdesk.passwd` 会留着，不需要可以删。
- 切回 root：`bash deploy/fnwebdesk-deploy.sh install --user root`。
- 非 root 运行时，unit 里的 `ExecStartPre` 用了 systemd 的 `+` 前缀（以 root 执行），
  用来建 `/tmp/.X11-unix` 和清 X 锁文件 —— 否则普通用户起 Xvnc 会报
  `Could not create directory /tmp/.X11-unix` 或 `server already running`。

### 2.4 与你原来的 XRDP 互不影响

- 不碰 `/etc/xrdp`、`~/.xsession`、3389 端口；
- 用的是**另一个 display（`:1`）**，XRDP 登录时建的是它自己的会话；
- 所以「RDP 进去的桌面」和「浏览器里的桌面」是两个独立会话 —— 这也是任何非 root
  程序都改不了的事实：XRDP 的会话按连接临时创建，别人接管不了。

### 2.5 关掉浏览器，桌面会保留吗？会。

这是这套部署的基本性质，不是附加功能：

- **Xvnc 不会因为"没有客户端"而退出**：`-MaxDisconnectionTime / -MaxConnectionTime /
  -MaxIdleTime` 三个超时默认都是 `0`（关闭），脚本又显式钉了一遍；
- **会话跑在 systemd 里**，不是挂在某个浏览器标签页上：`xfce4-session` 是独立进程，
  浏览器只是"看画面的客户端"；
- **noVNC 重连等于重新接上同一块屏幕**：RFB 协议里客户端连的是显示号 `:1`，
  换一个浏览器、换一台电脑打开，看到的都是同一个桌面。

验证（最直接）：

```bash
# 1) 打开桌面，随便开两个窗口（终端 / 文件管理器）
# 2) 关掉浏览器标签页，等十几分钟
# 3) 看会话还在不在、跑了多久
bash deploy/fnwebdesk-deploy.sh status
#    输出里有一行：xfce4-session 已运行 00:15:32；窗口/程序都在 NAS 上，与浏览器无关
# 4) 再从飞牛桌面点「网页桌面」→ 原来的窗口都还在
```

**什么会重置它**（这几件事发生时，桌面会被重建、窗口消失）：

| 操作 | 影响 |
|---|---|
| `deploy/fnwebdesk-deploy.sh install` / `restart` | 重启服务，会话重建 |
| `systemctl restart fnwebdesk-vnc` | 同上 |
| `xfce4-session` 自己退出（崩溃 / 点了注销） | 同上，systemd 2 秒后重建一个空桌面 |
| Xvnc 崩溃 | 同上（极少见；`diagnose` 里 `NRestarts` 会涨） |
| 切换模式（`--split` / `--single`） | 单元整套换掉，会话必然重建 |

**还有一件最容易被误认为"桌面没了"的事：锁屏。** 桌面空闲一段时间后，
`light-locker` / `xfce4-screensaver` 会把屏幕锁上；而通过 VNC 解锁需要输入系统账户
密码，VNC 连接本身又没有 PAM 会话——root 或没设密码的账户根本解不开，看起来就像
"打不开了"。脚本生成的 `/etc/X11/Xsession.d/99fnwebdesk-noblank` 里已经处理：

- `xset s off -dpms`：不黑屏；
- 只杀掉**绑定在 `:1` 上的**锁屏进程（读 `/proc/<pid>/environ` 里的 `DISPLAY` 比对），
  **XRDP 会话里的同名进程不受影响**；
- 整段逻辑用 `FNWEBDESK_SESSION=1` 标记包住，只有本服务的会话才执行。

反过来说：**只要不重启服务、会话不崩，关多少次浏览器都不影响桌面**。
如果重开时连不上（但服务其实还在），那是 `Target closed` 那类问题——见第 5 节。

**想更进一步：会话崩了也不重建 X 栈。** 默认是单进程模式（`xinit` 一起拉起 Xvnc 和
会话），会话一退出整条链就重来。可以换成拆分模式：

```bash
bash deploy/fnwebdesk-deploy.sh install --split     # Xvnc 常驻，会话单独重启
bash deploy/fnwebdesk-deploy.sh install --single    # 回退（要显式指定）
```

模式会记在 `deploy.conf` 的 `MODE=` 里：**之后不带参数重跑 `install`（比如改密码、
换用户）会沿用上次的模式**，不会悄悄切回单进程把桌面重建掉——这点很要紧，早期版本
就是每次 install 都回到单进程。

### 2.6 中文

脚本自己探测宿主的 locale（注意 `locale -a` 输出的是 `zh_CN.utf8`，需要归一化后比较）：
有 `zh_CN.UTF-8` 就写进 unit 的 `Environment`，
外加 `LANGUAGE=zh_CN:zh`，XFCE 菜单就是中文；没有就退回 `C.UTF-8`（界面英文，
中文文件名照常显示，因为字体用的是宿主的 `fonts-noto-cjk` / `fonts-wqy-*`）。

<a id="gpu-mode"></a>

### 2.7 GPU 物理桌面模式（`--gpu`，含 DP 诱骗器）

**适用场景**：NAS 有独立显卡，DP 口接了显示器；或者以后换成 **DP 诱骗器（dummy plug）**，
让显卡以为一直有显示器，从而持续渲染。桌面由你在物理终端执行的 `startx` 拉起，
fnwebdesk 只负责把这块真实屏幕转成网页。

不想每次开机都自己登录敲 `startx`，加 `--gpu-autostart`：脚本会额外生成
`fnwebdesk-xorg.service`，由 systemd 在 `tty2` 上用 logind 登录会话执行 `startx`，
开机即有桌面（物理屏想回控制台按 `Ctrl+Alt+F1`）。关掉用 `--no-gpu-autostart`，
开关记在 `deploy.conf` 的 `GPU_AUTOSTART=` 里；`uninstall` 会一并移除该单元。

**关于 `~/.xinitrc`**：GPU 模式 `install` 会检查它，若会话是用 `exec <命令>` 启动的，会改写成
`setsid --wait <命令>`，原文件备份为 `~/.xinitrc.fnwebdesk-orig`（`uninstall` 时还原）。
原因是 `startx` 会把 tty 作为整个会话的控制终端继承下去，会话里一旦有后台进程组读终端
（例如某个应用 spawn 了 `bash -i`），内核会向整个进程组发 `SIGTTIN`，整个桌面进入 stopped，
表现为「Xorg 还活着、网页还连着、但画面彻底冻住」，而且 `kill -CONT` 后立刻又被冻住。
`setsid --wait` 让会话在全新会话里运行、不持有控制终端，从机制上消除这个故障。

```
startx → Xorg :0（GPU → DP 显示器 / 诱骗器）→ XFCE
                        ▲
               x11vnc :5901 ── websockify :6080 ── FPK :6081
```

和虚拟屏模式的本质区别：

| | 虚拟屏（默认） | GPU 物理桌面（`--gpu`） |
|---|---|---|
| X server | `Xvnc :1`，由 fnwebdesk 启动 | `Xorg :0`，由你的 `startx` 启动 |
| 谁管 X 生命周期 | systemd 单元 | **你自己**（脚本不停止/重启 Xorg） |
| 分辨率 | `--resolution` 可改 | 由 Xorg/显示器/诱骗器 EDID 决定 |
| VNC 后端 | TigerVNC `Xvnc` | `X0tigervnc`（首选，支持分辨率自适应）；未装则回落 `x11vnc` |
| 显示器 | 不需要 | DP 显示器或 DP 诱骗器 |

#### 2.7.1 切换前检查

```bash
# 1) 物理桌面必须在跑，且是 :0（你的 startx 默认一般就是 :0）
ls -l /tmp/.X11-unix/X0
ps -eo pid,user,args | grep -E '[X]org|[s]tartx'

# 2) 确认当前部署信息（记下用户、密码、端口）
sudo bash deploy/fnwebdesk-deploy.sh status --show-password

# 3) 确认 Xorg 的授权文件（startx 常写成 /tmp/serverauth.XXXX）
ps -eo args= | sed -n 's/.*[X]org .*:0 .*-auth \([^ ]*\).*/\1/p'
```

`--gpu` 会按以下顺序找 Xauthority：`--xauth` 参数 → 从当前 `Xorg` 命令行里的 `-auth`
读取（startx 常是 `/tmp/serverauth.*`，startx 重启后能自动跟上）→ 上次 `deploy.conf`
里的 `XAUTH` → 桌面用户的 `~/.Xauthority` → `$XAUTHORITY` →
`/run/user/<uid>/gdm/Xauthority`。都找不到才退回 `x11vnc -auth guess`。

#### 2.7.2 安全切换（不重启、不丢 Xorg）

```bash
# 先备份配置和旧单元（可随时回滚）
sudo cp -a /etc/fnwebdesk "/root/fnwebdesk-backup-$(date +%Y%m%d-%H%M%S)"
sudo cp -a /etc/systemd/system/fnwebdesk-*.service /root/ 2>/dev/null || true

# 保持物理桌面运行，直接切；脚本只停掉旧的 fnwebdesk Xvnc 单元
sudo bash deploy/fnwebdesk-deploy.sh install --gpu --display :0 --user 你的桌面用户

# 如果 Xauthority 特殊，显式指定（示例）
sudo bash deploy/fnwebdesk-deploy.sh install --gpu --display :0 \
    --user 你的桌面用户 --xauth /tmp/serverauth.XXXXXX
```

脚本会做这些事：

1. 安装 `x11vnc`（以及 noVNC / websockify；密码文件继续用 `~/.vnc/fnwebdesk.passwd`）；
2. 停用并删除 `fnwebdesk-vnc` / `fnwebdesk-xvnc` / `fnwebdesk-session` 旧单元，
   以及 `fnwebdesk-*.service.bak*` / `.save` 旧备份；
3. 删除旧 Xvnc 的 `/etc/fnwebdesk/Xauthority` 和虚拟屏免黑屏片段；
4. 写 `fnwebdesk-x11vnc.service`（`-display :0 -localhost -rfbauth ... -forever -shared`）；
5. 启动 x11vnc + websockify，做端口和 `/vnc.html` 自检。

**它不会做**：停止/重启 `Xorg`、`startx`、`xfce4-session`；不会删除你的
`~/.Xauthority`、`~/.vnc/fnwebdesk.passwd` 或 `/tmp/serverauth.*`。

验证：

```bash
sudo bash deploy/fnwebdesk-deploy.sh status
systemctl status fnwebdesk-x11vnc fnwebdesk-web
journalctl -u fnwebdesk-x11vnc -n 50 --no-pager
```

浏览器打开 FPK 入口，或直接访问 `http://127.0.0.1:6080/vnc.html`。

#### 2.7.3 换 DP 诱骗器

诱骗器对软件是透明的：它让 DP 口保持“有显示器”的 EDID，Xorg 继续渲染，
x11vnc 继续采集。推荐顺序：

1. 先关机/注销，插上诱骗器，再开机执行 `startx`（最稳，Xorg 会按诱骗器 EDID 建屏）；
2. 如果热插拔后画面没了，重启一次 `startx`；
3. `startx` 重启后 `/tmp/serverauth.*` 会换文件；unit 会先尝试记录的路径，失效则
   自动回退 `-auth guess`。如果仍连不上，重新跑一次 `install --gpu` 刷新授权路径
   （或部署时用固定的 `XAUTHORITY` + `--xauth`）；
4. 用 `xrandr --display :0` 确认诱骗器输出的分辨率。

#### 2.7.4 回滚与残留清理

```bash
# 回到虚拟屏（会自动用 :1，避免抢物理 :0）
sudo bash deploy/fnwebdesk-deploy.sh install --single

# 或回到拆分模式
sudo bash deploy/fnwebdesk-deploy.sh install --split

# 只清理旧模式残留（不影响当前模式和运行中的 Xorg）
sudo bash deploy/fnwebdesk-deploy.sh cleanup
```

`cleanup` 会删除：不属于当前模式的 `fnwebdesk-*` 单元、旧单元备份
（`fnwebdesk-*.service.bak*` / `.save`）、非 split 模式下的 `/etc/fnwebdesk/Xauthority`、
GPU 模式下的 `99fnwebdesk-noblank`，以及 **PID 已不存在**的旧虚拟屏 `:1` 锁文件和 socket。
它**不会**删除 `~/.Xauthority`、`/tmp/serverauth.*`、`~/.vnc/fnwebdesk.passwd`。

彻底卸载：

```bash
sudo bash deploy/fnwebdesk-deploy.sh uninstall --purge
```

如果确实要手工清理已退出的旧虚拟屏残留锁文件，先确认没有 Xvnc 进程，再删：

```bash
pgrep -a Xtigervnc || true
rm -f /tmp/.X1-lock /tmp/.X11-unix/X1
```

> 不要在 Xorg 还运行时删除 `/tmp/serverauth.*`，否则 x11vnc 会失去授权。

**画面不刷新/局部花屏（少见）**：个别 GPU/合成器组合对 XDamage 支持不好，可临时在
`fnwebdesk-x11vnc.service` 的 `x11vnc` 参数里加 `-noxdamage` 后
`systemctl daemon-reload && systemctl restart fnwebdesk-x11vnc`。下次重跑 `install --gpu`
会覆盖这个手工改动，需要长期使用请把参数反馈到脚本里。

**已知限制：剪贴板**。GPU 模式的 VNC 后端 `X0tigervnc`（TigerVNC 1.12 的 x0vncserver）
不实现 VNC 剪贴板（cut text），浏览器与远端之间不能复制粘贴。TigerVNC 官方的剪贴板桥
`vncconfig` 也帮不上忙：它依赖 X 服务器上的 VNC 扩展，而该扩展只有 TigerVNC 自己的 `Xvnc`
提供；GPU 模式接管的是真实 Xorg，没有这个扩展。若剪贴板是硬需求，只能把后端换回 `x11vnc`
（自带 X 选区 ↔ VNC 剪贴板双向同步），代价是失去客户端驱动的分辨率自适应。

---

## 3. 端口映射 FPK

### 3.1 装完是什么样

应用中心出现 **网页桌面**，点开新标签页就是桌面。它做三件事：

- **反向代理**：`/` 及所有路径 → `127.0.0.1:6080`，**包含 WebSocket**（noVNC 的画面
  走 `/websockify`，握手和双向数据都透传）。
- **不预填密码**：`/` 统一 302 到 `vnc.html?autoconnect=1&resize=remote`，密码由 noVNC
  自己弹框问。密码不进 URL（不会落进浏览器历史、代理日志、分享链接），
  `deploy.conf` 里也不再保存。
- **状态页 `/_/`**：目标地址、systemd 两个单元的状态、分辨率、部署时间、延迟；
  桌面没起来时给出能照着敲的修复命令。

### 3.2 配置

安装向导只问「noVNC 地址 + 端口」，**留空会自动从 `deploy.conf` 读端口**，所以正常
流程一路下一步就行。之后在「应用中心 → 网页桌面 → 设置」里可以改，留空 = 不变。

改了部署脚本的端口，不用动应用设置：重跑
`bash deploy/fnwebdesk-deploy.sh install --web-port 6090` 后，应用每次请求都会重新读
`deploy.conf`（状态页和首页跳转逻辑即时生效）。

### 3.3 为什么 noVNC 只能通过 FPK 访问

部署脚本默认把 noVNC 绑在 `127.0.0.1:6080`，VNC 绑在 `127.0.0.1:5901`，
外部只能访问 FPK 的 6081。想局域网直连就 `--bind 0.0.0.0` 重跑一次。

**IPv6**：FPK 入口默认监听 `::`（IPv6 通配），Linux 上同时接受 IPv4 映射连接，即双栈。
只要 NAS 有 IPv6 地址，手机/电脑直接 `http://[<ipv6>]:6081/` 就能访问，无需额外配置。
若内核/容器禁用了 IPv6，应用会自动回退到 `0.0.0.0`（仅 IPv4）；也可以用环境变量
`FNWEBDESK_LISTEN_HOST=0.0.0.0` 强制 IPv4-only。

---

### 3.4 用 HTTPS 打开（证书放置与续期）

把证书放进 `/etc/fnwebdesk/tls/` 再重启应用，6081 就以 TLS 监听，`http://` 会被直接拒掉：

```bash
sudo install -d -o root -g fnwebdesk -m 750 /etc/fnwebdesk/tls
sudo install -o root -g fnwebdesk -m 640 /path/fullchain.crt /etc/fnwebdesk/tls/fullchain.pem
sudo install -o root -g fnwebdesk -m 640 /path/example.com.key /etc/fnwebdesk/tls/privkey.pem
sudo appcenter-cli stop fnwebdesk && sudo appcenter-cli start fnwebdesk
```

- `fullchain.pem` 要含中间证书（Let's Encrypt 的 `fullchain.crt` 是 3 张）；只放叶子证书会让部分客户端校验失败。
- 目录 `750`、文件 `640`、属组 `fnwebdesk`：应用以该用户运行，既读得到，又不给其他用户。
- 路径可用 `FNWEBDESK_TLS_CERT` / `FNWEBDESK_TLS_KEY` 覆盖；读不到时自动回退 HTTP（日志里有 warn，应用不会起不来）。
- **续期后**重跑上面两条 `install` 再重启应用——证书只在启动时读入，不会热加载。
- 应用入口 `ui/config` 的 `protocol` 是 `https`：如果从 IP 打开会报证书不匹配（证书只签了域名），用域名访问。

## 4. 包结构

```
fnwebdesk/
├── fnwebdesk-deploy.sh          # ★ root 部署脚本（独立交付，不进 fpk）
├── manifest                     # appname / 端口 6081 / 入口 / 依赖 nodejs_v26
├── ICON.PNG / ICON_256.PNG
├── app/
│   ├── server/server.js         # 反代（HTTP + WebSocket + 状态页）
│   ├── lib/libatomic.so.1       # Node 26 缺这个库，随包带一份
│   └── ui/config                # 桌面入口：http / 6081 / 根路径
├── cmd/                         # 9 个生命周期脚本
│   ├── main                     # 启动 / 停止 / 状态（Node 进程 + 端口兜底）
│   ├── install_callback         # 写 settings.conf（端口可自动继承 deploy.conf）
│   └── config_callback          # 留空不变 + 重启进程
├── wizard/                      # 安装 / 设置 / 卸载向导
├── config/{privilege,resource}  # run-as: package，无 docker-project
├── tools/                       # 打包、图标、两套自动化测试
└── docs/
```

---

## 5. 断连排查：noVNC 顶部显示「无法连接到服务器」

先说结论：**这不是浏览器的问题，是"浏览器 → noVNC"的链路断了**。noVNC 顶部那条
状态栏对应的是 RFB/WebSocket 连接状态，它一变红，说明这条链上的某一环没了：

```
浏览器 ──WS──▶ dist/fnwebdesk.fpk(6081) ──WS──▶ websockify(6080) ──TCP──▶ Xvnc(5901) ──▶ XFCE
```

### 5.1 常见成因（按实际遇到概率排序）

| # | 成因 | 典型表现 | 证据（diagnose 里看哪一段） |
|---|---|---|---|
| 1 | **systemd 放弃了重启**：默认 10 秒内失败 5 次就停手，单元停在 `failed` | 断一次之后**再也连不上**，必须手动 restart | 第 1 节 `failed`，或提示「单元是旧版脚本生成的」 |
| 2 | **Xvnc / XFCE 会话退出**（会话崩溃、点了注销、dbus 挂了） | 先是画面冻结，然后断开，几秒后自动重连出一个空桌面 | 第 1 节 `NRestarts` 增长 + 第 3 节的重启记录 |
| 3 | **空闲连接被中间设备回收**（NAT / 防火墙 / 反向代理，几分钟无包就断） | 人不在的时候断，一动鼠标才发现要刷新 | 第 2 节全通、第 4 节无错误 → 属于这一段 |
| 4 | **内存不足被 OOM**（大分辨率 + 浏览器/IDE 开很多） | 随机时间断，桌面里的窗口全没 | 第 4 节 `OOM:` 行、`dmesg` |
| 5 | **Xvnc 黑名单**：同一来源失败 5 次后静默丢弃后续连接 | 页面秒断，控制台报 `code 1000, reason: Target closed`，但端口是通的 | 第 6 节 WS 记录 + websockify 的 `Target closed connection` |
| 6 | **X 锁文件残留**导致重启失败 | 重启循环，日志里 `server already running` | 第 4 节关键字 `lock` / `already running` |
| 7 | **`/tmp` 被清理 / 磁盘满** | Xvnc 起不来或会话异常退出 | 第 4 节 `no space`、`cannot open display` |

### 5.2 可复现的排查步骤

故障发生时（页面已经显示断开），在 NAS 上执行：

```bash
bash deploy/fnwebdesk-deploy.sh diagnose
```

它只读、不改任何东西，输出六段：单元状态（含 `NRestarts` / 上次退出码 / 启动时间）、
端口与页面、最近 2 小时的重启记录、关键错误（含 OOM）、进程资源、**结论**。

按结论分支处理：

| 结论 | 处理 |
|---|---|
| 提示单元是旧版生成的 / 停在 `failed` | `bash deploy/fnwebdesk-deploy.sh install`（幂等，密码不变）。旧单元没有 `StartLimitIntervalSec=0`，systemd 放弃后就永远起不来 |
| `NRestarts` 一直涨 | 看第 4 节最后一条错误；`journalctl -u fnwebdesk-vnc -n 100` 找首次失败原因 |
| 服务侧全绿（端口通、页面 200） | 断开在「浏览器 → 入口」这段：看 FPK 状态页 `http://NAS:6081/_/` 的延迟，或浏览器直接刷新（noVNC 会自动重连） |
| 有 `OOM` | 降分辨率（`--resolution 1600x900`）、加内存，或减少桌面里常开的程序 |

想现场复现"断了之后能不能自己回来"，可以手动制造一次：

```bash
systemctl restart fnwebdesk-vnc     # 模拟 Xvnc 崩溃重启
# 浏览器不要刷新，看页面是否在 2~3 秒内自动恢复；桌面里的程序会被重置（会话是新的）
systemctl restart fnwebdesk-web     # 模拟入口重启：只断 WS，桌面本身不受影响
```

第二种情况（只重启 web）应该**无缝恢复**：Xvnc 一直在跑，noVNC 重连上来还是原来那个桌面。

### 5.3 已经做的稳定性加固

| 加固 | 解决的是 |
|---|---|
| `StartLimitIntervalSec=0`（两个单元） | 成因 1：不会再"放弃重启" |
| `Restart=always` + `RestartSec=2` | 崩了 2 秒内回来 |
| `ExecStartPre=+` 清 `/tmp/.X1-lock`、建 `/tmp/.X11-unix` | 成因 5 / 6 里的锁残留 |
| `websockify --heartbeat=30`（版本支持时自动加） | 成因 3 + 及时发现半死连接 |
| FPK 的 WS 隧道两端 `setKeepAlive(30s)` | 成因 3：空闲连接不被 NAT 回收 |
| noVNC 跳转页带 `reconnect=1&reconnect_delay=2000` | 断开后 2 秒自动重连，不用手动刷新 |
| `/etc/X11/Xsession.d/99fnwebdesk-noblank`（仅本会话） | 长时间无人操作黑屏，被误判成"断了" |

> 这套组合的语义是：**桌面进程死了 → systemd 2 秒拉起，noVNC 2 秒重连；
> 只是网络抖一下 → keepalive/心跳撑住，或重连后回到原桌面**。

### 5.4 读 WS 日志判断"是谁先断的"

FPK 会把每一次 WebSocket 的建立与关闭写进应用日志（`@appdata/fnwebdesk/info.log`），
`diagnose` 的第 6 段会列出最近 15 条：

```
WS 建立 ← 192.168.1.20 → 127.0.0.1:6080
WS 关闭 ← 192.168.1.20｜持续 3721.5s｜后端断开（Xvnc/websockify 侧）
WS 关闭 ← 192.168.1.20｜持续 12.3s｜浏览器断开（FIN / 关标签页）
WS 关闭 ← 192.168.1.20｜持续 0.0s｜连接失败 ECONNREFUSED
```

对着看结论：

| 日志 | 说明 | 该查什么 |
|---|---|---|
| `后端断开` / `后端关闭` | Xvnc 或 websockify 那头先掉 | 第 1、3、4 段（重启记录 / OOM / 锁） |
| `浏览器断开` / `浏览器关闭` | 浏览器那头先掉（关标签页、切网、休眠、被中间设备掐） | 网络路径；若人没操作就断，多半是空闲回收 |
| `连接失败 ECONNREFUSED` | 后端根本没监听 | 桌面服务没起来 |

浏览器控制台里的 `code: 1000, reason: Target closed` 是 **websockify 转述的**：
它连上了 Xvnc，但 Xvnc 随后把 TCP 关了。对应 websockify 源码里的
`if len(buf) == 0: raise self.CClose(1000, "Target closed")`。
最常见的是 **Xvnc 黑名单**（认证失败 5 次后静默丢弃，客户端连 RFB 版本号都收不到）。
1.1.0 起已把阈值调到 1000、惩罚缩到 1 秒，并给 websockify 加了 `--verbose`，
下一次能在 `journalctl -u fnwebdesk-web` 里看到 `Target closed connection`。

## 6. 常见问题

**Q：一定要先跑脚本再装 FPK 吗？**
反过来也行，但 FPK 只是入口：没部署时点开是 502 引导页（上面直接写了要执行的命令）。

**Q：为什么不用 `vncserver` 命令？**
见 2.2 的注：`vncserver` 在 TigerVNC 1.12 / 1.13 之间语义变过（1.12 只读
`~/.vnc/config`、1.13 又支持命令行），`xinit + Xtigervnc` 两个版本都稳定。

**Q：报 `vncpasswd: 未找到命令` / `tigervncpasswd: not found`？**
Debian 12 起的包拆分导致的。脚本已自动补装 `tigervnc-tools` 并同时识别两个命令名；
如果还报，手工确认：

```bash
apt-get install -y tigervnc-tools
ls -l /usr/bin/tigervncpasswd     # 有就是好的
```

**Q：装依赖失败 / 卡住？**
`novnc`、`websockify`、`tigervnc-standalone-server` 都在 Debian 官方源里。先在
飞牛「系统设置 → 软件源」换成可用源再重跑：

```bash
apt-get update && apt-get install -y novnc websockify tigervnc-standalone-server
```

**Q：打开「网页桌面」看到一页 `Directory listing for /`？**
这是 Debian 的 `novnc` 包**不带 `index.html`** 造成的：websockify 的静态服务器找不到首页，
就回退成目录浏览。1.0.1 起两侧都做了处理：

- FPK：根路径由它自己接管 —— 有密码就返回跳转页，没密码就 302 到 `/vnc.html`，
  任何情况下都不会把后端目录页透给你；
- 部署脚本：顺手在 `/usr/share/novnc/index.html` 补一个跳转页（带标记，卸载时只删它
  自己创建的那个），所以 `--bind 0.0.0.0` 直连 6080 也不会看到目录。

**Q：点开桌面要先输密码，能免掉吗？**
不能，1.2.2 起刻意取消。入口 `/` 只是 302 到 noVNC，密码由 noVNC 自己问：这样密码
不会出现在 URL、浏览器历史和反向代理日志里——入口公网可达时这点很重要。
忘了密码：`status --show-password`，或直接看 `/etc/fnwebdesk/passwd.plain`（0600）。

**Q：`status` 显示端口通，但浏览器打不开？**
说明后端 ok、问题在入口。检查 FPK 是否在运行（应用中心里的状态），再打开
`http://NAS:6081/_/` 看目标是否对得上 `deploy.conf` 的 `WEB_PORT`。

**Q：黑屏 / 连上就断？**
多半是 XFCE 会话没起来：

```bash
journalctl -u fnwebdesk-vnc -n 50 --no-pager
```

常见原因：没装 XFCE（`--with-desktop`）、`dbus-x11` 缺失、家目录不可写。

**Q：密码只有 8 位有效？**
VNC 的 `VncAuth` 协议就是 8 位，设更长也只有前 8 位参与校验。别把 VNC 端口暴露到
公网；外网走 FPK 入口或 FN Connect。

**Q：密码会被写进文件吗？**
`deploy.conf` 里不再有密码（1.2.2 起），它是 0644、同机进程都可读，所以不能放密码。
唯一的明文存放点是 `passwd.plain`（0600，只有 root 和桌面用户能读），用于你自己查。

**Q：卸载顺序？**
先卸 FPK（应用中心），再 `bash deploy/fnwebdesk-deploy.sh uninstall --purge`。
反过来的话，FPK 会一直在 502 引导页。

**Q：会不会影响 FN Connect 远程？**
FPK 是标准「端口服务」入口，飞牛会按入口分配访问方式；noVNC 的 WebSocket 走同一个
端口，反代已透传 `Upgrade`，不需要额外配置。

---

## 7. 打包与自测

```bash
bash tools/build.sh                 # 结构校验 + 语法 + 两套功能测试 + 打包
SKIP_TESTS=1 bash tools/build.sh     # 只打包

bash tools/test-deploy.sh      # 98 项：沙箱里跑 install/status/passwd/重装/切换模式/GPU/诊断/清理/卸载
node tools/test-server.js      # 31 项：HTTP 转发 / WS 隧道 / 一键进入 / 502 引导页 / 断连重连
```

两个测试都不需要 NAS：部署脚本用桩程序（`id`/`systemctl`/`apt-get`/`vncpasswd`…）
加 node 真监听端口来验证，反代测试则用一个假后端（HTTP + 原始 WebSocket 回声）。
