#!/bin/sh

BOARD_DIR="/mnt/us/kpw-board"
BIN="$BOARD_DIR/kpw-board"
PID_FILE="$BOARD_DIR/kpw-board.pid"
LOG_FILE="$BOARD_DIR/kpw-board.log"
SERVICE_LOG="$BOARD_DIR/service.log"
TOKEN="$(sed -n '1p' "$BOARD_DIR/board.token" 2>/dev/null)"
case "$TOKEN" in
    ""|*[![:graph:]]*) echo "Missing or invalid board.token" >&2; exit 1 ;;
esac
BOARD_PORT="8787"
SSH_PORT="2222"
KOREADER_DIR="/mnt/us/koreader"
SSH_PID_FILE="/tmp/dropbear_koreader.pid"
AUTHORIZED_KEYS="$KOREADER_DIR/settings/SSH/authorized_keys"
CLOUD_ENV="$BOARD_DIR/cloud.env"
LOCK_DIR="/tmp/kpw-board-service.lock"

acquire_lock() {
    ATTEMPT=0
    while ! mkdir "$LOCK_DIR" 2>/dev/null; do
        ATTEMPT=$((ATTEMPT + 1))
        LOCK_PID="$(sed -n '1p' "$LOCK_DIR/pid" 2>/dev/null)"
        if [ -n "$LOCK_PID" ] && ! kill -0 "$LOCK_PID" 2>/dev/null; then
            rm -f "$LOCK_DIR/pid"
            rmdir "$LOCK_DIR" 2>/dev/null
            continue
        fi
        if [ -z "$LOCK_PID" ] && [ "$ATTEMPT" -ge 2 ]; then
            rmdir "$LOCK_DIR" 2>/dev/null
            continue
        fi
        if [ "$ATTEMPT" -ge 6 ]; then
            log_service "service start already in progress"
            exit 0
        fi
        sleep 1
    done
    echo "$$" > "$LOCK_DIR/pid"
    trap 'rm -f "$LOCK_DIR/pid"; rmdir "$LOCK_DIR" 2>/dev/null' EXIT INT TERM
}

log_service() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$SERVICE_LOG"
}

process_matches() {
    CHECK_PID="$1"
    CHECK_TEXT="$2"
    [ -n "$CHECK_PID" ] || return 1
    [ -r "/proc/$CHECK_PID/cmdline" ] || return 1
    tr '\000' ' ' < "/proc/$CHECK_PID/cmdline" | grep -F "$CHECK_TEXT" >/dev/null 2>&1
}

find_board_pid() {
    for PROC_PATH in /proc/[0-9]*; do
        PROC_PID="${PROC_PATH##*/}"
        if process_matches "$PROC_PID" "$BIN"; then
            printf '%s\n' "$PROC_PID"
            return 0
        fi
    done
    return 1
}

log_service "service start"
acquire_lock

if [ ! -x "$BIN" ]; then
    log_service "fatal: board binary is not executable"
    exit 1
fi

# Never inhibit sleep from the background service. The KOReader plugin turns
# Wi-Fi on only for a manual or scheduled sync; powerd may suspend it between
# those short windows.
lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null

# Keep one firewall rule for each LAN service.
while iptables -D INPUT -i wlan0 -p tcp --dport "$BOARD_PORT" -j ACCEPT 2>/dev/null; do :; done
iptables -I INPUT 1 -i wlan0 -p tcp --dport "$BOARD_PORT" -j ACCEPT 2>/dev/null

BOARD_RUNNING="no"
if [ -f "$PID_FILE" ]; then
    OLD_PID="$(sed -n '1p' "$PID_FILE")"
    if process_matches "$OLD_PID" "$BIN"; then
        BOARD_RUNNING="yes"
        log_service "board already running pid=$OLD_PID"
    else
        log_service "discarding stale board pid=${OLD_PID:-empty}"
        rm -f "$PID_FILE"
    fi
fi

if [ "$BOARD_RUNNING" != "yes" ]; then
    FOUND_PID="$(find_board_pid)"
    if [ -n "$FOUND_PID" ]; then
        echo "$FOUND_PID" > "$PID_FILE"
        BOARD_RUNNING="yes"
        log_service "adopted running board pid=$FOUND_PID"
    fi
fi

if [ "$BOARD_RUNNING" != "yes" ]; then
    if [ -r "$CLOUD_ENV" ]; then
        . "$CLOUD_ENV"
        export KPW_BOARD_CLOUD_URL KPW_BOARD_CLOUD_TOKEN KPW_BOARD_CLOUD_DEVICE_ID KPW_BOARD_CLOUD_INTERVAL
    fi
    if command -v setsid >/dev/null 2>&1; then
        KPW_BOARD_ADDR="0.0.0.0:$BOARD_PORT" \
        KPW_BOARD_TOKEN="$TOKEN" \
        KPW_BOARD_STATE="$BOARD_DIR/state/board.json" \
        KPW_BOARD_PID="$PID_FILE" \
        KPW_BOARD_HEADLESS="1" \
        KPW_BOARD_START_DELAY="1s" \
        nohup setsid "$BIN" >> "$LOG_FILE" 2>&1 </dev/null &
    else
        KPW_BOARD_ADDR="0.0.0.0:$BOARD_PORT" \
        KPW_BOARD_TOKEN="$TOKEN" \
        KPW_BOARD_STATE="$BOARD_DIR/state/board.json" \
        KPW_BOARD_PID="$PID_FILE" \
        KPW_BOARD_HEADLESS="1" \
        KPW_BOARD_START_DELAY="1s" \
        nohup "$BIN" >> "$LOG_FILE" 2>&1 </dev/null &
    fi
    NEW_BOARD_PID="$!"
    echo "$NEW_BOARD_PID" > "$PID_FILE"
    sleep 2
    if ! process_matches "$NEW_BOARD_PID" "$BIN"; then
        log_service "fatal: board process exited pid=$NEW_BOARD_PID"
        exit 1
    fi
    log_service "board started pid=$NEW_BOARD_PID port=$BOARD_PORT"
fi

# KOReader's patched Dropbear reads this exact authorized_keys path. Never
# start it unless a key exists, and force key-only authentication with -s.
if [ -x "$KOREADER_DIR/dropbear" ] && [ -s "$AUTHORIZED_KEYS" ]; then
    while iptables -D INPUT -p tcp --dport "$SSH_PORT" -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
    while iptables -D OUTPUT -p tcp --sport "$SSH_PORT" -m conntrack --ctstate ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
    iptables -A INPUT -p tcp --dport "$SSH_PORT" -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT 2>/dev/null
    iptables -A OUTPUT -p tcp --sport "$SSH_PORT" -m conntrack --ctstate ESTABLISHED -j ACCEPT 2>/dev/null

    SSH_RUNNING="no"
    if [ -f "$SSH_PID_FILE" ]; then
        SSH_PID="$(sed -n '1p' "$SSH_PID_FILE")"
        if process_matches "$SSH_PID" "dropbear"; then
            SSH_RUNNING="yes"
            log_service "ssh already running pid=$SSH_PID"
        else
            log_service "discarding stale ssh pid=${SSH_PID:-empty}"
            rm -f "$SSH_PID_FILE"
        fi
    fi
    if [ "$SSH_RUNNING" != "yes" ]; then
        cd "$KOREADER_DIR" || exit 1
        ./dropbear -E -R -s -p "$SSH_PORT" -P "$SSH_PID_FILE" >> "$BOARD_DIR/dropbear.log" 2>&1
        sleep 1
        if [ -f "$SSH_PID_FILE" ] && process_matches "$(sed -n '1p' "$SSH_PID_FILE")" "dropbear"; then
            log_service "ssh started port=$SSH_PORT key_only=yes"
        else
            log_service "warning: ssh did not start"
        fi
    fi
else
    log_service "warning: SSH skipped (dropbear or authorized_keys missing)"
fi

log_service "service ready"
exit 0
