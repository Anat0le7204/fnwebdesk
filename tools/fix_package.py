# -*- coding: utf-8 -*-
"""修正常规 fnpack 产物的权限与换行符。

两个 Windows 上的坑：
1. fnpack 在 Windows 上打不出可执行位，cmd/ 下的脚本会变成 0666，装上直接执行失败；
2. 若源文件是 CRLF 结尾，bash 会报 `$'\\r': command not found`。

用法：python tools/fix_package.py fnwebtop.fpk
"""
import gzip
import io
import os
import sys
import tarfile
import time

# 这些目录里的文件按脚本处理：给 0755 并强制 LF
SCRIPT_DIRS = ("cmd/", "scripts/")
SCRIPT_ROOTS = ("cmd", "scripts")
BINARY_EXT = (".png", ".jpg", ".jpeg", ".ico", ".so", ".gz", ".fpk")


def need_lf(name):
    if name.lower().endswith(BINARY_EXT):
        return False
    return name in SCRIPT_ROOTS or name.startswith(SCRIPT_DIRS)


def is_text(name):
    """二进制文件（图标等）绝不能做 CRLF→LF，否则字节被吃掉、图片损坏。"""
    return not name.lower().endswith(BINARY_EXT)


def fix_inner_tgz(blob):
    """app.tgz 里也带着一层 tar，Windows 上同样是 0666，一并归一化。"""
    items = []
    with tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz") as tf:
        for m in tf.getmembers():
            data = tf.extractfile(m).read() if m.isfile() else None
            items.append((m, data))

    out_buf = io.BytesIO()
    now = int(time.time())
    with tarfile.open(fileobj=out_buf, mode="w", format=tarfile.GNU_FORMAT) as out:
        for m, data in items:
            name = m.name.lstrip("./")
            if data is not None and is_text(name):
                data = data.replace(b"\r\n", b"\n")
                m.size = len(data)
            m.mode = 0o755 if (m.isdir() or name.endswith(".sh")) else 0o644
            m.uid = 0
            m.gid = 0
            m.uname = "root"
            m.gname = "root"
            m.mtime = now
            if data is not None:
                out.addfile(m, io.BytesIO(data))
            else:
                out.addfile(m)

    # 外层仍是 app.tgz，必须重新压成 gzip，否则系统解包会报 not in gzip format
    gz_buf = io.BytesIO()
    with gzip.GzipFile(fileobj=gz_buf, mode="wb", mtime=0) as gz_out:
        gz_out.write(out_buf.getvalue())
    return gz_buf.getvalue()


def fix(path):
    with tarfile.open(path, "r:gz") as tf:
        items = []
        for m in tf.getmembers():
            data = tf.extractfile(m).read() if m.isfile() else None
            items.append((m, data))

    buf = io.BytesIO()
    now = int(time.time())
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as out:
        for m, data in items:
            name = m.name.lstrip("./")
            is_script = name in SCRIPT_ROOTS or name.startswith(SCRIPT_DIRS)

            if data is not None and need_lf(name):
                data = data.replace(b"\r\n", b"\n")
                m.size = len(data)

            if name == "app.tgz" and data is not None:
                data = fix_inner_tgz(data)
                m.size = len(data)

            m.mode = 0o755 if (m.isdir() or is_script) else 0o644
            m.uid = 0
            m.gid = 0
            m.uname = "root"
            m.gname = "root"
            m.mtime = now

            if data is not None:
                out.addfile(m, io.BytesIO(data))
            else:
                out.addfile(m)

    tmp = path + ".tmp"
    with open(tmp, "wb") as f:
        with gzip.GzipFile(fileobj=f, mode="wb", mtime=0) as gz:
            gz.write(buf.getvalue())
    os.replace(tmp, path)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("用法: python fix_package.py <app.fpk>")
        sys.exit(2)
    fix(sys.argv[1])
    print("已修正权限与换行符:", sys.argv[1])
