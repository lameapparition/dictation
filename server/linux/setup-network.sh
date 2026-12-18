#!/usr/bin/env bash
# Сетевой доступ к gigaam-stt (8100) и basalt (8080) из домашней LAN.
# ufw уже активен (default DROP + существующие правила) — добавляем только точечные allow.
# Запуск: sudo bash ~/gigaam-stt/setup-network.sh
set -euo pipefail

# Идемпотентность: убираем Previously добавленные правила (если есть)
for ip in 192.168.1.206 192.168.1.212; do
  ufw delete allow from "$ip" to any port 8080,8100 proto tcp >/dev/null 2>&1 || true
done
ufw delete allow from 192.168.1.0/24 to any port 5353 proto udp >/dev/null 2>&1 || true

# Allow-list: телефон (iPhone-Egor) и ноутбук (MBP-Egor) — порты STT и Basalt
ufw allow from 192.168.1.206 to any port 8080,8100 proto tcp comment 'iPhone-Egor'
ufw allow from 192.168.1.212 to any port 8080,8100 proto tcp comment 'MBP-Egor'

# mDNS (avahi): чтобы yegorpc.local резолвился с устройств LAN
ufw allow from 192.168.1.0/24 to any port 5353 proto udp comment 'mDNS-avahi'

echo "== ufw status =="
ufw status numbered

echo "== avahi =="
systemctl enable --now avahi-daemon
systemctl is-active avahi-daemon
ss -ulnp 2>/dev/null | grep 5353 || true
echo "DONE"