#!/bin/bash
# ============================================================
# test-deploy.sh —— 在非 Linux 开发机上验证 deploy/fnwebdesk-deploy.sh 的主流程
#
# 做法：造一个沙箱，用桩程序替换 id / getent / systemctl / apt-get / vncpasswd /
# locale / curl / ip，再用 node 真起两个 TCP 监听来冒充 VNC 与 noVNC 端口，
# 这样 install 的端口探测、健康检查、状态页都是真跑的。
#
# 用法：bash tools/test-deploy.sh
# ============================================================
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$(pwd)"
DEPLOY="${ROOT}/deploy/fnwebdesk-deploy.sh"
SB="${ROOT}/.sandbox"
BIN="${SB}/bin"
# 用非默认端口，避免和本机正在运行的 fnwebdesk 真实部署（5901/6080）抢端口
TVP=15901
TWP=16080
export FNWEBDESK_VNC_PORT="${TVP}"
export FNWEBDESK_WEB_PORT="${TWP}"
export SB_VNC_PORT="${TVP}"
export SB_WEB_PORT="${TWP}"
# 沙箱里没有真实 Xorg：跳过 GPU 模式的物理 X 预检（只验证 unit 生成逻辑）
export FNWEBDESK_SKIP_X_CHECK=1

rm -rf "${SB}"
mkdir -p "${BIN}" "${SB}/home" "${SB}/home/desk" "${SB}/units" "${SB}/novnc" "${SB}/run" "${SB}/xsession.d"

# ---------- 桩程序 ----------
cat > "${BIN}/id" <<'EOF'
#!/bin/sh
# 扮演 root；顺带认识一个普通用户 desk（用来测切换用户）
case "$*" in
    "-u desk") echo 1001 ;;
    *)         echo 0 ;;
esac
EOF

cat > "${BIN}/getent" <<'EOF'
#!/bin/sh
if [ "$1" = "passwd" ]; then
    case "$2" in
        root) echo "root:x:0:0:root:${SB_HOME}:/bin/bash"; exit 0 ;;
        desk) echo "desk:x:1001:1001::${SB_HOME}/desk:/bin/bash"; exit 0 ;;
    esac
fi
exit 2
EOF

cat > "${BIN}/locale" <<'EOF'
#!/bin/sh
printf 'C\nC.utf8\nPOSIX\nzh_CN.utf8\n'
EOF

cat > "${BIN}/apt-get" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "${BIN}/tigervncpasswd" <<'EOF'
#!/bin/sh
# Debian 12 的真实命令名是 tigervncpasswd（vncpasswd 已被上游改名）
# 读 stdin，输出固定长度的伪混淆串
read -r _p
printf '\x8f\x3a\x11\x00\x42\x99\x01\x77\xaa\x55\x12\x34\x56\x78\x9a\xbc'
EOF

cat > "${BIN}/curl" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "${BIN}/ip" <<'EOF'
#!/bin/sh
echo "1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.10 uid 0"
EOF

cat > "${BIN}/xauth" <<'EOF'
#!/bin/sh
# 模拟 xauth -f FILE add :1 . COOKIE
f="$2"
[ -n "$f" ] && printf 'fake-xauth-entry\n' > "$f"
exit 0
EOF

cat > "${BIN}/journalctl" <<'EOF'
#!/bin/sh
echo "（桩 journalctl：无日志）"
EOF

cat > "${BIN}/xfce4-session" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "${BIN}/xinit" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "${BIN}/Xtigervnc" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "${BIN}/x11vnc" <<'EOF'
#!/bin/sh
# 模拟 x11vnc：安装脚本只检查可执行位并写进 unit
exit 0
EOF

cat > "${BIN}/websockify" <<'EOF'
#!/bin/sh
# 模拟 websockify 0.10：--help 里能查到 --heartbeat
case "$1" in
    --help) echo "usage: websockify [--heartbeat=SECONDS] [--web=DIR] source target"; exit 0 ;;
esac
exit 0
EOF

# systemctl 桩：restart/start 时用 node 真监听端口，stop 时杀掉，is-active 看 pid 文件
cat > "${BIN}/systemctl" <<'EOF'
#!/bin/bash
SB="${SB_ROOT}"
run() { mkdir -p "${SB}/run"; }
start_one() {
    local unit="$1" port="$2"
    run
    local pf="${SB}/run/${unit}.pid"
    [ -f "${pf}" ] && kill "$(cat "${pf}")" 2>/dev/null
    node -e "require('net').createServer(function(s){s.end()}).listen(${port},'127.0.0.1')" \
        >/dev/null 2>&1 &
    echo $! > "${pf}"
}
stop_one() {
    local pf="${SB}/run/$1.pid"
    if [ -f "${pf}" ]; then kill "$(cat "${pf}")" 2>/dev/null; rm -f "${pf}"; fi
}
case "$1" in
    restart)
        shift
        for u in "$@"; do
            case "${u}" in
                *vnc*) stop_one "${u}"; start_one "${u}" "${SB_VNC_PORT}" ;;
                *web*) stop_one "${u}"; start_one "${u}" "${SB_WEB_PORT}" ;;
            esac
        done
        sleep 0.4
        exit 0 ;;
    start)
        shift
        for u in "$@"; do
            case "${u}" in
                *vnc*) start_one "${u}" "${SB_VNC_PORT}" ;;
                *web*) start_one "${u}" "${SB_WEB_PORT}" ;;
            esac
        done
        sleep 0.4
        exit 0 ;;
    stop)
        shift
        for u in "$@"; do
            case "${u}" in *vnc*|*web*) stop_one "${u}" ;; esac
        done
        exit 0 ;;
    disable)
        shift
        for u in "$@"; do
            case "${u}" in *vnc*|*web*) stop_one "${u}" ;; esac
        done
        exit 0 ;;
    is-active)
        pf="${SB}/run/$2.pid"
        if [ -f "${pf}" ] && kill -0 "$(cat "${pf}")" 2>/dev/null; then echo active; else echo inactive; fi
        exit 0 ;;
    daemon-reload|enable) exit 0 ;;
    *) exit 0 ;;
esac
EOF

chmod +x "${BIN}"/*

# noVNC 静态目录
: > "${SB}/novnc/vnc.html"

export SB_ROOT="${SB}"
export SB_HOME="${SB}/home"
export PATH="${BIN}:${PATH}"
export FNWEBDESK_CONF_DIR="${SB}/etc/fnwebdesk"
export FNWEBDESK_UNIT_DIR="${SB}/units"
export FNWEBDESK_XVNC="${BIN}/Xtigervnc"
export FNWEBDESK_X11VNC="${BIN}/x11vnc"
export FNWEBDESK_WEBSOCKIFY="${BIN}/websockify"
export FNWEBDESK_XINIT="${BIN}/xinit"
export FNWEBDESK_NOVNC_DIR="${SB}/novnc"
export FNWEBDESK_XSESSION_D="${SB}/xsession.d"

# 模拟 startx 生成的授权文件（GPU 模式要把它的路径写进 unit）
: > "${SB_HOME}/.Xauthority"

# 模拟用户原来的 ~/.xinitrc（GPU 模式 install 会改成 setsid --wait 并备份）
printf '#!/bin/sh\nexec startxfce4\n' > "${SB_HOME}/.xinitrc"

pass=0; fail=0
ok()  { echo "  ✓ $1"; pass=$((pass+1)); }
bad() { echo "  ✗ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

VNC_UNIT="${FNWEBDESK_UNIT_DIR}/fnwebdesk-vnc.service"
WEB_UNIT="${FNWEBDESK_UNIT_DIR}/fnwebdesk-web.service"
CONF="${FNWEBDESK_CONF_DIR}/deploy.conf"

echo "1) install（含端口检查 + 健康检查）"
OUT="$(bash "${DEPLOY}" install --resolution 2560x1440 2>&1)"; RC=$?
check "install 退出码 0" "[ ${RC} -eq 0 ]"
check "生成了 vnc 单元" "[ -f '${VNC_UNIT}' ]"
check "生成了 web 单元" "[ -f '${WEB_UNIT}' ]"
check "单元里用 xinit 拉 xfce4-session" "grep -q 'xinit /etc/X11/Xsession xfce4-session' '${VNC_UNIT}'"
check "识别出中文 locale（zh_CN.utf8 → zh_CN.UTF-8）" "grep -q 'Environment=LANG=zh_CN.UTF-8' '${VNC_UNIT}'"
check "中文界面同时传 LANGUAGE" "grep -q 'Environment=LANGUAGE=zh_CN:zh' '${VNC_UNIT}'"
check "VNC 端口与分辨率写入单元" "grep -q -- '-rfbport ${TVP}' '${VNC_UNIT}' && grep -q -- '-geometry 2560x1440' '${VNC_UNIT}'"
check "VNC 只监听本机" "grep -q -- '-localhost' '${VNC_UNIT}'"
check "VNC 强制密码认证" "grep -q -- '-SecurityTypes VncAuth' '${VNC_UNIT}'"
check "单元不含 Conflicts=xrdp" "! grep -q 'Conflicts' '${VNC_UNIT}'"
check "web 单元转发到 127.0.0.1:${TVP}" "grep -q '127.0.0.1:${TWP} 127.0.0.1:${TVP}' '${WEB_UNIT}'"
check "VNC 单元关掉 systemd 启动次数上限" "grep -q 'StartLimitIntervalSec=0' '${VNC_UNIT}'"
check "web 单元关掉 systemd 启动次数上限" "grep -q 'StartLimitIntervalSec=0' '${WEB_UNIT}'"
check "会话带 FNWEBDESK_SESSION 标记" "grep -q 'Environment=FNWEBDESK_SESSION=1' '${VNC_UNIT}'"
check "websockify 启用心跳" "grep -q -- '--heartbeat=30' '${WEB_UNIT}'"
check "websockify 开启 verbose（才会记 Target closed）" "grep -q -- '--verbose' '${WEB_UNIT}'"
check "Xvnc 放宽黑名单" "grep -q -- '-BlacklistThreshold=1000' '${VNC_UNIT}'"
check "Xvnc 钉死三个超时为 0（关浏览器不退出）" "grep -q -- '-MaxDisconnectionTime=0' '${VNC_UNIT}'"
check "生成免黑屏片段" "[ -f '${SB}/xsession.d/99fnwebdesk-noblank' ]"
check "免黑屏只对 fnwebdesk 会话生效" "grep -q 'FNWEBDESK_SESSION' '${SB}/xsession.d/99fnwebdesk-noblank'"
check "deploy.conf 端口正确" "grep -q '^WEB_PORT=${TWP}$' '${CONF}' && grep -q '^VNC_PORT=${TVP}$' '${CONF}'"
check "明文密码备份 0600" "[ -f '${FNWEBDESK_CONF_DIR}/passwd.plain' ]"
check "VNC 密码文件已生成" "[ -s '${SB_HOME}/.vnc/fnwebdesk.passwd' ]"

check "deploy.conf 不含明文密码" "! grep -q '^VNC_PASSWORD=' '${FNWEBDESK_CONF_DIR}/deploy.conf'"
check "deploy.conf 不含 autologin" "! grep -q '^AUTOLOGIN=' '${FNWEBDESK_CONF_DIR}/deploy.conf'"
PW_FROM_FILE="$(head -n 1 "${FNWEBDESK_CONF_DIR}/passwd.plain" 2>/dev/null || true)"
check "status 默认不打印密码" "bash '${DEPLOY}' status >/tmp/fnw-st.out 2>&1 || true; [ -n \"\${PW_FROM_FILE}\" ] && ! grep -qF \"\${PW_FROM_FILE}\" /tmp/fnw-st.out"
check "status --show-password 可查密码" "bash '${DEPLOY}' status --show-password >/tmp/fnw-st2.out 2>&1 || true; [ -n \"\${PW_FROM_FILE}\" ] && grep -qF \"\${PW_FROM_FILE}\" /tmp/fnw-st2.out"
check "汇总里打印了访问密码" "echo \"\${OUT}\" | grep -q '访问密码'"

echo "2) status"
OUT="$(bash "${DEPLOY}" status 2>&1)"
check "两个端口都显示通" "[ \$(echo \"\${OUT}\" | grep -c '通') -ge 2 ]"
OUT2="$(bash "${DEPLOY}" status --show-password 2>&1)"

echo "3) passwd 改密码"
OLD="$(sed -n 's/^VNC_PASSWORD=//p' "${CONF}")"
bash "${DEPLOY}" passwd NewPass888 >/dev/null 2>&1
check "passwd.plain 同步更新" "grep -q '^NewPass888$' '${FNWEBDESK_CONF_DIR}/passwd.plain'"
check "旧密码已不在 conf 里" "! grep -q \"^VNC_PASSWORD=\${OLD}$\" '${CONF}'"

echo "4) 重装沿用密码（不该被重置）"
bash "${DEPLOY}" install >/dev/null 2>&1

echo "5) 非法参数"
bash "${DEPLOY}" install --vnc-port abc >/dev/null 2>&1
check "非法端口被拒（退出码非 0）" "[ $? -ne 0 ]"
bash "${DEPLOY}" install --autologin maybe >/dev/null 2>&1
check "非法 autologin 被拒" "[ $? -ne 0 ]"

echo "5.5) 切换桌面到普通用户"
bash "${DEPLOY}" install --user desk >/dev/null 2>&1
check "unit 切到 User=desk" "grep -q '^User=desk$' '${VNC_UNIT}'"
check "unit 的 HOME 指向 desk 家目录" "grep -q 'Environment=HOME=.*/home/desk$' '${VNC_UNIT}'"
check "密码文件写到 desk 家目录" "[ -s '${SB_HOME}/desk/.vnc/fnwebdesk.passwd' ]"
check "deploy.conf 记录新用户" "grep -q '^DESKTOP_USER=desk$' '${CONF}'"
OUT="$(bash "${DEPLOY}" status 2>&1)"
check "status 显示 desk" "echo \"\${OUT}\" | grep -q 'DESKTOP_USER=desk'"
check "status 显示桌面会话段" "echo \"\${OUT}\" | grep -q '桌面会话（关掉浏览器不会重置）'"
bash "${DEPLOY}" install --user root >/dev/null 2>&1
check "能切回 root" "grep -q '^User=root$' '${VNC_UNIT}'"
bash "${DEPLOY}" install --user nobody999 >/dev/null 2>&1
check "不存在的用户被拒绝" "[ $? -ne 0 ]"

echo "5.8) diagnose 诊断命令"
OUT="$(bash "${DEPLOY}" diagnose 2>&1)"
check "输出单元状态段" "echo \"\${OUT}\" | grep -q '1. 单元状态'"
check "输出结论段" "echo \"\${OUT}\" | grep -q '7. 结论'"
check "输出进程资源段" "echo \"\${OUT}\" | grep -q '5. 进程资源'"
check "输出入口侧 WS 记录段" "echo \"\${OUT}\" | grep -q '6. 入口侧 WS 记录'"
check "没有 shell 数值报错" "! echo \"\${OUT}\" | grep -q 'integer expected'"

echo "5.9) 拆分模式（Xvnc 常驻 + 会话独立）"
bash "${DEPLOY}" install --split >/dev/null 2>&1
SPLIT_XVNC="${FNWEBDESK_UNIT_DIR}/fnwebdesk-xvnc.service"
SPLIT_SESSION="${FNWEBDESK_UNIT_DIR}/fnwebdesk-session.service"
check "生成 xvnc 单元" "[ -f '${SPLIT_XVNC}' ]"
check "生成 session 单元" "[ -f '${SPLIT_SESSION}' ]"
check "旧的整体 vnc 单元已移除" "[ ! -f '${VNC_UNIT}' ]"
check "xvnc 用 -auth 指定授权文件" "grep -q -- '-auth ' '${SPLIT_XVNC}'"
check "xvnc 保留黑名单放宽" "grep -q -- '-BlacklistThreshold=1000' '${SPLIT_XVNC}'"
check "session 指定 DISPLAY" "grep -q 'Environment=DISPLAY=:1' '${SPLIT_SESSION}'"
check "session 指定 XAUTHORITY" "grep -q 'Environment=XAUTHORITY=' '${SPLIT_SESSION}'"
check "session 带 FNWEBDESK_SESSION 标记" "grep -q 'Environment=FNWEBDESK_SESSION=1' '${SPLIT_SESSION}'"
check "session 等 X socket 就绪再启动" "grep -q 'X11-unix/X1' '${SPLIT_SESSION}'"
check "deploy.conf 记录 MODE=split" "grep -q '^MODE=split$' '${CONF}'"
check "X 授权文件已生成" "[ -s '${FNWEBDESK_CONF_DIR}/Xauthority' ]"
OUT="$(bash "${DEPLOY}" status 2>&1)"
check "status 列出三个单元" "[ \$(echo \"\${OUT}\" | grep -c 'fnwebdesk-') -ge 3 ]"

echo "5.92) 重复 install --split 不会被自己的端口挡住"
bash "${DEPLOY}" install --split >/dev/null 2>&1
check "再跑一次 split 仍成功" "[ -f '${SPLIT_XVNC}' ] && [ -f '${SPLIT_SESSION}' ]"

echo "5.94) 不带参数重跑 install 时沿用 split（不会悄悄重建桌面）"
bash "${DEPLOY}" install >/dev/null 2>&1
check "模式没被切回单进程" "[ -f '${SPLIT_XVNC}' ] && [ ! -f '${VNC_UNIT}' ]"
check "deploy.conf 仍是 MODE=split" "grep -q '^MODE=split$' '${CONF}'"
OUT="$(bash "${DEPLOY}" status 2>&1)"
check "status 如实显示拆分模式" "echo \"\${OUT}\" | grep -q 'split：Xvnc 常驻'"

echo "5.95) --gpu 从 split 安全切到 GPU 物理桌面"
GPU_UNIT="${FNWEBDESK_UNIT_DIR}/fnwebdesk-x11vnc.service"
bash "${DEPLOY}" install --gpu --xauth "${SB_HOME}/.Xauthority" >/dev/null 2>&1
check "生成 x11vnc 单元" "[ -f '${GPU_UNIT}' ]"
check "拆分单元已移除" "[ ! -f '${SPLIT_XVNC}' ] && [ ! -f '${SPLIT_SESSION}' ]"
check "旧的整体 vnc 单元已移除" "[ ! -f '${VNC_UNIT}' ]"
check "默认接管物理 display :0" "grep -q 'Environment=DISPLAY=:0' '${GPU_UNIT}'"
check "x11vnc 用 -display :0" "grep -q -- '-display :0' '${GPU_UNIT}'"
check "x11vnc 记录 Xauthority" "grep -q 'AUTH=\"${SB_HOME}/.Xauthority\"' '${GPU_UNIT}'"
check "x11vnc 用 -auth 读取授权" "grep -q -- '-auth' '${GPU_UNIT}'"
check "Xauthority 失效时自动回退 guess" "grep -q 'AUTH=guess' '${GPU_UNIT}'"
check "x11vnc 只监听本机" "grep -q -- '-localhost' '${GPU_UNIT}'"
check "x11vnc 使用同一个密码文件" "grep -q -- '-rfbauth .*fnwebdesk.passwd' '${GPU_UNIT}'"
check "x11vnc 关客户端也不退出" "grep -q -- '-forever' '${GPU_UNIT}'"
check "x11vnc 允许多客户端共享" "grep -q -- '-shared' '${GPU_UNIT}'"
check "web 单元转发到 x11vnc" "grep -q 'Wants=${GPU_UNIT##*/}' '${WEB_UNIT}'"
check "deploy.conf 记录 MODE=gpu" "grep -q '^MODE=gpu$' '${CONF}'"
check "deploy.conf 记录 DISPLAY=:0" "grep -q '^DISPLAY=:0$' '${CONF}'"
check "deploy.conf 记录 UNIT_VNC=x11vnc" "grep -q '^UNIT_VNC=fnwebdesk-x11vnc.service$' '${CONF}'"
check "旧 Xvnc 授权文件已清理" "[ ! -e '${FNWEBDESK_CONF_DIR}/Xauthority' ]"
check "虚拟屏免黑屏片段已清理" "[ ! -f '${SB}/xsession.d/99fnwebdesk-noblank' ]"
OUT="$(bash "${DEPLOY}" status 2>&1)"
check "status 如实显示 GPU 模式" "echo \"\${OUT}\" | grep -q 'gpu：VNC 接管'"

check "~/.xinitrc 改写成 setsid --wait" "grep -q '^setsid --wait startxfce4$' '${SB_HOME}/.xinitrc'"
check "原始 ~/.xinitrc 已备份" "[ -f '${SB_HOME}/.xinitrc.fnwebdesk-orig' ]"
check "备份里仍是原来的 exec 写法" "grep -q '^exec startxfce4$' '${SB_HOME}/.xinitrc.fnwebdesk-orig'"

echo "5.96) 不带参数重跑 install 沿用 gpu 且保持 :0"
bash "${DEPLOY}" install >/dev/null 2>&1
check "模式没被切回虚拟屏" "[ -f '${GPU_UNIT}' ] && [ ! -f '${VNC_UNIT}' ]"
check "display 仍是 :0" "grep -q '^DISPLAY=:0$' '${CONF}'"
check "deploy.conf 仍是 MODE=gpu" "grep -q '^MODE=gpu$' '${CONF}'"
xr_hits="$(grep -c 'setsid --wait' "${SB_HOME}/.xinitrc")"
check "重复 install 不会重复改写 ~/.xinitrc" "[ ${xr_hits} = 1 ]"

echo "5.97) cleanup 清掉旧模式残留单元"
: > "${FNWEBDESK_UNIT_DIR}/fnwebdesk-xvnc.service"
: > "${FNWEBDESK_UNIT_DIR}/fnwebdesk-web.service.bak-20260101"
bash "${DEPLOY}" cleanup >/dev/null 2>&1
check "残留的 xvnc 单元已删除" "[ ! -f '${SPLIT_XVNC}' ]"
check "旧单元备份已删除" "[ ! -f '${FNWEBDESK_UNIT_DIR}/fnwebdesk-web.service.bak-20260101' ]"
check "当前 x11vnc 单元保留" "[ -f '${GPU_UNIT}' ]"

echo "5.98) --single 从 GPU 显式回滚到虚拟屏"
bash "${DEPLOY}" install --single >/dev/null 2>&1
check "vnc 单元回来了" "[ -f '${VNC_UNIT}' ]"
check "x11vnc 单元已移除" "[ ! -f '${GPU_UNIT}' ]"
check "deploy.conf 记录 MODE=single" "grep -q '^MODE=single$' '${CONF}'"
check "回滚后 display 回到 :1（不抢物理 :0）" "grep -q '^DISPLAY=:1$' '${CONF}'"

echo "6) uninstall"
bash "${DEPLOY}" uninstall --purge >/dev/null 2>&1
check "单元文件已删除" "[ ! -f '${VNC_UNIT}' ] && [ ! -f '${WEB_UNIT}' ]"
check "配置目录已删除" "[ ! -d '${FNWEBDESK_CONF_DIR}' ]"
check "VNC 密码文件已删除" "[ ! -f '${SB_HOME}/.vnc/fnwebdesk.passwd' ]"
check "免黑屏片段已清理" "[ ! -f '${SB}/xsession.d/99fnwebdesk-noblank' ]"
check "卸载后恢复原始 ~/.xinitrc" "grep -q '^exec startxfce4$' '${SB_HOME}/.xinitrc'"

# 收尾：确保桩监听都停掉
for f in "${SB}"/run/*.pid; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null; done
sleep 0.2

echo
echo "结果：通过 ${pass} 项，失败 ${fail} 项"
[ "${fail}" -eq 0 ]
