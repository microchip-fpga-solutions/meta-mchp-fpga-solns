#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# stop_motor.sh
# Usage: ./stop_motor.sh --ip <ip> --port <port>
#        ./stop_motor.sh <ip>              (backward compat)

PORT=5000
PID_FILE="/tmp/motor_loop.pid"
IP_FILE="/tmp/motor_loop.ip"

# Default IP: from saved file, or fallback
if [ -f "$IP_FILE" ]; then
    MOTOR_BOARD_IP=$(cat "$IP_FILE")
else
    MOTOR_BOARD_IP="192.168.13.20"
fi

# Parse arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ip)
            MOTOR_BOARD_IP="$2"
            shift 2
            ;;
        --port)
            PORT="$2"
            shift 2
            ;;
        *)
            # Backward compatibility: bare IP as positional arg
            if [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                MOTOR_BOARD_IP="$1"
                shift
            else
                echo "Unknown argument: $1"
                echo "Usage: $0 [--ip <ip>] [--port <port>]"
                exit 1
            fi
            ;;
    esac
done

# Kill background loop
if [ -f "$PID_FILE" ]; then
    kill "$(cat "$PID_FILE")" 2>/dev/null
    rm -f "$PID_FILE"
fi

# Stop motor
echo "STOP" > /dev/udp/$MOTOR_BOARD_IP/$PORT

# Cleanup
rm -f "$IP_FILE"

echo "Motor stopped (IP: $MOTOR_BOARD_IP, Port: $PORT)"
