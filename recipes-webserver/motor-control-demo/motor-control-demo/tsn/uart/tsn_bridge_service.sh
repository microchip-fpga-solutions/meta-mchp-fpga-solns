#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Start/stop the read-only bridge register server, without touching networking.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SERVER="${SCRIPT_DIR}/bridge_reg_service.py"
PID_FILE="/run/tsn_bridge_service.pid"
READY_FILE="/run/tsn_bridge_service.ready"
LOCK_DIR="/run/tsn_bridge_service.lock"
LOG_FILE="/tmp/bridge_reg_service.log"

usage() {
    echo "Usage: $0 start [--bind-ip IP --talker-ip IP --port PORT --timeout SECONDS]" \
        "| stop | status" >&2
}

show_help() {
    usage 2>&1
    echo "Options also accept --name=value. Use start --help for service option details."
}

action="${1:-}"
server_args=()
case "$action" in
    start)
        shift
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --help|-h)
                    show_help
                    python3 -B "$SERVER" --help
                    exit $?
                    ;;
                --bind-ip=*|--talker-ip=*|--port=*|--timeout=*)
                    server_args+=("$1")
                    shift
                    ;;
                --bind-ip|--talker-ip|--port|--timeout)
                    if [ "$#" -lt 2 ] || [ -z "$2" ] || [[ "$2" == --* ]]; then
                        echo "Error: Missing value for $1." >&2
                        usage
                        exit 1
                    fi
                    server_args+=("$1" "$2")
                    shift 2
                    ;;
                *) echo "Error: Unknown option $1." >&2; usage; exit 1 ;;
            esac
        done
        # Use the service's validators before locking or changing PID/readiness files.
        python3 -B -c '
import sys
sys.path.insert(0, sys.argv[1])
from bridge_reg_service import parse_args
parse_args(sys.argv[2:])
' "$SCRIPT_DIR" "${server_args[@]}" || exit 1
        ;;
    stop|status) [ "$#" -eq 1 ] || { usage; exit 1; } ;;
    --help|-h) [ "$#" -eq 1 ] || { usage; exit 1; }; show_help; exit 0 ;;
    *) usage; exit 1 ;;
esac

matching_process() {
    local stat rest
    local -a argv fields
    case "$1" in ''|*[!0-9]*|0|1) return 1 ;; esac
    [ -r "/proc/$1/cmdline" ] || return 1
    mapfile -d '' -t argv < "/proc/$1/cmdline" || return 1
    [[ "${argv[0]##*/}" == python3 && "${argv[1]}" == -u && "${argv[2]}" == "$SERVER" ]] || return 1
    IFS= read -r stat < "/proc/$1/stat" || return 1
    rest="${stat##*) }"
    read -r -a fields <<< "$rest"
    [[ "${fields[0]}" != Z && ( -z "$2" || "${fields[19]}" == "$2" ) ]] || return 1
    PROCESS_START="${fields[19]}"
}

safe_state() {
    local path
    for path in "$PID_FILE" "$READY_FILE" "$LOG_FILE"; do
        if [[ -e "$path" || -L "$path" ]]; then
            [[ ! -L "$path" && -f "$path" && -O "$path" ]] || {
                echo "Error: Unsafe bridge service state: $path" >&2
                return 1
            }
        fi
    done
}

matching_configuration() {
    python3 -B -c '
import os
import sys
sys.path.insert(0, sys.argv[1])
from bridge_reg_service import parse_args
try:
    with open("/proc/" + sys.argv[3] + "/cmdline", "rb") as source:
        cmdline = [os.fsdecode(arg) for arg in source.read().split(b"\0") if arg]
    running = parse_args(cmdline[cmdline.index(sys.argv[2]) + 1:])
    requested = parse_args(sys.argv[4:])
    running.ready_file = requested.ready_file = None
    if running == requested:
        sys.exit(0)
except (OSError, ValueError):
    pass
sys.exit(1)
' "$SCRIPT_DIR" "$SERVER" "$pid" "${server_args[@]}" && return 0
    echo "Error: Running bridge configuration differs or cannot be verified;" \
        "stop then start with the desired options." >&2
    return 1
}

terminate_process() {
    local target="$1" attempt stamp=""
    if matching_process "$target"; then
        stamp="$PROCESS_START"
        matching_process "$target" "$stamp" || return 0
    fi
    kill "$target" 2>/dev/null || true
    for attempt in {1..20}; do
        matching_process "$target" "$stamp" || return 0
        sleep 0.1
    done
    echo "Error: Bridge server PID $target did not stop." >&2
    return 1
}

# Reject mismatched restarts without even creating the lifecycle lock.
pid=""
if [ -r "$PID_FILE" ]; then IFS= read -r pid < "$PID_FILE"; fi
if [ "$action" = start ] && matching_process "$pid"; then
    matching_configuration || exit 1
fi

case "$action" in
    start|stop)
        if [ "$(id -u)" -ne 0 ]; then
            echo "Error: Run bridge service start/stop as root." >&2
            exit 1
        fi
        umask 077
        safe_state || exit 1
        if ! mkdir "$LOCK_DIR" 2>/dev/null; then
            echo "Error: Another bridge service operation is in progress ($LOCK_DIR)." >&2
            exit 1
        fi
        trap 'rmdir "$LOCK_DIR"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        safe_state || exit 1
        ;;
    status) ;;
    *) usage; exit 1 ;;
esac

pid=""
if [ -r "$PID_FILE" ]; then IFS= read -r pid < "$PID_FILE"; fi

case "$action" in
    start)
        if matching_process "$pid"; then
            matching_configuration || exit 1
            echo "Bridge register server already running (PID: $pid)."
            exit 0
        fi
        rm -f "$PID_FILE" "$READY_FILE" "$LOG_FILE" || exit 1
        # Hold the exclusively-created log descriptor; never reopen a /tmp path in the child.
        set -o noclobber
        exec {log_fd}> "$LOG_FILE" || exit 1
        set +o noclobber
        python3 -u "$SERVER" "${server_args[@]}" --ready-file "$READY_FILE" \
            >&"$log_fd" 2>&1 {log_fd}>&- &
        child=$!
        exec {log_fd}>&-
        printf '%s\n' "$child" > "$PID_FILE"
        for attempt in {1..15}; do
            ready=""
            if [ -r "$READY_FILE" ]; then IFS= read -r ready < "$READY_FILE"; fi
            if [ "$ready" = "$child" ] && matching_process "$child"; then
                echo "Bridge register server started (PID: $child)."
                echo "Log: $LOG_FILE"
                exit 0
            fi
            kill -0 "$child" 2>/dev/null || break
            sleep 0.2
        done
        echo "Error: Bridge register server failed to become ready; check $LOG_FILE." >&2
        # This is the child just launched here, not a PID read from a stale file.
        terminate_process "$child" || exit 1
        wait "$child" 2>/dev/null || true
        rm -f "$PID_FILE" "$READY_FILE"
        exit 1
        ;;
    stop)
        if matching_process "$pid"; then
            terminate_process "$pid" || exit 1
            echo "Bridge register server stopped."
        else
            echo "Bridge register server not running."
        fi
        rm -f "$PID_FILE" "$READY_FILE"
        ;;
    status)
        if matching_process "$pid"; then
            echo "Bridge register server running (PID: $pid)."
        else
            echo "Bridge register server not running."
        fi
        ;;
esac
