#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""
uart_server.py - TSN UART Server
Uses libregaccess.so for hardware register access (volatile 32-bit transactions).
Fabric traffic registers use generic UIO, discovered by name fabric_traffic_gen.

Usage:
    sudo python3 uart_server.py                                    (defaults)
    sudo python3 uart_server.py /dev/ttyS2 115200                  (custom UART)
    sudo python3 uart_server.py --motor-ip=192.168.13.20           (motor board IP)
    sudo python3 uart_server.py --motor-port=5000                  (motor UDP port)
    sudo python3 uart_server.py --uart-device /dev/ttyS2 --uart-baud 115200
    sudo python3 uart_server.py --bridge-ip 192.168.13.30 --source-ip 192.168.13.10
    sudo python3 uart_server.py -h                                 (help)

Opcodes:
    0x30  No Mode                   payload: 01=apply
    0x31  Normal Traffic Mode       payload: 01=apply
    0x32  Critical Traffic Mode     payload: 01=apply
    0x33  Mixed Mode                payload: 01=apply
    0x34  Mixed + TSN Mode          payload: 01=apply
    0x35  Mixed + TSN + FRER Mode   payload: 01=apply
    0x36  Ring Topology + TSN + FRER payload: 01=apply
    0x60  Start/Stop Graph           payload: 01=start,  00=stop
          Graph output: 8 big-endian u32s (6 local, bridge 0x790, bridge 0x798).
          Bridge fields are zero outside ring mode or when unavailable.

Frame format:
    [0xA5] [0x5A] [LEN] [OPCODE] [PAYLOAD...]
    LEN = 1 (opcode) + payload_length

Control file types:
    .cfg : Register address/value pairs, executed by Python directly
    .sh  : Shell script, executed via subprocess
"""

import os
import sys
import struct
import time
import select
import subprocess
import threading
import termios
import argparse
import ctypes
import socket
import signal
from contextlib import nullcontext
from collections import defaultdict

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))

# ============================================================================
# Configuration
# ============================================================================

UART_DEVICE = "/dev/ttyS1"
UART_BAUD = 115200
BRIDGE_IP = "192.168.13.30"
TALKER_IP = "192.168.13.10"
BRIDGE_PORT = 5366
BRIDGE_TIMEOUT = 0.5
BRIDGE_POLL_INTERVAL = 1.0
BRIDGE_MAX_AGE = 2.0
SUPPORTED_BAUD = (9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600)

# ============================================================================
# cfg BASE directive: recognized names that switch to TRAFFIC window
# ============================================================================
TRAFFIC_BASE_NAMES = {'TRAFFIC_BASE'}

# ============================================================================
# Stream Sources Configuration
# Each entry: (name, type, source, interval_ms, opcode, auto)
#
# Types: 'reg'  = hardware register address
#        'file' = read integer from file
#        'func' = call time.time()
#
# Rules:
#   - All entries with same opcode MUST have same interval_ms
#   - All entries with same opcode MUST have same auto value
#   - auto=True  : starts streaming immediately with server
#   - auto=False : starts only when GUI sends enable command
# ============================================================================

STREAM_SOURCES_COMMON = [
    # --- 0x62: Motor data, 200ms, auto-start ---
    ('MOTOR_SPEED', 'file', '/tmp/motor.speed',      200,  0x62, True),
    ('MOTOR_DIR',   'file', '/tmp/motor.direction',  200,  0x62, True),
    # --- 0x61: Time and PTP offset, 1000ms, auto-start ---
    ('TIME_OF_DAY', 'func', None,                    1000, 0x61, True),
    ('PTP_OFFSET',  'file', '/tmp/current_offset',   1000, 0x61, True),
]

GRAPH_SOURCES_DEFAULT = [
    ('Q1_PKT_SENT', 'reg',  0x648,                   1000, 0x60, False),
    ('Q2_PKT_SENT', 'reg',  0x650,                   1000, 0x60, False),
    ('Q1_PKT_DROP', 'reg',  0x608,                   1000, 0x60, False),
    ('Q2_PKT_DROP', 'reg',  0x610,                   1000, 0x60, False),
    ('TX_PORT0',    'reg',  0x720,                   1000, 0x60, False),
    ('TX_PORT1',    'reg',  0x728,                   1000, 0x60, False),
]

GRAPH_SOURCES_FRER = [
    ('Q2_PKT_SENT', 'reg',  0x650,                   1000, 0x60, False),
    ('Q1_PKT_SENT', 'reg',  0x648,                   1000, 0x60, False),
    ('Q2_PKT_DROP', 'reg',  0x610,                   1000, 0x60, False),
    ('Q1_PKT_DROP', 'reg',  0x608,                   1000, 0x60, False),
    ('TX_PORT0',    'reg',  0x720,                   1000, 0x60, False),
    ('TX_PORT1',    'reg',  0x728,                   1000, 0x60, False),
]

STREAM_SOURCES = STREAM_SOURCES_COMMON + GRAPH_SOURCES_DEFAULT

SCRIPTS = {
    0x30: {
        1: """
        {script_dir}/stop_traffic.cfg,
        {script_dir}/mode0.cfg,
        {script_dir}/stop_motor.sh --ip {motor_ip} --port {motor_port}
        """,
    },
    0x31: {
        1: """
        {script_dir}/mode1.cfg,
        {script_dir}/stop_traffic.cfg,
        {script_dir}/stop_motor.sh --ip {motor_ip} --port {motor_port},
        {script_dir}/start_traffic.cfg
        """,
    },
    0x32: {
        1: """
        {script_dir}/stop_traffic.cfg,
        {script_dir}/mode2.cfg,
        {script_dir}/run_motor.sh --ip {motor_ip} --port {motor_port}
        """,
    },
    0x33: {
        1: """
        {script_dir}/stop_traffic.cfg,
        {script_dir}/run_motor.sh --ip {motor_ip} --port {motor_port},
        {script_dir}/mode3.cfg,
        {script_dir}/start_traffic.cfg
        """,
    },
    0x34: {
        1: """
        {script_dir}/stop_traffic.cfg,
        {script_dir}/stop_motor.sh --ip {motor_ip} --port {motor_port},
        {script_dir}/update_basetime.sh mode4,
        {script_dir}/mode4.cfg,
        {script_dir}/run_motor.sh --ip {motor_ip} --port {motor_port},
        {script_dir}/start_traffic.cfg
        """,
    },
    0x35: {
        1: """
        {script_dir}/stop_traffic.cfg,
        {script_dir}/stop_motor.sh --ip {motor_ip} --port {motor_port},
        {script_dir}/update_basetime.sh mode5,
        {script_dir}/mode5.cfg,
        {script_dir}/run_motor.sh --ip {motor_ip} --port {motor_port},
        {script_dir}/start_traffic.cfg
        """,
    },
    0x36: {
        1: """
        {script_dir}/stop_traffic.cfg,
        {script_dir}/stop_motor.sh --ip {motor_ip} --port {motor_port},
        {script_dir}/update_basetime.sh mode6,
        {script_dir}/mode6.cfg,
        {script_dir}/run_motor.sh --ip {motor_ip} --port {motor_port}
        """,
    },
}

# ============================================================================
# Protocol
# ============================================================================

SYNC_1 = 0xA5
SYNC_2 = 0x5A

OP_GRAPH  = 0x60
OP_STATUS = 0x61
OP_PTP    = 0x62

CONTROL_OPCODES = {0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36}

OPCODE_NAMES = {
    0x30: "No Mode",
    0x31: "Normal Traffic Mode",
    0x32: "Critical Traffic Mode",
    0x33: "Mixed Mode",
    0x34: "Mixed + TSN Mode",
    0x35: "Mixed + TSN + FRER Mode",
    0x36: "Ring Topology + TSN + FRER",
}

RESP_OK      = b'\x00'
RESP_ERR     = b'\x01'
RESP_UNKNOWN = b'\xFF'

# ============================================================================
# Globals
# ============================================================================

g_uart_fd   = -1
g_uart_lock = threading.Lock()
g_regs      = None
g_running   = True
g_streaming = False
g_motor_ip   = "192.168.13.20"
g_motor_port = 5000
g_graph_sources = GRAPH_SOURCES_DEFAULT
g_ring_enabled = False
g_ring_lock = threading.Lock()
g_ring_generation = 0
g_bridge_values = (0, 0)
g_bridge_ok = False
g_bridge_sample_time = 0.0
g_bridge_stop = threading.Event()

# ============================================================================
# Banner and Help
# ============================================================================

def print_banner():
    active_sources = STREAM_SOURCES_COMMON + g_graph_sources
    groups = defaultdict(list)
    for entry in active_sources:
        name, stype, source, interval_ms, opcode, auto = entry
        groups[(interval_ms, opcode, auto)].append(name)
    print()
    print("=" * 62)
    print("  TSN - UART Demo")
    print("=" * 62)
    print(f"  UART        : {UART_DEVICE} @ {UART_BAUD}")
    print(f"  Register I/O: libregaccess.so (volatile 32-bit)")
    print(f"  Motor IP    : {g_motor_ip}")
    print(f"  Motor Port  : {g_motor_port}")
    print(f"  Bridge      : {BRIDGE_IP}:{BRIDGE_PORT} (ring graph only)")
    print(f"  Responses   : 0x00=OK  0x01=ERR  0xFF=Unknown opcode")
    print(f"  Stream groups:")
    for (interval_ms, opcode, auto), names in sorted(groups.items()):
        if opcode == OP_GRAPH:
            names = names + ['BRIDGE_0x790', 'BRIDGE_0x798']
        mode = "auto" if auto else "on-command"
        print(f"    0x{opcode:02X} every {interval_ms}ms ({mode}): {names}")
    print("=" * 62)


def print_help():
    print_banner()
    print()
    print(f"  {'Opcode':<8} {'Command':<22} {'Payload':<18} {'Response'}")
    print(f"  {'------':<8} {'-------':<22} {'-------':<18} {'--------'}")
    print(f"  0x30     No Mode               01=apply            [00] | [01]")
    print(f"  0x31     Normal Traffic         01=apply            [00] | [01]")
    print(f"  0x32     Critical Traffic       01=apply            [00] | [01]")
    print(f"  0x33     Mixed Mode             01=apply            [00] | [01]")
    print(f"  0x34     Mixed + TSN            01=apply            [00] | [01]")
    print(f"  0x35     Mixed + TSN + FRER     01=apply            [00] | [01]")
    print(f"  0x36     Ring + TSN + FRER      01=apply            [00] | [01]")
    print(f"  0x60     Graph Start/Stop      01=start 00=stop    [00] | [01]")
    print("           Graph data: 8 u32s, final 2 zero unless ring reads succeed")
    print(f"  0x61     Time + PTP Offset     auto   [time][offset]")
    print(f"  0x62     Motor Data            auto   [speed][dir]")
    print()
    print("  Usage:")
    print("    sudo python3 uart_server.py                                (defaults)")
    print("    sudo python3 uart_server.py /dev/ttyS2 115200              (custom UART)")
    print("    sudo python3 uart_server.py --motor-ip=192.168.13.20       (motor board IP)")
    print("    sudo python3 uart_server.py --motor-port=5000             (motor board UDP port)")
    print("    sudo python3 uart_server.py -h                             (this help)")
    print()

# ============================================================================
# Register access via libregaccess.so
# ============================================================================

class Registers:
    def __init__(self):
        try:
            self._lib = ctypes.CDLL("libregaccess.so.1")
        except Exception as e:
            raise RuntimeError(
                f"Failed to load libregaccess.so.1: {e}\n"
                f"  Ensure libregaccess.so is installed in /usr/lib"
            )
        self._lib.regaccess_init.restype = ctypes.c_int
        self._lib.regaccess_close.restype = None
        self._lib.regaccess_read.argtypes = [
            ctypes.c_uint64, ctypes.POINTER(ctypes.c_uint32)
        ]
        self._lib.regaccess_read.restype = ctypes.c_int
        self._lib.regaccess_write.argtypes = [
            ctypes.c_uint64, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32)
        ]
        self._lib.regaccess_write.restype = ctypes.c_int
        if self._lib.regaccess_init() != 0:
            raise RuntimeError("regaccess_init() failed. Run as root (sudo).")

        self._lib.regaccess_traffic_init.restype = ctypes.c_int
        if self._lib.regaccess_traffic_init() != 0:
            self._lib.regaccess_close()
            raise RuntimeError(
                "regaccess_traffic_init() failed. "
                "Check the UIO device named 'fabric_traffic_gen', "
                "its map0, and device permissions."
            )
        self._lib.regaccess_traffic_device.argtypes = []
        self._lib.regaccess_traffic_device.restype = ctypes.c_char_p
        self._traffic_device = self._lib.regaccess_traffic_device().decode()
        self._lib.regaccess_traffic_read.argtypes = [
            ctypes.c_uint64, ctypes.POINTER(ctypes.c_uint32)
        ]
        self._lib.regaccess_traffic_read.restype = ctypes.c_int
        self._lib.regaccess_traffic_write.argtypes = [
            ctypes.c_uint64, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32)
        ]
        self._lib.regaccess_traffic_write.restype = ctypes.c_int
        print(f"[REG] libregaccess.so loaded OK")
        print(f"[REG] Fabric UIO: {self._traffic_device} (fabric_traffic_gen)")

    def read(self, offset):
        out = ctypes.c_uint32(0)
        rc = self._lib.regaccess_read(
            ctypes.c_uint64(offset), ctypes.byref(out)
        )
        if rc == 0:
            return True, out.value
        else:
            print(f"  [REG] Read failed: offset 0x{offset:03X}")
            return False, 0

    def write(self, offset, value):
        out = ctypes.c_uint32(0)
        rc = self._lib.regaccess_write(
            ctypes.c_uint64(offset), ctypes.c_uint32(value), ctypes.byref(out)
        )
        if rc == 0:
            return True, out.value
        else:
            print(f"  [REG] Write failed: offset 0x{offset:03X} = 0x{value:08X}")
            return False, 0

    def traffic_read(self, offset):
        out = ctypes.c_uint32(0)
        rc = self._lib.regaccess_traffic_read(
            ctypes.c_uint64(offset), ctypes.byref(out)
        )
        if rc == 0:
            return True, out.value
        else:
            print(f"  [REG] Traffic read failed: offset 0x{offset:03X}")
            return False, 0

    def traffic_write(self, offset, value):
        out = ctypes.c_uint32(0)
        rc = self._lib.regaccess_traffic_write(
            ctypes.c_uint64(offset), ctypes.c_uint32(value), ctypes.byref(out)
        )
        if rc == 0:
            return True, out.value
        else:
            print(f"  [REG] Traffic write failed: offset 0x{offset:03X} = 0x{value:08X}")
            return False, 0

    def close(self):
        self._lib.regaccess_close()

# ============================================================================
# UART
# ============================================================================

def uart_open(device, baudrate):

    baud_map = {
        9600: termios.B9600,
        19200: termios.B19200,
        38400: termios.B38400,
        57600: termios.B57600,
        115200: termios.B115200,
        230400: termios.B230400,
        460800: termios.B460800,
        921600: termios.B921600,
    }
    fd = os.open(device, os.O_RDWR | os.O_NOCTTY | os.O_SYNC)
    attrs = termios.tcgetattr(fd)
    speed = baud_map.get(baudrate, termios.B115200)
    attrs[4] = speed
    attrs[5] = speed
    attrs[2] &= ~termios.CSIZE
    attrs[2] |= termios.CS8
    attrs[2] |= (termios.CLOCAL | termios.CREAD)
    attrs[2] &= ~(
        termios.PARENB | termios.PARODD |
        termios.CSTOPB | termios.CRTSCTS
    )
    attrs[0] &= ~(
        termios.IXON | termios.IXOFF | termios.IXANY |
        termios.IGNBRK | termios.BRKINT | termios.PARMRK |
        termios.ISTRIP | termios.INLCR | termios.IGNCR |
        termios.ICRNL
    )
    attrs[3] = 0
    attrs[1] = 0
    attrs[6][termios.VMIN] = 0
    attrs[6][termios.VTIME] = 0
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    termios.tcflush(fd, termios.TCIOFLUSH)
    return fd

# ============================================================================
# Frame helpers
# ============================================================================

def build_frame(opcode, payload=b''):
    length = 1 + len(payload)
    return bytes([SYNC_1, SYNC_2, length, opcode]) + payload


def send_frame(opcode, payload=b''):

    frm = build_frame(opcode, payload)
    hex_str = " ".join(f"{b:02X}" for b in frm)
    print(f"  [TX] {hex_str}")
    with g_uart_lock:
        try:
            os.write(g_uart_fd, frm)
            termios.tcdrain(g_uart_fd)
        except OSError as e:
            print(f"  [TX] ERROR: {e}")

# ============================================================================
# Frame parser
# ============================================================================

class FrameParser:
    def __init__(self):
        self.state = 0
        self.expected = 0
        self.buf = bytearray()

    def feed(self, b):
        if self.state == 0:
            if b == SYNC_1:
                self.state = 1
        elif self.state == 1:
            self.state = 2 if b == SYNC_2 else 0
        elif self.state == 2:
            self.expected = b
            self.buf = bytearray()
            self.state = 3 if b > 0 else 0
        elif self.state == 3:
            self.buf.append(b)
            if len(self.buf) >= self.expected:
                opcode = self.buf[0]
                payload = bytes(self.buf[1:])
                self.state = 0
                return (opcode, payload)
        return None

# ============================================================================
# Script runner (for .sh files)
# ============================================================================

def run_script(cmd_str):
    print(f"  [SCRIPT] Running: {cmd_str}")
    try:
        r = subprocess.run(
            cmd_str, shell=True,
            capture_output=True, text=True, timeout=30
        )
        ok = r.returncode == 0
        out = r.stdout.strip() or r.stderr.strip()
        print(f"  [SCRIPT] {'OK' if ok else 'FAIL'}: {out[:80]}")
        return ok, out
    except Exception as e:
        print(f"  [SCRIPT] ERROR: {e}")
        return False, str(e)

# ============================================================================
# CFG file executor (for .cfg files) - offset-based with BASE directive
# ============================================================================
def execute_register_file(filepath, fail_fast=False, allow_shutdown=False):
    print(f"  [CFG] Loading: {filepath}")
    if not os.path.exists(filepath):
        print(f"  [ERR] File not found: {filepath}")
        return False, "File not found"

    count  = 0
    errors = 0
    use_traffic = False      # default: TSN device (no BASE directive needed)

    try:
        with open(filepath, 'r') as f:
            for line_num, line in enumerate(f, 1):
                if not g_running and not allow_shutdown:
                    return False, "Shutdown requested"
                # strip inline comments + whitespace
                line = line.split('#', 1)[0].strip()
                if not line:
                    continue

                parts = line.split()

                # ---- BASE directive ----
                if parts[0].upper() == 'BASE':
                    if len(parts) < 2:
                        print(f"  [CFG] WARN line {line_num}: BASE missing value")
                        errors += 1
                        if fail_fast:
                            return False, f"Invalid BASE directive at line {line_num}"
                        continue
                    token = parts[1].upper()
                    if token in TRAFFIC_BASE_NAMES:
                        use_traffic = True
                        print(f"  [CFG] BASE = TRAFFIC (UIO fabric_traffic_gen)")
                    else:
                        use_traffic = False
                        print(f"  [CFG] BASE = TSN (via device node)")
                    continue

                # ---- delay directive ----
                if parts[0].lower() == 'delay':
                    if len(parts) >= 2:
                        ms = int(parts[1])
                        print(f"  [CFG] delay {ms}ms")
                        time.sleep(ms / 1000.0)
                    continue

                # ---- offset value line ----
                if len(parts) < 2:
                    print(f"  [CFG] WARN line {line_num}: "
                          f"expected 'offset value', got: {line}")
                    if fail_fast:
                        return False, f"Invalid register directive at line {line_num}"
                    continue

                try:
                    offset = int(parts[0], 16)
                    val    = int(parts[1], 16)
                except ValueError as e:
                    print(f"  [CFG] WARN line {line_num}: parse error: {e}")
                    errors += 1
                    if fail_fast:
                        return False, str(e)
                    continue

                if use_traffic:
                    ok, rb = g_regs.traffic_write(offset, val)
                else:
                    ok, rb = g_regs.write(offset, val)
                if ok:
                    count += 1
                else:
                    print(f"  [CFG] FAIL: offset 0x{offset:03X} = 0x{val:08X}")
                    errors += 1
                    if fail_fast:
                        return False, f"Write failed at offset 0x{offset:03X}"

    except Exception as e:
        print(f"  [CFG] ERROR reading file: {e}")
        return False, str(e)

    if errors > 0:
        msg = f"{count} written, {errors} failed"
        print(f"  [CFG] DONE with errors: {msg}")
        return False, msg
    else:
        msg = f"{count} registers written"
        print(f"  [CFG] OK: {msg}")
        return True, msg

# ============================================================================
# Unified dispatch: .cfg or .sh
# ============================================================================

def execute_script_or_cfg(cmd_str, fail_fast=False):
    all_ok = True
    last_msg = ""
    parts = [p.strip() for p in cmd_str.split(',')]
    for part in parts:
        if not g_running:
            return False, "Shutdown requested"
        filepath = part.split()[0]
        if filepath.endswith('.cfg'):
            if fail_fast:
                ok, msg = execute_register_file(filepath, fail_fast=True)
            else:
                ok, msg = execute_register_file(filepath)
        else:
            ok, msg = run_script(part)
        if not g_running:
            return False, "Shutdown requested"
        if not ok:
            all_ok = False
            if fail_fast:
                return False, msg
        last_msg = msg
    return all_ok, last_msg

# ============================================================================
# Send quite frame to reduce logs
# ============================================================================
def send_frame_quiet(opcode, payload=b''):
    """Send frame without console output."""

    frm = build_frame(opcode, payload)
    with g_uart_lock:
        try:
            os.write(g_uart_fd, frm)
            termios.tcdrain(g_uart_fd)
        except OSError as e:
            print(f"  [TX] ERROR: {e}")

# ============================================================================
# Stream source reader
# ============================================================================
def read_source(entry):
    """Read one stream source. Returns (name, value, ok)."""
    name, stype, source, interval_ms, opcode, auto = entry
    try:
        if stype == 'reg':
            ok, val = g_regs.read(source)
            return name, val if ok else 0xFFFFFFFF, ok
        elif stype == 'file':
            with open(source, 'r') as f:
                return name, int(f.read().strip()), True
        elif stype == 'func':
            return name, int(time.time()), True
    except (OSError, ValueError):
        return name, 0, False

# ============================================================================
# Command handler
# ============================================================================

def handle_command(opcode, payload):
    global g_streaming, g_graph_sources
    global g_ring_enabled, g_ring_generation
    global g_bridge_values, g_bridge_ok, g_bridge_sample_time
    if not g_running:
        return
    raw = bytes([SYNC_1, SYNC_2, 1 + len(payload), opcode]) + payload
    hex_str = " ".join(f"{b:02X}" for b in raw)
    print(f"\n{'=' * 62}")
    print(f"  [RX] {hex_str}")
    print(f"  [RX] MAGIC=0xA55A  LEN={1 + len(payload)}  "
          f"OpCode=0x{opcode:02X}  "
          f"Data={payload.hex() if payload else '(none)'}")

    # 0x60: Graph Start/Stop
    if opcode == OP_GRAPH:
        if not payload:
            print(f"  [ERR] Graph: missing payload (01=start, 00=stop)")
            send_frame(OP_GRAPH, RESP_ERR)
            return
        action = payload[0]
        if action == 0x01:
            graph_entries = [
                e for e in STREAM_SOURCES if e[4] == OP_GRAPH
            ]
            interval = graph_entries[0][3] if graph_entries else 1000
            print(f"  [CMD] START GRAPH  "
                  f"({len(graph_entries) + 2} sources, "
                  f"{interval}ms interval)")
            with g_ring_lock:
                if not g_streaming:
                    g_ring_generation += 1
                g_streaming = True
                send_frame(OP_GRAPH, RESP_OK)
        elif action == 0x00:
            print(f"  [CMD] STOP GRAPH")
            with g_ring_lock:
                g_streaming = False
                g_ring_generation += 1
                g_bridge_values, g_bridge_ok, g_bridge_sample_time = (0, 0), False, 0.0
                send_frame(OP_GRAPH, RESP_OK)
        else:
            print(f"  [ERR] Graph: unknown action 0x{action:02X}")
            send_frame(OP_GRAPH, RESP_ERR)

    # 0x30-0x36: Mode Commands
    elif opcode in CONTROL_OPCODES:
        name = OPCODE_NAMES.get(opcode, f"Control 0x{opcode:02X}")
        if opcode == 0x36 and payload != b'\x01':
            print("  [ERR] Ring mode requires exactly 01=apply")
            send_frame(opcode, RESP_ERR)
            return
        if payload:
            action = payload[0]
            action_str = "ENABLE/START" if action == 1 else "DISABLE/STOP"
        else:
            print(f"  [ERR] {name}: missing payload (01=on, 00=off)")
            send_frame(opcode, RESP_ERR)
            return
        print(f"  [CMD] {name} -> {action_str}")
        script_map = SCRIPTS.get(opcode, {})
        script_cmd = script_map.get(action) or script_map.get(None)
        if not script_cmd:
            print(f"  [ERR] No script mapped for "
                  f"opcode=0x{opcode:02X} action={action}")
            send_frame(opcode, RESP_ERR)
            return
        script_cmd = script_cmd.replace('{script_dir}', SCRIPT_DIR).replace('{motor_ip}', g_motor_ip).replace('{motor_port}', str(g_motor_port))
        parts = [p.strip() for p in script_cmd.split(',')]
        for part in parts:
            filepath = part.split()[0]
            if not os.path.exists(filepath):
                print(f"  [ERR] File not found: {filepath}")
                send_frame(opcode, RESP_ERR)
                return
        # Invalidate network reads and graph snapshots before changing modes.
        with g_ring_lock:
            g_ring_enabled = False
            g_ring_generation += 1
            g_bridge_values, g_bridge_ok, g_bridge_sample_time = (0, 0), False, 0.0
            if opcode != 0x36:
                g_graph_sources = GRAPH_SOURCES_FRER if opcode == 0x35 else GRAPH_SOURCES_DEFAULT
        if opcode == 0x36:
            ok, _ = execute_script_or_cfg(script_cmd, fail_fast=True)
        else:
            ok, _ = execute_script_or_cfg(script_cmd)
        if (opcode == 0x36 and not ok) or not g_running:
            # Cleanup is allowed after shutdown; no transition may advance to a start step.
            ok = False
            execute_register_file(os.path.join(SCRIPT_DIR, 'stop_traffic.cfg'), allow_shutdown=True)
            run_script(f"{SCRIPT_DIR}/stop_motor.sh --ip {g_motor_ip} --port {g_motor_port}")
        with g_ring_lock:
            g_ring_generation += 1
            if ok and opcode == 0x36:
                g_graph_sources = GRAPH_SOURCES_FRER
                g_ring_enabled = True
            print(f"  [MODE] Graph sources: {'FRER' if g_graph_sources is GRAPH_SOURCES_FRER else 'DEFAULT'}")
            print(f"  [{'OK' if ok else 'ERR'}] {name}")
            send_frame(opcode, RESP_OK if ok else RESP_ERR)

    # Unknown opcode
    else:
        print(f"  [ERR] Unknown opcode 0x{opcode:02X}")
        send_frame(opcode, RESP_UNKNOWN)

# ============================================================================
# Unified streaming thread
# ============================================================================

def read_bridge_registers():
    deadline = time.monotonic() + BRIDGE_TIMEOUT
    with socket.create_connection((BRIDGE_IP, BRIDGE_PORT), timeout=BRIDGE_TIMEOUT,
                                  source_address=(TALKER_IP, 0)) as sock:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("Bridge connection deadline exceeded")
        sock.settimeout(remaining)
        sock.sendall(b'\x36')
        sock.shutdown(socket.SHUT_WR)
        data = bytearray()
        while len(data) < 9:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("Bridge reply deadline exceeded")
            sock.settimeout(remaining)
            chunk = sock.recv(9 - len(data))
            if not chunk:
                break
            data.extend(chunk)
    if len(data) != 8:
        raise OSError(f"Invalid bridge reply: {len(data)} bytes")
    return struct.unpack('>II', data)


def bridge_thread_func(ready=None):
    """Only this worker waits for networking; UART and telemetry use its cache."""
    global g_bridge_values, g_bridge_ok, g_bridge_sample_time
    last_warning = float('-inf')
    was_available = False
    if ready is not None:
        ready.set()
    while g_running and not g_bridge_stop.is_set():
        with g_ring_lock:
            active = g_ring_enabled and g_streaming
            generation = g_ring_generation
        if not active:
            g_bridge_stop.wait(0.1)
            continue
        started = time.monotonic()
        try:
            values = read_bridge_registers()
            ok = True
            if not was_available:
                print("  [RING] Bridge counters available")
        except OSError as exc:
            values, ok = (0, 0), False
            if time.monotonic() - last_warning >= 10:
                print(f"  [RING] Bridge unavailable; sending zero counters: {exc}")
                last_warning = time.monotonic()
        was_available = ok
        with g_ring_lock:
            if g_running and g_ring_enabled and g_streaming and generation == g_ring_generation:
                g_bridge_values, g_bridge_ok = values, ok
                g_bridge_sample_time = time.monotonic()
        g_bridge_stop.wait(max(0.0, BRIDGE_POLL_INTERVAL - (time.monotonic() - started)))


def stream_thread_func(ready=None):
    """Single thread handles all stream groups based on STREAM_SOURCES."""
    global g_running

    # Auto-group by (interval_ms, opcode, auto)
    groups = defaultdict(list)
    for entry in STREAM_SOURCES:
        name, stype, source, interval_ms, opcode, auto = entry
        groups[(interval_ms, opcode, auto)].append(entry)

    # Print groups
    for (interval_ms, opcode, auto), entries in sorted(groups.items()):
        names = [e[0] for e in entries]
        if opcode == OP_GRAPH:
            names += ['BRIDGE_0x790', 'BRIDGE_0x798']
        mode = "auto" if auto else "on-command"
        print(f"[STREAM] 0x{opcode:02X} every {interval_ms}ms "
              f"({mode}): {names}")

    # Track last-send time per group and last-log time per opcode
    timers = defaultdict(lambda: float('-inf'))
    log_timers = {}
    LOG_INTERVAL_S = 1.0
    tick = 0.05  # 50ms loop resolution
    if ready is not None:
        ready.set()

    while g_running:
        # Elapsed intervals must survive CLOCK_REALTIME steps from PTP synchronization.
        now = time.monotonic()

        # Rebuild active sources (graph may switch per mode)
        with g_ring_lock:
            active_sources = STREAM_SOURCES_COMMON + g_graph_sources
            generation = g_ring_generation
        groups = defaultdict(list)
        for entry in active_sources:
            name, stype, source, interval_ms, opcode, auto = entry
            groups[(interval_ms, opcode, auto)].append(entry)

        for (interval_ms, opcode, auto), entries in groups.items():
            interval_s = interval_ms / 1000.0

            if now - timers[(interval_ms, opcode, auto)] < interval_s:
                continue

            timers[(interval_ms, opcode, auto)] = now

            # Skip non-auto groups unless streaming is enabled
            if not auto and not g_streaming:
                continue

            # Read all sources in this group
            payload = bytearray()
            values = []
            for entry in entries:
                name, val, ok = read_source(entry)
                payload.extend(struct.pack('>I', val & 0xFFFFFFFF))
                values.append((name, val, ok))

            with g_ring_lock if opcode == OP_GRAPH else nullcontext():
                if opcode == OP_GRAPH:
                    # No stale mode/stop snapshot may be sent after its ACK.
                    if not g_streaming or generation != g_ring_generation:
                        continue
                    fresh = g_bridge_ok and time.monotonic() - g_bridge_sample_time <= BRIDGE_MAX_AGE
                    pair = g_bridge_values if g_ring_enabled and fresh else (0, 0)
                    bridge_ok = fresh if g_ring_enabled else True
                    payload.extend(struct.pack('>II', *pair))
                    values.extend((name, val, bridge_ok) for name, val in zip(
                        ('BRIDGE_0x790', 'BRIDGE_0x798'), pair))

                # Console output: always for graph, throttled for others.
                should_log = (now - log_timers.get(opcode, float('-inf'))) >= LOG_INTERVAL_S
                if opcode == OP_GRAPH or should_log:
                    log_timers[opcode] = now
                    ts = time.strftime("%H:%M:%S")
                    print(f"\n  [STREAM] {ts}  0x{opcode:02X}  "
                          f"({len(values)} sources)")
                    print(f"  {'Name':<16}  {'Hex':>10}  "
                          f"{'Dec':>12}  {'Status'}")
                    print(f"  {'-'*16}  {'-'*10}  "
                          f"{'-'*12}  {'-'*6}")
                    for name, val, ok in values:
                        status = "OK " if ok else "ERR"
                        print(f"  {name:<16}  "
                              f"0x{val & 0xFFFFFFFF:08X}  "
                              f"{val:>12}  {status}")
                    send_frame(opcode, bytes(payload))
                else:
                    send_frame_quiet(opcode, bytes(payload))

        time.sleep(tick)

# ============================================================================
# Main
# ============================================================================

def parse_args(argv=None):
    def ipv4(value, allow_unspecified=False):
        try:
            address = socket.inet_pton(socket.AF_INET, value)
        except OSError:
            raise argparse.ArgumentTypeError('expected an IPv4 literal')
        if 224 <= address[0] <= 239 or address == b'\xff' * 4 or (
                address == b'\x00' * 4 and not allow_unspecified):
            raise argparse.ArgumentTypeError('expected a unicast IPv4 address')
        return socket.inet_ntop(socket.AF_INET, address)

    def port(value):
        try:
            number = int(value)
        except ValueError:
            raise argparse.ArgumentTypeError('expected an integer port')
        if not 1 <= number <= 65535:
            raise argparse.ArgumentTypeError('port must be in 1..65535')
        return number

    def positive(value):
        try:
            number = float(value)
        except ValueError:
            raise argparse.ArgumentTypeError('expected a positive finite number')
        if not 0 < number <= 3600:
            raise argparse.ArgumentTypeError('expected a finite duration in (0, 3600] seconds')
        return number

    parser = argparse.ArgumentParser(
        description="TSN UART Server",
        epilog='Bridge timeout may exceed the poll interval; polls never overlap.',
        allow_abbrev=False
    )
    parser.add_argument('uart_device', nargs='?', default=None)
    parser.add_argument('uart_baud', nargs='?', type=int, choices=SUPPORTED_BAUD, default=None)
    parser.add_argument('--uart-device', dest='named_uart_device')
    parser.add_argument('--uart-baud', dest='named_uart_baud', type=int, choices=SUPPORTED_BAUD)
    parser.add_argument('--motor-ip', type=ipv4, default='192.168.13.20')
    parser.add_argument('--motor-port', type=port, default=5000)
    parser.add_argument('--bridge-ip', type=ipv4, default='192.168.13.30')
    parser.add_argument('--source-ip', type=lambda value: ipv4(value, True),
                        default='192.168.13.10',
                        help='local bridge connection bind address; 0.0.0.0 lets the OS choose')
    parser.add_argument('--bridge-port', type=port, default=5366)
    parser.add_argument('--bridge-timeout', type=positive, default=0.5)
    parser.add_argument('--bridge-poll-interval', type=positive, default=1.0)
    parser.add_argument('--bridge-max-age', type=positive, default=2.0)
    parser.add_argument('--ready-file', help='create PID readiness file after initialization')
    parser.add_argument('--validate-only', action='store_true',
                        help='validate configuration and exit without touching hardware')
    args = parser.parse_args(argv)
    if args.uart_device is not None and args.named_uart_device is not None:
        parser.error('use either positional uart_device or --uart-device, not both')
    if args.uart_baud is not None and args.named_uart_baud is not None:
        parser.error('use either positional uart_baud or --uart-baud, not both')
    args.uart_device = args.named_uart_device if args.named_uart_device is not None else args.uart_device
    if args.uart_device is None:
        args.uart_device = '/dev/ttyS1'
    if not args.uart_device or '\x00' in args.uart_device:
        parser.error('UART device must be a nonempty path')
    args.uart_baud = args.named_uart_baud if args.named_uart_baud is not None else args.uart_baud
    if args.uart_baud is None:
        args.uart_baud = 115200
    if args.bridge_max_age < args.bridge_poll_interval:
        parser.error('--bridge-max-age must be >= --bridge-poll-interval')
    return args


def main():
    global g_uart_fd, g_regs, g_running, g_streaming, g_motor_ip, g_motor_port
    global UART_DEVICE, UART_BAUD, BRIDGE_IP, TALKER_IP, BRIDGE_PORT
    global BRIDGE_TIMEOUT, BRIDGE_POLL_INTERVAL, BRIDGE_MAX_AGE

    args = parse_args()
    if args.validate_only:
        return 0

    g_motor_ip = args.motor_ip
    g_motor_port = args.motor_port
    uart_dev = args.uart_device
    uart_baud = args.uart_baud
    UART_DEVICE, UART_BAUD = uart_dev, uart_baud
    BRIDGE_IP, TALKER_IP, BRIDGE_PORT = args.bridge_ip, args.source_ip, args.bridge_port
    BRIDGE_TIMEOUT = args.bridge_timeout
    BRIDGE_POLL_INTERVAL, BRIDGE_MAX_AGE = args.bridge_poll_interval, args.bridge_max_age
    g_running = True
    g_streaming = False
    g_bridge_stop.clear()

    def shutdown(signum, frame):
        global g_running
        g_running = False

    previous_signals = {sig: signal.signal(sig, shutdown) for sig in (signal.SIGTERM, signal.SIGINT)}
    stream_t = bridge_t = None
    ready_identity = None

    # Startup banner
    print_banner()
    print()

    try:
        # Hardware init
        g_regs = Registers()
        print()

        # Quick register self-test
        print("--- Hardware register test ---")
        reg_entries = [e for e in STREAM_SOURCES if e[1] == 'reg']
        for entry in reg_entries[:2]:
            name, stype, offset, interval_ms, opcode, auto = entry
            ok, val = g_regs.read(offset)
            status = "OK " if ok else "ERR"
            print(f"  [{status}] {name:<16}  "
                  f"offset 0x{offset:03X} = 0x{val:08X} ({val})")
        print()

        g_uart_fd = uart_open(uart_dev, uart_baud)
        print(f"[UART] Opened: {uart_dev} @ {uart_baud}")

        banner = b"\r\n[TSN UART Server Ready]\r\n"
        os.write(g_uart_fd, banner)
        termios.tcdrain(g_uart_fd)
        print(f"[UART] Banner sent to remote side")

        stream_ready, bridge_ready = threading.Event(), threading.Event()
        stream_t = threading.Thread(target=stream_thread_func, args=(stream_ready,), daemon=True)
        stream_t.start()
        bridge_t = threading.Thread(target=bridge_thread_func, args=(bridge_ready,), daemon=True)
        bridge_t.start()
        if not (stream_ready.wait(2) and bridge_ready.wait(2) and
                stream_t.is_alive() and bridge_t.is_alive() and g_running):
            raise RuntimeError('Startup interrupted or worker failed to initialize')
        if args.ready_file:
            # Exclusive creation and inode checking avoid overwriting/removing another owner's file.
            with open(args.ready_file, 'x') as ready:
                stat = os.fstat(ready.fileno())
                ready_identity = (stat.st_dev, stat.st_ino)
                ready.write(f'{os.getpid()}\n')
        print()
        print("=" * 62)
        print("  READY - Waiting for commands")
        print("  Send A5 5A 02 36 01 to apply ring TSN/FRER mode")
        print("  Send A5 5A 02 60 01 to start graph streaming")
        print("  Send A5 5A 02 60 00 to stop  graph streaming")
        print("  Graph  (0x60): 8 counters every 1000ms when enabled")
        print("  Time/PTP (0x61) auto-streaming every 1000ms")
        print("  Motor    (0x62) auto-streaming every 200ms")
        print("  Ctrl+C to exit")
        print("=" * 62)
        print(flush=True)

        parser = FrameParser()
        while g_running:
            try:
                readable, _, _ = select.select(
                    [g_uart_fd], [], [], 1.0
                )
            except (OSError, ValueError):
                break
            if not readable:
                continue
            try:
                data = os.read(g_uart_fd, 256)
            except OSError:
                continue
            for b in data:
                if not g_running:
                    break
                result = parser.feed(b)
                if result and g_running:
                    handle_command(*result)
    except Exception as e:
        print(f"[FATAL] {e}")
        return 1
    finally:
        g_running = False
        g_streaming = False
        g_bridge_stop.set()
        if ready_identity is not None:
            try:
                stat = os.lstat(args.ready_file)
                if (stat.st_dev, stat.st_ino) == ready_identity:
                    os.unlink(args.ready_file)
            except FileNotFoundError:
                pass
        if bridge_t is not None and bridge_t.is_alive():
            # The daemon only touches its cache; a long network deadline must not delay exit.
            bridge_t.join(timeout=min(BRIDGE_TIMEOUT + 1, 1.0))
        if stream_t is not None and stream_t.is_alive():
            stream_t.join(timeout=2)
        if g_uart_fd >= 0:
            os.close(g_uart_fd)
            g_uart_fd = -1
        if g_regs is not None:
            g_regs.close()
            g_regs = None
        for sig, handler in previous_signals.items():
            signal.signal(sig, handler)
    print("[OK] Done.")
    return 0


if __name__ == '__main__':
    sys.exit(main())
