#!/usr/bin/env python3
"""
Generate static e-ink UI for Kindle Trackpad (1236x1648)
"""
from PIL import Image, ImageDraw, ImageFont
import os

W, H = 1236, 1648
img = Image.new("L", (W, H), 255) # Pure white background
draw = ImageDraw.Draw(img)

# Fonts
try:
    f_title = ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", 36)
    f_sub = ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", 22)
    f_header = ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", 28)
    f_body = ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", 22)
    f_code = ImageFont.truetype("/System/Library/Fonts/Menlo.ttc", 20)
    f_hud = ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", 26)
    f_btn = ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", 30)
except Exception:
    f_title = f_sub = f_header = f_body = f_code = f_hud = f_btn = ImageFont.load_default()

# 1. Top Bezel Swipe Area & Header
draw.rectangle([0, 0, W, 40], fill=240)
draw.line([(0, 40), (W, 40)], fill=180, width=2)
draw.text((W//2, 20), "◄ SWIPE TOP EDGE: WARMTH  |  SWIPE SIDE EDGES: BRIGHTNESS ►", fill=80, font=f_code, anchor="mm")

# Header Bar
draw.rectangle([0, 40, W, 120], fill=255)
draw.line([(0, 120), (W, 120)], fill=0, width=3)
draw.text((40, 75), "KINDLE WIRELESS TRACKPAD", fill=0, font=f_title, anchor="lm")
draw.text((W - 40, 68), "UDP 8092 • ZERO LAG", fill=60, font=f_header, anchor="rm")
draw.text((W - 40, 98), "Mac: configured on setup", fill=100, font=f_sub, anchor="rm")

# 2. Main Trackpad Touch Area
tp_left = 30
tp_top = 140
tp_right = W - 30
tp_bottom = 1440

# Outer border
draw.rounded_rectangle([tp_left, tp_top, tp_right, tp_bottom], radius=24, outline=0, width=4)

# Subtle center crosshair / guidelines
cx = W // 2
cy = (tp_top + tp_bottom) // 2
draw.line([(cx - 30, cy), (cx + 30, cy)], fill=180, width=2)
draw.line([(cx, cy - 30), (cx, cy + 30)], fill=180, width=2)

# Gesture Cheat Sheet Card (Centered elegantly inside the surface)
card_w = 980
card_h = 680
card_x1 = (W - card_w) // 2
card_y1 = cy - card_h // 2 - 40
card_x2 = card_x1 + card_w
card_y2 = card_y1 + card_h

# Draw elegant container for gestures
draw.rounded_rectangle([card_x1, card_y1, card_x2, card_y2], radius=16, outline=160, width=2, fill=250)

# Card Title
draw.rectangle([card_x1, card_y1, card_x2, card_y1 + 60], fill=230)
draw.line([(card_x1, card_y1 + 60), (card_x2, card_y1 + 60)], fill=160, width=2)
draw.text((W // 2, card_y1 + 30), "MULTI-TOUCH GESTURE REFERENCE", fill=0, font=f_header, anchor="mm")

# Gesture Sections
gestures = [
    ("1 FINGER", [
        ("• Slide", "Smooth cursor movement (with ballistic acceleration)"),
        ("• Tap", "Left Click  |  Double-Tap: Double Click"),
        ("• Tap & Drag", "Drag & Drop windows, text, or files"),
    ]),
    ("2 FINGERS", [
        ("• Drag ↕ / ↔", "Smooth natural scrolling (vertical & horizontal)"),
        ("• Pinch / Spread", "Zoom In (Cmd +) / Zoom Out (Cmd -)"),
        ("• 2-Finger Tap", "Right Click (context menu)"),
    ]),
    ("3 FINGERS", [
        ("• Swipe Left / Right", "Switch Spaces / Desktops (Ctrl + ◄ / ►)"),
        ("• Swipe Up", "Mission Control (All active windows)"),
        ("• Swipe Down", "App Exposé (Current application windows)"),
        ("• 3-Finger Tap", "Middle Mouse Click"),
    ]),
    ("4 FINGERS", [
        ("• Swipe Up / Down", "Mission Control  /  Show Desktop"),
        ("• Pinch In", "Open Launchpad"),
    ]),
]

y_cursor = card_y1 + 80
for group_title, items in gestures:
    # Pill for group title
    pill_w = 170
    pill_h = 32
    draw.rounded_rectangle([card_x1 + 30, y_cursor, card_x1 + 30 + pill_w, y_cursor + pill_h], radius=8, fill=0)
    draw.text((card_x1 + 30 + pill_w // 2, y_cursor + pill_h // 2), group_title, fill=255, font=f_sub, anchor="mm")
    
    # Items
    item_y = y_cursor + 4
    for action, desc in items:
        draw.text((card_x1 + 225, item_y), action, fill=0, font=f_code)
        draw.text((card_x1 + 470, item_y), desc, fill=60, font=f_body)
        item_y += 32
    
    y_cursor += max(pill_h + 10, len(items) * 32 + 10)
    if group_title != gestures[-1][0]:
        draw.line([(card_x1 + 25, y_cursor - 6), (card_x2 - 25, y_cursor - 6)], fill=210, width=1)

# Subtle touch hint below card
draw.text((W // 2, card_y2 + 45), "The entire area is active. Works seamlessly across all Mac displays.", fill=120, font=f_sub, anchor="mm")

# 3. Live Touch HUD Box (y: 1455 - 1525)
hud_y1 = 1455
hud_y2 = 1525
draw.rounded_rectangle([30, hud_y1, W - 30, hud_y2], radius=12, fill=240, outline=120, width=2)
draw.text((W // 2, (hud_y1 + hud_y2) // 2), "[ READY • TOUCH WITH 1, 2, 3, OR 4 FINGERS ]", fill=0, font=f_hud, anchor="mm")

# 4. Bottom Control Bar (y: 1540 - 1648)
btn_y1 = 1540
btn_y2 = 1638

# Left Click (0 .. 410)
draw.rounded_rectangle([20, btn_y1, 410, btn_y2], radius=14, fill=235, outline=0, width=3)
draw.text((215, (btn_y1 + btn_y2) // 2), "LEFT CLICK", fill=0, font=f_btn, anchor="mm")

# Middle Click / Clear (425 .. 810)
draw.rounded_rectangle([425, btn_y1, 810, btn_y2], radius=14, fill=235, outline=0, width=3)
draw.text((617, (btn_y1 + btn_y2) // 2 - 14), "MIDDLE CLICK", fill=0, font=f_btn, anchor="mm")
draw.text((617, (btn_y1 + btn_y2) // 2 + 18), "(Double-Tap: Screen Refresh)", fill=80, font=f_code, anchor="mm")

# Right Click (825 .. 1100)
draw.rounded_rectangle([825, btn_y1, 1100, btn_y2], radius=14, fill=235, outline=0, width=3)
draw.text((962, (btn_y1 + btn_y2) // 2), "RIGHT CLICK", fill=0, font=f_btn, anchor="mm")

# Exit (1115 .. 1216)
draw.rounded_rectangle([1115, btn_y1, 1216, btn_y2], radius=14, fill=0, outline=0, width=3)
draw.text((1165, (btn_y1 + btn_y2) // 2), "EXIT", fill=255, font=f_btn, anchor="mm")

output_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "trackpad_surface.png")
img.save(output_path, "PNG")
print(f"Generated {output_path} ({W}x{H}) successfully!")

# Generate HUD badge images (1176 x 70) for instant DU update on finger count changes
hud_w, hud_h = W - 60, 70
hud_states = [
    (0, "[ READY • TOUCH WITH 1, 2, 3, OR 4 FINGERS ]", 240, 0),
    (1, "[ ● 1 FINGER ACTIVE • CURSOR MOVE / TAP TO CLICK ]", 255, 0),
    (2, "[ ●● 2 FINGERS ACTIVE • NATURAL SCROLL / PINCH ZOOM / RIGHT-CLICK ]", 255, 0),
    (3, "[ ●●● 3 FINGERS ACTIVE • SWIPE SPACES / MISSION CONTROL / MIDDLE-CLICK ]", 0, 255),
    (4, "[ ●●●● 4 FINGERS ACTIVE • MISSION CONTROL / DESKTOP / LAUNCHPAD ]", 0, 255),
]

for count, text, bg_col, text_col in hud_states:
    h_img = Image.new("L", (hud_w, hud_h), 255)
    h_draw = ImageDraw.Draw(h_img)
    h_draw.rounded_rectangle([0, 0, hud_w, hud_h], radius=12, fill=bg_col, outline=0, width=2)
    h_draw.text((hud_w // 2, hud_h // 2), text, fill=text_col, font=f_hud, anchor="mm")
    h_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), f"hud_{count}f.png")
    h_img.save(h_path, "PNG")
    print(f"Generated {h_path}")
