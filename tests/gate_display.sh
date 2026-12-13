#!/bin/bash
# Гейт віртуального дисплея. Червоніє, якщо: немає DISPLAY_ID; піксельний розмір не той;
# кадр не сірий PNG точного розміру; перший кадр не changed=1; другий процес з іншим розміром не дає його;
# після QUIT дисплей не зник.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd); VD="$HERE/vd/kindle_vd"; T=$(mktemp -d)
PID=""
fail(){ echo "FAIL: $*"; [ -n "$PID" ] && kill "$PID" 2>/dev/null; echo "--- stderr:"; cat "$T/err" 2>/dev/null; exit 1; }
waitfor(){ for i in $(seq 1 "$2"); do grep -q "$1" "$T/out" && return 0; sleep 0.25; done; return 1; }
[ -x "$VD" ] || fail "немає бінарника $VD"
before=$(system_profiler SPDisplaysDataType 2>/dev/null | grep -c 'Resolution:')
mkfifo "$T/in"; exec 3<>"$T/in"
"$VD" 1236 1648 1 300 KindleGate <&3 >"$T/out" 2>"$T/err" & PID=$!
waitfor '^DISPLAY_ID' 60 || fail "немає DISPLAY_ID за 15 с"
echo INFO >&3; sleep 0.6
set -- $(grep '^INFO' "$T/out" | tail -1)          # INFO did pxW pxH ptW ptH
[ "${3:-}" = 1236 ] && [ "${4:-}" = 1648 ] || fail "піксельний розмір ${3:-?}x${4:-?} != 1236x1648"
[ "${5:-}" = 618 ] || echo "WARN: логічна ширина ${5:-?} pt (очікував 618 для HiDPI 2x)"
echo "CAP $T/f1.png 0 130 0" >&3; waitfor '^FRAME' 60 || fail "немає FRAME"
set -- $(grep '^FRAME' "$T/out" | tail -1)         # FRAME path w h hash changed ms
[ "${6:-}" = 1 ] || fail "перший кадр changed=${6:-?}, очікував 1"
MS1=$7
python3 - "$T/f1.png" <<'PY' || fail "PNG не сірий 1236x1648"
import sys; from PIL import Image
im = Image.open(sys.argv[1]); assert im.size == (1236, 1648), im.size; assert im.mode == "L", im.mode
print("png ok", im.size, im.mode, "рівнів сірого:", len(im.getcolors(256) or []))
PY
echo QUIT >&3; sleep 1.5; PID=""
"$VD" 1236 1600 1 300 KindleGate2 <&3 >"$T/out2" 2>>"$T/err" & PID=$!
for i in $(seq 1 60); do grep -q '^DISPLAY_ID' "$T/out2" && break; sleep 0.25; done
grep -q '^DISPLAY_ID' "$T/out2" || fail "другий процес: немає DISPLAY_ID"
set -- $(grep '^INFO' "$T/out2" | tail -1)
[ "${3:-}" = 1236 ] && [ "${4:-}" = 1600 ] && [ "${5:-}" = 618 ] || fail "другий розмір ${3:-?}x${4:-?} (${5:-?} pt) != 1236x1600 (618 pt)"
echo "CAP $T/f2.png 0 130 0 1236 1500" >&3; for i in $(seq 1 60); do grep -q '^FRAME' "$T/out2" && break; sleep 0.25; done
set -- $(grep '^FRAME' "$T/out2" | tail -1)
[ "${3:-}" = 1236 ] && [ "${4:-}" = 1500 ] && [ "${6:-}" = 1 ] || fail "обрізаний кадр другого дисплея: $*"
echo "CAP $T/f3.png 90 130 0 1236 1500" >&3; sleep 2; set -- $(grep '^FRAME' "$T/out2" | tail -1)
[ "${3:-}" = 1500 ] && [ "${4:-}" = 1236 ] || fail "повернутий кадр: $*"
echo QUIT >&3; sleep 2
after=$(system_profiler SPDisplaysDataType 2>/dev/null | grep -c 'Resolution:')
[ "$after" = "$before" ] || fail "дисплеїв після QUIT $after, до $before"
cp "$T/f1.png" "$HERE/tests/last_frame.png"
echo "PASS gate_display  (перший кадр $MS1 мс; кадр збережено в tests/last_frame.png)"
rm -rf "$T"
