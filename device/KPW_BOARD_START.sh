#!/bin/sh
# Name: Start Tito KPW Board Services (safe)
# Author: tito-kpw-board
# DontUseFBInk

BOARD_DIR="/mnt/us/kpw-board"
SERVICE="$BOARD_DIR/start-service.sh"

if [ ! -x "$BOARD_DIR/kpw-board" ] || [ ! -f "$SERVICE" ]; then
    exit 1
fi

# Deliberately do not stop Amazon's GUI or write to the framebuffer here.
# Once HTTP and SSH have been verified, the dashboard UI is launched separately.
exec /bin/sh "$SERVICE"
