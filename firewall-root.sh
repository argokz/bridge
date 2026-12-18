#!/bin/bash
# Открыть порты «Мостика» только для домашней сети. Запуск: sudo bash firewall-root.sh
set -e
ufw allow from 192.168.0.0/24 to any port 47820:47821 proto udp comment 'Mostik QUIC+discovery'
