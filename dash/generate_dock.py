#!/usr/bin/env python3
import os
from PIL import Image, ImageDraw, ImageFont

WIDTH = 1236
HEIGHT = 108

BG_COLOR = 230
KEY_BG = 255
KEY_ACTIVE_BG = 40
BORDER_COLOR = 70

FONT_BOLD = "/System/Library/Fonts/Supplemental/Arial Bold.ttf"
FONT_REG = "/System/Library/Fonts/Supplemental/Arial.ttf"

f_btn = ImageFont.truetype(FONT_BOLD, 17)
f_sub = ImageFont.truetype(FONT_REG, 10)

def get_buttons(speed_mode="smooth", scroll_mode="1f", kb_open=False):
    speed_sub = "14 FPS A2" if speed_mode == "turbo" else ("16-Gray" if speed_mode == "hq" else "10 FPS DU")
    speed_label = "TURBO" if speed_mode == "turbo" else ("HQ" if speed_mode == "hq" else "SMOOTH")

    scroll_label = "GRAB" if scroll_mode == "1f" else "MOUSE"
    scroll_sub = "iPhone Pan" if scroll_mode == "1f" else "Trackpad"
    scroll_active = (scroll_mode == "1f")

    kb_label = "HIDE KB" if kb_open else "KEYPAD"
    kb_sub = "Close" if kb_open else "Type"

    return [
        {"id": "invert",  "label": "INVERT",  "sub": "Dark/Light", "active": False},
        {"id": "apps",    "label": "APPS",    "sub": "Switcher",   "active": False},
        {"id": "rotate",  "label": "ROTATE",  "sub": "Orientation","active": False},
        {"id": "light",   "label": "LIGHT",   "sub": "0 - 24",     "active": False},
        {"id": "speed",   "label": speed_label, "sub": speed_sub, "active": True},
        {"id": "scroll",  "label": scroll_label, "sub": scroll_sub, "active": scroll_active},
        {"id": "windows", "label": "WINDOWS", "sub": "All Windows", "active": False},
        {"id": "clear",   "label": "CLEAR",   "sub": "Refresh",    "active": False},
        {"id": "kb",      "label": kb_label,  "sub": kb_sub,       "active": kb_open},
        {"id": "hide",    "label": "HIDE",    "sub": "Hold: Exit", "active": False},
    ]

def render_corner_badge(output_path="dock_corner_show.png"):
    w, h = 88, 36
    img = Image.new("L", (w, h), color=240)
    draw = ImageDraw.Draw(img)
    draw.rounded_rectangle([1, 1, w - 2, h - 2], radius=6, fill=250, outline=110, width=1)
    f_badge = ImageFont.truetype(FONT_BOLD, 13)
    txt = "▲ DOCK"
    bbox = draw.textbbox((0, 0), txt, font=f_badge)
    tw = bbox[2] - bbox[0]
    th = bbox[3] - bbox[1]
    draw.text(((w - tw) // 2, (h - th) // 2 - 1), txt, fill=30, font=f_badge)
    img.save(output_path)
    print(f"Rendered {output_path}")

def render_dock(speed_mode="smooth", scroll_mode="1f", kb_open=False, output_path="dock.png"):
    img = Image.new("L", (WIDTH, HEIGHT), color=BG_COLOR)
    draw = ImageDraw.Draw(img)
    draw.line([(0, 0), (WIDTH, 0)], fill=BORDER_COLOR, width=4)

    buttons = get_buttons(speed_mode, scroll_mode, kb_open)
    margin_x = 8
    gap = 6
    total_w = WIDTH - 2 * margin_x
    btn_w = (total_w - (len(buttons) - 1) * gap) / len(buttons)

    y0 = 10
    y1 = HEIGHT - 10

    for i, b in enumerate(buttons):
        x0 = int(margin_x + i * (btn_w + gap))
        x1 = int(x0 + btn_w)
        w = x1 - x0

        is_active = b["active"]
        bg = KEY_ACTIVE_BG if is_active else KEY_BG
        tx_fill = 255 if is_active else 0
        sub_fill = 200 if is_active else 90
        brd_fill = 0 if is_active else BORDER_COLOR

        draw.rounded_rectangle([x0, y0, x1, y1], radius=8, fill=bg, outline=brd_fill, width=2)
        if not is_active:
            draw.line([(x0 + 4, y1 + 1), (x1 - 4, y1 + 1)], fill=120, width=1)

        # Main Label
        bbox = draw.textbbox((0, 0), b["label"], font=f_btn)
        tw = bbox[2] - bbox[0]
        th = bbox[3] - bbox[1]
        tx = x0 + (w - tw) // 2
        ty = y0 + 16
        draw.text((tx, ty), b["label"], fill=tx_fill, font=f_btn)

        # Sub Label
        sbox = draw.textbbox((0, 0), b["sub"], font=f_sub)
        sw = sbox[2] - sbox[0]
        sx = x0 + (w - sw) // 2
        sy = ty + th + 6
        draw.text((sx, sy), b["sub"], fill=sub_fill, font=f_sub)

    img.save(output_path)
    print(f"Rendered {output_path}")

if __name__ == "__main__":
    out_dir = os.path.dirname(os.path.abspath(__file__))
    speeds = ["turbo", "smooth", "hq"]
    scrolls = ["1f", "2f"]
    for sp in speeds:
        for sc in scrolls:
            render_dock(sp, sc, False, os.path.join(out_dir, f"dock_{sp}_{sc}.png"))
            render_dock(sp, sc, True,  os.path.join(out_dir, f"dock_{sp}_{sc}_kb.png"))
    render_corner_badge(os.path.join(out_dir, "dock_corner_show.png"))
