#!/bin/bash
# ============================================================
# fnwebdesk-deploy.sh —— 在飞牛 fnOS 上用 root 部署「浏览器里的 XFCE 桌面」
#
#   用宿主机上已经装好的 XFCE（你之前跑 FnOS_Install_Desktop.sh 装的那套），
#   起一个独立的虚拟屏 + TigerVNC + noVNC，浏览器直接访问，全程不碰 Docker。
#
# 访问链路：
#   浏览器 → http://NAS:6080/vnc.html → websockify → Xvnc :1 → XFCE 会话
#
# 用法（root）：
#   bash fnwebdesk-deploy.sh install                 # 安装 + 启动（默认参数）
#   bash fnwebdesk-deploy.sh install --resolution 2560x1440 --autologin off
#   bash fnwebdesk-deploy.sh status [--show-password] # 看状态 / 端口 / 部署信息
#   bash fnwebdesk-deploy.sh passwd 新密码            # 改密码（立即生效）
#   bash fnwebdesk-deploy.sh restart                 # 重启本应用的服务
#   bash fnwebdesk-deploy.sh logs                    # 看最近日志
#   bash fnwebdesk-deploy.sh diagnose [--hours 12]   # 断连排查（只读，分段证据 + 结论）
#   bash fnwebdesk-deploy.sh uninstall [--purge]     # 卸载（--purge 连桌面配置一起删）
#
# 常用选项：
#   --resolution 1920x1080   虚拟屏分辨率
#   --vnc-port 5901          VNC 端口（始终只监听 127.0.0.1）
#   --web-port 6080          noVNC 网页端口
#   --bind 127.0.0.1         网页监听地址；0.0.0.0 = 局域网直连（默认只给本机 + FPK）
#   --user root              桌面以哪个系统用户运行（默认 root，权限最大）
#   --password xxx           指定 VNC 密码（默认沿用上次 / 随机生成 8 位）
#   --autologin on|off       是否把密码写进 deploy.conf，供 fnwebdesk.fpk 一键进入
#   --display :1             使用哪个 X display
#   --with-desktop           没装 XFCE 时顺手装上（默认只检查，不擅自装桌面）
#   --hours 12               diagnose 的回溯窗口（默认 2 小时；那次断连可能更早）
#   --split                  拆分模式：Xvnc 常驻 + 会话独立重启（会话崩了 VNC 连接不断）
#   --single                 回到单进程模式（xinit 一起拉起，会话结束则整条 X 栈重建）
#
# 本脚本不会改动你的 XRDP（3389）、~/.xsession、/etc/xrdp，两套桌面互不影响。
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
XAUTH_FILE="${CONF_DIR}/Xauthority"
XINIT_BIN="${FNWEBDESK_XINIT:-/usr/bin/xinit}"
XSESSION_D="${FNWEBDESK_XSESSION_D:-/etc/X11/Xsession.d}"
NOVNC_WEB="${FNWEBDESK_NOVNC_DIR:-/usr/share/novnc}"

# ---------- 默认参数 ----------
ACTION=""
RESOLUTION="1920x1080"
VNC_PORT="5901"
WEB_PORT="6080"
WEB_BIND="127.0.0.1"
DESKTOP_USER="root"
VNC_PASSWORD=""
AUTOLOGIN="on"
DISPLAY_NUM=":1"
WITH_DESKTOP="no"
PURGE="no"
SHOW_PASSWORD="no"
DIAG_HOURS="2"
SPLIT_MODE="no"
MODE_FLAG=""          # 命令行是否显式指定了模式（split / single）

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
        --resolution)     RESOLUTION="${2:-}"; shift 2 ;;
        --vnc-port)       VNC_PORT="${2:-}"; shift 2 ;;
        --web-port)       WEB_PORT="${2:-}"; shift 2 ;;
        --bind)           WEB_BIND="${2:-}"; shift 2 ;;
        --user)           DESKTOP_USER="${2:-}"; shift 2 ;;
        --password)       VNC_PASSWORD="${2:-}"; shift 2 ;;
        --autologin)      AUTOLOGIN="${2:-}"; shift 2 ;;
        --display)        DISPLAY_NUM="${2:-}"; shift 2 ;;
        --show-password)  SHOW_PASSWORD="yes"; shift ;;
        --hours)          DIAG_HOURS="${2:-2}"; shift 2 ;;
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
case "${AUTOLOGIN}" in on|off) ;; *) die "--autologin 只能是 on 或 off" ;; esac
case "${DIAG_HOURS}" in ''|*[!0-9]*) DIAG_HOURS=2 ;; esac
case "${WEB_BIND}" in
    127.0.0.1|0.0.0.0) ;;
    localhost) WEB_BIND="127.0.0.1" ;;
    *) die "--bind 只支持 127.0.0.1 或 0.0.0.0" ;;
esac

# 只有 install / passwd 需要落到具体用户；status 等动作不校验用户
resolve_user() {
    id -u "${DESKTOP_USER}" >/dev/null 2>&1 || die "系统里没有用户 ${DESKTOP_USER}"
    USER_HOME="$(getent passwd "${DESKTOP_USER}" | cut -d: -f6)"
    [ -n "${USER_HOME}" ] && [ -d "${USER_HOME}" ] || die "取不到 ${DESKTOP_USER} 的家目录"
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
    rm -f "${XSESSION_D}/99fnwebdesk-noblank"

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
    local core="tigervnc-standalone-server tigervnc-common novnc websockify xinit xauth dbus-x11 xfonts-base x11-xserver-utils"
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
    for u in "${UNIT_XVNC}" "${UNIT_SESSION}" "${UNIT_VNC}" "${UNIT_WEB}"; do
        [ -f "${UNIT_DIR}/${u}" ] && printf '%s\n' "${u}"
    done
    return 0
}

# ---------- systemd ----------
write_units_web() {
    cat > "${UNIT_DIR}/${UNIT_WEB}" <<EOF
[Unit]
Description=fnwebdesk · noVNC web frontend on port ${WEB_PORT}
After=network.target ${UNIT_VNC}
Wants=${UNIT_VNC}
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

write_units() {
    if [ "${SPLIT_MODE}" = "yes" ]; then
        write_units_split
    else
        write_units_single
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
        echo "MODE=$([ "${SPLIT_MODE}" = "yes" ] && echo split || echo single)"
        echo "AUTOLOGIN=${AUTOLOGIN}"
        [ "${AUTOLOGIN}" = "on" ] && echo "VNC_PASSWORD=${VNC_PASSWORD}"
        echo "UNIT_VNC=${UNIT_VNC}"
        echo "UNIT_WEB=${UNIT_WEB}"
    } > "${CONF_FILE}"
    # 含密码时 0644：同机的 fnwebdesk.fpk 要读它做「一键进入」
    chmod 644 "${CONF_FILE}"
}

# ---------- 动作 ----------
do_install() {
    need_root
    [ -r /etc/os-release ] && . /etc/os-release
    log "系统：${PRETTY_NAME:-unknown}｜桌面用户：${DESKTOP_USER}｜显示：${DISPLAY_NUM}"

    resolve_user
    check_desktop
    install_packages

    find_xvnc   || die "没找到 Xvnc/Xtigervnc，tigervnc-standalone-server 可能没装好"
    find_vncpasswd || die "没找到 vncpasswd / tigervncpasswd，请执行：apt-get install -y tigervnc-tools"
    find_websockify || die "没找到 websockify（apt 包 websockify 装好没？）"
    find_novnc_dir  || die "没找到 noVNC 静态文件（vnc.html），apt 包 novnc 装好没？"
    write_novnc_index
    detect_ws_heartbeat
    [ -x "${XINIT_BIN}" ] || die "没找到 xinit（apt 包 xinit）"

    detect_locale
    log "locale：${LANG_VAL}$([ -n "${LANGUAGE_VAL}" ] && echo "（中文界面）" || echo "（系统没有 zh_CN.UTF-8，界面英文）")"
    log "Xvnc：${XVNC_BIN}｜websockify：${WEBSOCKIFY_BIN}｜noVNC：${NOVNC_WEB}"

    # 模式：命令行 > 上次记录 > 默认单进程。
    # 没有这一步，改个密码重跑 install 会把 split 悄悄切回单进程、桌面会话被重建。
    if [ -n "${MODE_FLAG}" ]; then
        [ "${MODE_FLAG}" = "split" ] && SPLIT_MODE="yes" || SPLIT_MODE="no"
    elif [ -r "${CONF_FILE}" ] && [ "$(read_conf_value MODE)" = "split" ]; then
        SPLIT_MODE="yes"
        log "沿用上次的模式：拆分（要改回单进程加 --single）"
    fi

    # 端口占用：占着的很可能就是本应用自己 —— 另一模式（xvnc/session）或上一版单元。
    # 只停 UNIT_VNC 是不够的：split 模式下监听 5901 的是 fnwebdesk-xvnc，
    # 那样每次重复 install --split 都会被自己的端口挡住。
    if port_open "${VNC_PORT}" || port_open "${WEB_PORT}"; then
        warn "端口已被占用，先停掉本应用已有的服务（可能是另一模式）"
        local u
        while read -r u; do
            systemctl stop "${u}" >/dev/null 2>&1 || true
        done < <(unit_list)
        systemctl stop "${UNIT_VNC}" "${UNIT_XVNC}" "${UNIT_SESSION}" "${UNIT_WEB}" \
            >/dev/null 2>&1 || true
        sleep 1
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

    install_noblank
    if [ "${SPLIT_MODE}" = "yes" ]; then
        log "模式：拆分（Xvnc 常驻 + 会话独立）—— 会话崩溃只重启会话，VNC 连接不断"
        generate_xauth
    else
        log "模式：单进程（xinit 一起拉起）—— 会话结束会重建整条 X 栈"
    fi

    log "生成 systemd 服务：$([ "${SPLIT_MODE}" = "yes" ] && echo "${UNIT_XVNC} / ${UNIT_SESSION}" || echo "${UNIT_VNC}") / ${UNIT_WEB}$([ -n "${WS_HEARTBEAT_ARG}" ] && echo "（websockify 心跳 30s）" || echo "（websockify 版本无 --heartbeat，跳过）")"
    write_units
    write_conf

    # 切换模式时先拆掉另一套，避免两个 X 服务器抢 :1
    if [ "${SPLIT_MODE}" = "yes" ]; then
        systemctl disable --now "${UNIT_VNC}" >/dev/null 2>&1 || true
        rm -f "${UNIT_DIR}/${UNIT_VNC}"
    else
        systemctl disable --now "${UNIT_XVNC}" "${UNIT_SESSION}" >/dev/null 2>&1 || true
        rm -f "${UNIT_DIR}/${UNIT_XVNC}" "${UNIT_DIR}/${UNIT_SESSION}"
    fi
    systemctl daemon-reload

    log "启动服务"
    if [ "${SPLIT_MODE}" = "yes" ]; then
        systemctl enable "${UNIT_XVNC}" "${UNIT_SESSION}" "${UNIT_WEB}" >/dev/null 2>&1 || true
        systemctl restart "${UNIT_XVNC}"
        sleep 2
        systemctl restart "${UNIT_SESSION}"
        sleep 2
    else
        systemctl enable "${UNIT_VNC}" "${UNIT_WEB}" >/dev/null 2>&1 || true
        systemctl restart "${UNIT_VNC}"
        sleep 2
    fi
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
        journalctl -u "${UNIT_VNC}" -u "${UNIT_XVNC}" -u "${UNIT_SESSION}" -u "${UNIT_WEB}" \
            -n 40 --no-pager 2>/dev/null || true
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
    local f ts now age
    while read -r f; do
        grep -q 'StartLimitIntervalSec=0' "${UNIT_DIR}/${f}" 2>/dev/null \
            || warn "单元里没有 StartLimitIntervalSec=0，可能不是本版本脚本生成的：${f}"
    done < <(unit_list)
    f="${UNIT_DIR}/${UNIT_VNC}"
    if [ -n "${WS_HEARTBEAT_ARG}" ] \
            && ! grep -q -- '--heartbeat' "${UNIT_DIR}/${UNIT_WEB}" 2>/dev/null; then
        warn "web 单元里没有 --heartbeat，可能没写成功"
    fi
    ts="$(systemctl show -p ActiveEnterTimestamp --value "${UNIT_VNC}" 2>/dev/null)"
    if [ -n "${ts}" ] && command -v date >/dev/null 2>&1; then
        now="$(date +%s)"
        ts="$(date -d "${ts}" +%s 2>/dev/null || echo '')"
        if [ -n "${ts}" ]; then
            age=$((now - ts))
            if [ "${age}" -gt 180 ]; then
                warn "服务没有按新单元重启（启动于 ${age} 秒前）。请手动执行："
                warn "  systemctl daemon-reload && systemctl restart ${UNIT_VNC} ${UNIT_WEB}"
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
    local run_mode
    run_mode="$(read_conf_value MODE 2>/dev/null)"
    [ -n "${run_mode}" ] || run_mode="$([ -f "${UNIT_DIR}/${UNIT_XVNC}" ] && echo split || echo single)"
    printf ' 运行模式 : %s\n' "$([ "${run_mode}" = "split" ] && echo '拆分（Xvnc 常驻，会话可单独重启）' || echo '单进程（会话结束会重建整个 X 栈）')"
    printf ' 网页端口 : %s:%s\n' "${WEB_BIND}" "${WEB_PORT}"
    printf ' 访问密码 : %s\n' "${VNC_PASSWORD}"
    echo
    if [ "${WEB_BIND}" = "127.0.0.1" ]; then
        echo " 对外访问 : 装 fnwebdesk.fpk 当入口（应用中心点「网页桌面」）"
        echo "            想局域网直连：重跑 install 加 --bind 0.0.0.0"
    else
        echo " 局域网   : http://${lan_ip}:${WEB_PORT}/vnc.html"
    fi
    echo
    echo " 常用命令 :"
    echo "   systemctl status ${UNIT_VNC} ${UNIT_WEB}"
    echo "   journalctl -u ${UNIT_VNC} -f"
    echo "   bash $0 passwd 新密码"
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
    local run_mode
    run_mode="$(read_conf_value MODE 2>/dev/null)"
    [ -n "${run_mode}" ] || run_mode="$([ -f "${UNIT_DIR}/${UNIT_XVNC}" ] && echo split || echo single)"
    if [ "${run_mode}" = "split" ]; then
        printf '  split：Xvnc 常驻，会话崩了只重启会话（VNC 连接不断）\n'
    else
        printf '  single：xinit 一起拉起，会话结束会重建整个 X 栈\n'
    fi

    echo
    echo "== 部署信息 =="
    if [ -r "${CONF_FILE}" ]; then
        if [ "${SHOW_PASSWORD}" = "yes" ]; then
            sed 's/^/  /' "${CONF_FILE}"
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
    journalctl -u "${UNIT_VNC}" -u "${UNIT_XVNC}" -u "${UNIT_SESSION}" -u "${UNIT_WEB}" \
        --since "-${DIAG_HOURS} hours" --no-pager 2>/dev/null \
        | grep -E 'Started|Stopped|Failed|Main process exited|killed|Killed' | tail -n 12 \
        || echo "  （没有记录）"

    # 只报「最近 N 小时」会漏掉更早的那次重启，这里按最后一次启动时间开一个精确窗口
    local last_start win_since win_until
    last_start="$(systemctl show -p ActiveEnterTimestamp --value "${UNIT_VNC}" 2>/dev/null)"
    if [ -n "${last_start}" ]; then
        win_since="$(date -d "${last_start} -20 min" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)"
        win_until="$(date -d "${last_start} +2 min" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)"
        if [ -n "${win_since}" ]; then
            echo
            echo "----- ${UNIT_VNC} 最后一次启动（${last_start}）前后 20 分钟 -----"
            journalctl -u "${UNIT_VNC}" --since "${win_since}" --until "${win_until}" --no-pager 2>/dev/null \
                | tail -n 25 || echo "  （窗口内没有日志，可能已被 journal 轮转）"
        fi
    fi

    echo
    echo "===== 4. 关键错误 ====="
    journalctl -u "${UNIT_VNC}" -u "${UNIT_XVNC}" -u "${UNIT_SESSION}" -u "${UNIT_WEB}" \
        -n 200 --no-pager 2>/dev/null \
        | grep -iE 'cannot open display|already running|lock|dbus|no space|out of memory|fatal|error' \
        | tail -n 10 || echo "  （没抓到明显错误）"
    if command -v dmesg >/dev/null 2>&1; then
        dmesg 2>/dev/null | grep -iE 'out of memory|killed process' | tail -n 5 \
            | sed 's/^/  OOM: /' || true
    fi

    echo
    echo "===== 5. 进程资源 ====="
    ps -o pid,etime,rss,pcpu,cmd -C Xtigervnc -C Xvnc -C xfce4-session -C websockify 2>/dev/null \
        | sed 's/^/  /' || echo "  （没找到相关进程）"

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
    if grep -q . "/etc/systemd/system/${UNIT_VNC}" 2>/dev/null \
            && ! grep -q 'StartLimitIntervalSec' "/etc/systemd/system/${UNIT_VNC}" 2>/dev/null; then
        echo "  ! 单元是旧版脚本生成的：缺少 StartLimitIntervalSec=0，"
        echo "    连续失败 5 次后 systemd 会放弃重启，表现为「断了就再也连不上」。"
        echo "    修复：重跑 bash $0 install（幂等，密码不变）。"
    fi
    if [ "${failed}" = "1" ]; then
        echo "  ! 有单元停在 failed：先 reset-failed 再启动，"
        echo "    systemctl reset-failed ${UNIT_VNC} ${UNIT_WEB}"
        echo "    systemctl start ${UNIT_VNC} ${UNIT_WEB}"
    fi
    if [ "${restarts}" = "1" ]; then
        echo "  ! 有单元在反复重启：看第 4 节最后一条错误。"
        echo "    常见：X 锁残留（脚本已自动清）、XFCE 会话退出、内存不足被 OOM。"
    fi
    if ! port_open "${vp}"; then
        echo "  ! VNC 端口不通：Xvnc 没起来。systemctl status ${UNIT_VNC} 看失败原因。"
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
    AUTOLOGIN="$(read_conf_value AUTOLOGIN)"; AUTOLOGIN="${AUTOLOGIN:-on}"
    sed -i '/^VNC_PASSWORD=/d' "${CONF_FILE}"
    if [ "${AUTOLOGIN}" = "on" ]; then echo "VNC_PASSWORD=${VNC_PASSWORD}" >> "${CONF_FILE}"; fi
    chmod 644 "${CONF_FILE}"
    log "密码已更新（密码文件每次连接都会重读，无需重启 VNC）"
    systemctl restart "${UNIT_WEB}" 2>/dev/null || true
}

do_uninstall() {
    need_root
    local u home
    u="$(read_conf_value DESKTOP_USER)"; u="${u:-root}"
    home="$(getent passwd "${u}" | cut -d: -f6)"

    log "停止并移除服务"
    systemctl disable --now "${UNIT_WEB}" "${UNIT_VNC}" "${UNIT_XVNC}" "${UNIT_SESSION}" >/dev/null 2>&1 || true
    rm -f "${UNIT_DIR}/${UNIT_VNC}" "${UNIT_DIR}/${UNIT_WEB}" \
          "${UNIT_DIR}/${UNIT_XVNC}" "${UNIT_DIR}/${UNIT_SESSION}"
    systemctl daemon-reload
    [ -n "${home}" ] && rm -f "${home}/.vnc/fnwebdesk.passwd"

    if [ "${PURGE}" = "yes" ] && [ -n "${home}" ]; then
        log "清理桌面配置（--purge）：${home}/.config/xfce4、${home}/.cache/sessions"
        rm -rf "${home}/.config/xfce4" "${home}/.cache/sessions" 2>/dev/null || true
    fi

    rm -f "${XSESSION_D}/99fnwebdesk-noblank"

    for d in /usr/share/novnc /usr/share/noVNC /opt/novnc /opt/noVNC; do
        if [ -f "${d}/index.html" ] && grep -q 'fnwebdesk: 入口跳转页' "${d}/index.html" 2>/dev/null; then
            rm -f "${d}/index.html"
        fi
    done

    rm -rf "${CONF_DIR}"
    log "已卸载（noVNC / tigervnc 软件包保留，需要时：apt-get remove --purge novnc websockify tigervnc-standalone-server）"
    log "你的 XRDP（3389）与 ~/.xsession 全程没被改动。"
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
    logs)      journalctl -u "${UNIT_VNC}" -u "${UNIT_WEB}" -n 60 --no-pager 2>/dev/null || die "读取日志失败" ;;
    uninstall) do_uninstall ;;
    help|-h|--help) usage ;;
    *) die "未知命令：${ACTION}（install / status / passwd / restart / logs / uninstall）" ;;
esac
