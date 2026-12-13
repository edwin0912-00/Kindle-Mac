#!/bin/bash
# Наскрізний тест kindle-display: сторінка під токеном, перший кадр, розмір кадру = дисплей,
# hello з viewport → дисплей підганяється, чужий токен = 404, після зупинки дисплей зникає.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd); PORT=8099; T=$(mktemp -d); PID=""
fail(){ echo "FAIL: $*"; [ -n "$PID" ] && kill "$PID" 2>/dev/null; echo "--- log:"; cat "$T/log"; exit 1; }
before=$(system_profiler SPDisplaysDataType 2>/dev/null | grep -c 'Resolution:')
"$HERE/bin/kindle-display" --port $PORT --poll 2 --interval 0.3 >"$T/log" 2>&1 & PID=$!
for i in $(seq 1 80); do grep -q 'Kindle:' "$T/log" && break; sleep 0.25; done
grep -q 'Kindle:' "$T/log" || fail "сервер не стартував за 20 с"
URL=$(grep -o 'http://[^ ]*' "$T/log" | head -1); TOK=$(basename "$URL")
echo "url: $URL"
code=$(curl -s -m 40 -o "$T/page" -w '%{http_code}' "$URL"); [ "$code" = 200 ] && grep -q 'Kindle Screen' "$T/page" || fail "сторінка: HTTP $code"
bad=$(curl -s -m 40 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/zzzz/"); [ "$bad" = 404 ] || fail "чужий токен HTTP $bad"
w=$(curl -s -m 40 "${URL}wait?seq=0"); echo "wait: $w"; echo "$w" | grep -q '"seq": [1-9]' || fail "wait не дав кадру: $w"
curl -s -m 40 -o "$T/f.png" "${URL}frame.png?seq=1"
python3 - "$T/f.png" 1236 1648 <<'PY' || fail "кадр 1"
import sys; from PIL import Image; im=Image.open(sys.argv[1]); assert im.size==(int(sys.argv[2]),int(sys.argv[3])), im.size; assert im.mode=="L"; print("frame ok", im.size, "bytes", __import__("os").path.getsize(sys.argv[1]))
PY
t0=$(date +%s); to=$(curl -s -m 40 "${URL}wait?seq=999999"); t1=$(date +%s); [ $((t1-t0)) -ge 2 ] && [ $((t1-t0)) -le 4 ] || fail "long-poll таймаут $((t1-t0)) с (очікував ~2)"
h=$(curl -s -m 40 -X POST -d '{"w":1236,"h":1500,"dpr":1,"ua":"e2e-test"}' "${URL}hello"); echo "hello: $h"
echo "$h" | grep -q '"display": \[1236, 1600\]' || fail "fit не спрацював: $h"
sleep 2; curl -s -m 40 "${URL}wait?seq=0" >/dev/null; curl -s -m 40 -o "$T/f2.png" "${URL}frame.png"
python3 - "$T/f2.png" 1236 1500 <<'PY' || fail "кадр після fit"
import sys; from PIL import Image; im=Image.open(sys.argv[1]); assert im.size==(int(sys.argv[2]),int(sys.argv[3])), im.size; print("fit frame ok", im.size)
PY
tc=$(curl -s -m 40 -X POST -d '{"t":"move","x":20,"y":30}' "${URL}touch"); echo "touch: $tc"; echo "$tc" | grep -q '"ok": true' || fail "touch endpoint: $tc"
st=$(curl -s -m 40 "${URL}status"); echo "status: $st"
kill -INT $PID; sleep 3; PID=""
after=$(system_profiler SPDisplaysDataType 2>/dev/null | grep -c 'Resolution:')
[ "$after" = "$before" ] || fail "дисплеїв після зупинки $after, до $before"
cp "$T/f.png" "$HERE/tests/last_e2e_frame.png"; rm -rf "$T"
echo "PASS e2e_display"
