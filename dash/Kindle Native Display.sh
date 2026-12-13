#!/bin/sh
# Name: Kindle Native Display
# Author: kindle-screen
# DontUseFBInk
#
# Нативний монітор для Mac без браузера та рамок (1236x1648).

PID_FILE="/tmp/kindle_native.pid"
if [ -f "$PID_FILE" ]; then
  old_pid=$(cat "$PID_FILE" 2>/dev/null)
  if [ -n "$old_pid" ] && [ "$old_pid" != "$$" ] && [ -d "/proc/$old_pid" ]; then
    kill -9 "$old_pid" 2>/dev/null || true
  fi
fi
echo "$$" > "$PID_FILE"

URL_BASE="http://__MAC_IP__:__PORT__/__TOKEN__"
FB=/mnt/us/libkh/bin/fbink
[ -x "$FB" ] || FB=$(command -v fbink)

# 0. Автозапуск Dropbear SSH, щоб доступ по SSH не зникав
DROPBEAR=$(find /mnt/us/koreader -name dropbear 2>/dev/null | head -1)
[ -z "$DROPBEAR" ] && DROPBEAR=$(command -v dropbear)
if [ -n "$DROPBEAR" ] && [ -x "$DROPBEAR" ] && ! pgrep -f 'dropbear.*2222' >/dev/null 2>&1; then
  "$DROPBEAR" -E -R -p 2222 -P /tmp/dropbear_native.pid -n &
fi

# 1. Запобігаємо сну під час трансляції
lipc-set-prop com.lab126.powerd preventScreenSaver 1 2>/dev/null

# 2. Початкові параметри в RAM-диск (/dev/shm)
[ ! -f /dev/shm/refresh_mode ] && echo "DU" > /dev/shm/refresh_mode
echo "1540" > /dev/shm/viewport_h
rm -f /tmp/native_display.stop

# 3. Оголошуємо Mac повний нативний розмір матриці Kindle (1236x1648)
curl -s -X POST "$URL_BASE/hello" -d '{"w":1236,"h":1648,"dpr":1,"ua":"Kindle-Native-FBInk"}' >/dev/null 2>&1

# 4. Запуск нативного драйвера тачу та зонального пульта
TOUCH_PID=""
LUAJIT=/mnt/us/koreader/luajit
if [ -x "$LUAJIT" ] && [ -f /mnt/us/documents/kindle_touch.lua ]; then
  pkill -f kindle_touch.lua 2>/dev/null || true
  sleep 1
  "$LUAJIT" /mnt/us/documents/kindle_touch.lua >/tmp/touch.out 2>&1 &
  TOUCH_PID=$!
fi

cleanup_and_exit() {
  curl -s -m 1 -X POST "$URL_BASE/exit" >/dev/null 2>&1
  [ -n "$TOUCH_PID" ] && kill -9 "$TOUCH_PID" 2>/dev/null
  pkill -f kindle_touch.lua 2>/dev/null
  killall -9 curl 2>/dev/null
  rm -f /tmp/native_display.stop
  rm -f /dev/shm/live_frame.*
  lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null
  "$FB" -q -f -k
  lipc-set-prop com.lab126.appmgrd start app://com.lab126.booklet.home 2>/dev/null
  exit 0
}

trap cleanup_and_exit INT TERM

"$FB" -q -c -f -m -y 25 "Kindle Native Display (1236x1648 - Turbo)..."

draw_dock() {
  local vh="$1"
  local m="$2"
  if [ "$vh" -gt 1540 ]; then
    [ -f /mnt/us/documents/dock_corner_show.png ] && "$FB" -q -a -W DU -g file=/mnt/us/documents/dock_corner_show.png,x=1148,y=1608 2>/dev/null
  else
    local m_low="smooth"
    [ "$m" = "A2" ] && m_low="turbo"
    [ "$m" = "GL16" ] && m_low="hq"
    local kb_suf=""
    [ "$vh" -le 1120 ] && kb_suf="_kb"
    local dock_img="/mnt/us/documents/dock_${m_low}_1f${kb_suf}.png"
    [ -f "$dock_img" ] && "$FB" -q -a -W DU -g file="$dock_img",y=1540 2>/dev/null
  fi
}

draw_keyboard() {
  local kb_lay=$(cat /dev/shm/keyboard_layout 2>/dev/null || echo "en_normal")
  [ -z "$kb_lay" ] && kb_lay="en_normal"
  local kb_file="/mnt/us/documents/kb_${kb_lay}.png"
  [ ! -f "$kb_file" ] && kb_file="/mnt/us/documents/kb_en_normal.png"
  [ -f "$kb_file" ] && "$FB" -q -a -W DU -g file="$kb_file",y=1120 2>/dev/null
}

# Малюємо початковий зональний пульт керування внизу екрана (y=1540)
if [ -f /mnt/us/documents/dock_smooth_1f.png ]; then
  "$FB" -q -a -W DU -g file=/mnt/us/documents/dock_smooth_1f.png,y=1540 2>/dev/null
fi

seq=0
fails=0
frame_count=0
last_view_h=1540

while [ ! -f /tmp/native_display.stop ]; do
  # Атомарне завантаження кадру в RAM (таймаут 5с для швидкої реакції на тригери)
  TMP_FRAME="/dev/shm/live_frame.$$.tmp"
  curl -s -m 5 -D /dev/shm/headers "$URL_BASE/frame.png?since=$seq" -o "$TMP_FRAME"
  rc=$?
  [ -f /tmp/native_display.stop ] && break

  MODE=$(cat /dev/shm/refresh_mode 2>/dev/null || echo "DU")
  [ -z "$MODE" ] && MODE="DU"
  VIEW_H=$(cat /dev/shm/viewport_h 2>/dev/null || echo "1540")
  [ -z "$VIEW_H" ] && VIEW_H="1540"

  TRIG_CMD=""
  if [ -f /dev/shm/refresh_trigger ]; then
    read -r TRIG_CMD < /dev/shm/refresh_trigger 2>/dev/null
    rm -f /dev/shm/refresh_trigger
  elif [ -f /dev/shm/force_clean_refresh ]; then
    TRIG_CMD="GC16_FAST"
    rm -f /dev/shm/force_clean_refresh
  fi
  HDR_REFRESH=$(grep -i '^X-Refresh:' /dev/shm/headers 2>/dev/null | tr -d '\r\n' | awk '{print $2}')
  [ "$HDR_REFRESH" = "1" ] && [ -z "$TRIG_CMD" ] && TRIG_CMD="GC16_FAST"

  # Точкові тригери від Lua без мерехтіння всього екрана:
  if [ "$TRIG_CMD" = "KEYBOARD" ]; then
    draw_keyboard
    TRIG_CMD=""
  elif [ "$TRIG_CMD" = "DOCK" ] || [ "$TRIG_CMD" = "DOCK_SHOW" ]; then
    draw_dock "$VIEW_H" "$MODE"
    TRIG_CMD=""
  elif [ "$TRIG_CMD" = "DOCK_HIDE" ]; then
    "$FB" -q -W GC16_FAST -k top=1460,left=0,width=1236,height=188 2>/dev/null
    draw_dock "$VIEW_H" "$MODE"
    TRIG_CMD=""
  elif [ "$TRIG_CMD" = "KEYBOARD_CLOSED" ]; then
    "$FB" -q -W GC16_FAST -k top=1120,left=0,width=1236,height=420 2>/dev/null
    draw_dock "$VIEW_H" "$MODE"
    TRIG_CMD=""
  elif [ "$TRIG_CMD" = "APP_BAR" ]; then
    [ -f /dev/shm/app_bar.png ] && "$FB" -q -a -W DU -g file=/dev/shm/app_bar.png,y="$VIEW_H" 2>/dev/null
    TRIG_CMD=""
  elif [ "$TRIG_CMD" = "APP_BAR_CLOSE" ]; then
    "$FB" -q -W GC16_FAST -k top="$VIEW_H",left=0,width=1236,height=80 2>/dev/null
    TRIG_CMD=""
  fi

  if [ $rc -eq 0 ] && [ -s "$TMP_FRAME" ]; then
    fails=0
    mv -f "$TMP_FRAME" /dev/shm/live_frame.png
    new_seq=$(grep -i '^X-Seq:' /dev/shm/headers 2>/dev/null | tr -d '\r\n' | awk '{print $2}')
    [ -n "$new_seq" ] && seq=$new_seq

    frame_count=$((frame_count + 1))

    # Сторожовий таймер тачу
    if [ $((frame_count % 10)) -eq 0 ] && [ -x "$LUAJIT" ] && [ -f /mnt/us/documents/kindle_touch.lua ]; then
      if ! pgrep -f 'kindle_touch\.lua' >/dev/null 2>&1; then
        echo "[$(date +%T)] Touch driver dead, restarting..." >> /tmp/touch.out
        "$LUAJIT" /mnt/us/documents/kindle_touch.lua >>/tmp/touch.out 2>&1 &
        TOUCH_PID=$!
      elif [ -f /dev/shm/touch_alive ]; then
        read -r last_hb < /dev/shm/touch_alive 2>/dev/null
        read -r now_up _ < /proc/uptime 2>/dev/null
        stale=$(awk -v hb="${last_hb:-0}" -v now="${now_up:-0}" 'BEGIN { if (hb > 0 && now - hb > 3.5) print 1; else print 0 }')
        if [ "$stale" = "1" ]; then
          echo "[$(date +%T)] Touch driver hung (heartbeat > 3.5s), restarting..." >> /tmp/touch.out
          pkill -9 -f 'kindle_touch\.lua' 2>/dev/null || true
          usleep 100000 2>/dev/null || sleep 1
          "$LUAJIT" /mnt/us/documents/kindle_touch.lua >>/tmp/touch.out 2>&1 &
          TOUCH_PID=$!
        fi
      fi
    fi

    REQ_CLEAN=0
    if [ "$TRIG_CMD" = "GC16_FAST" ] || [ "$TRIG_CMD" = "CLEAR" ] || [ "$TRIG_CMD" = "FULL_CLEAR" ] || [ "$TRIG_CMD" = "KEYBOARD_TOGGLE" ]; then
      REQ_CLEAN=1
    fi

    if [ "$REQ_CLEAN" -eq 1 ] || [ $((frame_count % 300)) -eq 0 ]; then
      [ "$TRIG_CMD" = "FULL_CLEAR" ] && "$FB" -q -f -k 2>/dev/null
      "$FB" -q -a -W GC16_FAST -g file=/dev/shm/live_frame.png,y=0,h="$VIEW_H"
      if [ "$VIEW_H" -ne "$last_view_h" ] || [ "$TRIG_CMD" = "FULL_CLEAR" ] || [ "$TRIG_CMD" = "KEYBOARD_TOGGLE" ]; then
        draw_dock "$VIEW_H" "$MODE"
        [ "$VIEW_H" -le 1120 ] && draw_keyboard
      fi
      last_view_h="$VIEW_H"
    else
      # Швидкий DU рендер робочого столу без перемальовування клавіатури/доку
      "$FB" -q -a -W "$MODE" -g file=/dev/shm/live_frame.png,y=0,h="$VIEW_H"
      if [ "$VIEW_H" -ne "$last_view_h" ]; then
        draw_dock "$VIEW_H" "$MODE"
        [ "$VIEW_H" -le 1120 ] && draw_keyboard
        last_view_h="$VIEW_H"
      fi
    fi
  elif [ $rc -eq 28 ] || [ -n "$TRIG_CMD" ]; then
    fails=0
    if [ "$TRIG_CMD" = "GC16_FAST" ] || [ "$TRIG_CMD" = "CLEAR" ] || [ "$TRIG_CMD" = "FULL_CLEAR" ] || [ "$TRIG_CMD" = "KEYBOARD_TOGGLE" ]; then
      [ "$TRIG_CMD" = "FULL_CLEAR" ] && "$FB" -q -f -k 2>/dev/null
      "$FB" -q -a -W GC16_FAST -g file=/dev/shm/live_frame.png,y=0,h="$VIEW_H" 2>/dev/null
      draw_dock "$VIEW_H" "$MODE"
      [ "$VIEW_H" -le 1120 ] && draw_keyboard
      last_view_h="$VIEW_H"
    fi
    if [ -x "$LUAJIT" ] && [ -f /mnt/us/documents/kindle_touch.lua ] && ! pgrep -f 'kindle_touch\.lua' >/dev/null 2>&1; then
      "$LUAJIT" /mnt/us/documents/kindle_touch.lua >>/tmp/touch.out 2>&1 &
      TOUCH_PID=$!
    fi
  else
    fails=$((fails + 1))
    sleep 1
  fi
done

cleanup_and_exit
