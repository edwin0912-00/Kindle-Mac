#!/bin/sh
# Name: Kindle Clock
# Author: kindle-screen
# DontUseFBInk
#
# Настільний e-ink годинник з календарем та рівнем батареї.
# Вихід: будь-який дотик до екрана.

FB=/mnt/us/libkh/bin/fbink; [ -x "$FB" ] || FB=$(command -v fbink)
lipc-set-prop com.lab126.powerd preventScreenSaver 1 2>/dev/null

DEV=$(grep -B4 -i 'touch\|zforce\|cyttsp\|elan\|parade\|goodix' /proc/bus/input/devices 2>/dev/null | grep -o 'event[0-9]*' | head -1)
[ -n "$DEV" ] && ( dd if=/dev/input/$DEV bs=16 count=1 of=/dev/null 2>/dev/null; touch /tmp/clock.stop ) &
rm -f /tmp/clock.stop

while [ ! -f /tmp/clock.stop ]; do
  TIME=$(date +'%H:%M')
  DATE=$(date +'%A, %d %B %Y')
  BATT=$(lipc-get-prop com.lab126.powerd battLevel 2>/dev/null || cat /sys/class/power_supply/*/capacity 2>/dev/null || echo "?")
  
  "$FB" -q -c -f -m -y 15 "Kindle Clock"
  "$FB" -q -m -M "$TIME"
  "$FB" -q -m -y 45 "$DATE"
  "$FB" -q -m -y 50 "Заряд: $BATT%   (дотик для виходу)"
  
  # Чекаємо 60 секунд або перериваємось при дотику
  i=0
  while [ $i -lt 60 ] && [ ! -f /tmp/clock.stop ]; do
    sleep 2
    i=$((i + 2))
  done
done

rm -f /tmp/clock.stop
lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null
lipc-set-prop com.lab126.appmgrd start app://com.lab126.booklet.home 2>/dev/null
