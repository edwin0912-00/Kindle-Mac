#!/usr/bin/env python3
"""Гейт напряму скролу: свайп пальцем УГОРУ має тягнути контент угору (як на тачскріні).
Відкриває TextEdit із довгим текстом на віртуальному дисплеї, робить TOUCH scroll dy=-400,
міряє зсув рядків між двома кадрами. Падає, якщо нічого не прокрутилось або напрям протилежний."""
import os, subprocess, sys, tempfile, time
import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VD = os.path.join(HERE, "vd", "kindle_vd")
was_running = subprocess.run(["pgrep", "-x", "TextEdit"], capture_output=True).returncode == 0
p = subprocess.Popen([VD, "1236", "1648", "1", "300", "KindleScrollGate"], stdin=subprocess.PIPE,
                     stdout=subprocess.PIPE, stderr=open("/tmp/scroll_gate_err.txt", "w"), text=True, bufsize=1)
def cmd(c):
    p.stdin.write(c + "\n"); p.stdin.flush(); return p.stdout.readline().strip()
first = p.stdout.readline().strip(); info = p.stdout.readline().strip().split()
ox, oy, ptW, ptH = float(info[6]), float(info[7]), float(info[4]), float(info[5])
cur0 = cmd("CURSOR").split()

def cleanup():
    subprocess.run(["osascript", "-e", 'tell application "TextEdit" to close (every window whose name contains "kindle_scroll") saving no'],
                   capture_output=True, timeout=15)
    if not was_running:
        subprocess.run(["osascript", "-e", 'tell application "TextEdit" to quit saving no'], capture_output=True, timeout=15)
    cmd(f"WARP {cur0[1]} {cur0[2]}"); cmd("QUIT")
def fail(msg):
    print("FAIL:", msg); cleanup(); sys.exit(1)

txt = os.path.join(tempfile.gettempdir(), "kindle_scroll_gate.txt")
open(txt, "w").write("\n".join(f"LINE {i:04d} " + "#" * (i % 9) for i in range(1, 700)))
osa = f'''tell application "TextEdit"
  activate
  open POSIX file "{txt}"
  delay 1
  set bounds of front window to {{{int(ox) + 10}, {int(oy) + 40}, {int(ox + ptW) - 10}, {int(oy + ptH) - 10}}}
end tell'''
try:
    r = subprocess.run(["osascript", "-e", osa], capture_output=True, text=True, timeout=25)
except subprocess.TimeoutExpired:
    fail("osascript завис (дозвіл Automation для TextEdit?)")
if r.returncode != 0: fail("osascript: " + r.stderr.strip()[:300])
time.sleep(1.5)
cmd("CAP /tmp/sg1.png 0 100 1 0 0 0")
cx, cy = 618, 900
r = cmd(f"TOUCH scroll {cx} {cy} 0 -400"); time.sleep(0.9)      # палець угору на 400 px кадру
cmd("CAP /tmp/sg2.png 0 100 1 0 0 0")
a = np.asarray(Image.open("/tmp/sg1.png"), dtype=np.float32); b = np.asarray(Image.open("/tmp/sg2.png"), dtype=np.float32)
changed = int((np.abs(a - b) > 40).sum())
y0, y1, x0, x1 = 250, 1550, 120, 1100
pa = a[y0:y1, x0:x1].mean(axis=1); pb = b[y0:y1, x0:x1].mean(axis=1); pa -= pa.mean(); pb -= pb.mean()
best = (0, -1e18)
for sh in range(-600, 601, 2):        # sh > 0: b[y] = a[y+sh], тобто контент поїхав УГОРУ
    if sh >= 0: c = float(np.dot(pa[sh:], pb[:len(pb) - sh])) / max(len(pa) - sh, 1)
    else:       c = float(np.dot(pa[:sh], pb[-sh:])) / max(len(pa) + sh, 1)
    if c > best[1]: best = (sh, c)
print(f"змінених пікселів: {changed}, найкращий зсув: {best[0]} px ({'контент угору = за пальцем' if best[0] > 0 else 'контент униз = проти пальця' if best[0] < 0 else 'нема зсуву'})")
if changed < 2000: fail("контент не змінився — скрол не дійшов до вікна")
if best[0] <= 0: fail("напрям скролу протилежний до пальця: запускай kindle-display з --scroll-invert")
cleanup()
print("PASS gate_scroll (свайп угору на 400 px кадру = зсув контенту на", best[0], "px угору)")
