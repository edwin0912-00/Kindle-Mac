#!/bin/sh
# Name: Kindle Trackpad
# Author: Edwin Novak
# DontUseFBInk
#
# Standalone Low-Latency Wireless Trackpad for Mac (1, 2, 3, 4 fingers, UDP 8092)

FB=/mnt/us/libkh/bin/fbink
[ -x "$FB" ] || FB=$(command -v fbink)

# 0. Start Dropbear SSH if not running
DROPBEAR=$(find /mnt/us/koreader -name dropbear 2>/dev/null | head -1)
[ -z "$DROPBEAR" ] && DROPBEAR=$(command -v dropbear)
if [ -n "$DROPBEAR" ] && [ -x "$DROPBEAR" ] && ! pgrep -f 'dropbear.*2222' >/dev/null 2>&1; then
  "$DROPBEAR" -E -R -p 2222 -P /tmp/dropbear_native.pid -n &
fi

# 1. Stop any active display streaming apps to conserve 100% battery & CPU
touch /tmp/native_display.stop
pkill -f kindle_touch 2>/dev/null || true
pkill -f 'Kindle.*Display' 2>/dev/null || true
rm -f /tmp/trackpad.stop

# 2. Prevent sleep while trackpad is active
lipc-set-prop com.lab126.powerd preventScreenSaver 1 2>/dev/null

# 3. Draw clean full screen static Trackpad UI (1236x1648)
if [ -f /mnt/us/documents/trackpad_surface.png ]; then
  "$FB" -q -c -f -g file=/mnt/us/documents/trackpad_surface.png 2>/dev/null
else
  "$FB" -q -c -f -m -y 20 "Kindle Wireless Trackpad (UDP 8092)..." 2>/dev/null
fi

# 4. Render initial HUD state (Ready)
if [ -f /mnt/us/documents/hud_0f.png ]; then
  "$FB" -q -a -W DU -g file=/mnt/us/documents/hud_0f.png,x=30,y=1455 2>/dev/null
fi

cleanup_trackpad() {
  pkill -f kindle_trackpad 2>/dev/null || true
  rm -f /tmp/trackpad.stop /tmp/native_display.stop
  lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null
  "$FB" -q -f -k 2>/dev/null
  lipc-set-prop com.lab126.appmgrd start app://com.lab126.booklet.home 2>/dev/null
  exit 0
}

trap cleanup_trackpad INT TERM

# 5. Launch native Trackpad driver with Luajit
LUAJIT=/mnt/us/koreader/luajit
if [ -x "$LUAJIT" ] && [ -f /mnt/us/documents/kindle_trackpad.lua ]; then
  "$LUAJIT" /mnt/us/documents/kindle_trackpad.lua
fi

cleanup_trackpad
