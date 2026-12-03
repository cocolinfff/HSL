"""Minimal environment for the HSL build/sign helpers (standalone repo)."""
from __future__ import annotations

import os
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def _load() -> None:
    for name in ("hsl.env", "hsts.env"):
        f = ROOT / name
        if not f.is_file():
            continue
        for raw in f.read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))
        break


_load()


def _path(name: str, default: str) -> Path:
    return Path(os.environ.get(name, default)).expanduser()


BUILD = _path("HSL_BUILD", str(ROOT / "build"))
OHOS_SDK = _path("OHOS_SDK", "D:/py/Hunciv/sdk/ohos/23")
HOST_JDK = _path("HOST_JDK", "D:/py/Hunciv/sdk/host-jdk21/bin")
HDC = _path("HDC", str(OHOS_SDK / "toolchains" / "hdc.exe"))
HAP_SIGN_TOOL = OHOS_SDK / "toolchains" / "lib" / "hap-sign-tool.jar"
