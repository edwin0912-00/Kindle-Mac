#!/usr/bin/env python3
"""Гейт тачу: TOUCH move ставить курсор у точку кадру, і курсор ВИДНО в наступному кадрі саме там
(rot 0 без crop, rot 90 з crop). Падає, якщо немає дозволу Accessibility, курсор не захоплюється або мапінг кривий."""
import os, subprocess, sys, time
from PIL import Image, ImageChops

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VD = os.path.join(HERE, "vd", "kindle_vd")
p = subprocess.Popen([VD, "1236", "1648", "1", "300", "KindleTouchGate"], stdin=subprocess.PIPE,
                     stdout=subprocess.PIPE, stderr=open("/tmp/touch_gate_err.txt", "w"), text=True, bufsize=1)
def cmd(c):
    p.stdin.write(c + "\n"); p.stdin.flush(); return p.stdout.readline().strip()
def fail(msg):
    print("FAIL:", msg); cmd("QUIT"); sys.exit(1)

first = p.stdout.readline().strip(); info = p.stdout.readline().strip().split()
if not first.startswith("DISPLAY_ID"): fail("no display: " + first)
cur0 = cmd("CURSOR").split()

def diff_bbox(fa, fb):
    d = ImageChops.difference(Image.open(fa), Image.open(fb)).point(lambda v: 255 if v > 40 else 0)
    return d.getbbox()

def check(rot, crop, A, B, label):
    cmd(f"CAP /tmp/tg0.png {rot} 130 1 {crop[0]} {crop[1]} 0")      # зафіксувати геометрію кадру
    r = cmd(f"TOUCH move {A[0]} {A[1]}"); time.sleep(0.3)
    if not r.startswith("TOUCHED"): fail(f"{label}: {r}")
    cmd(f"CAP /tmp/tgA.png {rot} 130 1 {crop[0]} {crop[1]} 0")
    cmd(f"TOUCH move {B[0]} {B[1]}"); time.sleep(0.3)
    cmd(f"CAP /tmp/tgB.png {rot} 130 1 {crop[0]} {crop[1]} 0")
    bb = diff_bbox("/tmp/tgA.png", "/tmp/tgB.png")
    if not bb: fail(f"{label}: кадри однакові — курсор не рухається (дозвіл Accessibility?) або не захоплюється")
    x0, y0, x1, y1 = bb; m = 90
    lo = (min(A[0], B[0]), min(A[1], B[1])); hi = (max(A[0], B[0]), max(A[1], B[1]))
    ok = (lo[0] - m <= x0 <= lo[0] + 8 and lo[1] - m <= y0 <= lo[1] + 8 and
          hi[0] - 8 <= x1 <= hi[0] + m and hi[1] - 8 <= y1 <= hi[1] + m)
    print(f"{label}: точки {A},{B} -> bbox різниці {bb} {'ok' if ok else 'MISMATCH'}")
    if not ok: fail(f"{label}: курсор не там, де тап")

check(0, (0, 0), (300, 400), (900, 1200), "rot0")
check(90, (1236, 1500), (200, 300), (1000, 1100), "rot90+crop")
cmd(f"WARP {cur0[1]} {cur0[2]}")
cmd("QUIT")
print("PASS gate_touch")
