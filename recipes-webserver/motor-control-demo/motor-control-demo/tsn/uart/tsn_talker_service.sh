#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# uart_service.sh - Start/Stop uart_server

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PID_FILE="/tmp/uart_server.pid"
LOG_FILE="/tmp/uart_server.log"
LOG_MAX_KB=512
READY_FILE="/run/uart_server.ready"
LOCK_DIR="/run/uart_server.lock"
SERVER="${SCRIPT_DIR}/uart_server.py"

# Match whole argv fields, not a substring of an unrelated command line.
own_pid() {
    local pid="$1" stat rest
    local -a argv fields
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    [[ -r "/proc/$pid/cmdline" ]] || return 1
    mapfile -d '' -t argv < "/proc/$pid/cmdline" || return 1
    [[ "${argv[0]##*/}" == python3 && "${argv[1]}" == -u && "${argv[2]}" == "$SERVER" ]] || return 1
    read -r stat < "/proc/$pid/stat" || return 1
    rest="${stat##*) }"
    read -r -a fields <<< "$rest"
    [[ "${fields[0]}" != Z ]] || return 1
    [[ -z "$2" || "${fields[19]}" == "$2" ]] || return 1
    PID_START="${fields[19]}"
}

read_pid() {
    PID=""
    [[ ! -f "$PID_FILE" ]] || read -r PID < "$PID_FILE"
}

stop_service() {
    local pid stamp i
    read_pid
    pid="$PID"
    if own_pid "$pid"; then
        stamp="$PID_START"
        # Recheck the captured process lifetime immediately before signaling it.
        if own_pid "$pid" "$stamp"; then
            kill "$pid" 2>/dev/null || return 1
        fi
        for ((i=0; i<100; i++)); do
            own_pid "$pid" "$stamp" || break
            sleep 0.1
        done
        if own_pid "$pid" "$stamp"; then
            echo "[ERROR] Service did not stop (PID: $pid)" >&2
            return 1
        fi
        echo "Stopped"
    else
        echo "Not running"
    fi
    rm -f "$PID_FILE" "$READY_FILE"
}

usage() {
    echo "Usage: $0 {start [motor-ip] [options]|stop|status|log|rotate}"
    echo "Start options: --motor-ip --motor-port --uart-device --uart-baud"
    echo "  --bridge-ip --source-ip --bridge-port --bridge-timeout"
    echo "  --bridge-poll-interval --bridge-max-age (each requires a value)"
    echo "--source-ip 0.0.0.0 permits OS-selected local binding."
}

safe_state() {
    local path
    for path in "$PID_FILE" "$LOG_FILE" "$READY_FILE"; do
        if [[ -e "$path" || -L "$path" ]]; then
            [[ ! -L "$path" && -f "$path" && ( -O "$path" || "$1" == readonly ) ]] || {
                echo "[ERROR] Unsafe service state: $path" >&2
                return 1
            }
        fi
    done
}

COMMAND="${1:-}"
[[ $# -eq 0 ]] || shift
if [[ "$COMMAND" == --help || "$COMMAND" == -h ]]; then
    usage
    exit 0
fi
ARGS=()
if [[ "$COMMAND" == start ]]; then
    if [[ $# -gt 0 && "$1" != -* ]]; then
        ARGS+=(--motor-ip "$1")
        shift
    fi
    while [[ $# -gt 0 ]]; do
        case "${1%%=*}" in
            --help|-h) usage; exit 0 ;;
            --motor-ip|--motor-port|--uart-device|--uart-baud|--bridge-ip|--source-ip|\
            --bridge-port|--bridge-timeout|--bridge-poll-interval|--bridge-max-age)
                if [[ "$1" == *=* ]]; then
                    ARGS+=("$1")
                    shift
                else
                    [[ $# -ge 2 && "$2" != --* ]] || { echo "Missing value for $1" >&2; exit 2; }
                    ARGS+=("$1" "$2")
                    shift 2
                fi
                ;;
            *) echo "Unknown start option: $1" >&2; exit 2 ;;
        esac
    done
    # This must precede any stop, state cleanup, or operation-lock creation.
    python3 "$SERVER" --validate-only "${ARGS[@]}" || exit $?
else
    [[ $# -eq 0 ]] || { usage >&2; exit 2; }
fi

case "$COMMAND" in
    start|stop|rotate)
        safe_state || exit 1
        mkdir -m 700 "$LOCK_DIR" 2>/dev/null || {
            echo "[ERROR] Service operation locked: $LOCK_DIR" >&2
            exit 1
        }
        trap 'rmdir "$LOCK_DIR"' EXIT
        trap 'exit 1' HUP INT TERM
        safe_state || exit 1
        ;;
    status|log) safe_state readonly || exit 1 ;;
    *) usage >&2; exit 2 ;;
esac

rotate_log() {
    if [ -f "$LOG_FILE" ]; then
        SIZE_KB=$(du -k "$LOG_FILE" 2>/dev/null | cut -f1)
        if [ "${SIZE_KB:-0}" -gt "$LOG_MAX_KB" ]; then
            mv "$LOG_FILE" "${LOG_FILE}.old"
            echo "[LOG] Rotated at ${SIZE_KB}KB" > "$LOG_FILE"
        fi
    fi
}

case "$COMMAND" in
    start)
        stop_service || exit 1
        rm -f "$LOG_FILE" || exit 1
        # Exclusive creation also rejects links introduced after the preflight checks.
        (set -o noclobber; : > "$PID_FILE" && : > "$LOG_FILE") || {
            echo "[ERROR] Cannot create service PID/log files" >&2
            exit 1
        }
        nohup python3 -u "$SERVER" "${ARGS[@]}" --ready-file "$READY_FILE" \
            > "$LOG_FILE" 2>&1 &
        PID=$!
        echo "$PID" > "$PID_FILE"
        ready=false
        stamp=""
        for ((i=0; i<100; i++)); do
            if own_pid "$PID" "$stamp"; then
                stamp="$PID_START"
                ready_pid=""
                [[ ! -f "$READY_FILE" ]] || read -r ready_pid < "$READY_FILE"
                if [[ "$ready_pid" == "$PID" ]] && own_pid "$PID" "$stamp"; then
                    ready=true
                    break
                fi
            elif ! kill -0 "$PID" 2>/dev/null; then
                break
            fi
            sleep 0.1
        done
        if [[ "$ready" != true ]]; then
            echo "[ERROR] UART service failed to become ready; see $LOG_FILE" >&2
            stop_service || exit 1
            wait "$PID" 2>/dev/null
            exit 1
        fi
        echo "Started (PID: $PID)"
        echo "  Log max : ${LOG_MAX_KB}KB"
        ;;
    stop)
        stop_service || exit 1
        ;;
    status)
        read_pid
        if own_pid "$PID"; then
            SIZE=$(du -h "$LOG_FILE" 2>/dev/null | cut -f1)
            ready_pid=""
            [[ ! -f "$READY_FILE" ]] || read -r ready_pid < "$READY_FILE"
            if [[ "$ready_pid" == "$PID" ]]; then
                echo "Running (PID: $PID) Log: $SIZE"
            else
                echo "Starting (PID: $PID) Log: $SIZE"
            fi
        else
            echo "Not running"
        fi
        ;;
    log)
        tail -f "$LOG_FILE"
        ;;
    rotate)
        rotate_log
        ;;
esac
