#!/bin/sh
# Name: Stop Tito KPW Board
# Author: tito-kpw-board
# DontUseFBInk

BOARD_DIR="/mnt/us/kpw-board"
PID_FILE="$BOARD_DIR/kpw-board.pid"
FBINK="/mnt/us/libkh/bin/fbink"
SSH_PID_FILE="/tmp/dropbear_koreader.pid"

if [ -f "$PID_FILE" ]; then
    PID="$(sed -n '1p' "$PID_FILE")"
    kill "$PID" 2>/dev/null
    rm -f "$PID_FILE"
fi

if [ -f "$SSH_PID_FILE" ]; then
    SSH_PID="$(sed -n '1p' "$SSH_PID_FILE")"
    kill "$SSH_PID" 2>/dev/null
    rm -f "$SSH_PID_FILE"
fi

rm -f "$BOARD_DIR/state/open-dashboard"
while iptables -D INPUT -i wlan0 -p tcp --dport 8787 -j ACCEPT 2>/dev/null; do :; done
while iptables -D INPUT -p tcp --dport 2222 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
while iptables -D OUTPUT -p tcp --sport 2222 -m conntrack --ctstate ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null
"$FBINK" -k
cd /
start lab126_gui 2>/dev/null
