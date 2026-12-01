#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# ptp_reader.sh - Read PTP offset using pmc and update /tmp/current_offset

PID_FILE="/tmp/ptp_reader.pid"
OUT_FILE="/tmp/current_offset"

case "$1" in
    stop)
        if [ -f "$PID_FILE" ]; then
            kill "$(cat "$PID_FILE")" 2>/dev/null
            rm -f "$PID_FILE"
            echo "Stopped"
        fi
        exit 0
        ;;
esac

if [ -f "$PID_FILE" ]; then
    kill "$(cat "$PID_FILE")" 2>/dev/null
fi

echo "0" > "$OUT_FILE"
echo $$ > "$PID_FILE"

trap 'rm -f "$PID_FILE"; exit 0' INT TERM
trap 'rm -f "$PID_FILE"' EXIT

while true; do
    val=$(pmc -u -b 0 -t 1 'GET CURRENT_DATA_SET' 2>/dev/null | \
        awk '$1 == "offsetFromMaster" {print $2; exit}')

    # Accept integer or decimal values, positive or negative.
    # Examples: -77, 18.0, -302.0, 134.0
    echo "$val" | awk '
        /^[-+]?[0-9]+([.][0-9]+)?$/ {
            exit 0
        }
        {
            exit 1
        }
    '

    if [ $? -eq 0 ]; then
        printf "%.0f\n" "$val" > "$OUT_FILE"
    fi

    sleep 1
done
