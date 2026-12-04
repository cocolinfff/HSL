#!/usr/bin/env python3
"""Shared paths for the HSL project.

Everything HSL writes lives under <repo>/build (git-ignored). Inputs that are
not shipped in git (OpenHarmony SDK, game install, Godot engine sources, the
AOT payload) are located through environment variables, falling back to
sensible defaults on the author's machine.

Copy `hsl.env.example` to `hsl.env` and adjust; `hsl.env` is git-ignored.
"""
from __future__ import annotations

import json
import os
import re
from pathlib import Path

# <repo>/scripts/_hsl_env.py -> <repo>
HSL = Path(__file__).resolve().parent.parent
ROOT = HSL


def _load_env() -> None:
    for name in ("hsl.env", "hsts.env"):
        env_file = ROOT / name
        if not env_file.is_file():
            continue
        for raw in env_file.read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            v = v.strip().strip('"').strip("'")
            os.environ.setdefault(k.strip(), v)
        break


_load_env()


def _path(name: str, default: str) -> Path:
    return Path(os.environ.get(name, default)).expanduser()


BUILD = _path("HSL_BUILD", str(ROOT / "build"))
OHOS_SDK = _path("OHOS_SDK", "D:/py/Hunciv/sdk/ohos/23")
HOST_JDK = _path("HOST_JDK", "D:/py/Hunciv/sdk/host-jdk21/bin")
HDC = _path("HDC", str(OHOS_SDK / "toolchains" / "hdc.exe"))
STS2_DIR = _path("STS2_DIR", "D:/SteamLibrary/steamapps/common/Slay the Spire 2")

# Game/runtime inputs.
ENGINE_SRC = _path("HSL_ENGINE_SRC", str(BUILD / "engine-src"))
PAYLOAD = _path("HSL_PAYLOAD", str(BUILD / "hap-payload"))

# HSL-owned outputs.
HSL_BUILD = BUILD / "hsl"


def _node() -> str:
    """hvigor still calls `fs.rmdirSync(dir, {recursive:true})`, which Node >= 26
    rejects (`ERR_INVALID_ARG_VALUE`) the moment it has to drop a stale native
    build dir -- e.g. the first release build after a debug one. Prefer the Node
    that ships with DevEco Studio (24.x, still accepts the call)."""
    override = os.environ.get("HSL_NODE", "").strip()
    if override:
        return override
    for cand in (os.environ.get("DEVECO_NODE", ""),
                 "C:/Program Files/Huawei/DevEco Studio/tools/node/node.exe"):
        if cand and Path(cand).is_file():
            return str(Path(cand))
    return "node"


NODE = _node()
RUNTIME = HSL_BUILD / "runtime"
PROBE_OUT = HSL_BUILD / "probe"
LAUNCHER_OUT = HSL_BUILD / "launcher"

BUNDLE = "com.hsts1.sts2"
BUNDLE_PROBE = "com.sts2ohos.hslprobe"
BUNDLE_LAUNCHER = "com.sts2ohos.hsl"
VERSION_CODE = 7_000_000


def gradle_quote(p: Path) -> str:
    return str(p).replace("\\", "/")


def load_versions() -> dict:
    f = HSL_BUILD / "versions.json"
    if f.is_file():
        return json.loads(f.read_text(encoding="utf-8"))
    return {}


def pinned_version() -> int:
    """HSL_VERSION_CODE=<n> freezes the HAP versionCode.

    The shell and the runtime module must share one versionCode, so a shell-only
    iteration can reuse the runtime HAP already signed and stored on the device
    instead of re-sending 220 MB. Only pin when the engine payload is unchanged.
    """
    raw = os.environ.get("HSL_VERSION_CODE", "").strip()
    return int(raw) if raw.isdigit() else 0


def bump_versions(key: str) -> dict:
    """Monotonic across all HSL HAPs: they share one bundle, so install -r
    rejects equal or lower versionCode (9568263)."""
    v = load_versions()
    top = [VERSION_CODE]
    for name in v:
        top.append(int(v[name]))
    pin = pinned_version()
    v[key] = pin if pin else max(top) + 1
    HSL_BUILD.mkdir(parents=True, exist_ok=True)
    (HSL_BUILD / "versions.json").write_text(json.dumps(v, indent=2), encoding="utf-8")
    return v


def read_text(p: Path) -> str:
    return p.read_text(encoding="utf-8")


def write_text(p: Path, s: str) -> None:
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(s, encoding="utf-8")
