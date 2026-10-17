"""生成房间标记（方案 B：ARImageAnchor 的物理锚点）。

产物：
  markers/plana_room_marker.png        ARKit 参考图（2048x2048，物理宽度 180mm）
  markers/plana_room_marker_a4.pdf     A4 打印页（标记 180mm + 100mm 校验尺）
  PlanaClient/Assets.xcassets/PlanaRoomMarker.imageset/plana_room_marker.png

用法（conda pro）：
  python PlanaServer/markers/make_room_marker.py
打印：A4、缩放选“100% / 实际大小”，打印后用尺子量页面下方校验尺是否 100mm。
标记贴好后不要再移动；它的中心就是房间坐标原点。
"""
from __future__ import annotations

import random
import shutil
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent                      # E:\PlanaClient
ASSET_DIR = ROOT / "PlanaClient" / "Assets.xcassets" / "PlanaRoomMarker.imageset"

SIZE = 2048
BORDER = 28
MARGIN = 112          # 网格外的留白（同时给角标留位置）
CELLS = 15
SEED = 20261017
# 打印物理宽度。留 15mm 页边距，避开普通打印机不可打印区域；
# iOS 的 ARReferenceImage physicalWidth 必须与这个值一致（0.18m）。
MARKER_MM = 180

MARKER_PNG = HERE / "plana_room_marker.png"
MARKER_PDF = HERE / "plana_room_marker_a4.pdf"


def _font(size: int) -> ImageFont.FreeTypeFont:
    for name in ("msyh.ttc", "msyhbd.ttc", "arial.ttf"):
        path = Path("C:/Windows/Fonts") / name
        if path.exists():
            try:
                return ImageFont.truetype(str(path), size)
            except OSError:
                continue
    return ImageFont.load_default()


def make_marker() -> Image.Image:
    image = Image.new("RGB", (SIZE, SIZE), "white")
    draw = ImageDraw.Draw(image)
    draw.rectangle([0, 0, SIZE - 1, SIZE - 1], outline="black", width=BORDER)

    cell = (SIZE - 2 * MARGIN) // CELLS
    grid = cell * CELLS
    x0 = (SIZE - grid) // 2
    y0 = (SIZE - grid) // 2
    rnd = random.Random(SEED)

    # 随机黑白格子：高对比、非重复、旋转不对称，给 ARKit 足够特征点
    for gy in range(CELLS):
        for gx in range(CELLS):
            if rnd.random() < 0.5:
                x = x0 + gx * cell
                y = y0 + gy * cell
                draw.rectangle([x + 5, y + 5, x + cell - 6, y + cell - 6],
                               fill="black")

    # 网格外框，边界清晰
    draw.rectangle([x0 - 10, y0 - 10, x0 + grid + 9, y0 + grid + 9],
                   outline="black", width=8)

    # 四个角标打破旋转对称：圆 / 三角 / 方 / 菱形
    r = 46
    cy = MARGIN // 2 + 8
    cx = MARGIN // 2 + 8
    draw.ellipse([cx - r, cy - r, cx + r, cy + r], fill="black")
    tx = SIZE - cx
    draw.polygon([(tx, cy - r), (tx + r, cy + r), (tx - r, cy + r)], fill="black")
    by = SIZE - cy
    draw.rectangle([cx - r, by - r, cx + r, by + r], fill="black")
    draw.polygon([(tx, by - r), (tx + r, by), (tx, by + r), (tx - r, by)],
                 fill="black")

    # 顶部/底部文字（同时作为方向提示）
    title_font = _font(48)
    top_text = "PLANA ROOM MARKER · TOP"
    tw = draw.textbbox((0, 0), top_text, font=title_font)[2]
    draw.text(((SIZE - tw) / 2, 44), top_text, fill="black", font=title_font)
    bottom_font = _font(38)
    bottom_text = f"v1 · {MARKER_MM} mm"
    bw = draw.textbbox((0, 0), bottom_text, font=bottom_font)[2]
    draw.text(((SIZE - bw) / 2, SIZE - 94), bottom_text, fill="black",
              font=bottom_font)
    return image


def make_a4(marker: Image.Image) -> Image.Image:
    """A4 @300dpi：标记按 MARKER_MM 贴入，下方画 100mm 校验尺。"""
    dpi = 300
    page = Image.new("RGB", (2480, 3508), "white")
    draw = ImageDraw.Draw(page)

    marker_px = int(round(MARKER_MM / 25.4 * dpi))          # 180mm -> 2126px
    marker_img = marker.resize((marker_px, marker_px), Image.LANCZOS)
    mx = (page.width - marker_px) // 2
    my = 120
    page.paste(marker_img, (mx, my))

    # 100mm 校验尺
    y = my + marker_px + 90
    x = (page.width - int(round(100 / 25.4 * dpi))) // 2
    length = int(round(100 / 25.4 * dpi))              # 1181
    draw.line([(x, y), (x + length, y)], fill="black", width=6)
    for i in range(11):
        tx = x + int(round(i * 10 / 25.4 * dpi))
        draw.line([(tx, y - 18), (tx, y + 18)], fill="black", width=4)
    draw.text((x, y + 30), "0", fill="black", font=_font(34))
    draw.text((x + length - 26, y + 30), "100 mm", fill="black",
              font=_font(34))

    font = _font(40)
    font_small = _font(32)
    lines = [
        "1. 打印：A4、缩放 100% / 实际大小（不要选“适合页面”）。",
        "2. 打印后用尺子量下面这条线：应为 100 mm；标记黑框外沿应为 180 mm。",
        "3. 标记平贴在桌面/墙上，TOP 朝上，贴好后不要再移动。",
        "4. 手机 App 里看到 Marker: OK 即可；它就是房间坐标的原点。",
    ]
    ty = y + 150
    for line in lines:
        draw.text((150, ty), line, fill="black", font=font_small)
        ty += 58
    draw.text((150, ty + 10), "Plana Room Marker", fill="black", font=font)
    return page


def main() -> None:
    marker = make_marker()
    marker.save(MARKER_PNG, "PNG")
    page = make_a4(marker)
    page.save(MARKER_PDF, "PDF", resolution=300.0)

    ASSET_DIR.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(MARKER_PNG, ASSET_DIR / "plana_room_marker.png")
    (ASSET_DIR / "Contents.json").write_text(
        '{\n'
        '  "images" : [\n'
        '    {\n'
        '      "filename" : "plana_room_marker.png",\n'
        '      "idiom" : "universal",\n'
        '      "scale" : "1x"\n'
        '    }\n'
        '  ],\n'
        '  "info" : {\n'
        '    "author" : "xcode",\n'
        '    "version" : 1\n'
        '  }\n'
        '}\n', encoding="utf-8")

    print("marker png :", MARKER_PNG)
    print("a4 pdf     :", MARKER_PDF)
    print("asset      :", ASSET_DIR / "plana_room_marker.png")


if __name__ == "__main__":
    main()
