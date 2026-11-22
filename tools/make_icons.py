# -*- coding: utf-8 -*-
"""生成 fnwebdesk 应用图标（ICON.PNG / ICON_256.PNG / app/ui/images/*）。

设计：翠绿→青蓝渐变圆角方块 + 白色浏览器窗口（顶部三个圆点）+ 深色光标指针。
窗口 = 「网页」，光标 = 「能操控的桌面」，和 fnwebtop（靛蓝显示器）区分开。
"""
import os
from PIL import Image, ImageDraw

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASE = os.path.join(ROOT, "fpk")          # manifest / ICON 都在 fpk/ 下
S = 1024

EMERALD = (5, 150, 105)    # #059669
CYAN = (8, 145, 178)       # #0891B2
WHITE = (255, 255, 255)
CURSOR = (6, 78, 59)       # #064E3B


def gradient(size, c1, c2):
    """小图算渐变再放大，比逐像素画 1024² 快得多，且足够平滑。"""
    n = 160
    img = Image.new("RGB", (n, n))
    px = img.load()
    for y in range(n):
        ty = y / (n - 1)
        for x in range(n):
            t = (x / (n - 1)) * 0.45 + ty * 0.55
            px[x, y] = tuple(int(c1[i] + (c2[i] - c1[i]) * t) for i in range(3))
    return img.resize((size, size), Image.BICUBIC)


def rounded_mask(size, radius):
    m = Image.new("L", (size, size), 0)
    ImageDraw.Draw(m).rounded_rectangle([0, 0, size - 1, size - 1], radius=radius, fill=255)
    return m


def cursor_points(cx, cy, h):
    """标准鼠标指针轮廓，h 为整体高度。"""
    unit = h / 26.0
    shape = [
        (0, 0), (0, 25), (6.2, 19.2), (9.9, 27.8),
        (14.2, 26.0), (10.6, 17.4), (17.6, 17.4),
    ]
    return [(cx + px * unit, cy + py * unit) for px, py in shape]


def build():
    canvas = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    bg = gradient(S, EMERALD, CYAN).convert("RGBA")
    canvas.paste(bg, (0, 0), rounded_mask(S, int(S * 0.235)))

    left, top = int(S * 0.135), int(S * 0.205)
    right, bottom = int(S * 0.865), int(S * 0.795)
    bar = int(S * 0.105)                      # 窗口标题栏高度

    # 内容区铺一层很淡的白，做出「页面」的层次
    layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(layer).rounded_rectangle(
        [left, top + bar, right, bottom],
        radius=int(S * 0.018),
        fill=(255, 255, 255, 34),
    )
    canvas = Image.alpha_composite(canvas, layer)

    d = ImageDraw.Draw(canvas)
    # 窗口外框
    d.rounded_rectangle(
        [left, top, right, bottom],
        radius=int(S * 0.048),
        outline=WHITE,
        width=int(S * 0.036),
    )
    # 标题栏分隔线
    d.line([left + int(S * 0.02), top + bar, right - int(S * 0.02), top + bar],
           fill=WHITE, width=int(S * 0.022))
    # 三个圆点
    r = int(S * 0.016)
    cy = top + int(bar * 0.46)
    for i, cx in enumerate((left + int(S * 0.075), left + int(S * 0.125), left + int(S * 0.175))):
        d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=WHITE)

    # 光标：放在内容区偏左，深色高对比
    cxp, cyp = int(S * 0.435), int(S * 0.395)
    h = int(S * 0.255)
    d.polygon(cursor_points(cxp, cyp, h), fill=CURSOR)

    return canvas.resize((256, 256), Image.LANCZOS)


def main():
    icon256 = build()
    icon256.save(os.path.join(BASE, "ICON_256.PNG"), "PNG")
    icon256.resize((64, 64), Image.LANCZOS).save(os.path.join(BASE, "ICON.PNG"), "PNG")

    ui = os.path.join(BASE, "app", "ui", "images")
    os.makedirs(ui, exist_ok=True)
    icon256.save(os.path.join(ui, "icon_256.png"), "PNG")
    icon256.resize((64, 64), Image.LANCZOS).save(os.path.join(ui, "icon_64.png"), "PNG")

    docs = os.path.join(ROOT, "docs")
    os.makedirs(docs, exist_ok=True)
    icon256.save(os.path.join(docs, "icon-preview.png"), "PNG")
    print("icons written:", os.path.join(BASE, "ICON_256.PNG"))


if __name__ == "__main__":
    main()
