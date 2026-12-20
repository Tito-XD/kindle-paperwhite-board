#!/bin/sh
# Name: KOReader
# Author: KOReader + tito-kpw-board
# DontUseFBInk

BOARD_DIR="/mnt/us/kpw-board"
SERVICE="$BOARD_DIR/start-service.sh"

if [ ! -f /mnt/us/koreader/koreader.sh ]; then
    if [ -x /mnt/us/libkh/bin/fbink ]; then
        /mnt/us/libkh/bin/fbink -k
        /mnt/us/libkh/bin/fbink -m -y 8 -S 4 "KOReader files are missing"
    fi
    sleep 10
    exit 1
fi

[ -f "$SERVICE" ] && /bin/sh "$SERVICE" >/dev/null 2>&1
exec /bin/sh /mnt/us/koreader/koreader.sh --framework_stop
