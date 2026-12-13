#!/bin/sh
# Name: Sleep Screen Rotator
# Author: kindle-screen
# DontUseFBInk
#
# Скриптлет і демон випадкової ротації шпалер при засинанні Kindle Paperwhite 5.
# Працює при кожному натисканні кнопки живлення / закритті чохла.
# Шпалери класти у: /mnt/us/screensavers/ (формат: 1236x1648 PNG або JPG).

DIR="/mnt/us/screensavers"
CUSTOM_DIR="/var/local/custom_screensavers"
LAST_FILE="/mnt/us/screensavers/.last"
PID_FILE="/tmp/sleepscreen.pid"
LOG_FILE="/tmp/sleepscreen.log"

FB="/mnt/us/libkh/bin/fbink"
[ -x "$FB" ] || FB=$(command -v fbink)

msg() {
  if [ -x "$FB" ]; then
    "$FB" -q -m -y 25 "$1"
  else
    echo "$1"
  fi
}

draw_wallpaper() {
  [ -d "$DIR" ] || return 1

  # Збираємо всі зображення (ігноруємо приховані, .sdr та бекапи)
  files=""
  count=0
  for f in "$DIR"/*.png "$DIR"/*.jpg "$DIR"/*.jpeg; do
    [ -f "$f" ] || continue
    case "$f" in
      *.sdr*|*original_backup*) continue ;;
    esac
    files="$files $f"
    count=$((count + 1))
  done

  [ "$count" -eq 0 ] && return 1

  # Генерація випадкового числа від 1 до count
  rand=$(hexdump -n 2 -e '/2 "%u"' /dev/urandom 2>/dev/null || awk 'BEGIN{srand(); print int(rand()*65536)}')
  [ -z "$rand" ] && rand=1
  target_num=$(( (rand % count) + 1 ))

  # Уникаємо повторення того самого зображення двічі поспіль, якщо шпалер більше однієї
  last_used=""
  [ -f "$LAST_FILE" ] && last_used=$(cat "$LAST_FILE" 2>/dev/null)

  # Витягуємо файл за номером
  set -- $files
  eval "target=\"\${$target_num}\""

  if [ "$target" = "$last_used" ] && [ "$count" -gt 1 ]; then
    target_num=$(( (target_num % count) + 1 ))
    eval "target=\"\${$target_num}\""
  fi

  echo "$target" > "$LAST_FILE"

  # 1. Синхронізуємо в /var/local/custom_screensavers/ для нативного шелла Blanket
  if [ -d "$CUSTOM_DIR" ] || mkdir -p "$CUSTOM_DIR" 2>/dev/null; then
    i=0
    while [ $i -le 19 ]; do
      num=$(printf '%02d' $i)
      cp -f "$target" "$CUSTOM_DIR/bg_ss${num}.png" 2>/dev/null
      i=$(( i + 1 ))
    done
  fi
  echo "ss00" > /var/local/blanket/screensaver/last_ss 2>/dev/null

  # 2. Якщо зараз активно не читають у KOReader — малюємо чистий e-ink кадр через fbink
  if ! pgrep -f "reader.lua" >/dev/null 2>&1; then
    if [ -n "$target" ] && [ -x "$FB" ]; then
      # -q: quiet, -f: full flash (чистка e-ink від ghosting), -c: clear, -g: image
      "$FB" -q -f -c -g file="$target",w=1236,h=1648
      return 0
    fi
  fi
  return 0
}

run_daemon() {
  echo "$$" > "$PID_FILE"
  echo "Sleep Screen Random Daemon started at $(date)" > "$LOG_FILE"

  # Моніторинг системної події засинання LIPC
  lipc-wait-event -m com.lab126.powerd "goingToScreenSaver" 2>/dev/null | while read -r event; do
    case "$event" in
      *"goingToScreenSaver"*)
        # Пауза 0.35 с, щоб системний powerd/pillow завершив дефолтний перехід
        sleep 0.35
        draw_wallpaper >> "$LOG_FILE" 2>&1
        ;;
    esac
  done
}

# --- Точка входу ---

case "$1" in
  --daemon)
    run_daemon
    ;;

  --stop)
    if [ -f "$PID_FILE" ]; then
      pid=$(cat "$PID_FILE" 2>/dev/null)
      [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null
      rm -f "$PID_FILE"
      msg "Sleep Screen: ВИМКНЕНО"
    else
      msg "Sleep Screen: не був запущений"
    fi
    ;;

  --once)
    draw_wallpaper
    ;;

  --status)
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
      echo "running (PID $(cat "$PID_FILE"))"
    else
      echo "stopped"
    fi
    ;;

  *)
    # Запуск без аргументів (тап по іконці в бібліотеці Kindle)
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
      pid=$(cat "$PID_FILE" 2>/dev/null)
      kill -9 "$pid" 2>/dev/null
      rm -f "$PID_FILE"
      msg "Sleep Screen: ВИМКНЕНО"
    else
      [ -d "$DIR" ] || mkdir -p "$DIR"
      total=0
      for f in "$DIR"/*.png "$DIR"/*.jpg "$DIR"/*.jpeg; do
        [ -f "$f" ] || continue
        case "$f" in *.sdr*|*original_backup*) continue ;; esac
        total=$((total + 1))
      done

      if [ "$total" -eq 0 ]; then
        msg "Sleep Screen: покладіть фото у screensavers/"
        exit 0
      fi

      nohup "$0" --daemon > /dev/null 2>&1 &
      msg "Sleep Screen: РАНДОМ УВІМКНЕНО ($total шпалер)"
    fi
    ;;
esac
