#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Read-only bridge TSN counters: request 0x36 + EOF, response two BE u32s."""
import argparse
import ctypes
import os
import signal
import socket
import struct
import sys
import time

BRIDGE_IP = "192.168.13.30"
TALKER_IP = "192.168.13.10"
PORT = 5366
TIMEOUT = 1.0
OFFSETS = (0x790, 0x798)


class Registers:
    def __init__(self):
        self.lib = ctypes.CDLL("libregaccess.so.1")
        self.lib.regaccess_init.argtypes = []
        self.lib.regaccess_init.restype = ctypes.c_int
        self.lib.regaccess_read.argtypes = [ctypes.c_uint64, ctypes.POINTER(ctypes.c_uint32)]
        self.lib.regaccess_read.restype = ctypes.c_int
        self.lib.regaccess_close.argtypes = []
        self.lib.regaccess_close.restype = None
        if self.lib.regaccess_init() != 0:
            raise RuntimeError("Cannot open/map the bridge TSN device")

    def read(self, offset):
        value = ctypes.c_uint32()
        if self.lib.regaccess_read(offset, ctypes.byref(value)) != 0:
            raise RuntimeError(f"Bridge TSN read failed at 0x{offset:03x}")
        return value.value

    def close(self):
        self.lib.regaccess_close()


def handle_connection(conn, peer, regs, talker_ip=TALKER_IP, timeout=TIMEOUT):
    with conn:
        if peer[0] != talker_ip:
            return
        deadline = time.monotonic() + timeout
        request = bytearray()
        try:
            while len(request) < 2:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError("Bridge request deadline exceeded")
                conn.settimeout(remaining)
                chunk = conn.recv(2 - len(request))
                if not chunk:
                    break
                request.extend(chunk)
            if request != b'\x36':
                return
            values = tuple(regs.read(offset) for offset in OFFSETS)
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("Bridge response deadline exceeded")
            conn.settimeout(remaining)
            conn.sendall(struct.pack('>II', *values))
        except (OSError, RuntimeError) as exc:
            # Closing without a reply distinguishes failure from valid zero counters.
            print(f"Bridge counter request failed: {exc}", file=sys.stderr, flush=True)


def stop(signum, frame):
    raise SystemExit(0)


def ipv4_address(value, allow_unspecified=False):
    try:
        address = socket.inet_pton(socket.AF_INET, value)
    except OSError:
        raise argparse.ArgumentTypeError('Expected an IPv4 literal address') from None
    if 224 <= address[0] <= 239 or address == b'\xff' * 4 or (
            address == b'\x00' * 4 and not allow_unspecified):
        raise argparse.ArgumentTypeError('Expected a unicast IPv4 address')
    return socket.inet_ntop(socket.AF_INET, address)


def port_number(value):
    try:
        port = int(value)
    except ValueError:
        raise argparse.ArgumentTypeError('Port must be an integer from 1 to 65535') from None
    if not 1 <= port <= 65535:
        raise argparse.ArgumentTypeError('Port must be an integer from 1 to 65535')
    return port


def positive_timeout(value):
    try:
        timeout = float(value)
    except ValueError:
        raise argparse.ArgumentTypeError('Timeout must be finite and positive') from None
    if not 0 < timeout <= 3600:
        raise argparse.ArgumentTypeError('Timeout must be finite and in (0, 3600] seconds')
    return timeout


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--bind-ip', default=BRIDGE_IP,
                        type=lambda value: ipv4_address(value, allow_unspecified=True),
                        help='IPv4 bind address (default: %(default)s; 0.0.0.0 allows all interfaces)')
    parser.add_argument('--talker-ip', default=TALKER_IP, type=ipv4_address,
                        help='Allowed source IPv4 address (default: %(default)s)')
    parser.add_argument('--port', default=PORT, type=port_number,
                        help='TCP port (default: %(default)s)')
    parser.add_argument('--timeout', default=TIMEOUT, type=positive_timeout,
                        help='Total request/response deadline, 0 < seconds <= 3600 (default: %(default)s)')
    parser.add_argument('--ready-file', help='Service wrapper readiness file')
    return parser.parse_args(argv)


def main():
    args = parse_args()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    regs = Registers()
    ready_written = False
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as server:
            server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            server.bind((args.bind_ip, args.port))
            server.listen(8)
            print(f"Bridge counters listening on {args.bind_ip}:{args.port}; allowed talker {args.talker_ip}", flush=True)
            if args.ready_file:
                with open(args.ready_file, 'w') as ready:
                    ready.write(f"{os.getpid()}\n")
                ready_written = True
            while True:
                conn, peer = server.accept()
                handle_connection(conn, peer, regs, args.talker_ip, args.timeout)
    finally:
        regs.close()
        if ready_written:
            try:
                with open(args.ready_file) as ready:
                    own_file = ready.read().strip() == str(os.getpid())
                if own_file:
                    os.unlink(args.ready_file)
            except FileNotFoundError:
                pass


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError) as exc:
        sys.exit(f"Bridge counter service failed: {exc}")
