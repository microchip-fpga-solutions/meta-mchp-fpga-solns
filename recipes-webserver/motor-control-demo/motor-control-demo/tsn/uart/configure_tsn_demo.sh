#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
set -e

# configure_tsn_demo.sh
#
# Usage:
#   ./configure_tsn_demo.sh talker
#   ./configure_tsn_demo.sh listener
#   ./configure_tsn_demo.sh bridge
#   ./configure_tsn_demo.sh stop
#   ./configure_tsn_demo.sh status
#
# Talker flow:
#   ./board_setup.sh talker (overlay, MAC checks, VLAN/IP and role setup)
#   UIO device fabric_traffic_gen is checked by name
#   ./tsn_talker_service.sh start 192.168.13.20
#   phc2sys starts in background

# Bridge flow:
#   ./board_setup.sh bridge (overlay, MAC checks, VLAN/IP and forwarding; no demo services)
#   ./tsn_bridge_service.sh start
#
# Listener flow:
#   ./board_setup.sh listener (overlay, MAC checks, VLAN/IP and role setup)
#   UIO device fabric_traffic_gen is checked by name
#   ./tsn_listener_service.sh start
#   phc2sys starts in background

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOARD_SETUP="${SCRIPT_DIR}/board_setup.sh"
TALKER_SERVICE="${SCRIPT_DIR}/tsn_talker_service.sh"
LISTENER_SERVICE="${SCRIPT_DIR}/tsn_listener_service.sh"
BRIDGE_SERVICE="${SCRIPT_DIR}/tsn_bridge_service.sh"

DEFAULT_LISTENER_IP="192.168.13.20"
TALKER_IP="192.168.13.10"
LISTENER_IP="$DEFAULT_LISTENER_IP"
BRIDGE_IP="192.168.13.30"
PREFIX_LENGTH=24
INTERFACE="eth1"
VLAN_ID=2
PCP=2
MTU=1400
MAC_BASE_INTERFACE="eth0"
MAC_INTERFACES="eth1,eth2,eth3"
MAC_READY_TIMEOUT=20
CONFIG_DIR="$SCRIPT_DIR"
OVERLAY_FILE="/boot/mpfs_motor_control_bldc_tsn.dtbo"
OVERLAY_TOOL="/opt/microchip/dt-overlays/overlay.sh"
MOTOR_PORT=5000
UART_DEVICE="/dev/ttyS1"
UART_BAUD=115200
BRIDGE_PORT=5366
BRIDGE_TIMEOUT=0.5
BRIDGE_POLL_INTERVAL=1.0
BRIDGE_MAX_AGE=2.0
BRIDGE_REQUEST_TIMEOUT=1.0
INTERFACE_READY_TIMEOUT=20
BOARD_ARGS=()

PHC2SYS_LOG="/tmp/phc2sys.log"
PHC2SYS_IFACE=""

PTP4L_READY_TIMEOUT=60
PTP4L_READY_GOOD_SAMPLES=2
PTP4L_READY_MAX_OFFSET=9999

# ============================================================================
# Fabric traffic-generator UIO device
#
# The kernel's generic UIO driver creates /dev/uioX from Device Tree.
# libregaccess.so discovers it by linux,uio-name, not by its UIO number.
# Kernel support: CONFIG_UIO=y, CONFIG_UIO_PDRV_GENIRQ=y and boot argument
# uio_pdrv_genirq.of_id=generic-uio. No custom fabric module is loaded.
#
# ============================================================================
FABRIC_UIO_NAME="fabric_traffic_gen"
FABRIC_DEVICE=""

check_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "Error: Please run as root or using sudo."
        echo "Example:"
        echo "  sudo $0 talker"
        exit 1
    fi
}

check_file() {
    if [ ! -f "$1" ]; then
        echo "Error: Required file not found: $1"
        exit 1
    fi
}

check_executable() {
    check_file "$1"

    if [ ! -x "$1" ]; then
        echo "Making executable: $1"
        chmod +x "$1"
    fi
}

check_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "Error: Required command not found: $1"
        exit 1
    fi
}

# ============================================================================
# UIO discovery
# ============================================================================

find_fabric_uio() {
    local name_file name uio_dir
    FABRIC_DEVICE=""

    for name_file in /sys/class/uio/uio[0-9]*/name; do
        [ -r "$name_file" ] || continue
        IFS= read -r name < "$name_file" || continue
        [ "$name" = "$FABRIC_UIO_NAME" ] || continue

        if [ -n "$FABRIC_DEVICE" ]; then
            echo "Error: Multiple UIO devices named $FABRIC_UIO_NAME."
            FABRIC_DEVICE=""
            return 1
        fi
        uio_dir="${name_file%/name}"
        FABRIC_DEVICE="/dev/${uio_dir##*/}"
    done

    [ -n "$FABRIC_DEVICE" ] && [ -c "$FABRIC_DEVICE" ]
}

check_fabric_uio() {
    if ! find_fabric_uio; then
        echo "Error: UIO device '$FABRIC_UIO_NAME' is not available."
        echo "Check the DT overlay, generic UIO kernel support, and boot argument:"
        echo "  uio_pdrv_genirq.of_id=generic-uio"
        return 1
    fi
    echo "Fabric UIO device: $FABRIC_DEVICE (name: $FABRIC_UIO_NAME)"
    echo "MMIO base address and size are configured through Device Tree."
}

wait_for_interface() {
    local iface="$1"
    local timeout="${2:-20}"
    local count=0

    echo "Waiting for interface $iface..."

    while [ "$count" -lt "$timeout" ]; do
        if ip link show "$iface" >/dev/null 2>&1; then
            echo "Interface $iface is available."
            return 0
        fi

        sleep 1
        count=$((count + 1))
    done

    echo "Warning: Interface $iface not found after ${timeout}s."
    echo "Continuing anyway..."
}

pmc_query() {
    local query="$1"

    pmc -u -b 0 -t 1 "$query" 2>/dev/null || \
    pmc -u -b 0 "$query" 2>/dev/null || \
    true
}

is_abs_offset_within_limit() {
    local offset="$1"
    local max_offset="$2"

    awk -v off="$offset" -v max="$max_offset" '
        BEGIN {
            if (off !~ /^[-+]?[0-9]+([.][0-9]+)?$/) {
                exit 1
            }

            if (off < 0) {
                off = -off
            }

            if (off <= max) {
                exit 0
            }

            exit 1
        }
    '
}

wait_for_ptp4l_ready()
{
    local timeout_s="$PTP4L_READY_TIMEOUT"
    local good_samples="$PTP4L_READY_GOOD_SAMPLES"
    local max_offset="$PTP4L_READY_MAX_OFFSET"

    local start_time
    local now
    local elapsed
    local port_data
    local current_data
    local port_state
    local offset
    local good_count=0
    local progress progress_width=0

    echo "Waiting for ptp4l to reach stable SLAVE state..."
    echo "Required condition:"
    echo "  portState = SLAVE"
    echo "  abs(offsetFromMaster) <= $max_offset"
    echo "Required good samples: $good_samples"

    check_command pmc

    start_time=$(date +%s)

    while true; do
        now=$(date +%s)
        elapsed=$((now - start_time))

        if [ "$elapsed" -ge "$timeout_s" ]; then
            if [ "$progress_width" -gt 0 ]; then printf '\n'; fi
            echo "Error: ptp4l did not become ready within ${timeout_s}s."
            return 1
        fi

        port_data=$(pmc_query 'GET PORT_DATA_SET')
        current_data=$(pmc_query 'GET CURRENT_DATA_SET')

        port_state=$(echo "$port_data" | awk '$1 == "portState" {print $2; exit}')
        offset=$(echo "$current_data" | awk '$1 == "offsetFromMaster" {print $2; exit}')

        if [ "$port_state" = "SLAVE" ] && \
           is_abs_offset_within_limit "$offset" "$max_offset"; then

            good_count=$((good_count + 1))

        else
            good_count=0
        fi

        printf -v progress 'PTP [%02d/%ds] portState=%s offset=%s good=%d/%d' \
            "$elapsed" "$timeout_s" "${port_state:-unknown}" "${offset:-unknown}" \
            "$good_count" "$good_samples"
        if [ "${#progress}" -gt "$progress_width" ]; then progress_width=${#progress}; fi
        printf '\r%-*s' "$progress_width" "$progress"
        if [ "$good_count" -ge "$good_samples" ]; then
            printf '\n'
            echo "ptp4l is ready."
            return 0
        fi
        sleep 1
    done
}

run_board_setup() {
    local mode="$1"
    local setup_pid="" status

    echo
    echo "=========================================="
    echo "Step 1: Applying overlay and setting up board: $mode"
    echo "=========================================="

    check_executable "$BOARD_SETUP"

    cd "$SCRIPT_DIR"
    local board_ip
    case "$mode" in
        talker) board_ip="$TALKER_IP" ;;
        listener) board_ip="$LISTENER_IP" ;;
        bridge) board_ip="$BRIDGE_IP" ;;
    esac
    trap 'kill -TERM "$setup_pid" 2>/dev/null || true
        wait "$setup_pid" 2>/dev/null || true
        exit 130' INT
    trap 'kill -TERM "$setup_pid" 2>/dev/null || true
        wait "$setup_pid" 2>/dev/null || true
        exit 143' TERM
    trap 'kill -TERM "$setup_pid" 2>/dev/null || true
        wait "$setup_pid" 2>/dev/null || true
        exit 129' HUP
    "$BOARD_SETUP" "$mode" --ip "$board_ip/$PREFIX_LENGTH" "${BOARD_ARGS[@]}" &
    setup_pid=$!
    if wait "$setup_pid"; then status=0; else status=$?; fi
    trap - INT TERM HUP
    [ "$status" -eq 0 ] || return "$status"
    wait_for_interface "$PHC2SYS_IFACE" "$INTERFACE_READY_TIMEOUT"
}

start_talker_service() {
    local listener_ip="${1:-$DEFAULT_LISTENER_IP}"

    echo
    echo "=========================================="
    echo "Step 3: Starting TSN talker service"
    echo "=========================================="

    check_executable "$TALKER_SERVICE"

    cd "$SCRIPT_DIR"
    "$TALKER_SERVICE" start --motor-ip "$listener_ip" --motor-port "$MOTOR_PORT" \
        --uart-device "$UART_DEVICE" --uart-baud "$UART_BAUD" \
        --bridge-ip "$BRIDGE_IP" --source-ip "$TALKER_IP" --bridge-port "$BRIDGE_PORT" \
        --bridge-timeout "$BRIDGE_TIMEOUT" --bridge-poll-interval "$BRIDGE_POLL_INTERVAL" \
        --bridge-max-age "$BRIDGE_MAX_AGE"
}

start_listener_service() {
    echo
    echo "=========================================="
    echo "Step 3: Starting TSN listener service"
    echo "=========================================="

    check_executable "$LISTENER_SERVICE"

    cd "$SCRIPT_DIR"
    "$LISTENER_SERVICE" start
}

start_bridge_service() {
    check_executable "$BRIDGE_SERVICE"
    "$BRIDGE_SERVICE" start --bind-ip "$BRIDGE_IP" --talker-ip "$TALKER_IP" \
        --port "$BRIDGE_PORT" --timeout "$BRIDGE_REQUEST_TIMEOUT"
}

start_phc2sys() {
    echo
    echo "=========================================="
    echo "Step 4: Starting phc2sys"
    echo "=========================================="

    check_command phc2sys
    check_command pmc

    if ! ip link show "$PHC2SYS_IFACE" >/dev/null 2>&1; then
        echo "Warning: Interface $PHC2SYS_IFACE not found."
        echo "phc2sys may fail if $PHC2SYS_IFACE is not available."
    fi

    echo "Stopping any existing phc2sys instance..."
    pkill phc2sys 2>/dev/null || true

    if ! wait_for_ptp4l_ready; then
        echo "Warning: ptp4l is not ready."
        echo "phc2sys will not be started."
        exit 1
    fi

    echo "Starting phc2sys on interface $PHC2SYS_IFACE..."
    echo "Log file: $PHC2SYS_LOG"

    phc2sys -s "$PHC2SYS_IFACE" \
        -c CLOCK_REALTIME \
        -m \
        --transportSpecific 1 \
        -O 0 \
        -w > "$PHC2SYS_LOG" 2>&1 &

    sleep 1

    if pgrep -x phc2sys >/dev/null 2>&1; then
        echo "phc2sys started successfully."
        pgrep -a phc2sys || true
    else
        echo "Warning: phc2sys does not appear to be running."
        echo "Check log:"
        echo "  cat $PHC2SYS_LOG"
    fi
}

stop_all() {
    echo
    echo "=========================================="
    echo "Stopping TSN demo"
    echo "=========================================="

    # Stop register access before removing the bridge VLAN.
    if [ -f "$BRIDGE_SERVICE" ]; then
        bash "$BRIDGE_SERVICE" stop || return 1
    fi

    if [ -f "$TALKER_SERVICE" ]; then
        cd "$SCRIPT_DIR"
        "$TALKER_SERVICE" stop || return 1
    fi

    if [ -f "$LISTENER_SERVICE" ]; then
        cd "$SCRIPT_DIR"
        "$LISTENER_SERVICE" stop 2>/dev/null || true
    fi

    local cleanup_ok=1
    if [ -f "$BOARD_SETUP" ]; then
        cd "$SCRIPT_DIR"
        "$BOARD_SETUP" 0 "${BOARD_ARGS[@]}" || cleanup_ok=0
    fi

    echo "Stopping phc2sys..."
    pkill phc2sys 2>/dev/null || true

    # Generic UIO remains available; other devices may also use it.

    if [ "$cleanup_ok" -ne 1 ]; then
        echo "Error: Services stopped, but VLAN cleanup failed." >&2
        return 1
    fi
    echo "Stopped TSN demo services, VLAN configuration, and phc2sys."
}

show_status() {
    echo
    echo "=========================================="
    echo "TSN demo status"
    echo "=========================================="

    if [ -f "$BRIDGE_SERVICE" ]; then
        echo "Bridge register service:"
        bash "$BRIDGE_SERVICE" status || true
    fi

    if [ -f "$BOARD_SETUP" ]; then
        cd "$SCRIPT_DIR"
        "$BOARD_SETUP" status "${BOARD_ARGS[@]}"
    fi

    echo

    if [ -f "$TALKER_SERVICE" ]; then
        echo "Talker service:"
        cd "$SCRIPT_DIR"
        "$TALKER_SERVICE" status || true
    fi

    echo

    if [ -f "$LISTENER_SERVICE" ]; then
        echo "Listener service:"
        cd "$SCRIPT_DIR"
        "$LISTENER_SERVICE" status || true
    fi

    echo
    echo "Fabric UIO device status:"

    if find_fabric_uio; then
        echo "UIO name: $FABRIC_UIO_NAME"
        ls -l "$FABRIC_DEVICE"
        echo "MMIO base address and size are configured through Device Tree."
    else
        echo "UIO device '$FABRIC_UIO_NAME' is not available."
    fi

    echo
    echo "phc2sys status:"

    if pgrep -x phc2sys >/dev/null 2>&1; then
        echo "phc2sys is running:"
        pgrep -a phc2sys || true
    else
        echo "phc2sys is not running."
    fi

    echo

    if [ -f "$PHC2SYS_LOG" ]; then
        echo "Last 10 lines of $PHC2SYS_LOG:"
        tail -n 10 "$PHC2SYS_LOG" || true
    else
        echo "phc2sys log not found: $PHC2SYS_LOG"
    fi
}

usage() {
    echo "Usage:"
    echo "  $0 {talker [listener-ip]|listener|bridge|stop|status} [options]"
    echo "Options (current deployment defaults when omitted):"
    echo "  --talker-ip IP                 Talker IPv4 address ($TALKER_IP)"
    echo "  --listener-ip IP               Listener/motor IPv4 address ($LISTENER_IP)"
    echo "  --bridge-ip IP                 Bridge IPv4 address ($BRIDGE_IP)"
    echo "  --prefix-length N              Board subnet prefix ($PREFIX_LENGTH)"
    echo "  --interface IFACE              VLAN parent and FPGA MAC source ($INTERFACE)"
    echo "  --vlan-id N --pcp N --mtu N     Management VLAN ($VLAN_ID), PCP ($PCP), MTU ($MTU)"
    echo "  --mac-base-interface IFACE     MAC derivation base ($MAC_BASE_INTERFACE)"
    echo "  --mac-interfaces A,B,C         Ordered MAC targets, offsets +2/+3/+4 ($MAC_INTERFACES)"
    echo "  --mac-ready-timeout N          MAC readiness seconds ($MAC_READY_TIMEOUT)"
    echo "  --config-dir DIR               Traffic cfg directory ($CONFIG_DIR)"
    echo "  --overlay-file PATH            DT overlay ($OVERLAY_FILE)"
    echo "  --overlay-tool PATH            Executable overlay helper ($OVERLAY_TOOL)"
    echo "  --ptp-interface IFACE          phc2sys source (defaults to --interface)"
    echo "  --motor-port N                 Talker destination UDP port ($MOTOR_PORT)"
    echo "  --uart-device PATH             Talker UART ($UART_DEVICE)"
    echo "  --uart-baud N                  Talker UART baud ($UART_BAUD)"
    echo "  --bridge-port N                Bridge TCP port ($BRIDGE_PORT)"
    echo "  --bridge-timeout SECONDS       Talker TCP deadline ($BRIDGE_TIMEOUT)"
    echo "  --bridge-poll-interval SECONDS  Talker polling interval ($BRIDGE_POLL_INTERVAL)"
    echo "  --bridge-max-age SECONDS        Counter cache lifetime ($BRIDGE_MAX_AGE)"
    echo "  --bridge-request-timeout SEC   Bridge request deadline ($BRIDGE_REQUEST_TIMEOUT)"
    echo "  --interface-ready-timeout N    Interface readiness seconds ($INTERFACE_READY_TIMEOUT)"
    echo "  --ptp-ready-timeout N           PTP readiness seconds ($PTP4L_READY_TIMEOUT)"
    echo "  --ptp-good-samples N            Required stable PTP samples ($PTP4L_READY_GOOD_SAMPLES)"
    echo "  --ptp-max-offset N              Maximum PTP offset in ns ($PTP4L_READY_MAX_OFFSET)"
    echo "  -h, --help                     Show help without modifying hardware"
    echo
    echo "Custom IPs must be distinct and share the configured subnet."
    echo "Custom interfaces/VLAN/MTU must match the FPGA and external PTP configuration."
    echo "--vlan-id changes management networking, not fixed FPGA stream VLAN rules."
    echo "--motor-port changes the talker destination only; configure the listener separately."
    echo "With custom networking, repeat --interface/--vlan-id for stop and status."
    echo "Alternate --config-dir must also be the UART deployment directory for talker mode."
    echo
    echo "Examples:"
    echo "  sudo $0 talker"
    echo "  sudo $0 talker 192.168.13.20"
    echo "  sudo $0 listener"
    echo "  sudo $0 stop"
    echo "  sudo $0 status"
}

argument_error() {
    echo "Error: $*" >&2
    exit 2
}

parse_arguments() {
    ACTION="${1:-}"
    case "$ACTION" in
        ''|-h|--help) usage; exit 0 ;;
        talker|listener|bridge|stop|status) shift ;;
        *) argument_error "Unknown command: $ACTION" ;;
    esac
    # Preserve the shipped positional listener-IP syntax.
    if [ "$ACTION" = talker ] && [ "$#" -gt 0 ] && [[ "$1" != -* ]]; then
        LISTENER_IP="$1"
        shift
    fi
    while [ "$#" -gt 0 ]; do
        if [[ "$1" == --*=* ]]; then
            set -- "${1%%=*}" "${1#*=}" "${@:2}"
        fi
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --talker-ip|--listener-ip|--bridge-ip|--prefix-length|--interface|\
            --vlan-id|--pcp|--mtu|--mac-base-interface|--mac-interfaces|\
            --mac-ready-timeout|--config-dir|--overlay-file|--overlay-tool|--ptp-interface|\
            --motor-port|--uart-device|--uart-baud|--bridge-port|--bridge-timeout|\
            --bridge-poll-interval|--bridge-max-age|--bridge-request-timeout|\
            --interface-ready-timeout|\
            --ptp-ready-timeout|--ptp-good-samples|--ptp-max-offset)
                [ "$#" -ge 2 ] && [ -n "$2" ] && [[ "$2" != --* ]] || \
                    argument_error "$1 requires a value"
                ;;
            *) argument_error "Unknown option: $1" ;;
        esac
        case "$1" in
            --talker-ip) TALKER_IP="$2" ;;
            --listener-ip) LISTENER_IP="$2" ;;
            --bridge-ip) BRIDGE_IP="$2" ;;
            --prefix-length) PREFIX_LENGTH="$2" ;;
            --interface) INTERFACE="$2" ;;
            --vlan-id) VLAN_ID="$2" ;;
            --pcp) PCP="$2" ;;
            --mtu) MTU="$2" ;;
            --mac-base-interface) MAC_BASE_INTERFACE="$2" ;;
            --mac-interfaces) MAC_INTERFACES="$2" ;;
            --mac-ready-timeout) MAC_READY_TIMEOUT="$2" ;;
            --config-dir) CONFIG_DIR="$2" ;;
            --overlay-file) OVERLAY_FILE="$2" ;;
            --overlay-tool) OVERLAY_TOOL="$2" ;;
            --ptp-interface) PHC2SYS_IFACE="$2" ;;
            --motor-port) MOTOR_PORT="$2" ;;
            --uart-device) UART_DEVICE="$2" ;;
            --uart-baud) UART_BAUD="$2" ;;
            --bridge-port) BRIDGE_PORT="$2" ;;
            --bridge-timeout) BRIDGE_TIMEOUT="$2" ;;
            --bridge-poll-interval) BRIDGE_POLL_INTERVAL="$2" ;;
            --bridge-max-age) BRIDGE_MAX_AGE="$2" ;;
            --bridge-request-timeout) BRIDGE_REQUEST_TIMEOUT="$2" ;;
            --interface-ready-timeout) INTERFACE_READY_TIMEOUT="$2" ;;
            --ptp-ready-timeout) PTP4L_READY_TIMEOUT="$2" ;;
            --ptp-good-samples) PTP4L_READY_GOOD_SAMPLES="$2" ;;
            --ptp-max-offset) PTP4L_READY_MAX_OFFSET="$2" ;;
        esac
        shift 2
    done
    PHC2SYS_IFACE="${PHC2SYS_IFACE:-$INTERFACE}"
    check_command python3
    python3 - "$TALKER_IP" "$LISTENER_IP" "$BRIDGE_IP" "$PREFIX_LENGTH" \
        "$INTERFACE" "$MAC_BASE_INTERFACE" "$MAC_INTERFACES" "$PHC2SYS_IFACE" \
        "$VLAN_ID" "$PCP" "$MTU" "$MAC_READY_TIMEOUT" "$MOTOR_PORT" "$BRIDGE_PORT" \
        "$UART_BAUD" "$BRIDGE_TIMEOUT" "$BRIDGE_POLL_INTERVAL" "$BRIDGE_MAX_AGE" \
        "$BRIDGE_REQUEST_TIMEOUT" "$INTERFACE_READY_TIMEOUT" "$PTP4L_READY_TIMEOUT" \
        "$PTP4L_READY_GOOD_SAMPLES" "$PTP4L_READY_MAX_OFFSET" "$CONFIG_DIR" \
        "$UART_DEVICE" "$ACTION" <<'PY'
import os
import re
import socket
import sys
import termios

def integer(value, name, low, high):
    if not re.fullmatch(r"[0-9]+", value) or not low <= int(value) <= high:
        raise ValueError(f"{name} must be an integer in {low}..{high}")
    return int(value)

try:
    a = sys.argv[1:]
    addresses = []
    for value, name in zip(a[:3], ('talker-ip', 'listener-ip', 'bridge-ip')):
        try:
            packed = socket.inet_pton(socket.AF_INET, value)
        except OSError:
            raise ValueError(f"{name} must be an IPv4 literal") from None
        if packed == b'\0' * 4 or packed[0] >= 224:
            raise ValueError(f"{name} must be a unicast IPv4 address")
        addresses.append(int.from_bytes(packed, 'big'))
    if len(set(addresses)) != 3:
        raise ValueError('talker, listener, and bridge IP addresses must be distinct')
    prefix = integer(a[3], 'prefix-length', 1, 30)
    mask = (0xffffffff << (32 - prefix)) & 0xffffffff
    if len({ip & mask for ip in addresses}) != 1:
        raise ValueError('board IP addresses must share the configured subnet')
    if any(ip & ~mask in (0, ~mask & 0xffffffff) for ip in addresses):
        raise ValueError('board IP addresses cannot be subnet network/broadcast addresses')
    targets = a[6].split(',')
    for name in [a[4], a[5], a[7], *targets]:
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_-]{0,14}', name):
            raise ValueError(
                'interface names must be 1..15 plain letters, digits, underscores or hyphens')
    if len(targets) != 3 or len(set(targets)) != 3 or a[5] in targets:
        raise ValueError('mac-interfaces needs three unique targets excluding mac-base-interface')
    if a[25] in ('talker', 'listener', 'bridge') and a[4] not in targets:
        raise ValueError('startup interface must be included in mac-interfaces')
    for value, name, low, high in (
        (a[8], 'vlan-id', 1, 4094), (a[9], 'pcp', 0, 7), (a[10], 'mtu', 68, 65535),
        (a[11], 'mac-ready-timeout', 0, 3600), (a[12], 'motor-port', 1, 65535),
        (a[13], 'bridge-port', 1, 65535), (a[19], 'interface-ready-timeout', 1, 3600),
        (a[20], 'ptp-ready-timeout', 1, 3600), (a[21], 'ptp-good-samples', 1, 3600),
        (a[22], 'ptp-max-offset', 0, 2147483647)):
        integer(value, name, low, high)
    if len(f'{a[4]}.{int(a[8])}') > 15:
        raise ValueError('generated VLAN interface name must not exceed 15 characters')
    baud = integer(a[14], 'uart-baud', 1, 4000000)
    if (baud not in (9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600)
            or not hasattr(termios, f'B{baud}')):
        raise ValueError('uart-baud is not supported by the UART server')
    for value, name in zip(a[15:19], (
            'bridge-timeout', 'bridge-poll-interval', 'bridge-max-age', 'bridge-request-timeout')):
        if not 0 < float(value) <= 3600:
            raise ValueError(f'{name} must be finite and in (0, 3600] seconds')
    if float(a[17]) < float(a[16]):
        raise ValueError('bridge-max-age must be at least bridge-poll-interval')
    if not os.path.isdir(a[23]):
        raise ValueError('config-dir must be an existing directory')
    if not os.path.isabs(a[24]) or any(ord(c) < 32 for c in a[24]):
        raise ValueError('uart-device must be an absolute device path without control characters')
except (ValueError, OverflowError) as exc:
    sys.exit(f'Error: {exc}')
PY
    # Normalize decimal integers before shell arithmetic or downstream utilities.
    PREFIX_LENGTH=$((10#$PREFIX_LENGTH))
    VLAN_ID=$((10#$VLAN_ID))
    PCP=$((10#$PCP))
    MTU=$((10#$MTU))
    MAC_READY_TIMEOUT=$((10#$MAC_READY_TIMEOUT))
    INTERFACE_READY_TIMEOUT=$((10#$INTERFACE_READY_TIMEOUT))
    PTP4L_READY_TIMEOUT=$((10#$PTP4L_READY_TIMEOUT))
    PTP4L_READY_GOOD_SAMPLES=$((10#$PTP4L_READY_GOOD_SAMPLES))
    PTP4L_READY_MAX_OFFSET=$((10#$PTP4L_READY_MAX_OFFSET))
    CONFIG_DIR="$(cd "$CONFIG_DIR" && pwd)"
    [[ "$OVERLAY_FILE" == /* && "$OVERLAY_TOOL" == /* ]] || \
        argument_error "Overlay file and tool must be absolute paths"
    if [ "$ACTION" = talker ] && [ "$CONFIG_DIR" != "$SCRIPT_DIR" ]; then
        argument_error "Talker --config-dir must match the deployed UART directory ($SCRIPT_DIR)"
    fi
    BOARD_ARGS=(--interface "$INTERFACE" --vlan-id "$VLAN_ID" --pcp "$PCP" --mtu "$MTU"
        --mac-base-interface "$MAC_BASE_INTERFACE" --mac-interfaces "$MAC_INTERFACES"
        --mac-ready-timeout "$MAC_READY_TIMEOUT" --config-dir "$CONFIG_DIR"
        --overlay-file "$OVERLAY_FILE" --overlay-tool "$OVERLAY_TOOL")
}

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    return 0
fi
parse_arguments "$@"

case "$ACTION" in
    talker)
        check_root

        run_board_setup talker
        check_fabric_uio
        start_talker_service "$LISTENER_IP"
        start_phc2sys

        echo
        echo "=========================================="
        echo "Talker configuration complete"
        echo "=========================================="
        echo "Listener IP: $LISTENER_IP"
        echo "phc2sys log: $PHC2SYS_LOG"
        ;;

    listener)
        check_root

        run_board_setup listener
        check_fabric_uio
        start_listener_service
        start_phc2sys

        echo
        echo "=========================================="
        echo "Listener configuration complete"
        echo "=========================================="
        echo "phc2sys log: $PHC2SYS_LOG"
        ;;

    bridge)
        check_root
        run_board_setup bridge
        start_bridge_service
        ;;

    stop)
        check_root
        stop_all
        ;;

    status)
        show_status
        ;;

    *)
        usage
        exit 1
        ;;
esac
