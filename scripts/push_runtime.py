#!/usr/bin/env python3
"""Push one file to the debug inbox (TCP 48700) of a running launcher.

No UI on the device by design; this is the dev loop:
    1. install/start the launcher HAP
    2. py -3 -I scripts/push_runtime.py --host <device-ip>
           --file build/hsl/runtime-zip/hsl-runtime-coreclr.zip
    3. the shell writes it to the sandbox, then hands it to the matching import:
       `*.pck` becomes the active game PCK, anything else goes through the
       launcher's runtime-zip import. Watch HSLLanInbox / HSLRuntime in hilog.

The receiver is `launcher/entry/src/main/ets/common/LanInbox.ets`; the host
defaults to `HSTS_DEVICE_HOST` (hsl.env).

Wire format: b"HSL1 <name> <size>\\n" + raw bytes.
"""
from __future__ import annotations

import argparse
import os
import socket
import sys
import time
from pathlib import Path


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default=os.environ.get("HSTS_DEVICE_HOST", os.environ.get("HSL_DEVICE_HOST", "")))
    ap.add_argument("--port", type=int, default=48700)
    ap.add_argument("--file", type=Path, required=True)
    ap.add_argument("--timeout", type=float, default=600.0)
    args = ap.parse_args()

    if not args.host:
        sys.exit(
            "!! no device host given: pass --host <device-ip> "
            "or set HSTS_DEVICE_HOST / HSL_DEVICE_HOST"
        )

    f = args.file
    if not f.is_file():
        sys.exit(f"!! {f} missing")
    size = f.stat().st_size
    print(f"  -> {args.host}:{args.port}  {f.name} ({size/1e6:.1f} MB)")

    s = socket.create_connection((args.host, args.port), timeout=30)
    s.settimeout(args.timeout)
    header = f"HSL1 {f.name} {size}\n".encode()
    s.sendall(header)
    sent = 0
    t0 = time.time()
    with f.open("rb") as fh:
        while True:
            chunk = fh.read(1 << 20)
            if not chunk:
                break
            s.sendall(chunk)
            ack = s.recv(1)
            if ack != b"K":
                sys.exit(f"!! device did not ack at {sent/1e6:.1f} MB: {ack!r}")
            sent += len(chunk)
            if sent % (32 << 20) < (1 << 20):
                dt = max(time.time() - t0, 1e-6)
                print(f"  {sent/1e6:7.1f} / {size/1e6:.1f} MB  ({sent/1e6/dt:.1f} MB/s)", flush=True)
    # Wait for the device's completion byte. Acks for the last chunk can be
    # delivered before the final write lands, so keep reading until 'D'.
    got = b""
    while True:
        b = s.recv(1)
        if not b:
            break
        if b == b"D":
            break
        got += b
    s.close()
    print(f"  sent {sent/1e6:.1f} MB in {time.time()-t0:.1f}s")
    print("  now watch: hdc hilog | grep -E 'HSLLanInbox|HSLRuntime'")
    return 0


if __name__ == "__main__":
    sys.exit(main())
