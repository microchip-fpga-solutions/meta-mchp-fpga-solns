#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Program this board's MAC and fixed FPGA VLAN-2 role registers."""

import argparse
import ctypes
import os
import re
import sys
import stat
import tempfile

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
NET_SYSFS = "/sys/class/net"


def configure(role, interface="eth1", config_dir=None):
    if role not in ("talker", "listener", "bridge"):
        raise RuntimeError(f"Invalid role: {role}")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,14}", interface):
        raise RuntimeError(f"Invalid interface name: {interface!r}")
    config_dir = SCRIPT_DIR if config_dir is None else config_dir
    if not os.path.isdir(config_dir) or not os.access(config_dir, os.R_OK | os.X_OK):
        raise RuntimeError(f"Config directory is not accessible: {config_dir}")
    with open(os.path.join(NET_SYSFS, interface, "address")) as source:
        mac = source.read().strip()
    if not re.fullmatch(r"[0-9a-fA-F]{2}(?::[0-9a-fA-F]{2}){5}", mac):
        raise RuntimeError(f"Invalid {interface} MAC address: {mac!r}")
    value = int(mac.replace(":", ""), 16)
    if value == 0 or (value >> 40) & 1:
        raise RuntimeError(f"Invalid {interface} MAC address: {mac!r}; expected nonzero unicast")
    low, high = value & 0xFFFFFFFF, (value >> 32) & 0xFFFF

    # Validate BOTH files before programming hardware or mutating either file.
    configs = []
    if role == "talker":
        for filename in ("start_traffic.cfg", "stop_traffic.cfg"):
            path = os.path.join(config_dir, filename)
            with open(path) as cfg:
                text = cfg.read()
                metadata = os.fstat(cfg.fileno())
            for offset, value in ((0x014, low), (0x018, high)):
                text, count = re.subn(
                    rf"(?m)^0x{offset:03X}[ \t]+[^\r\n]*$",
                    f"0x{offset:03X}    0x{value:08X}", text,
                    flags=re.IGNORECASE,
                )
                if count != 1:
                    raise RuntimeError(f"{filename}: expected one source-MAC entry at 0x{offset:03X}")
            configs.append((path, text, metadata))

    lib = ctypes.CDLL("libregaccess.so.1")
    lib.regaccess_init.argtypes = []
    lib.regaccess_init.restype = ctypes.c_int
    lib.regaccess_write.argtypes = [ctypes.c_uint64, ctypes.c_uint32,
                                   ctypes.POINTER(ctypes.c_uint32)]
    lib.regaccess_write.restype = ctypes.c_int
    lib.regaccess_close.argtypes = []
    lib.regaccess_close.restype = None
    if lib.regaccess_init() != 0:
        raise RuntimeError("Cannot open/map the local TSN device")

    writes = [(0x808, low), (0x80C, high)]
    if role == "bridge":
        writes.append((0x160, 0x140))
    elif role == "listener":
        writes.extend([(0x164, 0x00000000), (0x168, 0x80020000),
                       (0x16C, 0x00000002), (0x160, 0x00000141)])
    try:
        for offset, value in writes:
            actual = ctypes.c_uint32()
            if lib.regaccess_write(offset, value, ctypes.byref(actual)) != 0:
                raise RuntimeError(f"TSN write failed at 0x{offset:03x}")
            print(f"  TSN 0x{offset:03X} <- 0x{value:08X}")
            if actual.value != value:
                print(f"WARNING: TSN readback mismatch at 0x{offset:03x}: "
                      f"expected 0x{value:08x}, read 0x{actual.value:08x}. "
                      "Continuing setup; verify the programmed FPGA job file.",
                      file=sys.stderr, flush=True)
    finally:
        lib.regaccess_close()

    staged = []
    try:
        for path, text, metadata in configs:
            with tempfile.NamedTemporaryFile(mode="w", dir=config_dir,
                                             prefix=".tsn-mac-", delete=False) as cfg:
                staged.append((cfg.name, path))
                cfg.write(text)
                os.fchown(cfg.fileno(), metadata.st_uid, metadata.st_gid)
                os.fchmod(cfg.fileno(), stat.S_IMODE(metadata.st_mode))
        # Stage all replacements first; each rename is atomic, not the pair.
        for temporary, path in staged:
            os.replace(temporary, path)
            print(f"  Updated source MAC in {os.path.basename(path)}")
    finally:
        for temporary, _ in staged:
            if os.path.exists(temporary):
                os.unlink(temporary)
    print(f"{role}: configured {interface} MAC {mac}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(
        description="Program MAC and fixed FPGA role registers (VLAN 2).",
        epilog="Hardware configuration must match custom deployments; Linux management VLAN options do not change FPGA programming.",
        allow_abbrev=False,
    )
    parser.add_argument("role", choices=("talker", "listener", "bridge"))
    parser.add_argument("--interface", default="eth1", help="MAC source interface (default: eth1)")
    parser.add_argument("--config-dir", default=SCRIPT_DIR, help="traffic cfg directory (default: script directory)")
    if len(sys.argv) == 1:
        parser.print_help()
        sys.exit(0)
    args = parser.parse_args()
    try:
        configure(args.role, args.interface, args.config_dir)
    except (OSError, RuntimeError) as exc:
        sys.exit(f"TSN MAC setup failed: {exc}")
