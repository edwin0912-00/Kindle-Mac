#!/bin/bash
# Гейт ttyd: сторінка лише під токеном, корінь закритий, режим лише читання (немає -W у команді).
set -u
PORT=$((20000 + RANDOM % 20000)); TOK=gate$RANDOM; T=$(mktemp -d)
ttyd -p "$PORT" -b "/$TOK" -t fontSize=26 tmux -L kindlegate new-session -A -s g >"$T/log" 2>&1 & PID=$!
sleep 0.8
fail(){ echo "FAIL: $*"; kill $PID 2>/dev/null; cat "$T/log"; exit 1; }
code=$(curl -s -o "$T/page" -w '%{http_code}' "http://127.0.0.1:$PORT/$TOK/")
[ "$code" = 200 ] || fail "сторінка під токеном: HTTP $code"
grep -qi 'ttyd\|<title>' "$T/page" || fail "сторінка не схожа на ttyd"
root=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/")
[ "$root" != 200 ] || fail "корінь без токена відкритий (HTTP 200)"
ps -o command= -p $PID | grep -q -- ' -W ' && fail "ttyd запущено з -W (writable)"
kill $PID; tmux -L kindlegate kill-server 2>/dev/null; rm -rf "$T"
echo "PASS gate_term (порт $PORT, токен $TOK, корінь HTTP $root)"
