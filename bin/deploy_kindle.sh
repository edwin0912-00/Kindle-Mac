#!/bin/bash
set -euo pipefail

KINDLE_HOST="${1:-kindle}"
PORT="${KINDLE_PORT:-2222}"
KINDLE_DISPLAY_PORT="${KINDLE_DISPLAY_PORT:-8090}"
DIR="$(cd "$(dirname "$0")/.." && pwd)"
STATE="$HOME/.kindle-screen"
mkdir -p "$STATE"
chmod 700 "$STATE"

TOKEN="$(cat "$STATE/token" 2>/dev/null || true)"
if ! [[ "$TOKEN" =~ ^[0-9a-f]{32}$ ]]; then
    TOKEN="$(/usr/bin/openssl rand -hex 16)"
    printf '%s\n' "$TOKEN" >"$STATE/token"
    chmod 600 "$STATE/token"
fi

MAC_IP="${KINDLE_MAC_IP:-$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)}"
if [ -z "$MAC_IP" ]; then
    echo "Could not determine this Mac's LAN address. Set KINDLE_MAC_IP and retry." >&2
    exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
sed -e "s/__MAC_IP__/$MAC_IP/g" -e "s/__PORT__/$KINDLE_DISPLAY_PORT/g" -e "s/__TOKEN__/$TOKEN/g" \
    "$DIR/dash/kindle_touch.lua" >"$TMP/kindle_touch.lua"
sed -e "s/__MAC_IP__/$MAC_IP/g" -e "s/__PORT__/$KINDLE_DISPLAY_PORT/g" -e "s/__TOKEN__/$TOKEN/g" \
    "$DIR/dash/Kindle Native Display.sh" >"$TMP/Kindle Native Display.sh"
sed "s/__MAC_IP__/$MAC_IP/g" "$DIR/dash/kindle_trackpad.lua" >"$TMP/kindle_trackpad.lua"

KB_FILES=(
    "$DIR/dash/kb_en_normal.png"
    "$DIR/dash/kb_en_shift.png"
    "$DIR/dash/kb_ua_normal.png"
    "$DIR/dash/kb_ua_shift.png"
)
KB_LAYOUT="$DIR/dash/kb_layout.lua"
for file in "${KB_FILES[@]}" "$KB_LAYOUT"; do
    if [ ! -f "$file" ]; then
        echo "Missing Kindle keyboard asset: $file" >&2
        exit 1
    fi
done

SSH=(ssh -p "$PORT" -o ConnectTimeout=4)
SCP=(scp -O -P "$PORT" -o ConnectTimeout=4)
"${SSH[@]}" "$KINDLE_HOST" "mkdir -p /mnt/us/documents"
"${SCP[@]}" \
    "$TMP/kindle_touch.lua" "$TMP/Kindle Native Display.sh" "$TMP/kindle_trackpad.lua" \
    "$DIR/dash/kindle_multitouch_sm.lua" "$DIR/dash/Kindle Trackpad.sh" \
    "$DIR/dash"/dock_*.png "$DIR/dash"/hud_*.png \
    "${KB_FILES[@]}" "$KB_LAYOUT" "$DIR/dash"/trackpad_surface.png \
    "$KINDLE_HOST:/mnt/us/documents/"
"${SSH[@]}" "$KINDLE_HOST" \
    "chmod +x '/mnt/us/documents/Kindle Native Display.sh' '/mnt/us/documents/Kindle Trackpad.sh'; pkill -f 'Kindle Native Display' 2>/dev/null || true; nohup /bin/sh '/mnt/us/documents/Kindle Native Display.sh' </dev/null >/tmp/native_display.log 2>&1 &"

echo "Deployed configured Kindle scripts to $KINDLE_HOST."
