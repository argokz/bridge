#!/bin/bash
# Виртуальная веб-камера «Мостик камера» (/dev/video10) для камеры телефона.
# Запуск один раз: sudo bash camera-root.sh   (переживает перезагрузку)
set -euo pipefail
echo 'options v4l2loopback video_nr=10 card_label="Мостик камера" exclusive_caps=1' > /etc/modprobe.d/mostik-camera.conf
echo 'v4l2loopback' > /etc/modules-load.d/mostik-camera.conf
modprobe -r v4l2loopback 2>/dev/null || true
modprobe v4l2loopback
echo "Готово: $(cat /sys/class/video4linux/video10/name 2>/dev/null) → /dev/video10"
