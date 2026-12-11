#!/bin/bash
# ============================================================
# fnwebdesk-deploy.sh —— 在飞牛 fnOS 上用 root 部署「浏览器里的 XFCE 桌面」
#
#   用宿主机上已经装好的 XFCE（你之前跑 FnOS_Install_Desktop.sh 装的那套），
#   起一个独立的虚拟屏 + TigerVNC + noVNC，浏览器直接访问，全程不碰 Docker。
#
# 访问链路（虚拟屏模式）：
#   浏览器 → http://NAS:6080/vnc.html → websockify → Xvnc :1 → XFCE 会话
#
# 访问链路（GPU 物理桌面模式 --gpu）：
#   浏览器 → http://NAS:6080/vnc.html → websockify → x11vnc :0 → 本机 Xorg/XFCE
#   （Xorg 由你执行 startx 拉起，显卡 DP 接显示器或诱骗器；本脚本只接管画面）
#
# 用法（root）：
#   bash fnwebdesk-deploy.sh install                 # 安装 + 启动（默认虚拟屏）
#   bash fnwebdesk-deploy.sh install --gpu           # 接管已运行的物理 X（默认 :0）
#   bash fnwebdesk-deploy.sh install --resolution 2560x1440 --autologin off
#   bash fnwebdesk-deploy.sh status [--show-password] # 看状态 / 端口 / 部署信息
#   bash fnwebdesk-deploy.sh passwd 新密码            # 改密码（立即生效）
#   bash fnwebdesk-deploy.sh restart                 # 重启本应用的服务
#   bash fnwebdesk-deploy.sh logs                    # 看最近日志
#   bash fnwebdesk-deploy.sh diagnose [--hours 12]   # 断连排查（只读，分段证据 + 结论）
#   bash fnwebdesk-deploy.sh cleanup                 # 清掉旧模式残留的单元/授权文件
#   bash fnwebdesk-deploy.sh uninstall [--purge]     # 卸载（--purge 连桌面配置一起删）
#
# 常用选项：
#   --resolution 1920x1080   虚拟屏分辨率（--gpu 模式下由 Xorg/显示器决定）
#   --vnc-port 5901          VNC 端口（始终只监听 127.0.0.1）
#   --web-port 6080          noVNC 网页端口
#   --bind 127.0.0.1         网页监听地址；0.0.0.0 = 局域网直连（默认只给本机 + FPK）
#   --user root              桌面以哪个系统用户运行（默认 root，权限最大）
#   --password xxx           指定 VNC 密码（默认沿用上次 / 随机生成 8 位）
#   --autologin on|off       [已废弃] 入口不再预填密码；传了也忽略，仅保留旧命令行兼容
#   --display :1             使用哪个 X display（--gpu 默认 :0）
#   --xauth 文件             --gpu 模式读取哪个 Xauthority（默认从 Xorg/startx 自动探测）
#   --with-desktop           没装 XFCE 时顺手装上（默认只检查，不擅自装桌面）
#   --hours 12               diagnose 的回溯窗口（默认 2 小时；那次断连可能更早）
#   --gpu                    GPU 物理桌面模式：x11vnc 接管 startx 起的 Xorg（推荐配合诱骗器）
#   --gpu-autostart          配合 --gpu：由 systemd 在 tty2 上自动拉起 startx，开机即有桌面
#   --no-gpu-autostart       关掉上次的自动启动（开关会被记进 deploy.conf 沿用）
#   --split                  拆分模式：Xvnc 常驻 + 会话独立重启（会话崩了 VNC 连接不断）
#   --single                 回到单进程模式（xinit 一起拉起，会话结束则整条 X 栈重建）
#
# 本脚本不会改动你的 XRDP（3389）、~/.xsession、/etc/xrdp，两套桌面互不影响。
# --gpu 模式也不会停止/重启你的 Xorg：它只连接已经存在的物理 display
# （除非显式加 --gpu-autostart，让 systemd 在 tty 上拉起 startx）。
#
# GPU 模式下会接管 ~/.xinitrc：若是 `exec <会话命令>` 的写法，改成 `setsid --wait <会话命令>`，
# 原文件备份为 ~/.xinitrc.fnwebdesk-orig（uninstall 时还原）。原因：startx 会把 tty 作为整个
# 会话的控制终端继承下去，会话里任何「后台进程组」去读终端（例如应用 spawn 了 bash -i），
# 内核就向整个进程组发 SIGTTIN，整个桌面进入 stopped —— 表现为「Xorg 还活着、网页还连着，
# 但画面彻底冻住」，而且 kill -CONT 恢复后立刻又被冻住。
# ============================================================
set -uo pipefail

# 路径都可以用环境变量覆盖（非标准安装 / 自动化测试用）
CONF_DIR="${FNWEBDESK_CONF_DIR:-/etc/fnwebdesk}"
CONF_FILE="${CONF_DIR}/deploy.conf"
PASS_PLAIN="${CONF_DIR}/passwd.plain"
UNIT_DIR="${FNWEBDESK_UNIT_DIR:-/etc/systemd/system}"
UNIT_VNC="fnwebdesk-vnc.service"          # 单进程模式：xinit 拉起 Xvnc + 会话
UNIT_WEB="fnwebdesk-web.service"
UNIT_XVNC="fnwebdesk-xvnc.service"        # 拆分模式：常驻 X 服务器
UNIT_SESSION="fnwebdesk-session.service"  # 拆分模式：桌面会话（可单独重启）
UNIT_X11VNC="fnwebdesk-x11vnc.service"    # GPU 模式：接管已有物理 Xorg
UNIT_XORG="fnwebdesk-xorg.service"        # GPU 模式 + --gpu-autostart：systemd 拉起 startx
XAUTH_FILE="${CONF_DIR}/Xauthority"       # 拆分模式 Xvnc 的 cookie（不是用户的 ~/.Xauthority）
XINIT_BIN="${FNWEBDESK_XINIT:-/usr/bin/xinit}"
XSESSION_D="${FNWEBDESK_XSESSION_D:-/etc/X11/Xsession.d}"
NOVNC_WEB="${FNWEBDESK_NOVNC_DIR:-/usr/share/novnc}"

# ---------- 默认参数 ----------
ACTION=""
RESOLUTION="1920x1080"
RESOLUTION_FLAG=""    # 命令行是否显式指定了 --resolution
VNC_PORT="${FNWEBDESK_VNC_PORT:-5901}"
WEB_PORT="${FNWEBDESK_WEB_PORT:-6080}"
WEB_BIND="127.0.0.1"
DESKTOP_USER="root"
USER_FLAG=""          # 命令行是否显式指定了 --user
VNC_PASSWORD=""
AUTOLOGIN=""          # 已废弃：仅记录旧命令行是否传了 --autologin，不再影响任何行为
DISPLAY_NUM=":1"
DISPLAY_FLAG=""       # 命令行是否显式指定了 --display
XAUTH_OPT=""          # --gpu 模式下显式指定的 Xauthority
GPU_AUTOSTART=""      # yes/no；空 = 沿用上次部署（默认 no）
AUTOSTART_FLAG=""     # 命令行是否显式指定了自动启动开关
AUTOSTART_TTY="${FNWEBDESK_AUTOSTART_TTY:-2}"   # 自动启动用哪个 tty
STARTX_BIN=""         # --gpu-autostart 时用来拉起物理桌面的 startx
DESKTOP_UID=""        # 桌面用户的 uid（拼 XDG_RUNTIME_DIR 用）
X11VNC_AUTH=""        # 实际传给 x11vnc -auth 的值（路径或 guess）
X0VNC_BIN=""          # 若装了 tigervnc-scraping-server，优先用它（支持 SetDesktopSize）
WITH_DESKTOP="no"
PURGE="no"
SHOW_PASSWORD="no"
DIAG_HOURS="2"
MODE="single"         # single | split | gpu
MODE_FLAG=""          # 命令行是否显式指定了模式（split / single / gpu）

log()  { printf '\033[36m[fnwebdesk]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[警告]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[错误]\033[0m %s\n' "$*" >&2; exit 1; }
# 直接打印脚本开头的注释块（到第一行非注释为止），改注释不用同步改行号
usage() { awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; }
need_root() { [ "$(id -u)" -eq 0 ] || die "请用 root 运行（sudo bash $0 $ACTION）"; }

# ---------- 参数解析 ----------
[ $# -gt 0 ] || { usage; exit 1; }
ACTION="$1"; shift
case "${ACTION}" in help|-h|--help) usage; exit 0 ;; esac

while [ $# -gt 0 ]; do
    case "$1" in
        --resolution)     RESOLUTION="${2:-}"; RESOLUTION_FLAG="yes"; shift 2 ;;
        --vnc-port)       VNC_PORT="${2:-}"; shift 2 ;;
        --web-port)       WEB_PORT="${2:-}"; shift 2 ;;
        --bind)           WEB_BIND="${2:-}"; shift 2 ;;
        --user)           DESKTOP_USER="${2:-}"; USER_FLAG="yes"; shift 2 ;;
        --password)       VNC_PASSWORD="${2:-}"; shift 2 ;;
        --autologin)      AUTOLOGIN="${2:-}"; warn "--autologin 已废弃：入口不再预填密码，公网暴露时更安全"; shift 2 ;;
        --display)        DISPLAY_NUM="${2:-}"; DISPLAY_FLAG="yes"; shift 2 ;;
        --xauth)          XAUTH_OPT="${2:-}"; shift 2 ;;
        --show-password)  SHOW_PASSWORD="yes"; shift ;;
        --hours)          DIAG_HOURS="${2:-2}"; shift 2 ;;
        --gpu|--x11vnc)   MODE_FLAG="gpu"; shift ;;
        --gpu-autostart)  GPU_AUTOSTART="yes"; AUTOSTART_FLAG="yes"; [ -z "${MODE_FLAG}" ] && MODE_FLAG="gpu"; shift ;;
        --no-gpu-autostart) GPU_AUTOSTART="no"; AUTOSTART_FLAG="yes"; shift ;;
        --split)          MODE_FLAG="split"; shift ;;
        --single)         MODE_FLAG="single"; shift ;;
        --with-desktop)   WITH_DESKTOP="yes"; shift ;;
        --purge)          PURGE="yes"; shift ;;
        -h|--help)        usage; exit 0 ;;
        *)
            # passwd 的密码可以写成位置参数
            if [ "${ACTION}" = "passwd" ] && [ -z "${VNC_PASSWORD}" ] && [ "${1#--}" = "$1" ]; then
                VNC_PASSWORD="$1"; shift
            else
                die "未知参数：$1（用 --help 看用法）"
            fi
            ;;
    esac
done

# ---------- 参数校验 ----------
case "${RESOLUTION}" in
    [0-9]*x[0-9]*) ;;
    *) die "分辨率格式应为 1920x1080" ;;
esac
case "${VNC_PORT}" in ''|*[!0-9]*) die "--vnc-port 必须是数字" ;; esac
case "${WEB_PORT}" in ''|*[!0-9]*) die "--web-port 必须是数字" ;; esac
case "${DISPLAY_NUM}" in :[0-9]*) ;; *) die "--display 应形如 :1" ;; esac
case "${AUTOLOGIN}" in ""|on|off) ;; *) die "--autologin 只能是 on 或 off" ;; esac
case "${DIAG_HOURS}" in ''|*[!0-9]*) DIAG_HOURS=2 ;; esac
case "${WEB_BIND}" in
    127.0.0.1|0.0.0.0) ;;
    localhost) WEB_BIND="127.0.0.1" ;;
    *) die "--bind 只支持 127.0.0.1 或 0.0.0.0" ;;
esac

# 只有 install / passwd 需要落到具体用户；status 等动作不校验用户
resolve_user() {
    # 没显式给 --user 时沿用上次部署的用户，避免改一次模式就把桌面切回 root
    if [ -z "${USER_FLAG}" ]; then
        local saved_user
        saved_user="$(read_conf_value DESKTOP_USER 2>/dev/null || true)"
        [ -n "${saved_user}" ] && DESKTOP_USER="${saved_user}"
    fi
    id -u "${DESKTOP_USER}" >/dev/null 2>&1 || die "系统里没有用户 ${DESKTOP_USER}"
    USER_HOME="$(getent passwd "${DESKTOP_USER}" | cut -d: -f6)"
    [ -n "${USER_HOME}" ] && [ -d "${USER_HOME}" ] || die "取不到 ${DESKTOP_USER} 的家目录"
    DESKTOP_UID="$(id -u "${DESKTOP_USER}")"
    PASS_FILE="${USER_HOME}/.vnc/fnwebdesk.passwd"
}

# ---------- 小工具 ----------
port_open() { ( echo > "/dev/tcp/127.0.0.1/$1" ) >/dev/null 2>&1; }

http_ok() { # $1 = http://host:port/path
    local rest hostport path h p
    if command -v curl >/dev/null 2>&1; then
        curl -fsS -m 5 -o /dev/null "$1" 2>/dev/null
        return
    fi
    rest="${1#http://}"
    hostport="${rest%%/*}"
    path="/${rest#*/}"
    h="${hostport%%:*}"
    p="${hostport##*:}"
    exec 3<>"/dev/tcp/${h}/${p}" 2>/dev/null || return 1
    printf 'GET %s HTTP/1.0\r\nHost: %s\r\n\r\n' "${path}" "${h}" >&3
    head -n 1 <&3 | grep -q ' 200' || { exec 3<&- 3>&-; return 1; }
    exec 3<&- 3>&-
}

gen_password() { tr -dc 'A-Za-z0-9' </dev/urandom | head -c 8; }

read_conf_value() { # $1=key
    [ -r "${CONF_FILE}" ] || return 1
    sed -n "s/^$1=//p" "${CONF_FILE}" | tail -n 1
}

# 当前模式对应哪个「VNC 后端」单元。GPU 模式是 x11vnc，虚拟屏是 Xvnc。
active_vnc_unit() { # $1 = single|split|gpu（省略则用全局 MODE）
    case "${1:-${MODE}}" in
        gpu)   printf '%s\n' "${UNIT_X11VNC}" ;;
        split) printf '%s\n' "${UNIT_XVNC}" ;;
        *)     printf '%s\n' "${UNIT_VNC}" ;;
    esac
}

unit_exists() { [ -f "${UNIT_DIR}/$1" ]; }

# 模式优先级：命令行 > deploy.conf 记忆 > 默认单进程。
# --gpu 未显式给 --display 时默认 :0；从 GPU 切回虚拟屏时回到 :1，
# 避免 Xvnc 去抢物理 Xorg 正在用的 :0。
resolve_mode() {
    local saved_mode="" saved_disp=""
    saved_mode="$(read_conf_value MODE 2>/dev/null || true)"
    saved_disp="$(read_conf_value DISPLAY 2>/dev/null || true)"

    if [ -n "${MODE_FLAG}" ]; then
        MODE="${MODE_FLAG}"
    else
        case "${saved_mode}" in
            split|single|gpu) MODE="${saved_mode}"; log "沿用上次的模式：${MODE}（要改模式请显式加 --gpu / --split / --single）" ;;
            *) MODE="single" ;;
        esac
    fi

    if [ -z "${DISPLAY_FLAG}" ]; then
        if [ "${MODE}" = "gpu" ] && [ "${saved_mode}" != "gpu" ]; then
            DISPLAY_NUM=":0"
        elif [ "${MODE}" = "gpu" ] && [ -n "${saved_disp}" ]; then
            DISPLAY_NUM="${saved_disp}"
        elif [ "${MODE}" != "gpu" ] && [ "${saved_mode}" = "gpu" ]; then
            DISPLAY_NUM=":1"
        elif [ -n "${saved_disp}" ]; then
            DISPLAY_NUM="${saved_disp}"
        fi
    fi
}

# 自动启动开关：命令行 > deploy.conf 记忆 > 关。只在 gpu 模式下有意义。
# 打开后会多写一个 fnwebdesk-xorg.service，由 systemd 在指定 tty 上执行 startx。
resolve_autostart() {
    if [ "${MODE}" != "gpu" ]; then
        [ "${GPU_AUTOSTART}" = "yes" ] \
            && warn "--gpu-autostart 只在 GPU 物理桌面模式下有效，已忽略"
        GPU_AUTOSTART="no"
        return 0
    fi
    if [ -z "${AUTOSTART_FLAG}" ] && [ -z "${GPU_AUTOSTART}" ]; then
        local saved
        saved="$(read_conf_value GPU_AUTOSTART 2>/dev/null || true)"
        GPU_AUTOSTART="${saved:-no}"
        [ "${GPU_AUTOSTART}" = "yes" ] && log "沿用上次的设置：开机自动拉起 startx"
    fi
    case "${GPU_AUTOSTART}" in yes|no) ;; *) GPU_AUTOSTART="no" ;; esac
    [ "${GPU_AUTOSTART}" = "yes" ] || return 0

    local b
    for b in /usr/bin/startx /usr/local/bin/startx; do
        [ -x "$b" ] && STARTX_BIN="$b" && break
    done
    [ -n "${STARTX_BIN}" ] || STARTX_BIN="$(command -v startx 2>/dev/null || true)"
    [ -n "${STARTX_BIN}" ] || die "--gpu-autostart 需要 startx（apt 包 xinit）"
    command -v chvt >/dev/null 2>&1 \
        || warn "没找到 chvt（apt 包 kbd）：开机时可能切不到 tty${AUTOSTART_TTY}，X 起不来就装一下 kbd"
    return 0
}

# 桌面会话脱离控制终端：把 ~/.xinitrc 里最后一条 `exec <命令>` 改写成
# `setsid --wait <命令>`。只动这一行，其余内容（xmodmap / xset 之类）原样保留；
# 原文件备份为 ~/.xinitrc.fnwebdesk-orig，uninstall 时还原。
ensure_xinitrc() {
    [ "${MODE}" = "gpu" ] || return 0
    local xr="${USER_HOME}/.xinitrc"

    if [ -f "${xr}" ] && grep -qE '^[[:space:]]*setsid[[:space:]]+--wait[[:space:]]' "${xr}"; then
        log "~/.xinitrc 已是 setsid --wait 写法，无需改动"
        return 0
    fi

    if [ ! -e "${xr}" ]; then
        {
            echo '#!/bin/sh'
            echo '# fnwebdesk：桌面会话脱离控制终端，避免后台进程读 tty 触发 SIGTTIN 把整个会话停住'
            echo 'setsid --wait startxfce4'
        } > "${xr}"
        chown "${DESKTOP_USER}:" "${xr}" 2>/dev/null || true
        chmod 755 "${xr}"
        log "已创建 ${xr}：setsid --wait startxfce4"
        return 0
    fi

    local found ln cmd
    found="$(grep -nE '^[[:space:]]*exec[[:space:]]+' "${xr}" | tail -n 1)"
    if [ -z "${found}" ]; then
        warn "${xr} 里没有可识别的 exec 行，保持原样。"
        warn "  若遇到过「画面整个冻住」，把会话启动那行改成：setsid --wait <原命令>"
        return 0
    fi
    ln="${found%%:*}"
    cmd="${found#*:}"
    cmd="$(printf '%s' "${cmd}" | sed -e 's/^[[:space:]]*exec[[:space:]]*//')"

    [ -f "${xr}.fnwebdesk-orig" ] || cp -a "${xr}" "${xr}.fnwebdesk-orig"
    awk -v n="${ln}" -v c="${cmd}" '
        NR == n {
            print "# fnwebdesk：脱离控制终端后再启动会话，避免后台进程读 tty 触发 SIGTTIN 把整个桌面停住"
            print "setsid --wait " c
            next
        }
        { print }
    ' "${xr}" > "${xr}.fnwebdesk-tmp" && mv -f "${xr}.fnwebdesk-tmp" "${xr}"
    chown "${DESKTOP_USER}:" "${xr}" 2>/dev/null || true
    chmod 755 "${xr}"
    log "已改写 ${xr}：exec → setsid --wait（原文件备份为 .xinitrc.fnwebdesk-orig）"
    return 0
}

# 卸载时把 ensure_xinitrc 改过的文件还原，不给用户留半截配置。
restore_xinitrc() {
    local home="$1"
    [ -n "${home}" ] || return 0
    if [ -f "${home}/.xinitrc.fnwebdesk-orig" ]; then
        mv -f "${home}/.xinitrc.fnwebdesk-orig" "${home}/.xinitrc"
        log "已恢复原始 ~/.xinitrc（来自 .xinitrc.fnwebdesk-orig）"
    fi
}

# x11vnc 需要 X 的授权 cookie。优先显式参数，其次从当前 Xorg 命令行解析
# -auth（startx 的 /tmp/serverauth.*，能自动跟上 startx 重启），再用部署记录、
# ~/.Xauthority；都找不到就交给 x11vnc 的 -auth guess（它会扫描常见位置）。
resolve_xauth() {
    local c saved
    if [ -n "${XAUTH_OPT}" ]; then
        [ -r "${XAUTH_OPT}" ] || die "--xauth 指定的文件不可读：${XAUTH_OPT}"
        X11VNC_AUTH="${XAUTH_OPT}"
        return 0
    fi
    # startx/xinit 常把 cookie 写成 /tmp/serverauth.XXXX。Xorg 的 -auth 参数
    # 最贴近「当前这个 display」，优先于可能过期/属于别的 display 的旧配置。
    c="$(ps -eo args= 2>/dev/null \
        | sed -n "s/.*[X]org .*${DISPLAY_NUM} .*-auth \([^ ]*\).*/\1/p" | head -n 1)"
    [ -n "${c}" ] && [ -r "${c}" ] && X11VNC_AUTH="${c}" && return 0
    saved="$(read_conf_value XAUTH 2>/dev/null || true)"
    if [ -n "${saved}" ] && [ -r "${saved}" ]; then
        X11VNC_AUTH="${saved}"
        return 0
    fi
    for c in "${USER_HOME}/.Xauthority" "${XAUTHORITY:-}" \
             "/run/user/$(id -u "${DESKTOP_USER}" 2>/dev/null)/gdm/Xauthority"; do
        [ -n "${c}" ] && [ -r "${c}" ] && X11VNC_AUTH="${c}" && return 0
    done
    X11VNC_AUTH="guess"
}

# GPU 模式下分辨率由 Xorg/显示器决定。能从 xrandr 读就读，读不到就标 physical，
# 不让 status 页把虚拟屏的默认 1920x1080 当成真实值。
detect_x_resolution() {
    local out=""
    command -v xrandr >/dev/null 2>&1 || return 1
    if [ "${X11VNC_AUTH}" != "guess" ] && [ -n "${X11VNC_AUTH}" ]; then
        out="$(XAUTHORITY="${X11VNC_AUTH}" xrandr --display "${DISPLAY_NUM}" --current 2>/dev/null || true)"
    else
        out="$(xrandr --display "${DISPLAY_NUM}" --current 2>/dev/null || true)"
    fi
    out="$(printf '%s\n' "${out}" | sed -n 's/.*current \([0-9][0-9]*\) x \([0-9][0-9]*\).*/\1x\2/p' | head -n 1)"
    [ -n "${out}" ] && printf '%s\n' "${out}"
}

find_xvnc() {
    XVNC_BIN="${FNWEBDESK_XVNC:-}"
    [ -n "${XVNC_BIN}" ] && [ -x "${XVNC_BIN}" ] && return 0
    XVNC_BIN=""
    local b
    for b in /usr/bin/Xtigervnc /usr/bin/Xvnc /usr/bin/tigervnc; do
        [ -x "$b" ] && XVNC_BIN="$b" && return 0
    done
    return 1
}

# GPU 模式不启动任何虚拟 X，只把已存在的物理 display 通过 x11vnc 转成 RFB。
find_x11vnc() {
    X11VNC_BIN="${FNWEBDESK_X11VNC:-}"
    [ -n "${X11VNC_BIN}" ] && [ -x "${X11VNC_BIN}" ] && return 0
    X11VNC_BIN=""
    local b
    for b in /usr/bin/x11vnc /usr/local/bin/x11vnc; do
        [ -x "$b" ] && X11VNC_BIN="$b" && return 0
    done
    command -v x11vnc >/dev/null 2>&1 && X11VNC_BIN="$(command -v x11vnc)" && return 0
    return 1
}

# GPU 模式优先用 TigerVNC 的 X0tigervnc。注意要直接调这个真正的服务端二进制，
# 不要用 /usr/bin/x0vncserver：那是 perl 包装器，fork 出 X0tigervnc 后自己就
# exit 0，Type=simple 会误判成服务已退出而不停重启。
# 为什么换：noVNC 前端带 resize=remote，会向服务端请求 SetDesktopSize 让画面随
# 浏览器窗口自适应；x11vnc 收到这个请求是静默忽略的（手册里连 SetDesktopSize
# 条目都没有），分辨率被钉死在 EDID 上。X0tigervnc 会真的用 XRandR 改分辨率。
# 没装 tigervnc-scraping-server 时 X0VNC_BIN 为空，自动回落 x11vnc，行为同旧版。
find_x0vncserver() {
    X0VNC_BIN="${FNWEBDESK_X0VNC:-}"
    [ -n "${X0VNC_BIN}" ] && [ -x "${X0VNC_BIN}" ] && return 0
    X0VNC_BIN=""
    local b
    for b in /usr/bin/X0tigervnc /usr/local/bin/X0tigervnc; do
        [ -x "$b" ] && X0VNC_BIN="$b" && return 0
    done
    command -v X0tigervnc >/dev/null 2>&1 && X0VNC_BIN="$(command -v X0tigervnc)" && return 0
    return 1
}

# Debian 12 把 vncpasswd 改名成 tigervncpasswd 并放进了 tigervnc-tools 包，
# 上游源码装的还是 vncpasswd，两个名字都认。
find_vncpasswd() {
    VNC_PASSWD_BIN=""
    local b
    for b in /usr/bin/vncpasswd /usr/bin/tigervncpasswd; do
        [ -x "$b" ] && VNC_PASSWD_BIN="$b" && return 0
    done
    for b in vncpasswd tigervncpasswd; do
        command -v "$b" >/dev/null 2>&1 && VNC_PASSWD_BIN="$b" && return 0
    done
    return 1
}

find_websockify() {
    WEBSOCKIFY_BIN="${FNWEBDESK_WEBSOCKIFY:-}"
    [ -n "${WEBSOCKIFY_BIN}" ] && return 0
    WEBSOCKIFY_BIN=""
    if [ -x /usr/bin/websockify ]; then WEBSOCKIFY_BIN="/usr/bin/websockify"; return 0; fi
    if command -v websockify >/dev/null 2>&1; then WEBSOCKIFY_BIN="$(command -v websockify)"; return 0; fi
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import websockify' 2>/dev/null; then
        WEBSOCKIFY_BIN="python3 -m websockify"; return 0
    fi
    return 1
}

# noVNC 静态目录：Debian 包是 /usr/share/novnc，上游 tarball 可能是 /usr/share/noVNC
find_novnc_dir() {
    local d
    [ -n "${FNWEBDESK_NOVNC_DIR:-}" ] && [ -f "${FNWEBDESK_NOVNC_DIR}/vnc.html" ] && return 0

    for d in /usr/share/novnc /usr/share/noVNC /opt/novnc /opt/noVNC; do
        [ -f "${d}/vnc.html" ] && NOVNC_WEB="$d" && return 0
    done
    return 1
}

# websockify 0.9 才有 --heartbeat；老版本传了会直接起不来，所以先探测
detect_ws_heartbeat() {
    WS_HEARTBEAT_ARG=""
    local out=""
    if [ "${WEBSOCKIFY_BIN}" = "python3 -m websockify" ]; then
        out="$(python3 -m websockify --help 2>&1 || true)"
    else
        out="$("${WEBSOCKIFY_BIN}" --help 2>&1 || true)"
    fi
    case "${out}" in
        *--heartbeat*) WS_HEARTBEAT_ARG="--heartbeat=30" ;;
    esac
}

# Debian 的 novnc 包里没有 index.html，直接访问 http://NAS:6080/ 会列出目录。
# 补一个只做跳转的入口页（带标记，卸载时只删自己创建的那个）。
write_novnc_index() {
    [ -d "${NOVNC_WEB}" ] || return 0
    [ -f "${NOVNC_WEB}/index.html" ] && return 0
    cat > "${NOVNC_WEB}/index.html" <<'HTMLEOF'
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<!-- fnwebdesk: 入口跳转页，由 fnwebdesk-deploy.sh 生成 -->
<meta http-equiv="refresh" content="0; url=vnc.html">
<title>网页桌面</title></head>
<body style="font:15px/1.7 sans-serif;padding:24px">
<p>正在进入桌面…如果没跳转，<a href="vnc.html">点这里</a>。</p>
</body></html>
HTMLEOF
    chmod 0644 "${NOVNC_WEB}/index.html" 2>/dev/null
    log "已补 noVNC 入口页：${NOVNC_WEB}/index.html"
}

# VNC 桌面长时间没人动就黑屏，很容易被当成"断开了"。这里在 Xsession 里关掉
# 屏保/DPMS，但用 FNWEBDESK_SESSION 标记限定只对本服务生效，XRDP 那边不受影响。
install_noblank() {
    local f="${XSESSION_D}/99fnwebdesk-noblank"
    [ -d "${XSESSION_D}" ] || return 0
    cat > "${f}" <<'SHEOF'
# 由 fnwebdesk-deploy.sh 生成：网页桌面保持常亮、且不被锁屏。
# 用 FNWEBDESK_SESSION=1 标记限定只对本服务的会话生效，XRDP 会话完全不受影响。
if [ "${FNWEBDESK_SESSION:-}" = "1" ]; then
    if command -v xset >/dev/null 2>&1; then
        xset s off     2>/dev/null || true
        xset -dpms     2>/dev/null || true
        xset s noblank 2>/dev/null || true
    fi

    # 锁屏在网页桌面里是死路：解锁要输系统账户密码，而 VNC 连接没有 PAM 会话，
    # root/无密码账户根本解不开 —— 用户看到的就是「桌面打不开了」。
    # 只杀绑定在本 DISPLAY 上的那个锁屏进程，XRDP 会话里的同名进程不动。
    (
        i=0
        while [ "$i" -lt 20 ]; do
            for pid in $(pgrep -x light-locker 2>/dev/null) \
                       $(pgrep -x xfce4-screensaver 2>/dev/null) \
                       $(pgrep -x xscreensaver 2>/dev/null); do
                if tr '\0' '\n' < "/proc/${pid}/environ" 2>/dev/null \
                        | grep -qx -- "DISPLAY=${DISPLAY:-:0}"; then
                    kill "${pid}" 2>/dev/null || true
                fi
            done
            i=$((i + 1))
            sleep 1
        done
    ) >/dev/null 2>&1 &

    echo "fnwebdesk: 已关闭屏保与锁屏（仅本会话）"
fi
SHEOF
    chmod 0644 "${f}"
}

# 只删除带本脚本标记的免黑屏片段，避免误删用户自己放的同名文件
remove_noblank() {
    local f="${XSESSION_D}/99fnwebdesk-noblank"
    [ -f "${f}" ] || return 0
    if grep -q '由 fnwebdesk-deploy.sh 生成' "${f}" 2>/dev/null; then
        rm -f "${f}"
    else
        warn "${f} 不是本脚本生成的，保留不动"
    fi
}

detect_locale() {
    # locale -a 常见输出是 zh_CN.utf8（没有横杠），必须归一化后再比，否则永远匹配不上
    if command -v locale >/dev/null 2>&1 \
            && locale -a 2>/dev/null | tr 'A-Z' 'a-z' | sed 's/utf8/utf-8/g' | grep -qx 'zh_cn.utf-8'; then
        LANG_VAL="zh_CN.UTF-8"; LANGUAGE_VAL="zh_CN:zh"
    else
        LANG_VAL="C.UTF-8"; LANGUAGE_VAL=""
    fi
}

# ---------- 依赖 / 桌面 ----------
install_packages() {
    local core
    if [ "${MODE}" = "gpu" ]; then
        # GPU 模式只需要 x11vnc 接管现有 Xorg；tigervnc-tools 仅用于提供 vncpasswd
        core="tigervnc-scraping-server novnc websockify tigervnc-tools xauth x11-xserver-utils kbd"
    else
        core="tigervnc-standalone-server tigervnc-common novnc websockify xinit xauth dbus-x11 xfonts-base x11-xserver-utils"
    fi
    log "安装依赖：${core}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq || warn "apt-get update 有报错，继续尝试安装"
    # shellcheck disable=SC2086
    apt-get install -y --no-install-recommends ${core} || die "依赖安装失败。
    多半是软件源不可用：请先在飞牛「系统设置 → 软件源」换一个可用源再重跑。
    手工验证：apt-get install -y novnc websockify tigervnc-standalone-server"

    # vncpasswd 在 Debian 12 里改名叫 tigervncpasswd，且被拆到 tigervnc-tools；
    # 有些发行版没有这个包，所以单独装、失败不致命（后面 find_vncpasswd 会兜底判定）。
    if ! find_vncpasswd; then
        log "补装 tigervnc-tools（提供 tigervncpasswd）"
        apt-get install -y --no-install-recommends tigervnc-tools >/dev/null 2>&1 \
            || warn "tigervnc-tools 装不上，稍后若找不到 vncpasswd 会再提示"
    fi
}

check_desktop() {
    [ -f /usr/share/xsessions/xfce.desktop ] && return 0
    command -v xfce4-session >/dev/null 2>&1 && return 0
    if [ "${WITH_DESKTOP}" = "yes" ]; then
        log "未检测到 XFCE，按 --with-desktop 安装最小桌面"
        export DEBIAN_FRONTEND=noninteractive
        apt-get install -y --no-install-recommends xfce4 xfce4-session xfce4-terminal dbus-x11 \
            || die "XFCE 安装失败，请检查软件源"
        return 0
    fi
    die "没有检测到 XFCE 桌面。请先跑原来的 FnOS_Install_Desktop.sh，或加 --with-desktop。"
}

# ---------- 密码 ----------
write_password() { # $1=明文
    local dir; dir="$(dirname "${PASS_FILE}")"
    find_vncpasswd || die "找不到 vncpasswd / tigervncpasswd。请先执行：apt-get install -y tigervnc-tools"
    mkdir -p "${dir}"; chmod 700 "${dir}"
    printf '%s\n' "$1" | "${VNC_PASSWD_BIN}" -f > "${PASS_FILE}" \
        || die "写入 VNC 密码文件失败（${VNC_PASSWD_BIN} 报错）"
    chmod 600 "${PASS_FILE}"
    chown "${DESKTOP_USER}:" "${dir}" "${PASS_FILE}" 2>/dev/null || true
    # root 专用的明文备份，重装时沿用，避免每次都换密码。
    # 注意目录本身要 0755：fnwebdesk.fpk 以普通应用用户运行，要能读到 deploy.conf；
    # 明文密码靠 passwd.plain 的 0600 保护。
    mkdir -p "${CONF_DIR}"; chmod 755 "${CONF_DIR}"
    printf '%s\n' "$1" > "${PASS_PLAIN}"; chmod 600 "${PASS_PLAIN}"
}

# 拆分模式下 Xvnc 用 -auth 指定授权文件，会话靠它连上 :1。
# 没有这个文件，Xvnc 会以 "Could not open authority file" 直接退出。
generate_xauth() {
    mkdir -p "${CONF_DIR}"
    if [ -s "${XAUTH_FILE}" ]; then
        chown "${DESKTOP_USER}:" "${XAUTH_FILE}" 2>/dev/null || true
        chmod 600 "${XAUTH_FILE}" 2>/dev/null || true
        return 0
    fi
    command -v xauth >/dev/null 2>&1 || die "缺少 xauth（apt 包 xauth）"
    local cookie
    cookie="$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n')"
    [ -n "${cookie}" ] || die "生成 X cookie 失败"
    xauth -f "${XAUTH_FILE}" add "${DISPLAY_NUM}" . "${cookie}" || die "写入 ${XAUTH_FILE} 失败"
    chown "${DESKTOP_USER}:" "${XAUTH_FILE}" 2>/dev/null || true
    chmod 600 "${XAUTH_FILE}"
    log "已生成 X 授权文件：${XAUTH_FILE}"
}

# 当前磁盘上存在哪些单元（单进程模式 2 个，拆分模式 3 个）
unit_list() {
    local u
    for u in "${UNIT_XVNC}" "${UNIT_SESSION}" "${UNIT_VNC}" "${UNIT_X11VNC}" "${UNIT_XORG}" "${UNIT_WEB}"; do
        [ -f "${UNIT_DIR}/${u}" ] && printf '%s\n' "${u}"
    done
    return 0
}

# 只保留当前模式需要的单元，其它模式的单元 stop + 删除。
# 切到 GPU 时这里只可能停掉 fnwebdesk 自己的 Xvnc/xinit，不会碰用户的 Xorg。
prune_other_units() { # $1 = 要保留的模式
    local keep="$1" keep_unit u ga
    keep_unit="$(active_vnc_unit "${keep}")"
    ga="${GPU_AUTOSTART}"
    [ -n "${ga}" ] || ga="$(read_conf_value GPU_AUTOSTART 2>/dev/null || true)"
    for u in "${UNIT_VNC}" "${UNIT_XVNC}" "${UNIT_SESSION}" "${UNIT_X11VNC}" "${UNIT_XORG}"; do
        [ "${u}" = "${keep_unit}" ] && continue
        [ "${keep}" = "split" ] && [ "${u}" = "${UNIT_SESSION}" ] && continue
        # 自动启动单元只在 gpu + 开关打开时保留
        [ "${u}" = "${UNIT_XORG}" ] && [ "${keep}" = "gpu" ] && [ "${ga}" = "yes" ] && continue
        if unit_exists "${u}"; then
            systemctl disable --now "${u}" >/dev/null 2>&1 || true
            rm -f "${UNIT_DIR}/${u}"
            log "已移除旧模式单元：${u}"
        fi
    done
}

# GPU 模式下，旧虚拟屏默认用的是 :1。只有锁文件里的 PID 已经不存在时才删，
# 正在运行的 Xorg/Xvnc（即使是别人的）不会被误伤。
prune_stale_virtual_locks() { # $1 = 当前模式
    [ "$1" = "gpu" ] || return 0
    local lock="/tmp/.X1-lock" pid=""
    [ -f "${lock}" ] || return 0
    pid="$(head -n 1 "${lock}" 2>/dev/null | tr -dc '0-9')"
    if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
        return 0
    fi
    rm -f "${lock}" "/tmp/.X11-unix/X1" 2>/dev/null || true
    log "已清理失效的虚拟屏 :1 锁文件（PID 已不存在）"
}

# 旧版本手工升级时留下的 unit 备份不算配置，统一清掉（不影响任何正在运行的单元）
prune_unit_backups() {
    local bak
    for bak in "${UNIT_DIR}"/fnwebdesk-*.service.bak* "${UNIT_DIR}"/fnwebdesk-*.service.save; do
        [ -f "${bak}" ] || continue
        rm -f "${bak}"
        log "已删除旧单元备份：${bak}"
    done
}

# ---------- systemd ----------
write_units_web() {
    # WEB_VNC_UNIT 由 write_units 按当前模式选好（单进程 / 拆分 / GPU 的 x11vnc）
    cat > "${UNIT_DIR}/${UNIT_WEB}" <<EOF
[Unit]
Description=fnwebdesk · noVNC web frontend on port ${WEB_PORT}
After=network.target ${WEB_VNC_UNIT}
Wants=${WEB_VNC_UNIT}
StartLimitIntervalSec=0

[Service]
Type=simple
# --heartbeat：定期给浏览器发 WS ping，既能让中间的 NAT/反代不回收空闲连接，
# 也能及时发现「对端其实已经没了」的半死连接（websockify 0.9+ 才有，脚本会探测）
ExecStart=${WEBSOCKIFY_BIN} --web=${NOVNC_WEB} ${WS_HEARTBEAT_ARG} --verbose ${WEB_BIND}:${WEB_PORT} 127.0.0.1:${VNC_PORT}
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

}

write_units_single() {

    local n_disp="${DISPLAY_NUM#:}"
    mkdir -p "${UNIT_DIR}"
    cat > "${UNIT_DIR}/${UNIT_VNC}" <<EOF
[Unit]
Description=fnwebdesk · XFCE desktop on ${DISPLAY_NUM} (Xvnc + xinit)
After=network.target
# 关键：默认 10 秒内失败 5 次 systemd 就"放弃重启"，单元停在 failed，
# 表现就是「用一段时间后 noVNC 顶部显示无法连接，且再也连不上」。
StartLimitIntervalSec=0

[Service]
Type=simple
User=${DESKTOP_USER}
Environment=HOME=${USER_HOME}
Environment=FNWEBDESK_SESSION=1
Environment=LANG=${LANG_VAL}
Environment=LANGUAGE=${LANGUAGE_VAL}
Environment=XDG_RUNTIME_DIR=/run/fnwebdesk
RuntimeDirectory=fnwebdesk
RuntimeDirectoryMode=0700
# 黑名单：Xvnc 默认对同一来源失败 5 次就"静默丢弃"后续连接，客户端只会看到
# "Target closed"（没有任何 RFB 响应）。本服务只允许 127.0.0.1 连，不存在暴力破解
# 面，所以把阈值调到 1000、惩罚缩到 1 秒，避免一次认证抖动变成持续性不可用。
# 前缀 + 表示「以 root 执行」：即使桌面用户是普通用户，也要能建 X11 socket 目录、
# 清掉上次异常退出留下的锁文件（否则切换用户后 Xvnc 直接报 already running）。
ExecStartPre=+/bin/sh -c 'mkdir -p /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix; rm -f /tmp/.X${n_disp}-lock /tmp/.X11-unix/X${n_disp}'
ExecStart=${XINIT_BIN} /etc/X11/Xsession xfce4-session -- ${XVNC_BIN} ${DISPLAY_NUM} \\
    -geometry ${RESOLUTION} -depth 24 -rfbport ${VNC_PORT} -localhost \\
    -SecurityTypes VncAuth -rfbauth ${PASS_FILE} -AlwaysShared \\
    -BlacklistThreshold=1000 -BlacklistTimeout=1 \\
    -MaxDisconnectionTime=0 -MaxConnectionTime=0 -MaxIdleTime=0 -desktop "Web Desk"
Restart=always
RestartSec=2
KillMode=control-group
TimeoutStopSec=15

[Install]
WantedBy=multi-user.target
EOF
}

write_units_split() {
    local n_disp="${DISPLAY_NUM#:}"
    mkdir -p "${UNIT_DIR}"
    cat > "${UNIT_DIR}/${UNIT_XVNC}" <<EOF
[Unit]
Description=fnwebdesk · Xvnc ${DISPLAY_NUM}（常驻 X 服务器，不随桌面会话退出）
After=network.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${DESKTOP_USER}
Environment=HOME=${USER_HOME}
Environment=XDG_RUNTIME_DIR=/run/fnwebdesk
RuntimeDirectory=fnwebdesk
RuntimeDirectoryMode=0700
ExecStartPre=+/bin/sh -c 'mkdir -p /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix; rm -f /tmp/.X${n_disp}-lock /tmp/.X11-unix/X${n_disp}'
ExecStart=${XVNC_BIN} ${DISPLAY_NUM} -geometry ${RESOLUTION} -depth 24 -rfbport ${VNC_PORT} -localhost \\
    -SecurityTypes VncAuth -rfbauth ${PASS_FILE} -AlwaysShared \\
    -BlacklistThreshold=1000 -BlacklistTimeout=1 \\
    -MaxDisconnectionTime=0 -MaxConnectionTime=0 -MaxIdleTime=0 \\
    -auth ${XAUTH_FILE} -desktop "Web Desk"
Restart=always
RestartSec=2
KillMode=control-group
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
EOF

    cat > "${UNIT_DIR}/${UNIT_SESSION}" <<EOF
[Unit]
Description=fnwebdesk · XFCE session on ${DISPLAY_NUM}（崩了只重启会话，VNC 连接不断）
After=${UNIT_XVNC}
Wants=${UNIT_XVNC}
StartLimitIntervalSec=0

[Service]
Type=simple
User=${DESKTOP_USER}
Environment=HOME=${USER_HOME}
Environment=DISPLAY=${DISPLAY_NUM}
Environment=XAUTHORITY=${XAUTH_FILE}
Environment=FNWEBDESK_SESSION=1
Environment=LANG=${LANG_VAL}
Environment=LANGUAGE=${LANGUAGE_VAL}
Environment=XDG_RUNTIME_DIR=/run/fnwebdesk
# 等 X socket 就绪再拉会话，避免起来就失败
ExecStartPre=/bin/sh -c 'i=0; while [ \$i -lt 30 ]; do [ -S /tmp/.X11-unix/X${n_disp} ] && exit 0; i=\$((i+1)); sleep 1; done; exit 1'
ExecStart=/etc/X11/Xsession xfce4-session
Restart=always
RestartSec=2
KillMode=control-group
TimeoutStopSec=15

[Install]
WantedBy=multi-user.target
EOF

}

# GPU 物理桌面模式：不启动 Xvnc，只把 startx 已经拉起的 Xorg 画面交给 x11vnc。
# 显示器换成 DP 诱骗器（dummy plug）后 Xorg 仍然认为有输出，x11vnc 照常工作，
# 所以这里不需要为诱骗器改任何参数。
write_units_gpu() {
    local n_disp="${DISPLAY_NUM#:}"
    # 没装 x11vnc 时用 /bin/false 占位：回落分支的写法保留（便于阅读和测试断言），
    # 但真走到那里会立刻非零退出，而不是执行一个空命令。
    local xv_fallback="${X11VNC_BIN:-/bin/false}"
    mkdir -p "${UNIT_DIR}"
    cat > "${UNIT_DIR}/${UNIT_X11VNC}" <<EOF
[Unit]
Description=fnwebdesk · x11vnc on existing X display ${DISPLAY_NUM} (GPU desktop)
After=network.target
# startx / xinit 不归 systemd 管；这里只等它的 socket，Xorg 起来后再接管。
StartLimitIntervalSec=0

[Service]
Type=simple
User=${DESKTOP_USER}
Environment=HOME=${USER_HOME}
Environment=DISPLAY=${DISPLAY_NUM}
Environment=XDG_RUNTIME_DIR=/run/fnwebdesk
RuntimeDirectory=fnwebdesk
RuntimeDirectoryMode=0700
# Type=simple 下先由 sh 等物理 X 的 socket，再 exec x11vnc：
# 这样开机时即使还没 startx 也不会卡住 multi-user.target 的启动。
# 记录的 Xauthority 不存在时（startx 重启后 /tmp/serverauth.* 会变）回退到
# x11vnc -auth guess，从当前 Xorg 命令行重新找，不需要每次重跑 install。
# 黑名单必须关（-UseBlacklist=0）：本机有服务会定期对 VNC 端口做裸 TCP 探活
# （连上就断，不做 RFB 握手），TigerVNC 把这算作「未认证连接尝试」，累计到
# BlacklistThreshold（默认 5）就把 127.0.0.1 拉黑，此后所有 noVNC 连接一律被拒
# （RFB 3.3 + connection failed），表现为「网页能打开、桌面连不上」。
# 端口只监听 127.0.0.1，本来没有暴力破解面，黑名单在这里没有安全价值。
ExecStart=/bin/sh -c 'i=0; while [ ! -S /tmp/.X11-unix/X${n_disp} ]; do i=\$((i+1)); [ "\$i" -ge 300 ] && exit 1; sleep 1; done; if [ -n "${X0VNC_BIN}" ] && [ -x "${X0VNC_BIN}" ]; then XA="\$(ls -t /tmp/serverauth.* 2>/dev/null | head -1)"; [ -n "\$XA" ] && export XAUTHORITY="\$XA"; exec ${X0VNC_BIN} -display ${DISPLAY_NUM} -rfbport ${VNC_PORT} -localhost=1 -PasswordFile=${PASS_FILE} -SecurityTypes VncAuth -AlwaysShared=1 -UseBlacklist=0; fi; AUTH="${X11VNC_AUTH}"; [ -r "\$AUTH" ] || AUTH=guess; exec ${xv_fallback} -display ${DISPLAY_NUM} -auth "\$AUTH" -rfbport ${VNC_PORT} -localhost -rfbauth ${PASS_FILE} -forever -shared -repeat -xrandr resize -norc -desktop "Web Desk (GPU)"'
Restart=always
RestartSec=2
KillMode=control-group
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
EOF
}

# GPU 模式 + --gpu-autostart：由 systemd 在指定 tty 上直接执行 startx。
# 手工 startx 的痛点是「没人登录就没有桌面」，这个单元把它变成开机即起。
# 三个关键点：
#   - PAMName=login + TTYPath：Debian 的 Xorg 不是 setuid，非 root 启动要靠 logind 的
#     TakeDevice 拿 /dev/dri/card0 的 DRM master，没有真实登录会话就拿不到；
#   - ExecStartPre 里的 chvt：logind 只把 DRM 设备交给「活动会话」，先切到该 tty；
#   - 清 /tmp/.X<n>-lock：上次异常退出留下的锁会让 Xorg 报 "Server is already active"。
write_units_xorg() {
    local n_disp="${DISPLAY_NUM#:}"
    mkdir -p "${UNIT_DIR}"
    cat > "${UNIT_DIR}/${UNIT_XORG}" <<EOF
[Unit]
Description=fnwebdesk · startx on tty${AUTOSTART_TTY} → Xorg ${DISPLAY_NUM} (GPU desktop, 开机自启)
After=systemd-user-sessions.service systemd-udev-settle.service
Wants=systemd-udev-settle.service
Conflicts=getty@tty${AUTOSTART_TTY}.service
Before=${UNIT_X11VNC}
StartLimitIntervalSec=0

[Service]
Type=simple
User=${DESKTOP_USER}
PAMName=login
TTYPath=/dev/tty${AUTOSTART_TTY}
TTYReset=yes
TTYVHangup=yes
TTYVTDisallocate=no
StandardInput=tty
StandardOutput=journal
StandardError=journal
UtmpIdentifier=tty${AUTOSTART_TTY}

Environment=HOME=${USER_HOME}
Environment=USER=${DESKTOP_USER}
Environment=LOGNAME=${DESKTOP_USER}
Environment=SHELL=/bin/bash
Environment=XDG_RUNTIME_DIR=/run/user/${DESKTOP_UID}
Environment=XDG_SESSION_TYPE=x11
Environment=XDG_SESSION_CLASS=user
Environment=DISPLAY=${DISPLAY_NUM}

ExecStartPre=+/bin/sh -c 'mkdir -p /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix; rm -f /tmp/.X${n_disp}-lock /tmp/.X11-unix/X${n_disp}'
ExecStartPre=+/bin/sh -c 'chvt ${AUTOSTART_TTY} 2>/dev/null || true'
ExecStart=${STARTX_BIN} -- ${DISPLAY_NUM}

Restart=always
RestartSec=5
KillMode=control-group
TimeoutStopSec=15

[Install]
WantedBy=multi-user.target
EOF
}

write_units() {
    WEB_VNC_UNIT="$(active_vnc_unit "${MODE}")"
    case "${MODE}" in
        gpu)   write_units_gpu ;;
        split) write_units_split ;;
        *)     write_units_single ;;
    esac
    # 自动启动单元只在 gpu + 开关打开时需要，否则顺手清掉
    if [ "${MODE}" = "gpu" ] && [ "${GPU_AUTOSTART}" = "yes" ]; then
        write_units_xorg
    elif unit_exists "${UNIT_XORG}"; then
        systemctl disable --now "${UNIT_XORG}" >/dev/null 2>&1 || true
        rm -f "${UNIT_DIR}/${UNIT_XORG}"
        log "已移除自动启动单元：${UNIT_XORG}"
    fi
    write_units_web
    systemctl daemon-reload
}

write_conf() {
    mkdir -p "${CONF_DIR}"; chmod 755 "${CONF_DIR}"
    {
        echo "# fnwebdesk 部署信息（由 fnwebdesk-deploy.sh 生成；fnwebdesk.fpk 会读它）"
        echo "DEPLOYED_AT=$(date '+%Y-%m-%d %H:%M:%S')"
        echo "DISPLAY=${DISPLAY_NUM}"
        echo "VNC_PORT=${VNC_PORT}"
        echo "WEB_PORT=${WEB_PORT}"
        echo "WEB_BIND=${WEB_BIND}"
        echo "RESOLUTION=${RESOLUTION}"
        echo "DESKTOP_USER=${DESKTOP_USER}"
        echo "LOCALE=${LANG_VAL}"
        echo "MODE=${MODE}"
        [ "${MODE}" = "gpu" ] && echo "XAUTH=${X11VNC_AUTH}"
        [ "${MODE}" = "gpu" ] && echo "GPU_AUTOSTART=${GPU_AUTOSTART}"
        [ "${MODE}" = "gpu" ] && [ "${GPU_AUTOSTART}" = "yes" ] && echo "UNIT_XORG=${UNIT_XORG}"
        echo "UNIT_VNC=$(active_vnc_unit "${MODE}")"
        echo "UNIT_WEB=${UNIT_WEB}"
    } > "${CONF_FILE}"
    # 这里只剩端口/单元名（不含密码），0644 让同机的 fnwebdesk.fpk 能读
    chmod 644 "${CONF_FILE}"
}

# ---------- 动作 ----------
do_install() {
    need_root
    [ -r /etc/os-release ] && . /etc/os-release

    resolve_user
    check_desktop
    resolve_mode
    log "系统：${PRETTY_NAME:-unknown}｜桌面用户：${DESKTOP_USER}｜模式：${MODE}｜显示：${DISPLAY_NUM}"

    install_packages

    find_vncpasswd || die "没找到 vncpasswd / tigervncpasswd，请执行：apt-get install -y tigervnc-tools"
    find_websockify || die "没找到 websockify（apt 包 websockify 装好没？）"
    find_novnc_dir  || die "没找到 noVNC 静态文件（vnc.html），apt 包 novnc 装好没？"
    write_novnc_index
    detect_ws_heartbeat

    if [ "${MODE}" = "gpu" ]; then
        find_x0vncserver || true   # 首选：TigerVNC 的 X0tigervnc（支持分辨率自适应）
        find_x11vnc || true        # 可选回落：x11vnc（不装也能跑）
        if [ -z "${X0VNC_BIN}" ] && [ -z "${X11VNC_BIN}" ]; then
            die "GPU 模式需要一个 VNC 后端：apt-get install -y tigervnc-scraping-server（推荐）或 apt-get install -y x11vnc"
        fi
        resolve_xauth
        resolve_autostart
        ensure_xinitrc
        if [ "${GPU_AUTOSTART}" = "yes" ]; then
            log "自动启动：由 systemd 在 tty${AUTOSTART_TTY} 上拉起 startx（${STARTX_BIN}），部署后无需人工执行"
        elif [ -z "${FNWEBDESK_SKIP_X_CHECK:-}" ]; then
            local xsock="/tmp/.X11-unix/X${DISPLAY_NUM#:}"
            [ -S "${xsock}" ] || die "GPU 模式需要物理 X 已运行：没找到 ${xsock}。
    请先在物理终端执行 startx（或确认 --display 是 :0），再重跑 install --gpu。
    （这样不会先拆掉你现有的虚拟桌面，避免切换失败后两边都没了。）"
            if command -v xrandr >/dev/null 2>&1; then
                if [ "${X11VNC_AUTH}" != "guess" ]; then
                    XAUTHORITY="${X11VNC_AUTH}" xrandr --display "${DISPLAY_NUM}" --current >/dev/null 2>&1 \
                        || die "无法用 Xauthority=${X11VNC_AUTH} 读取 ${DISPLAY_NUM}。
    请确认 --user 是运行 startx 的账号，或用 --xauth 指定正确的授权文件（物理终端执行：
    xrandr --display ${DISPLAY_NUM} --current 可验证）。"
                else
                    xrandr --display "${DISPLAY_NUM}" --current >/dev/null 2>&1 \
                        || die "无法连接 ${DISPLAY_NUM}（x11vnc -auth guess 也可能失败）。
    请在物理终端确认 startx 正常，或用 --xauth 指定 Xauthority。"
                fi
            fi
        fi
        X_RES="$(detect_x_resolution || true)"
        if [ -n "${X_RES}" ]; then
            RESOLUTION="${X_RES}"
        elif [ -z "${RESOLUTION_FLAG}" ]; then
            RESOLUTION="physical"
        fi
        if [ -n "${X0VNC_BIN}" ]; then
            log "VNC 后端：${X0VNC_BIN}（支持 SetDesktopSize，分辨率可随窗口自适应）｜接管 display ${DISPLAY_NUM}"
        else
            log "VNC 后端：${X11VNC_BIN}（不支持 SetDesktopSize，分辨率固定）｜接管 display ${DISPLAY_NUM}｜Xauthority：${X11VNC_AUTH}"
        fi
    else
        find_xvnc   || die "没找到 Xvnc/Xtigervnc，tigervnc-standalone-server 可能没装好"
        [ -x "${XINIT_BIN}" ] || die "没找到 xinit（apt 包 xinit）"
        log "Xvnc：${XVNC_BIN}｜websockify：${WEBSOCKIFY_BIN}｜noVNC：${NOVNC_WEB}"
    fi

    detect_locale
    log "locale：${LANG_VAL}$([ -n "${LANGUAGE_VAL}" ] && echo "（中文界面）" || echo "（系统没有 zh_CN.UTF-8，界面英文）")"

    # 端口占用：占着的很可能就是本应用自己 —— 另一模式（xvnc/session/x11vnc）或上一版单元。
    # 只停 UNIT_VNC 是不够的：split 模式下监听 5901 的是 fnwebdesk-xvnc，
    # 那样每次重复 install --split 都会被自己的端口挡住。
    if port_open "${VNC_PORT}" || port_open "${WEB_PORT}"; then
        warn "端口已被占用，先停掉本应用已有的服务（可能是另一模式）"
        local u i
        while read -r u; do
            systemctl stop "${u}" >/dev/null 2>&1 || true
        done < <(unit_list)
        systemctl stop "${UNIT_VNC}" "${UNIT_XVNC}" "${UNIT_SESSION}" "${UNIT_X11VNC}" "${UNIT_WEB}" \
            >/dev/null 2>&1 || true
        # Xvnc 退出可能比 systemctl stop 返回晚，给最多 10 秒释放端口
        for i in $(seq 1 10); do
            port_open "${VNC_PORT}" || port_open "${WEB_PORT}" || break
            sleep 1
        done
    fi
    port_open "${VNC_PORT}" && die "端口 ${VNC_PORT} 仍被其他程序占用（ss -lntp | grep ${VNC_PORT}）"
    port_open "${WEB_PORT}" && die "端口 ${WEB_PORT} 仍被其他程序占用（ss -lntp | grep ${WEB_PORT}）"

    # 密码：命令行 > 上次的明文备份 > 随机
    if [ -z "${VNC_PASSWORD}" ] && [ -r "${PASS_PLAIN}" ]; then
        VNC_PASSWORD="$(head -n 1 "${PASS_PLAIN}")"
        [ -n "${VNC_PASSWORD}" ] && log "沿用上次的 VNC 密码"
    fi
    if [ -z "${VNC_PASSWORD}" ]; then
        VNC_PASSWORD="$(gen_password)"
        log "已生成随机 VNC 密码：${VNC_PASSWORD}"
    fi
    case "${VNC_PASSWORD}" in
        *[!A-Za-z0-9_.!@-]*) die "密码只能用字母、数字和 _ . ! @ -（VNC 协议只认前 8 位）" ;;
    esac

    log "写入 VNC 密码文件：${PASS_FILE}"
    write_password "${VNC_PASSWORD}"

    case "${MODE}" in
        gpu)
            if [ "${GPU_AUTOSTART}" = "yes" ]; then
                log "模式：GPU 物理桌面（VNC 接管 ${DISPLAY_NUM}；Xorg 由 ${UNIT_XORG} 开机自启）"
            else
                log "模式：GPU 物理桌面（VNC 接管 ${DISPLAY_NUM}；Xorg 由 startx 管理，本服务不重启它）"
            fi
            remove_noblank
            rm -f "${XAUTH_FILE}"
            ;;
        split)
            log "模式：拆分（Xvnc 常驻 + 会话独立）—— 会话崩溃只重启会话，VNC 连接不断"
            install_noblank
            generate_xauth
            ;;
        *)
            log "模式：单进程（xinit 一起拉起）—— 会话结束会重建整条 X 栈"
            install_noblank
            rm -f "${XAUTH_FILE}"
            ;;
    esac

    log "生成 systemd 服务：$(active_vnc_unit "${MODE}") / ${UNIT_WEB}$([ -n "${WS_HEARTBEAT_ARG}" ] && echo "（websockify 心跳 30s）" || echo "（websockify 版本无 --heartbeat，跳过）")"
    write_units
    write_conf

    # 切换模式时拆掉另一套，避免两个 X 服务器抢同一个 display。
    # GPU 模式只停旧单元，绝不动正在运行的 Xorg。
    prune_other_units "${MODE}"
    prune_unit_backups
    prune_stale_virtual_locks "${MODE}"
    systemctl daemon-reload

    log "启动服务"
    case "${MODE}" in
        gpu)
            systemctl enable "${UNIT_X11VNC}" "${UNIT_WEB}" >/dev/null 2>&1 || true
            if [ "${GPU_AUTOSTART}" = "yes" ]; then
                # 先由 systemd 拉起 startx，等物理 X 就绪再让 VNC 接管
                systemctl enable "${UNIT_XORG}" >/dev/null 2>&1 || true
                systemctl restart "${UNIT_XORG}"
                local xw=0
                while [ ! -S "/tmp/.X11-unix/X${DISPLAY_NUM#:}" ] && [ "${xw}" -lt 40 ]; do
                    sleep 1
                    xw=$((xw + 1))
                done
                [ -S "/tmp/.X11-unix/X${DISPLAY_NUM#:}" ] \
                    || warn "40 秒内没等到 /tmp/.X11-unix/X${DISPLAY_NUM#:}，看 journalctl -u ${UNIT_XORG} -n 40"
            fi
            systemctl restart "${UNIT_X11VNC}"
            sleep 2
            ;;
        split)
            systemctl enable "${UNIT_XVNC}" "${UNIT_SESSION}" "${UNIT_WEB}" >/dev/null 2>&1 || true
            systemctl restart "${UNIT_XVNC}"
            sleep 2
            systemctl restart "${UNIT_SESSION}"
            sleep 2
            ;;
        *)
            systemctl enable "${UNIT_VNC}" "${UNIT_WEB}" >/dev/null 2>&1 || true
            systemctl restart "${UNIT_VNC}"
            sleep 2
            ;;
    esac
    systemctl restart "${UNIT_WEB}"

    local i ok_vnc="no" ok_web="no"
    for i in $(seq 1 20); do
        port_open "${VNC_PORT}" && ok_vnc="yes"
        port_open "${WEB_PORT}" && ok_web="yes"
        [ "${ok_vnc}" = "yes" ] && [ "${ok_web}" = "yes" ] && break
        sleep 1
    done

    if [ "${ok_vnc}" != "yes" ] || [ "${ok_web}" != "yes" ]; then
        warn "20 秒内没就绪（VNC=${ok_vnc} WEB=${ok_web}），最近日志："
        journalctl -u "${UNIT_VNC}" -u "${UNIT_XVNC}" -u "${UNIT_SESSION}" -u "${UNIT_X11VNC}" -u "${UNIT_WEB}" \
            -n 40 --no-pager 2>/dev/null || true
        if [ "${MODE}" = "gpu" ] && [ ! -S "/tmp/.X11-unix/X${DISPLAY_NUM#:}" ]; then
            warn "没有找到物理 X 的 socket /tmp/.X11-unix/X${DISPLAY_NUM#:}。"
            warn "请先在物理终端执行 startx（或在显示管理器里登录），再重跑 install --gpu。"
        fi
        die "部署未完成，请把上面的日志发出来排查"
    fi

    http_ok "http://127.0.0.1:${WEB_PORT}/vnc.html" \
        && log "noVNC 页面自检通过" \
        || warn "端口已监听，但 /vnc.html 没返回 200，请用浏览器再确认一次"

    verify_units
    print_summary
}

# 装完自检：确认「写下去的单元」就是「正在跑的单元」。
# 没有这一步，出现「install 说成功、实际还是旧单元」时只能靠人肉比对。
verify_units() {
    local f ts now age active
    active="$(active_vnc_unit "${MODE}")"
    while read -r f; do
        grep -q 'StartLimitIntervalSec=0' "${UNIT_DIR}/${f}" 2>/dev/null \
            || warn "单元里没有 StartLimitIntervalSec=0，可能不是本版本脚本生成的：${f}"
    done < <(unit_list)
    if [ -n "${WS_HEARTBEAT_ARG}" ] \
            && ! grep -q -- '--heartbeat' "${UNIT_DIR}/${UNIT_WEB}" 2>/dev/null; then
        warn "web 单元里没有 --heartbeat，可能没写成功"
    fi
    ts="$(systemctl show -p ActiveEnterTimestamp --value "${active}" 2>/dev/null)"
    if [ -n "${ts}" ] && command -v date >/dev/null 2>&1; then
        now="$(date +%s)"
        ts="$(date -d "${ts}" +%s 2>/dev/null || echo '')"
        if [ -n "${ts}" ]; then
            age=$((now - ts))
            if [ "${age}" -gt 180 ]; then
                warn "服务没有按新单元重启（启动于 ${age} 秒前）。请手动执行："
                warn "  systemctl daemon-reload && systemctl restart ${active} ${UNIT_WEB}"
            fi
        fi
    fi
}

print_summary() {
    local lan_ip
    lan_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)"
    [ -n "${lan_ip}" ] || lan_ip="<NAS-IP>"

    echo
    echo "============================================================"
    echo " 部署完成"
    echo "============================================================"
    printf ' 桌面用户 : %s   显示 : %s   分辨率 : %s\n' "${DESKTOP_USER}" "${DISPLAY_NUM}" "${RESOLUTION}"
    printf ' VNC 端口 : 127.0.0.1:%s（固定只监听本机）\n' "${VNC_PORT}"
    case "${MODE}" in
        gpu)   printf ' 运行模式 : GPU 物理桌面（VNC 接管 %s，%s）\n' "${DISPLAY_NUM}" \
               "$([ "${GPU_AUTOSTART}" = "yes" ] && echo "Xorg 由 ${UNIT_XORG} 自启" || echo "Xorg 由 startx 手动管理")" ;;
        split) printf ' 运行模式 : 拆分（Xvnc 常驻，会话可单独重启）\n' ;;
        *)     printf ' 运行模式 : 单进程（会话结束会重建整个 X 栈）\n' ;;
    esac
    printf ' 网页端口 : %s:%s\n' "${WEB_BIND}" "${WEB_PORT}"
    printf ' 访问密码 : %s\n' "${VNC_PASSWORD}"
    echo
    if [ "${WEB_BIND}" = "127.0.0.1" ]; then
        echo " 对外访问 : 装 fnwebdesk.fpk 当入口（应用中心点「网页桌面」）"
        echo "            想局域网直连：重跑 install 加 --bind 0.0.0.0"
    else
        echo " 局域网   : http://${lan_ip}:${WEB_PORT}/vnc.html"
    fi
    if [ "${MODE}" = "gpu" ]; then
        echo
        if [ "${GPU_AUTOSTART}" = "yes" ]; then
            printf ' 自动启动 : 已开启，systemd 会在 tty%s 上拉起 startx（%s）\n' \
                "${AUTOSTART_TTY}" "${UNIT_XORG}"
            echo "            重启后无需登录、无需手敲 startx；物理屏切回控制台按 Ctrl+Alt+F1"
        else
            echo " GPU 提示 : 物理桌面先由 startx 拉起；换成 DP 诱骗器后无需改配置，"
            echo "            只要 Xorg 仍认为有输出，VNC 就能继续采集画面。"
            echo "            想开机自动拉起：重跑 install --gpu --gpu-autostart"
        fi
    fi
    echo
    echo " 常用命令 :"
    echo "   systemctl status $(active_vnc_unit "${MODE}") ${UNIT_WEB}"
    echo "   journalctl -u $(active_vnc_unit "${MODE}") -f"
    echo "   bash $0 passwd 新密码"
    echo "   bash $0 cleanup"
    echo "   bash $0 uninstall --purge"
    echo "============================================================"
}

do_status() {
    echo "== 服务状态 =="
    local u st
    while read -r u; do
        st="$(systemctl is-active "${u}" 2>/dev/null || true)"
        local nr rc since
        nr="$(systemctl show -p NRestarts --value "${u}" 2>/dev/null)"
        rc="$(systemctl show -p ExecMainStatus --value "${u}" 2>/dev/null)"
        since="$(systemctl show -p ActiveEnterTimestamp --value "${u}" 2>/dev/null | sed 's/^ *//; s/ [A-Z]*$//')"
        printf '  %-24s %-10s 重启 %-3s 次  上次退出码 %-4s  自 %s\n' \
            "${u}" "${st:-unknown}" "${nr:-0}" "${rc:-0}" "${since:-?}"
    done < <(unit_list)
    echo
    echo "== 端口 =="
    if [ -r "${CONF_FILE}" ]; then
        local vp wp wb
        vp="$(read_conf_value VNC_PORT)"; wp="$(read_conf_value WEB_PORT)"; wb="$(read_conf_value WEB_BIND)"
        printf '  VNC  127.0.0.1:%s  %s\n' "${vp}" "$(port_open "${vp}" && echo 通 || echo 不通)"
        printf '  WEB  %s:%s  %s\n' "${wb}" "${wp}" "$(port_open "${wp}" && echo 通 || echo 不通)"
        printf '  页面 %s\n' "$(http_ok "http://127.0.0.1:${wp}/vnc.html" && echo "http://127.0.0.1:${wp}/vnc.html 可访问" || echo "打不开，看 logs")"
    else
        echo "  未找到 ${CONF_FILE}，可能还没部署"
    fi
    echo
    echo "== 桌面会话（关掉浏览器不会重置）=="
    local sess_up
    sess_up="$(ps -o etime= -C xfce4-session 2>/dev/null | head -n 1 | tr -d ' ')"
    if [ -n "${sess_up}" ]; then
        printf '  xfce4-session 已运行 %s；窗口/程序都在 NAS 上，与浏览器无关\n' "${sess_up}"
    else
        printf '  没有 xfce4-session 进程（会话没起来，看 diagnose）\n'
    fi

    echo
    echo "== 运行模式 =="
    local run_mode run_disp
    run_mode="$(read_conf_value MODE 2>/dev/null)"
    run_disp="$(read_conf_value DISPLAY 2>/dev/null)"
    [ -n "${run_mode}" ] || run_mode="$([ -f "${UNIT_DIR}/${UNIT_XVNC}" ] && echo split || echo single)"
    case "${run_mode}" in
        gpu)
            printf '  gpu：VNC 接管已有物理 X（%s），Xorg/startx 不由 VNC 服务管理\n' "${run_disp:-:0}"
            printf '  物理 X socket：%s\n' "$([ -S "/tmp/.X11-unix/X${run_disp#:}" ] && echo "就绪（显卡输出正常）" || echo "未找到（先执行 startx，或用 --gpu-autostart 让 systemd 拉起）")"
            if [ "$(read_conf_value GPU_AUTOSTART 2>/dev/null)" = "yes" ]; then
                printf '  自动启动：%s（%s）\n' "${UNIT_XORG}" \
                    "$(systemctl is-active "${UNIT_XORG}" 2>/dev/null || echo unknown)"
            fi
            ;;
        split) printf '  split：Xvnc 常驻，会话崩了只重启会话（VNC 连接不断）\n' ;;
        *)     printf '  single：xinit 一起拉起，会话结束会重建整个 X 栈\n' ;;
    esac

    echo
    echo "== 部署信息 =="
    if [ -r "${CONF_FILE}" ]; then
        if [ "${SHOW_PASSWORD}" = "yes" ]; then
            sed 's/^/  /' "${CONF_FILE}"
            if [ -r "${PASS_PLAIN}" ]; then
                echo "  VNC 密码（来自 passwd.plain）：$(head -n 1 "${PASS_PLAIN}")"
            else
                echo "  （没有 ${PASS_PLAIN}，可用 passwd 新密码 重设）"
            fi
        else
            grep -v '^VNC_PASSWORD=' "${CONF_FILE}" | sed 's/^/  /'
            grep -q '^VNC_PASSWORD=' "${CONF_FILE}" && echo "  VNC_PASSWORD=＊＊＊＊＊＊（status --show-password 查看）"
        fi
    fi
}

# ---------- 断连诊断 ----------
# 只读操作：把「为什么连不上」需要看的证据一次收集完，并给出初步结论。
do_diagnose() {
    local u active sub nr rc res since failed=0 restarts=0
    local run_mode run_disp active_unit
    run_mode="$(read_conf_value MODE 2>/dev/null)"; run_mode="${run_mode:-single}"
    run_disp="$(read_conf_value DISPLAY 2>/dev/null)"; run_disp="${run_disp:-:1}"
    active_unit="$(active_vnc_unit "${run_mode}")"

    echo "===== 1. 单元状态 ====="
    while read -r u; do
        active="$(systemctl show -p ActiveState --value "${u}" 2>/dev/null)"
        sub="$(systemctl show -p SubState --value "${u}" 2>/dev/null)"
        nr="$(systemctl show -p NRestarts --value "${u}" 2>/dev/null)"
        rc="$(systemctl show -p ExecMainStatus --value "${u}" 2>/dev/null)"
        res="$(systemctl show -p Result --value "${u}" 2>/dev/null)"
        since="$(systemctl show -p ActiveEnterTimestamp --value "${u}" 2>/dev/null)"
        printf '  %-24s %-10s 重启 %-3s 次  Result=%-8s 退出码=%s\n' \
            "${u}" "${active:-?}/${sub:-?}" "${nr:-0}" "${res:-?}" "${rc:-?}"
        printf '  %-24s 启动于 %s\n' "" "${since:-?}"
        [ "${active}" = "failed" ] && failed=1
        # NRestarts 取不到时是空串，先归零再比较，否则 [ -ge ] 会报 integer expected
        case "${nr}" in ''|*[!0-9]*) nr=0 ;; esac
        [ "${nr}" -ge 2 ] && restarts=1
    done < <(unit_list)

    local vp wp
    if [ -r "${CONF_FILE}" ]; then
        vp="$(read_conf_value VNC_PORT)"; wp="$(read_conf_value WEB_PORT)"
    fi
    vp="${vp:-5901}"; wp="${wp:-6080}"

    echo
    echo "===== 2. 端口与页面 ====="
    printf '  VNC  127.0.0.1:%s  %s\n' "${vp}" "$(port_open "${vp}" && echo 通 || echo 不通)"
    printf '  WEB  127.0.0.1:%s  %s\n' "${wp}" "$(port_open "${wp}" && echo 通 || echo 不通)"
    printf '  /vnc.html          %s\n' "$(http_ok "http://127.0.0.1:${wp}/vnc.html" && echo 200 || echo 打不开)"

    echo
    echo "===== 3. 最近 ${DIAG_HOURS} 小时的重启/停止记录 ====="
    journalctl -u "${UNIT_VNC}" -u "${UNIT_XVNC}" -u "${UNIT_SESSION}" -u "${UNIT_X11VNC}" -u "${UNIT_WEB}" \
        --since "-${DIAG_HOURS} hours" --no-pager 2>/dev/null \
        | grep -E 'Started|Stopped|Failed|Main process exited|killed|Killed' | tail -n 12 \
        || echo "  （没有记录）"

    # 只报「最近 N 小时」会漏掉更早的那次重启，这里按最后一次启动时间开一个精确窗口
    local last_start win_since win_until
    last_start="$(systemctl show -p ActiveEnterTimestamp --value "${active_unit}" 2>/dev/null)"
    if [ -n "${last_start}" ]; then
        win_since="$(date -d "${last_start} -20 min" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)"
        win_until="$(date -d "${last_start} +2 min" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)"
        if [ -n "${win_since}" ]; then
            echo
            echo "----- ${active_unit} 最后一次启动（${last_start}）前后 20 分钟 -----"
            journalctl -u "${active_unit}" --since "${win_since}" --until "${win_until}" --no-pager 2>/dev/null \
                | tail -n 25 || echo "  （窗口内没有日志，可能已被 journal 轮转）"
        fi
    fi

    echo
    echo "===== 4. 关键错误 ====="
    journalctl -u "${UNIT_VNC}" -u "${UNIT_XVNC}" -u "${UNIT_SESSION}" -u "${UNIT_X11VNC}" -u "${UNIT_WEB}" \
        -n 200 --no-pager 2>/dev/null \
        | grep -iE 'cannot open display|already running|Authorization required|lock|dbus|no space|out of memory|fatal|error' \
        | tail -n 12 || echo "  （没抓到明显错误）"
    if command -v dmesg >/dev/null 2>&1; then
        dmesg 2>/dev/null | grep -iE 'out of memory|killed process' | tail -n 5 \
            | sed 's/^/  OOM: /' || true
    fi

    echo
    echo "===== 5. 进程资源 ====="
    ps -o pid,etime,rss,pcpu,cmd -C Xtigervnc -C Xvnc -C Xorg -C xfce4-session -C x11vnc -C websockify 2>/dev/null \
        | sed 's/^/  /' || echo "  （没找到相关进程）"

    if [ "${run_mode}" = "gpu" ]; then
        echo
        echo "===== 5.1 GPU / 物理显示 ====="
        printf '  display %s socket：%s\n' "${run_disp}" \
            "$([ -S "/tmp/.X11-unix/X${run_disp#:}" ] && echo 就绪 || echo '未找到（先执行 startx）')"
        printf '  Xauthority：%s\n' "$(read_conf_value XAUTH 2>/dev/null || echo '?')"
        ps -o pid,etime,cmd -C Xorg 2>/dev/null | sed 's/^/  /' || echo "  （没有 Xorg 进程）"
        if command -v xrandr >/dev/null 2>&1; then
            local xa
            xa="$(read_conf_value XAUTH 2>/dev/null || true)"
            if [ -n "${xa}" ] && [ "${xa}" != "guess" ] && [ -r "${xa}" ]; then
                XAUTHORITY="${xa}" xrandr --display "${run_disp}" --current 2>/dev/null \
                    | sed -n '1,8p' | sed 's/^/  /' || echo "  （读不到 xrandr：检查 Xauthority）"
            else
                xrandr --display "${run_disp}" --current 2>/dev/null | sed -n '1,8p' | sed 's/^/  /' \
                    || echo "  （读不到 xrandr：检查 Xauthority）"
            fi
        fi
    fi

    echo
    echo "===== 6. 入口侧 WS 记录（fnwebdesk 应用日志）====="
    local aflog="" f
    for f in /vol*/@appdata/fnwebdesk/info.log /vol*/@docker/fnwebdesk/info.log; do
        [ -r "${f}" ] && aflog="${f}" && break
    done
    if [ -n "${aflog}" ]; then
        grep -E 'WS (建立|关闭)' "${aflog}" 2>/dev/null | tail -n 15 | sed 's/^/  /' \
            || echo "  （还没有 WS 记录；1.0.2 起才会记）"
        echo "  日志：${aflog}"
    else
        echo "  （没找到应用日志，可能还没装 fnwebdesk.fpk）"
    fi

    echo
    echo "===== 7. 结论 ====="
    if grep -q . "${UNIT_DIR}/${active_unit}" 2>/dev/null \
            && ! grep -q 'StartLimitIntervalSec' "${UNIT_DIR}/${active_unit}" 2>/dev/null; then
        echo "  ! 单元是旧版脚本生成的：缺少 StartLimitIntervalSec=0，"
        echo "    连续失败 5 次后 systemd 会放弃重启，表现为「断了就再也连不上」。"
        echo "    修复：重跑 bash $0 install（幂等，密码不变）。"
    fi
    if [ "${failed}" = "1" ]; then
        echo "  ! 有单元停在 failed：先 reset-failed 再启动，"
        echo "    systemctl reset-failed ${active_unit} ${UNIT_WEB}"
        echo "    systemctl start ${active_unit} ${UNIT_WEB}"
    fi
    if [ "${restarts}" = "1" ]; then
        echo "  ! 有单元在反复重启：看第 4 节最后一条错误。"
        echo "    常见：X 锁残留（脚本已自动清）、XFCE 会话退出、内存不足被 OOM。"
        [ "${run_mode}" = "gpu" ] && echo "    GPU 模式还要确认 Xorg 还在跑、Xauthority 没换（startx 重启后 cookie 可能变）。"
    fi
    if ! port_open "${vp}"; then
        if [ "${run_mode}" = "gpu" ]; then
            echo "  ! VNC 端口不通：x11vnc 没起来。systemctl status ${active_unit} 看失败原因。"
            echo "    先确认物理终端里 startx 没退出、/tmp/.X11-unix/X${run_disp#:} 存在。"
        else
            echo "  ! VNC 端口不通：Xvnc 没起来。systemctl status ${active_unit} 看失败原因。"
        fi
    fi
    if ! http_ok "http://127.0.0.1:${wp}/vnc.html"; then
        echo "  ! noVNC 页面打不开：websockify 没起来或端口不对。"
    fi
    if [ "${failed}" = "0" ] && [ "${restarts}" = "0" ] \
            && port_open "${vp}" && http_ok "http://127.0.0.1:${wp}/vnc.html"; then
        echo "  ✓ 服务侧全部正常：断开发生在「浏览器 → 入口」这一段。"
        echo "    · 先看 FPK 状态页 http://NAS:6081/_/ 的延迟/可达性；"
        echo "    · 浏览器端重新打开页面即可（noVNC 会自动重连一次）。"
    fi
}

do_passwd() {
    need_root
    [ -n "${VNC_PASSWORD}" ] || die "用法：bash $0 passwd 新密码"
    case "${VNC_PASSWORD}" in
        *[!A-Za-z0-9_.!@-]*) die "密码只能用字母、数字和 _ . ! @ -" ;;
    esac
    [ -r "${CONF_FILE}" ] || die "还没部署过，先运行 install"
    DESKTOP_USER="$(read_conf_value DESKTOP_USER)"; DESKTOP_USER="${DESKTOP_USER:-root}"
    resolve_user
    write_password "${VNC_PASSWORD}"
    # 顺手清掉老版本写进 deploy.conf 的明文密码（1.2.2 起不再保存）
    sed -i '/^VNC_PASSWORD=/d;/^AUTOLOGIN=/d' "${CONF_FILE}"
    chmod 644 "${CONF_FILE}"
    # Xvnc 会在每次连接时重读密码文件；x11vnc 保险起见重启一次（只断一下 WS）
    if [ "$(read_conf_value MODE 2>/dev/null || true)" = "gpu" ]; then
        log "密码已更新；重启 x11vnc 使新密码生效"
        systemctl restart "${UNIT_X11VNC}" 2>/dev/null || true
    else
        log "密码已更新（密码文件每次连接都会重读，无需重启 VNC）"
    fi
    systemctl restart "${UNIT_WEB}" 2>/dev/null || true
}

do_uninstall() {
    need_root
    local u home
    u="$(read_conf_value DESKTOP_USER)"; u="${u:-root}"
    home="$(getent passwd "${u}" | cut -d: -f6)"

    log "停止并移除服务"
    systemctl disable --now "${UNIT_WEB}" "${UNIT_VNC}" "${UNIT_XVNC}" "${UNIT_SESSION}" "${UNIT_X11VNC}" "${UNIT_XORG}" >/dev/null 2>&1 || true
    rm -f "${UNIT_DIR}/${UNIT_VNC}" "${UNIT_DIR}/${UNIT_WEB}" \
          "${UNIT_DIR}/${UNIT_XVNC}" "${UNIT_DIR}/${UNIT_SESSION}" "${UNIT_DIR}/${UNIT_X11VNC}" \
          "${UNIT_DIR}/${UNIT_XORG}"
    prune_unit_backups
    systemctl daemon-reload
    [ -n "${home}" ] && rm -f "${home}/.vnc/fnwebdesk.passwd"
    rm -f "${XAUTH_FILE}"
    restore_xinitrc "${home}"

    local un_mode
    un_mode="$(read_conf_value MODE 2>/dev/null || true)"
    if [ "${PURGE}" = "yes" ] && [ -n "${home}" ]; then
        if [ "${un_mode}" = "gpu" ]; then
            # GPU 模式的 ~/.config/xfce4 就是物理桌面正在使用的配置，不能当成本应用残留删掉
            warn "当前是 GPU 物理桌面模式，--purge 不会删除 ${home}/.config/xfce4（你自己的桌面配置）。"
        else
            log "清理桌面配置（--purge）：${home}/.config/xfce4、${home}/.cache/sessions"
            rm -rf "${home}/.config/xfce4" "${home}/.cache/sessions" 2>/dev/null || true
        fi
    fi

    remove_noblank

    for d in /usr/share/novnc /usr/share/noVNC /opt/novnc /opt/noVNC; do
        if [ -f "${d}/index.html" ] && grep -q 'fnwebdesk: 入口跳转页' "${d}/index.html" 2>/dev/null; then
            rm -f "${d}/index.html"
        fi
    done

    rm -rf "${CONF_DIR}"
    log "已卸载（noVNC / tigervnc 软件包保留，需要时：apt-get remove --purge novnc websockify tigervnc-scraping-server tigervnc-standalone-server）"
    log "你的 Xorg（GPU 物理桌面）、XRDP（3389）与 ~/.xsession 全程没被改动。"
}

# 只清「本应用生成、但当前模式用不到」的残留文件；不碰用户自己的 Xorg、
# ~/.Xauthority、~/.vnc/fnwebdesk.passwd（后两者仍被当前模式使用）。
do_cleanup() {
    need_root
    local mode active
    mode="$(read_conf_value MODE 2>/dev/null)"; mode="${mode:-single}"
    active="$(active_vnc_unit "${mode}")"
    local keep_list="${active} / ${UNIT_WEB}"
    if [ "${mode}" = "gpu" ] && [ "$(read_conf_value GPU_AUTOSTART 2>/dev/null)" = "yes" ]; then
        keep_list="${keep_list} / ${UNIT_XORG}（开机自启）"
    fi
    log "当前模式：${mode}；保留 ${keep_list}"

    prune_other_units "${mode}"
    prune_unit_backups
    prune_stale_virtual_locks "${mode}"

    if [ "${mode}" != "split" ] && [ -e "${XAUTH_FILE}" ]; then
        rm -f "${XAUTH_FILE}"
        log "已删除旧 Xvnc 授权文件：${XAUTH_FILE}"
    fi
    if [ "${mode}" = "gpu" ] && [ -e "${XSESSION_D}/99fnwebdesk-noblank" ]; then
        remove_noblank
        [ ! -e "${XSESSION_D}/99fnwebdesk-noblank" ] \
            && log "已删除虚拟屏专用的免黑屏片段：${XSESSION_D}/99fnwebdesk-noblank"
    fi

    systemctl daemon-reload
    log "清理完成。未改动：正在运行的 Xorg、~/.Xauthority、~/.vnc/fnwebdesk.passwd。"
}

do_restart() {
    need_root
    local u any=""
    while read -r u; do
        any="yes"
        systemctl restart "${u}" 2>/dev/null || true
        sleep 1
    done < <(unit_list)
    [ -n "${any}" ] || die "没找到 fnwebdesk 的单元，先运行 install"
    log "已重启"; SHOW_PASSWORD="no"; do_status
}

case "${ACTION}" in
    install)   do_install ;;
    status)    do_status ;;
    passwd)    do_passwd ;;
    diagnose|diag) do_diagnose ;;
    restart)   do_restart ;;
    cleanup)   do_cleanup ;;
    logs)      journalctl -u "${UNIT_VNC}" -u "${UNIT_XVNC}" -u "${UNIT_SESSION}" -u "${UNIT_X11VNC}" \
                   -u "${UNIT_WEB}" -n 60 --no-pager 2>/dev/null || die "读取日志失败" ;;
    uninstall) do_uninstall ;;
    help|-h|--help) usage ;;
    *) die "未知命令：${ACTION}（install / status / passwd / restart / logs / cleanup / diagnose / uninstall）" ;;
esac
