#!/bin/bash
# ============================================================
# 打包 fnwebdesk.fpk
#   可选环境变量：
#     FNPACK=/usr/local/bin/fnpack   fnpack 路径（默认自动探测 tools/fnpack.exe）
#     SKIP_TESTS=1                   跳过功能自测（只做语法检查 + 打包）
#
# Windows 上的两个坑在这里统一处理：
#   1. fnpack 打不出可执行位 → cmd/ 变 0666，装上直接执行失败；
#   2. 源文件 CRLF → bash 报 `$'\r': command not found`。
# 打包前后由 tools/fix_package.py 归一化（含 app.tgz 内层 tar）。
# ============================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="${ROOT}/fpk"
APP_NAME="fnwebdesk"
OUT="${ROOT}/dist/${APP_NAME}.fpk"
mkdir -p "${ROOT}/dist"

# fnpack 是飞牛官方的打包器，不放仓库（3.9 MB 二进制）。优先用本地的，没有再下。
FNPACK_URL_BASE="https://static2.fnnas.com/fnpack/fnpack-1.2.1"
if [ -z "${FNPACK:-}" ]; then
    for c in "${ROOT}/tools/fnpack" "${ROOT}/tools/fnpack.exe" /usr/local/bin/fnpack \
             "$(command -v fnpack 2>/dev/null || true)"; do
        [ -n "$c" ] && [ -x "$c" ] && FNPACK="$c" && break
    done
fi
if [ -z "${FNPACK:-}" ]; then
    case "$(uname -s)-$(uname -m)" in
        Linux-x86_64)          suf=linux-amd64 ;;
        Linux-aarch64|Linux-arm64) suf=linux-arm64 ;;
        Darwin-arm64)          suf=darwin-arm64 ;;
        *)                     suf="" ;;
    esac
    if [ -n "${suf}" ] && command -v curl >/dev/null 2>&1; then
        echo "本地没有 fnpack，尝试下载：${FNPACK_URL_BASE}-${suf}"
        mkdir -p "${ROOT}/.cache"
        if curl -fsSL "${FNPACK_URL_BASE}-${suf}" -o "${ROOT}/.cache/fnpack"; then
            chmod +x "${ROOT}/.cache/fnpack"; FNPACK="${ROOT}/.cache/fnpack"
        fi
    fi
fi
[ -n "${FNPACK:-}" ] || {
    echo "找不到 fnpack。手动下载放到 tools/ 下即可：" >&2
    echo "  https://static2.fnnas.com/fnpack/fnpack-1.2.1-linux-amd64" >&2
    exit 1
}
cd "${APP_DIR}"

echo "== 1/4 校验目录结构 =="
for f in manifest config/privilege config/resource ICON.PNG ICON_256.PNG \
         app cmd wizard app/server/server.js app/ui/config \
         app/ui/images/icon_64.png app/lib/libatomic.so.1; do
    [ -e "$APP_DIR/$f" ] || { echo "缺少必需项: $f" >&2; exit 1; }
done

echo "== 2/4 换行 + 语法检查 =="
for s in cmd/* app/server/*.js; do
    if grep -q $'\r' "$s" 2>/dev/null; then
        sed -i 's/\r$//' "$s"
        echo "已转换 CRLF→LF: $s"
    fi
done

python3 - <<'PY'
import json, sys
for p in ("config/privilege", "config/resource", "app/ui/config",
          "wizard/install", "wizard/config", "wizard/uninstall"):
    try:
        json.load(open(p, encoding="utf-8"))
    except Exception as e:
        print("JSON 非法:", p, e); sys.exit(1)
print("JSON 配置全部合法")

# fnpack 的 manifest 解析把分号当注释起点，字段值里出现 ; 会把值截断
bad = []
for line in open("manifest", encoding="utf-8"):
    line = line.rstrip("\n")
    if not line.strip() or line.lstrip()[0] in "#;":
        continue
    if "=" in line:
        k, v = line.split("=", 1)
        if ";" in v:
            bad.append(k.strip())
if bad:
    print("manifest 字段值里不能出现分号：", ", ".join(bad)); sys.exit(1)
print("manifest 无分号陷阱")
PY

for s in cmd/*; do bash -n "$s" || { echo "脚本语法错误: $s" >&2; exit 1; }; done
bash -n "${ROOT}/deploy/fnwebdesk-deploy.sh" || { echo "部署脚本语法错误" >&2; exit 1; }
echo "Bash 脚本语法检查通过"

if command -v node >/dev/null 2>&1; then
    node --check app/server/server.js || { echo "server.js 语法错误" >&2; exit 1; }
    echo "server.js 语法检查通过"
else
    echo "  （没装 node，跳过 server.js 语法检查）"
fi

if [ "${SKIP_TESTS:-0}" != "1" ] && command -v node >/dev/null 2>&1; then
    echo "== 3/4 功能自测 =="
    node "${ROOT}/tools/test-server.js" | sed 's/^/  /'
    bash "${ROOT}/tools/test-deploy.sh" | tail -n 3 | sed 's/^/  /'
    rm -rf "${ROOT}/.sandbox"
else
    echo "== 3/4 跳过功能自测（SKIP_TESTS=1 或没有 node）=="
fi

echo "== 4/4 fnpack build =="
rm -f "$OUT"          # 先删旧包：fnpack 失败时不会覆盖，残留的旧包会骗过 [ -f ] 检查
PACK_LOG="$("$FNPACK" build --directory "$APP_DIR" 2>&1)" || true
printf '%s\n' "$PACK_LOG" | sed 's/^/  /'
case "${PACK_LOG}" in
    *failed*|*error*) echo "fnpack 报错，见上面输出" >&2; exit 1 ;;
esac
# fnpack 只会把包写在工作目录（fpk/），再挪到 dist/
[ -f "${APP_DIR}/${APP_NAME}.fpk" ] && mv -f "${APP_DIR}/${APP_NAME}.fpk" "$OUT"
[ -f "$OUT" ] || { echo "打包失败，未生成 $OUT" >&2; exit 1; }

# 再验一次包内 manifest：防止「解析失败但退出码 0」这类假成功
python3 - "$APP_DIR/manifest" "$OUT" <<'PY2'
import sys, tarfile, re
src = open(sys.argv[1], encoding="utf-8").read()
want = re.search(r"^version\s*=\s*(\S+)", src, re.M).group(1)
with tarfile.open(sys.argv[2], "r:gz") as tf:
    got = re.search(r"^version\s*=\s*(\S+)",
                    tf.extractfile("manifest").read().decode("utf-8"), re.M).group(1)
if want != got:
    print(f"包内版本 {got} ≠ manifest 版本 {want}（fnpack 可能解析失败）"); sys.exit(1)
print(f"包内版本校验通过：{got}")
PY2

python3 "${ROOT}/tools/fix_package.py" "$OUT"

echo
echo "完成：$OUT  ($(du -h "$OUT" | cut -f1))"
tar --force-local -tvf "$OUT" | sed -n '1,12p'
