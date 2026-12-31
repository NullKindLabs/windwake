"""Command line: start the app, or report on this computer without a network."""

from __future__ import annotations

import argparse
import json
import os
import sys
import time

from . import __version__


def _write(payload, target: str) -> None:
    text = json.dumps(payload, indent=2, sort_keys=True, ensure_ascii=False)
    if target == "-":
        print(text)
    else:  # the packaged Windows program has no console to print to
        with open(target, "w", encoding="utf-8") as handle:
            handle.write(text + "\n")


def memory_mb() -> float:
    """Resident memory of this process."""
    if sys.platform == "win32":
        import ctypes
        from ctypes import wintypes

        class Counters(ctypes.Structure):
            _fields_ = [("cb", wintypes.DWORD), ("faults", wintypes.DWORD)] + [
                (name, ctypes.c_size_t) for name in ("peak", "working_set", "a", "b", "c", "d", "pagefile", "peak_pagefile")
            ]

        counters = Counters(cb=ctypes.sizeof(Counters))
        kernel = ctypes.WinDLL("kernel32")
        kernel.GetCurrentProcess.restype = wintypes.HANDLE
        kernel.K32GetProcessMemoryInfo.argtypes = [wintypes.HANDLE, ctypes.POINTER(Counters), wintypes.DWORD]
        kernel.K32GetProcessMemoryInfo(kernel.GetCurrentProcess(), ctypes.byref(counters), counters.cb)
        return round(counters.working_set / 1048576, 1)
    try:
        with open("/proc/self/statm", encoding="ascii") as handle:
            return round(int(handle.read().split()[1]) * os.sysconf("SC_PAGE_SIZE") / 1048576, 1)
    except OSError:
        import subprocess

        out = subprocess.run(["ps", "-o", "rss=", "-p", str(os.getpid())], capture_output=True, text=True, check=False)
        return round(int(out.stdout.strip() or 0) / 1024, 1)


def self_check(target: str, started: float) -> int:
    """What works on this computer, how long the windows take and what they weigh."""
    import dataclasses
    import platform

    from .ui.app import build

    windows = build([sys.argv[0]])
    start_ms = round((time.perf_counter() - started) * 1000)
    controller = windows.controller
    try:
        _write(
            {
                "version": __version__,
                "platform": {
                    "system": platform.system(),
                    "release": platform.release(),
                    "python": platform.python_version(),
                    "adapter": controller.adapter.platform_key,
                    "session": os.environ.get("XDG_SESSION_TYPE", ""),
                },
                "ui": {"start_ms": start_ms, "memory_mb": memory_mb()},
                "capabilities": [dataclasses.asdict(item) for item in controller.adapter.capabilities()],
                "speech": controller.speech.status()["state"],
                "keyring": controller.keyring_backend_name(),
            },
            target,
        )
        return 0
    finally:
        controller.shutdown()


def main(argv: list[str] | None = None) -> int:
    started = time.perf_counter()
    parser = argparse.ArgumentParser(prog="windwake", description="Say it, and your computer does it (Windows 11 and Linux)")
    parser.add_argument("--version", action="store_true", help="print the version")
    parser.add_argument("--self-check", nargs="?", const="-", metavar="FILE", help="report what works on this computer as JSON (offline)")
    parser.add_argument("--no-hotkey", action="store_true", help="do not register the global shortcut")
    args = parser.parse_args(argv)
    if args.version:
        print(f"Windwake {__version__}")
        return 0
    if args.no_hotkey or args.self_check:
        os.environ["WINDWAKE_DISABLE_HOTKEY"] = "1"
    if args.self_check:
        try:
            return self_check(args.self_check, started)
        except Exception:
            import traceback

            _write({"error": traceback.format_exc()}, args.self_check)
            return 1
    from .ui.app import run

    return run([sys.argv[0]])
