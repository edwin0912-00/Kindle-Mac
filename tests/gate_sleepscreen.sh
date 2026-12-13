#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
SC_SCRIPT="$ROOT_DIR/screensaver/Sleep Screen.sh"

echo "=== 1. Перевірка синтаксису Sleep Screen.sh ==="
sh -n "$SC_SCRIPT"
echo "✓ Синтаксис коректний"

echo "=== 2. Перевірка kindle-wallpaper CLI ==="
python3 "$SCRIPT_DIR/test_wallpaper.py"
echo "✓ Модульні тести kindle-wallpaper пройдено"

echo "=== 3. Тест логіки випадкового вибору без повторів поспіль ==="
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$TMP_DIR/screensavers"
touch "$TMP_DIR/screensavers/001.png" "$TMP_DIR/screensavers/002.png" "$TMP_DIR/screensavers/003.png"

DIR="$TMP_DIR/screensavers"
LAST_FILE="$TMP_DIR/screensavers/.last"

# Перевірка, що вибір випадковий і не повторюється два рази поспіль
last_picked=""
for step in 1 2 3 4 5 6 7 8 9 10; do
  files=""
  count=0
  for f in "$DIR"/*.png; do
    [ -f "$f" ] || continue
    files="$files $f"
    count=$((count + 1))
  done

  rand=$(od -An -N2 -i /dev/urandom 2>/dev/null | tr -d ' ' || echo "$step")
  target_num=$(( (rand % count) + 1 ))

  last_used=""
  [ -f "$LAST_FILE" ] && last_used=$(cat "$LAST_FILE" 2>/dev/null)

  set -- $files
  eval "target=\"\${$target_num}\""

  if [ "$target" = "$last_used" ] && [ "$count" -gt 1 ]; then
    target_num=$(( (target_num % count) + 1 ))
    eval "target=\"\${$target_num}\""
  fi

  echo "$target" > "$LAST_FILE"
  picked_name=$(basename "$target")
  echo "Step $step: picked $picked_name"

  if [ "$picked_name" = "$last_picked" ]; then
    echo "Помилка: одне й те саме зображення обрано двічі поспіль: $picked_name"
    exit 1
  fi
  last_picked="$picked_name"
done
echo "✓ Логіка випадкового вибору без повторів працює ідеально"

echo "=== Всі гейти пройдено успішно! ==="
