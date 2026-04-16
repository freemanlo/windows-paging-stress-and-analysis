#!/usr/bin/env python3
"""
Create sustained memory pressure to trigger real Windows pagefile I/O.

Author: Freeman Lo

How it works:
1) Allocates and commits a large amount of memory (touches every 4KB page).
2) Keeps a small hot working set active.
3) Periodically touches colder blocks to force page-ins while pressure remains high.

Use only on a test machine or VM. This can make the system slow/unresponsive.
"""

from __future__ import annotations

import argparse
import ctypes
import sys
import time
from dataclasses import dataclass
from typing import List


PAGE_SIZE = 4096
MB = 1024 * 1024


class MEMORYSTATUSEX(ctypes.Structure):
    _fields_ = [
        ("dwLength", ctypes.c_ulong),
        ("dwMemoryLoad", ctypes.c_ulong),
        ("ullTotalPhys", ctypes.c_ulonglong),
        ("ullAvailPhys", ctypes.c_ulonglong),
        ("ullTotalPageFile", ctypes.c_ulonglong),
        ("ullAvailPageFile", ctypes.c_ulonglong),
        ("ullTotalVirtual", ctypes.c_ulonglong),
        ("ullAvailVirtual", ctypes.c_ulonglong),
        ("ullAvailExtendedVirtual", ctypes.c_ulonglong),
    ]


def get_total_ram_mb() -> int:
    statex = MEMORYSTATUSEX()
    statex.dwLength = ctypes.sizeof(MEMORYSTATUSEX)
    ok = ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(statex))
    if not ok:
        raise OSError("GlobalMemoryStatusEx failed")
    return int(statex.ullTotalPhys // MB)


@dataclass
class Config:
    target_mb: int
    block_mb: int
    hold_seconds: int
    hot_ratio: float
    pulse_interval_ms: int
    log_interval_sec: int


def touch_every_page(buf: bytearray, marker: int = 1) -> None:
    for i in range(0, len(buf), PAGE_SIZE):
        buf[i] = marker


def parse_args() -> Config:
    parser = argparse.ArgumentParser(
        description="Cause real Windows pagefile I/O by sustained memory pressure."
    )
    parser.add_argument(
        "--target-mb",
        type=int,
        default=0,
        help="Total memory to allocate+commit in MB. If 0, derived from --target-fraction.",
    )
    parser.add_argument(
        "--target-fraction",
        type=float,
        default=1.10,
        help="Target allocation as fraction of physical RAM (used when --target-mb is 0).",
    )
    parser.add_argument(
        "--block-mb",
        type=int,
        default=64,
        help="Allocation block size in MB.",
    )
    parser.add_argument(
        "--hold-seconds",
        type=int,
        default=120,
        help="How long to keep pressure after allocation finishes.",
    )
    parser.add_argument(
        "--hot-ratio",
        type=float,
        default=0.10,
        help="Fraction of blocks treated as hot working set.",
    )
    parser.add_argument(
        "--pulse-interval-ms",
        type=int,
        default=200,
        help="Interval between cold-block pulses in milliseconds.",
    )
    parser.add_argument(
        "--log-interval-sec",
        type=int,
        default=2,
        help="Print progress every N seconds.",
    )

    ns = parser.parse_args()

    if ns.block_mb <= 0:
        parser.error("--block-mb must be > 0")
    if ns.hold_seconds <= 0:
        parser.error("--hold-seconds must be > 0")
    if not (0.01 <= ns.hot_ratio <= 0.9):
        parser.error("--hot-ratio must be between 0.01 and 0.9")
    if ns.pulse_interval_ms < 10:
        parser.error("--pulse-interval-ms must be >= 10")

    total_ram_mb = get_total_ram_mb()
    target_mb = ns.target_mb if ns.target_mb > 0 else int(total_ram_mb * ns.target_fraction)
    if target_mb < ns.block_mb:
        parser.error("target memory must be at least one block")

    return Config(
        target_mb=target_mb,
        block_mb=ns.block_mb,
        hold_seconds=ns.hold_seconds,
        hot_ratio=ns.hot_ratio,
        pulse_interval_ms=ns.pulse_interval_ms,
        log_interval_sec=ns.log_interval_sec,
    )


def main() -> int:
    cfg = parse_args()
    total_ram_mb = get_total_ram_mb()

    block_bytes = cfg.block_mb * MB
    block_count = max(1, cfg.target_mb // cfg.block_mb)
    target_mb_actual = block_count * cfg.block_mb

    print("Starting pagefile I/O stressor")
    print(f"Physical RAM: {total_ram_mb} MB")
    print(f"Target allocation: {target_mb_actual} MB in {block_count} blocks of {cfg.block_mb} MB")
    print(f"Hold time: {cfg.hold_seconds}s, hot ratio: {cfg.hot_ratio:.2f}")
    print("Press Ctrl+C to stop early")

    blocks: List[bytearray] = []

    try:
        for idx in range(block_count):
            b = bytearray(block_bytes)
            touch_every_page(b, marker=(idx % 251) + 1)
            blocks.append(b)

            if (idx + 1) % 4 == 0 or (idx + 1) == block_count:
                allocated_mb = (idx + 1) * cfg.block_mb
                print(f"Allocated and committed: {allocated_mb} MB")

        hot_count = max(1, int(len(blocks) * cfg.hot_ratio))
        hot = blocks[:hot_count]
        cold = blocks[hot_count:] if hot_count < len(blocks) else []

        print(f"Hot blocks: {len(hot)}, Cold blocks: {len(cold)}")

        start = time.time()
        next_log = start + cfg.log_interval_sec
        pulse_index = 0

        while True:
            elapsed = time.time() - start
            if elapsed >= cfg.hold_seconds:
                break

            for hb in hot:
                touch_every_page(hb, marker=7)

            if cold:
                cb = cold[pulse_index % len(cold)]
                touch_every_page(cb, marker=(pulse_index % 251) + 1)
                pulse_index += 1

            now = time.time()
            if now >= next_log:
                print(
                    f"Elapsed {elapsed:6.1f}s | pulses: {pulse_index:6d} | "
                    f"allocated: {target_mb_actual} MB"
                )
                next_log = now + cfg.log_interval_sec

            time.sleep(cfg.pulse_interval_ms / 1000.0)

        print("Done. Memory pressure phase complete.")
        return 0

    except MemoryError:
        print("MemoryError: allocation exceeded commit limit before target was reached.")
        print("Try reducing --target-fraction or --target-mb.")
        return 2
    except KeyboardInterrupt:
        print("Interrupted by user.")
        return 130


if __name__ == "__main__":
    sys.exit(main())
