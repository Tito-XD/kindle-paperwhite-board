#!/bin/sh
# Name: Start Tito KPW Board
# Author: tito-kpw-board
# DontUseFBInk

BOARD_DIR="/mnt/us/kpw-board"
SERVICE="$BOARD_DIR/start-service.sh"
MARKER="$BOARD_DIR/state/open-dashboard"
READY="$BOARD_DIR/state/dashboard-ready"
KOREADER="/mnt/us/koreader/koreader.sh"
WATCHDOG_LOG="$BOARD_DIR/dashboard-watchdog.log"

# Clear the legacy always-awake flag before starting either component. This is
# also a recovery guard when upgrading from an older plugin version.
lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null
/bin/sh "$SERVICE" || exit 1
mkdir -p "$BOARD_DIR/state"
rm -f "$READY"
touch "$MARKER"

# Run KOReader under a recovery watchdog. The plugin writes READY only after
# its full-screen widget has actually reached onShow().
/bin/sh "$KOREADER" --framework_stop &
KOREADER_WRAPPER_PID="$!"

(
    sleep 75
    if [ ! -f "$READY" ]; then
        printf '%s dashboard did not become ready; recovering GUI\n' "$(date '+%Y-%m-%d %H:%M:%S')" >> "$WATCHDOG_LOG"
        killall -TERM luajit 2>/dev/null
        kill "$KOREADER_WRAPPER_PID" 2>/dev/null
        rm -f "$MARKER"
        lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null
        cd /
        start lab126_gui 2>/dev/null
    fi
) &
WATCHDOG_PID="$!"

wait "$KOREADER_WRAPPER_PID"
RESULT="$?"
kill "$WATCHDOG_PID" 2>/dev/null
rm -f "$MARKER"
exit "$RESULT"
