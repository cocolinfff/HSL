#!/usr/bin/env python3
"""Single source of truth for hdc device access.

The HDC path comes from `scripts/_hsl_env.py` (`HDC` in hsl.env, default
`<OHOS_SDK>/toolchains/hdc[.exe]`), so every script that needs a device uses the
same one. Nothing here is pinned to one host's directory layout.

Connection model (user's note): on-device work is hdc over USB; "remote" is a
wired real device. A wireless target is the SAME hdc commands once the target
is connected with `hdc tconn <ip>:<port>` -- that is the only difference.

ensure_device() therefore:
  1. If `hdc list targets` already shows a Connected target (USB or an
     already-established TCP session), use it as-is.
  2. Else if a TCP endpoint is configured (--connect / HSTS1_HDC_ENDPOINT /
     default from sts2.lock.json), run `hdc tconn <ip>:<port>` and re-check.
  3. Else fail with a clear message.

`hdc -t <key>` is used for every command when a specific target key is known,
so a stray COM/UART entry cannot be picked by accident.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

ROOT = env.ROOT
HDC = env.HDC
LOCK = ROOT / "sts2.lock.json"

# Endpoint from the lock file (<device-ip>:40483, direct LAN) -- the
# wireless default. The device also answers on its EasyTier address; the direct
# LAN is preferred because it costs the CPU no relay work.
def default_endpoint() -> str:
    try:
        return json.loads(LOCK.read_text(encoding="utf-8"))["device"]["hdc_key"]
    except Exception:
        return ""


def hdc(*args: str, check: bool = True, target: str | None = None) -> str:
    argv = [str(HDC)]
    if target:
        argv += ["-t", target]
    argv += list(args)
    p = subprocess.run(argv, capture_output=True, text=True,
                       encoding="utf-8", errors="replace")
    out = (p.stdout or "") + (p.stderr or "")
    if check and p.returncode != 0:
        print(out, file=sys.stderr)
        raise RuntimeError(f"hdc {' '.join(args)} exited {p.returncode}")
    return out


def list_targets() -> list[dict]:
    """Return [{key, type, state}] from `hdc list targets -v`."""
    out = hdc("list", "targets", "-v", check=False)
    rows = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 3 and (":" in parts[0] or parts[0].startswith("COM")):
            rows.append({"key": parts[0], "type": parts[1], "state": parts[2]})
    return rows


def _alive(key: str) -> bool:
    out = hdc("shell", "echo", "hstsping", check=False, target=key)
    return "hstsping" in out


def connected_target(prefer: str | None = None) -> str | None:
    """A target whose shell actually answers. `hdc list targets` can keep a
    stale TCP row after the device changes address (observed: .2 Connected but
    every command E001005), so a row alone is not proof of life. When several
    addresses reach the same device, `prefer` (the configured endpoint) wins."""
    alive = []
    for r in list_targets():
        if r["state"].lower() != "connected":
            continue
        if _alive(r["key"]):
            alive.append(r["key"])
        else:
            print(f"  skipping stale target {r['key']} (shell does not answer)")
    if prefer and prefer in alive:
        return prefer
    return alive[0] if alive else None


def ensure_device(connect: str | None = None, wait: int = 15) -> str:
    """Return a connected target key, doing `tconn` first if needed."""
    if not HDC.is_file():
        raise RuntimeError(
            f"hdc not found at {HDC}\n"
            "  set HDC in hsl.env, or OHOS_SDK so <OHOS_SDK>/toolchains/hdc is used"
            " (docs/building.md)")
    endpoint = connect or os.environ.get("HSTS1_HDC_ENDPOINT") or default_endpoint()
    key = connected_target(prefer=endpoint)
    if key:
        return key

    if not endpoint:
        raise RuntimeError("no device on hdc and no TCP endpoint configured; "
                           "pass --connect <ip>:<port> or set HSTS1_HDC_ENDPOINT")
    print(f"  no connected target -- hdc tconn {endpoint}")
    out = hdc("tconn", endpoint, check=False)
    print("  " + out.strip().replace("\n", "\n  "))
    for _ in range(wait):
        key = connected_target(prefer=endpoint)
        if key:
            print(f"  connected: {key}")
            return key
        time.sleep(1)
    raise RuntimeError(f"tconn {endpoint} did not yield a Connected target within {wait}s")


def device_udid(target: str) -> str:
    out = hdc("shell", "bm", "get", "--udid", target=target)
    m = re.search(r"\b([0-9A-Fa-f]{64})\b", out)
    if not m:
        raise RuntimeError("could not read a 64-hex-digit UDID from 'bm get --udid': " + out.strip())
    return m.group(1).upper()


if __name__ == "__main__":
    # Quick self-test: python -I scripts/device.py [--connect ip:port]
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--connect", help="TCP endpoint to tconn if nothing is connected")
    a = ap.parse_args()
    k = ensure_device(a.connect)
    print(f"  target={k}  udid={device_udid(k)}")
