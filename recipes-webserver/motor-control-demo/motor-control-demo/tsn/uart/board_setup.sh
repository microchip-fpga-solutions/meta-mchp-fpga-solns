#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# board_setup.sh - Create/Delete VLAN interface + start services
# Startup roles apply the overlay before MAC setup, VLAN creation, and services.
#
# Usage:
#   ./board_setup.sh talker     (create VLAN, IP=192.168.13.10, start PTP + motor listener)
#   ./board_setup.sh listener   (create VLAN, IP=192.168.13.20, start ptp-pi)
#   ./board_setup.sh bridge     (create VLAN/IP=192.168.13.30, MAC/forwarding)
#   ./board_setup.sh 0          (delete VLAN, kill services)
#   ./board_setup.sh status     (show interface status)
#   ./board_setup.sh            (help)

IFACE="eth1"
VLAN_ID=2
PCP=2
MTU=1400
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$SCRIPT_DIR"
NET_SYSFS="/sys/class/net"
MAC_BASE_IFACE="eth0"
CORETSE_IFACES=(eth1 eth2 eth3)
MAC_READY_TIMEOUT=20
OVERLAY_FILE="/boot/mpfs_motor_control_bldc_tsn.dtbo"
OVERLAY_TOOL="/opt/microchip/dt-overlays/overlay.sh"

usage() {
    echo "Usage: $0 ROLE [--ip CIDR --interface IFACE --vlan-id ID --pcp PCP --mtu MTU"
    echo "       --mac-base-interface IFACE --mac-interfaces IFACE1,IFACE2,IFACE3"
    echo "       --mac-ready-timeout SECONDS --config-dir DIR" \
        "--overlay-file PATH --overlay-tool PATH]"
    echo "  ROLE: talker, listener, bridge, 0 (delete VLAN and kill services), status"
    echo "  Defaults: talker/listener/bridge IP 192.168.13.10/.20/.30 with /24;"
    echo "            interface eth1, management VLAN 2, PCP 2, MTU 1400;"
    echo "            MAC base eth0, targets eth1,eth2,eth3, timeout 20 seconds;"
    echo "            config directory $SCRIPT_DIR"
    echo "  --overlay-file PATH: DT overlay (default: $OVERLAY_FILE)"
    echo "  --overlay-tool PATH: executable overlay helper (default: $OVERLAY_TOOL)"
    echo "  Overlay options require absolute paths; only startup roles apply the overlay."
    echo "  Safe plain interface names only; MAC targets must be three unique names,"
    echo "  exclude the base, and include the startup interface. Timeout: 0..3600."
    echo "  VLAN: 1..4094; PCP: 0..7; MTU: 68..65535. --ip requires IPv4 CIDR."
    echo "  --vlan-id changes only the Linux management VLAN, not fixed FPGA VLAN 2"
    echo "  programming. The FPGA hardware configuration must match custom deployments."
}

valid_interface() {
    [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,14}$ ]]
}

valid_number() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= $2 && 10#$1 <= $3 ))
}

parse_args() {
    ROLE="$1"
    shift
    case "$ROLE" in
        talker) IP_ADDR="192.168.13.10/24" ;;
        listener) IP_ADDR="192.168.13.20/24" ;;
        bridge) IP_ADDR="192.168.13.30/24" ;;
        0|status) IP_ADDR="" ;;
        *) echo "Error: Unknown role: $ROLE" >&2; return 1 ;;
    esac
    local option targets="eth1,eth2,eth3" iface other found=0
    while [ "$#" -gt 0 ]; do
        if [[ "$1" == --*=* ]]; then
            set -- "${1%%=*}" "${1#*=}" "${@:2}"
        fi
        option="$1"
        case "$option" in
            -h|--help) usage; exit 0 ;;
            --ip|--interface|--vlan-id|--pcp|--mtu|--mac-base-interface|--mac-interfaces|\
            --mac-ready-timeout|--config-dir|--overlay-file|--overlay-tool)
                [ "$#" -ge 2 ] && [ -n "$2" ] || {
                    echo "Error: Missing value for $option" >&2
                    return 1
                }
                case "$option" in
                    --ip) IP_ADDR="$2" ;;
                    --interface) IFACE="$2" ;;
                    --vlan-id) VLAN_ID="$2" ;;
                    --pcp) PCP="$2" ;;
                    --mtu) MTU="$2" ;;
                    --mac-base-interface) MAC_BASE_IFACE="$2" ;;
                    --mac-interfaces) targets="$2" ;;
                    --mac-ready-timeout) MAC_READY_TIMEOUT="$2" ;;
                    --config-dir) CONFIG_DIR="$2" ;;
                    --overlay-file) OVERLAY_FILE="$2" ;;
                    --overlay-tool) OVERLAY_TOOL="$2" ;;
                esac
                shift 2 ;;
            *) echo "Error: Unknown option: $option" >&2; return 1 ;;
        esac
    done
    valid_interface "$IFACE" && valid_interface "$MAC_BASE_IFACE" || {
        echo "Error: Invalid interface name" >&2; return 1;
    }
    valid_number "$VLAN_ID" 1 4094 && valid_number "$PCP" 0 7 &&
        valid_number "$MTU" 68 65535 && valid_number "$MAC_READY_TIMEOUT" 0 3600 || {
        echo "Error: Invalid VLAN, PCP, MTU, or MAC timeout range" >&2; return 1;
    }
    VLAN_ID=$((10#$VLAN_ID))
    PCP=$((10#$PCP))
    MTU=$((10#$MTU))
    MAC_READY_TIMEOUT=$((10#$MAC_READY_TIMEOUT))
    [[ "$targets" =~ ^[^,]+,[^,]+,[^,]+$ ]] || {
        echo "Error: MAC targets must contain exactly three interface names" >&2; return 1;
    }
    IFS=, read -r -a CORETSE_IFACES <<< "$targets"
    local -a seen=()
    for iface in "${CORETSE_IFACES[@]}"; do
        valid_interface "$iface" && [ "$iface" != "$MAC_BASE_IFACE" ] || {
            echo "Error: Invalid MAC target or target equals base: $iface" >&2; return 1;
        }
        for other in "${seen[@]}"; do
            [ "$iface" != "$other" ] || {
                echo "Error: Duplicate MAC target: $iface" >&2
                return 1
            }
        done
        seen+=("$iface")
        [ "$iface" != "$IFACE" ] || found=1
    done
    case "$ROLE" in
        talker|listener|bridge)
            [ "$found" -eq 1 ] || {
                echo "Error: Startup interface must be in MAC targets" >&2
                return 1
            }
            ;;
    esac
    if [ -n "$IP_ADDR" ]; then
        python3 - "$IP_ADDR" <<'PY' || return 1
import re
import socket
import sys
try:
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){3}/[0-9]{1,2}", sys.argv[1]):
        raise ValueError("expected IPv4 CIDR")
    address, prefix = sys.argv[1].split("/")
    packed = socket.inet_pton(socket.AF_INET, address)
    if not 1 <= int(prefix) <= 32:
        raise ValueError("invalid prefix")
    if packed == b'\0' * 4 or packed[0] >= 224:
        raise ValueError("expected unicast address")
    if int(prefix) <= 30:
        host_mask = (1 << (32 - int(prefix))) - 1
        if int.from_bytes(packed, 'big') & host_mask in (0, host_mask):
            raise ValueError("network or broadcast address")
except (OSError, ValueError):
    sys.exit("Error: Invalid IPv4 CIDR")
PY
    fi
    [ -d "$CONFIG_DIR" ] && [ -r "$CONFIG_DIR" ] && [ -x "$CONFIG_DIR" ] || {
        echo "Error: Config directory is not accessible: $CONFIG_DIR" >&2; return 1;
    }
    VLAN_IFACE="${IFACE}.${VLAN_ID}"
    [ "${#VLAN_IFACE}" -le 15 ] || {
        echo "Error: VLAN interface name exceeds 15 characters" >&2
        return 1
    }
    [[ "$OVERLAY_FILE" == /* && "$OVERLAY_TOOL" == /* ]] || {
        echo "Error: Overlay file and tool must be absolute paths" >&2; return 1;
    }
}

valid_unicast_mac() {
    [[ "$1" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] &&
        [ "$1" != "00:00:00:00:00:00" ] && (( (16#${1:0:2} & 1) == 0 ))
}

ensure_coretse_macs() (
    # This worker owns only its per-interface cleanup, not the caller's global default.
    trap - EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    local attempt base_mac actual_mac expected_mac last ipv6_saved iface index ready
    local -a expected_macs=()
    for ((attempt=0; attempt<=MAC_READY_TIMEOUT; attempt++)); do
        ready=1
        if ! [ -r "$NET_SYSFS/$MAC_BASE_IFACE/address" ] ||
           ! IFS= read -r base_mac < "$NET_SYSFS/$MAC_BASE_IFACE/address" ||
           [ -z "$base_mac" ]; then
            ready=0
        fi
        for iface in "${CORETSE_IFACES[@]}"; do
            if ! [ -r "$NET_SYSFS/$iface/address" ] ||
               ! IFS= read -r actual_mac < "$NET_SYSFS/$iface/address" || [ -z "$actual_mac" ]; then
                ready=0
                break
            fi
        done
        [ "$ready" -eq 0 ] || break
        if [ "$attempt" -eq "$MAC_READY_TIMEOUT" ]; then
            echo "Error: $MAC_BASE_IFACE/${CORETSE_IFACES[*]}" \
                "MAC addresses not ready within ${MAC_READY_TIMEOUT}s." >&2
            exit 1
        fi
        sleep 1
    done
    base_mac="${base_mac,,}"
    if ! valid_unicast_mac "$base_mac"; then
        echo "Error: Invalid $MAC_BASE_IFACE base MAC: $base_mac" >&2
        exit 1
    fi
    # Validate all three targets before changing any NIC.
    for index in "${!CORETSE_IFACES[@]}"; do
        last=$(( (16#${base_mac##*:} + index + 2) & 0xff ))
        printf -v expected_mac '%s:%02x' "${base_mac%:*}" "$last"
        if ! valid_unicast_mac "$expected_mac"; then
            echo "Error: Invalid derived ${CORETSE_IFACES[index]} MAC: $expected_mac" >&2
            exit 1
        fi
        expected_macs+=("$expected_mac")
    done

    for index in "${!CORETSE_IFACES[@]}"; do
        iface="${CORETSE_IFACES[index]}"
        expected_mac="${expected_macs[index]}"
        IFS= read -r actual_mac < "$NET_SYSFS/$iface/address" || exit 1
        if [ "${actual_mac,,}" = "$expected_mac" ]; then
            echo "$iface MAC already correct: $expected_mac"
            continue
        fi
        echo "Correcting $iface MAC: $actual_mac -> $expected_mac"
        ipv6_saved=$(sysctl -n "net.ipv6.conf.${iface}.disable_ipv6") || exit 1
        case "$ipv6_saved" in
            0|1) ;;
            *) echo "Error: Invalid IPv6 setting for $iface" >&2; exit 1 ;;
        esac
        # Cleanup is local to this NIC; global IPv6 defaults remain untouched.
        trap 'sysctl -qw "net.ipv6.conf.${iface}.disable_ipv6=$ipv6_saved"' EXIT
        sysctl -qw "net.ipv6.conf.${iface}.disable_ipv6=1" || exit 1
        ip link set dev "$iface" down || exit 1
        ip link set dev "$iface" address "$expected_mac" || exit 1
        sysctl -qw "net.ipv6.conf.${iface}.disable_ipv6=$ipv6_saved" || exit 1
        trap - EXIT
        ip link set dev "$iface" up || exit 1
        if ! IFS= read -r actual_mac < "$NET_SYSFS/$iface/address" ||
           [ "${actual_mac,,}" != "$expected_mac" ]; then
            echo "Error: $iface MAC verification failed;" \
                "expected $expected_mac, read $actual_mac" >&2
            ip link set dev "$iface" down 2>/dev/null || true
            exit 1
        fi
        echo "$iface MAC verified: $expected_mac"
    done
)

initialize_board() {
    local ipv6_saved iface index setting status attempt monitor_saved=0
    local -a interface_ipv6=() interface_present=()
    if [[ "$-" == *m* ]]; then monitor_saved=1; fi
    [ -f "$OVERLAY_FILE" ] && [ -r "$OVERLAY_FILE" ] || {
        echo "Error: Overlay is not readable: $OVERLAY_FILE" >&2; exit 1;
    }
    [ -f "$OVERLAY_TOOL" ] && [ -x "$OVERLAY_TOOL" ] || {
        echo "Error: Overlay helper is not executable: $OVERLAY_TOOL" >&2; exit 1;
    }
    ipv6_saved=$(sysctl -n net.ipv6.conf.default.disable_ipv6) || exit 1
    case "$ipv6_saved" in
        0|1) ;;
        *) echo "Error: Invalid default IPv6 setting" >&2; exit 1 ;;
    esac
    for iface in "${CORETSE_IFACES[@]}"; do
        setting="$ipv6_saved"
        if [ -d "$NET_SYSFS/$iface" ]; then
            setting=$(sysctl -n "net.ipv6.conf.${iface}.disable_ipv6") || exit 1
            interface_present+=(1)
        else
            interface_present+=(0)
        fi
        case "$setting" in
            0|1) interface_ipv6+=("$setting") ;;
            *) echo "Error: Invalid IPv6 setting for $iface" >&2; exit 1 ;;
        esac
    done
    # New ports must not generate link-local addresses from their initial duplicate MACs.
    # EXIT runs after function locals unwind, so its cleanup state must outlive this function.
    BOARD_INIT_IPV6_SAVED="$ipv6_saved"
    BOARD_INIT_CHILD_PID=""
    trap 'status=$?
        if [ -n "$BOARD_INIT_CHILD_PID" ]; then
            kill -TERM -- "-$BOARD_INIT_CHILD_PID" 2>/dev/null || true
            for attempt in {1..20}; do
                kill -0 -- "-$BOARD_INIT_CHILD_PID" 2>/dev/null || break
                sleep 0.1
            done
            if kill -0 -- "-$BOARD_INIT_CHILD_PID" 2>/dev/null; then
                kill -KILL -- "-$BOARD_INIT_CHILD_PID" 2>/dev/null || true
            fi
            wait "$BOARD_INIT_CHILD_PID" 2>/dev/null || true
        fi
        sysctl -qw "net.ipv6.conf.default.disable_ipv6=$BOARD_INIT_IPV6_SAVED" || {
            echo "Error: Failed to restore default IPv6 setting" >&2; status=1;
        }
        exit "$status"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    sysctl -qw net.ipv6.conf.default.disable_ipv6=1 || exit 1
    echo "Applying overlay: $OVERLAY_FILE"
    # Match overlay.sh's /boot + basename calling convention, including custom paths.
    # Give each startup job its own process group so cancellation also reaches its children.
    set -m
    (
        trap - EXIT INT TERM HUP
        cd "$(dirname "$OVERLAY_FILE")" && exec "$OVERLAY_TOOL" "${OVERLAY_FILE##*/}"
    ) &
    BOARD_INIT_CHILD_PID=$!
    if [ "$monitor_saved" -eq 0 ]; then set +m; fi
    if wait "$BOARD_INIT_CHILD_PID"; then
        BOARD_INIT_CHILD_PID=""
    else
        BOARD_INIT_CHILD_PID=""
        echo "Error: Failed to apply overlay: $OVERLAY_FILE" >&2; exit 1;
    fi
    set -m
    ensure_coretse_macs &
    BOARD_INIT_CHILD_PID=$!
    if [ "$monitor_saved" -eq 0 ]; then set +m; fi
    if wait "$BOARD_INIT_CHILD_PID"; then
        BOARD_INIT_CHILD_PID=""
    else
        BOARD_INIT_CHILD_PID=""
        exit 1
    fi
    for index in "${!CORETSE_IFACES[@]}"; do
        iface="${CORETSE_IFACES[index]}"
        # A newly probed port may already have the right MAC but still be down.
        if [ "${interface_present[index]}" -eq 0 ]; then
            ip link set dev "$iface" up || exit 1
        fi
        sysctl -qw "net.ipv6.conf.${iface}.disable_ipv6=${interface_ipv6[index]}" || exit 1
    done
    sysctl -qw "net.ipv6.conf.default.disable_ipv6=$ipv6_saved" || exit 1
    trap - EXIT INT TERM HUP
    unset BOARD_INIT_IPV6_SAVED BOARD_INIT_CHILD_PID
}

# Keep MAC readiness helpers available to callers that source this script.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    return 0
fi
if [ "$#" -eq 0 ] || [ "$1" = "--help" ] || [ "$1" = "-h" ]; then
    usage
    exit 0
fi
parse_args "$@" || exit 1

case "$ROLE" in
    talker)
        initialize_board || exit 1
        echo "Step 2: Configuring VLAN/IP (talker)"
        echo "Creating VLAN interface: $VLAN_IFACE (talker)"
        ip link add link "$IFACE" name "$VLAN_IFACE" type vlan id "$VLAN_ID" \
            egress-qos-map "0:$PCP" || exit 1
        sleep 1
        ip link set dev "$VLAN_IFACE" up || exit 1
        sleep 1
        ip addr add "$IP_ADDR" dev "$VLAN_IFACE" || exit 1
        sleep 1
        ip link set dev "$VLAN_IFACE" mtu "$MTU" || exit 1
        sleep 1
        echo "  Interface : $VLAN_IFACE"
        echo "  VLAN ID   : $VLAN_ID"
        echo "  PCP       : $PCP"
        echo "  IP        : $IP_ADDR"
        python3 "${SCRIPT_DIR}/setup_tsn_mac.py" talker \
            --interface "$IFACE" --config-dir "$CONFIG_DIR" || exit 1
        # Start ptp-pi (launches ptp4l as PTP slave)
        cd /opt/microchip/ptp-pi-controller/ && ./ptp-pi > /dev/null 2>&1 &
        echo "  ptp-pi started (PID: $!)"
        cd "$SCRIPT_DIR"
        # Start PTP reader and motor params listener
        "${SCRIPT_DIR}/ptp_reader.sh" &
        echo "  ptp_reader.sh started (PID: $!)"
        python3 "${SCRIPT_DIR}/get_motor_params.py" &
        echo "  get_motor_params.py started (PID: $!)"
        echo "Done."
        ;;
    listener)
        initialize_board || exit 1
        echo "Step 2: Configuring VLAN/IP (listener)"
        echo "Creating VLAN interface: $VLAN_IFACE (listener)"
        ip link add link "$IFACE" name "$VLAN_IFACE" type vlan id "$VLAN_ID" \
            egress-qos-map "0:$PCP" || exit 1
        sleep 1
        ip link set dev "$VLAN_IFACE" up || exit 1
        sleep 1
        ip addr add "$IP_ADDR" dev "$VLAN_IFACE" || exit 1
        sleep 1
        ip link set dev "$VLAN_IFACE" mtu "$MTU" || exit 1
        sleep 1
        echo "  Interface : $VLAN_IFACE"
        echo "  VLAN ID   : $VLAN_ID"
        echo "  PCP       : $PCP"
        echo "  IP        : $IP_ADDR"
        python3 "${SCRIPT_DIR}/setup_tsn_mac.py" listener \
            --interface "$IFACE" --config-dir "$CONFIG_DIR" || exit 1
        # Start ptp-pi and phc2sys
        cd /opt/microchip/ptp-pi-controller/ && ./ptp-pi > /dev/null 2>&1 &
        echo "  ptp-pi started (PID: $!)"
        echo "Done."
        ;;
    bridge)
        initialize_board || exit 1
        echo "Step 2: Configuring VLAN/IP (bridge)"
        echo "Creating VLAN interface: $VLAN_IFACE (bridge)"
        ip link add link "$IFACE" name "$VLAN_IFACE" type vlan id "$VLAN_ID" \
            egress-qos-map "0:$PCP" || exit 1
        sleep 1
        ip link set dev "$VLAN_IFACE" up || exit 1
        sleep 1
        ip addr add "$IP_ADDR" dev "$VLAN_IFACE" || exit 1
        sleep 1
        ip link set dev "$VLAN_IFACE" mtu "$MTU" || exit 1
        sleep 1
        echo "  Interface : $VLAN_IFACE"
        echo "  VLAN ID   : $VLAN_ID"
        echo "  PCP       : $PCP"
        echo "  IP        : $IP_ADDR"
        python3 "${SCRIPT_DIR}/setup_tsn_mac.py" bridge \
            --interface "$IFACE" --config-dir "$CONFIG_DIR" || exit 1
        echo "Bridge VLAN/IP and MAC/forwarding registers configured."
        ;;
    0)
        echo "Deleting VLAN interface: $VLAN_IFACE"
        # Repeated stop must still clean up services when the VLAN is absent.
        cleanup_ok=1
        if ip link show "$VLAN_IFACE" >/dev/null 2>&1; then
            ip link set "$VLAN_IFACE" down || cleanup_ok=0
            ip link del "$VLAN_IFACE" || cleanup_ok=0
        fi
        # Kill services
        pkill -f "ptp_reader.sh" 2>/dev/null
        pkill -f "get_motor_params.py" 2>/dev/null
        pkill -f "ptp-pi" 2>/dev/null
        echo "  Services killed"
        echo "Done."
        [ "$cleanup_ok" -eq 1 ] || exit 1
        ;;
    status)
        if ip link show "$VLAN_IFACE" > /dev/null 2>&1; then
            echo "$VLAN_IFACE exists:"
            ip addr show "$VLAN_IFACE" || exit 1
        else
            echo "$VLAN_IFACE does not exist"
        fi
        echo
        echo "Services:"
        pgrep -af ptp_reader || echo "  ptp_reader.sh: not running"
        pgrep -af get_motor_params || echo "  get_motor_params.py: not running"
        pgrep -af ptp-pi || echo "  ptp-pi: not running"
        ;;
esac
