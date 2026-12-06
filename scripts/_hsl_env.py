#!/usr/bin/env python3
"""Shared paths for the HSL project.

Everything HSL writes lives under `<repo>/build` (git-ignored). Everything HSL
*reads* comes from one of three places, in this order:

  1. `hsl.env` in the repository root (git-ignored, see `hsl.env.example`);
  2. the process environment (same names, so CI can export them);
  3. a default -- either repo-relative (`engine/godot`, `build/hap-payload`) or a
     standard location of the official tool (DevEco Studio's bundled SDK/JDK/
     Node).

No path in this file points at a particular person's machine. Every external
input is named by an environment variable, so a developer and CI configure the
same thing the same way:

    OHOS_SDK              OpenHarmony / HarmonyOS NDK root (API 23 in the
                          proven payload). Engine SCons (`OPENHARMONY_SDK_PATH`),
                          `llvm-strip`, `clang` for the shims, `libc++_shared.so`
                          and `hdc` are all taken from here.
    DEVECO_SDK_HOME       DevEco Studio SDK root (holds `default/openharmony`,
                          the API 26.0.1 SDK hvigor needs for the launcher HAP
                          and the `.app`). Not the same tree as OHOS_SDK: hvigor
                          builds the shell, the NDK above compiles the engine.
    HOST_JDK              `bin` directory of a JDK 21 (`java`, `keytool`).
    HDC                   full path of `hdc`; defaults to `<OHOS_SDK>/toolchains`
                          (`HSL_HDC` is accepted as an alias).
    HSL_NODE              Node.js 24 binary for hvigor (older than 26).
    STS2_DIR              the user's own Steam install of "Slay the Spire 2".
    HSL_ENGINE_REPO       engine git worktree, default `engine/godot` submodule.
    HSL_ENGINE_SRC        tree SCons compiles, default `HSL_ENGINE_REPO`.
    HSL_PAYLOAD           staged engine-side payload (FMOD/Spine/GDExtensions).
    HSL_DOTNET_FX         extracted official linux-musl-arm64 runtime pack.
    HSL_CORECLR_NATIVE    patched CoreCLR `.so`s (win over HSL_DOTNET_FX).
    HSL_STEAMWORKS_SHIM   built `Steamworks.NET.dll` replacement.
    HSL_HOST_TEMPLATE     an hvigor project that already has `node_modules`.

Copy `hsl.env.example` to `hsl.env` and adjust; `hsl.env` is git-ignored. See
`docs/building.md` for the full table (what to install, which version, licence).
"""
from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

# <repo>/scripts/_hsl_env.py -> <repo>
HSL = Path(__file__).resolve().parent.parent
ROOT = HSL

# Late-bound so `HSL_STEAMWORKS_SHIM` and friends can be reported without the
# module refusing to import on a machine that is only building the HAP.
_WINDOWS = os.name == "nt"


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


def _env(name: str) -> str:
    return os.environ.get(name, "").strip()


def _path(name: str, default: str | Path = "") -> Path:
    return Path(os.environ.get(name, str(default)) or default).expanduser()


def _first_dir(candidates) -> Path | None:
    for c in candidates:
        if not c:
            continue
        p = Path(str(c)).expanduser()
        if p.is_dir():
            return p
    return None


BUILD = _path("HSL_BUILD", ROOT / "build")
HSL_BUILD = BUILD / "hsl"

# --------------------------------------------------------------- SDKs / JDK --
# DevEco Studio ships one tree per API level under `<DEVECO_SDK_HOME>/default/`:
# `openharmony/` (ets, js, native, previewer, toolchains) and `hms/`. OHOS_SDK is
# such a tree -- `.../sdk/ohos/23` for the API 23 NDK the payload was proven with,
# or DevEco's own `.../sdk/default/openharmony` for API 26.0.1.
_DEVECO_DEFAULT = Path("C:/Program Files/Huawei/DevEco Studio/sdk") if _WINDOWS else None

DEVECO_SDK_HOME: Path | None = _first_dir(
    [_env("DEVECO_SDK_HOME"), _DEVECO_DEFAULT])

_sdk_guess = _first_dir([
    (DEVECO_SDK_HOME / "default" / "openharmony") if DEVECO_SDK_HOME else None,
    (_DEVECO_DEFAULT / "default" / "openharmony") if _DEVECO_DEFAULT else None,
])
OHOS_SDK_FROM_ENV = bool(_env("OHOS_SDK"))
OHOS_SDK: Path = (_path("OHOS_SDK") if OHOS_SDK_FROM_ENV
                  else (_sdk_guess or Path("<OHOS_SDK-unset>")))
if not OHOS_SDK_FROM_ENV and _sdk_guess is not None and not _env("HSL_QUIET"):
    # Loud on purpose: the NDK decides the bytes of libgodot.so AND of the
    # libc++_shared.so that goes into the payload, so silently compiling against
    # DevEco's API 26 instead of the proven API 23 produces a different archive.
    print(f"[hsl] OHOS_SDK unset -> {OHOS_SDK}\n"
          "      this NDK decides libgodot.so / libc++_shared.so bytes; pin it in "
          "hsl.env (docs/building.md 1.1, HSL_QUIET=1 to silence)", file=sys.stderr)
elif OHOS_SDK_FROM_ENV and not OHOS_SDK.is_dir() and not _env("HSL_QUIET"):
    print(f"[hsl] OHOS_SDK={OHOS_SDK} is not a directory -- fix it in hsl.env "
          "(docs/building.md 1.1)", file=sys.stderr)

# DevEco's own JBR is the JDK DevEco itself runs hvigor/hap-sign-tool with (21 on
# older releases, 25 on 26.0.1), so it is the default. `.` means "whatever `java`
# resolves to on PATH"; set HOST_JDK to a JDK 21 `bin` directory to pin Temurin.
_deveco_jbr = (_DEVECO_DEFAULT.parent / "jbr" / "bin") if _DEVECO_DEFAULT else None
HOST_JDK: Path = (_path("HOST_JDK") if _env("HOST_JDK")
                  else (_deveco_jbr if _deveco_jbr and _deveco_jbr.is_dir()
                        else Path(".")))

HDC: Path = (_path("HDC") if _env("HDC")
             else _path("HSL_HDC") if _env("HSL_HDC")   # documented alias
             else OHOS_SDK / "toolchains" / ("hdc.exe" if _WINDOWS else "hdc"))

STS2_DIR: Path = (_path("STS2_DIR") if _env("STS2_DIR")
                  else Path("<STS2_DIR-unset>"))

# ------------------------------------------------------------ engine sources --
# `engine/godot` is the git submodule (fork cocolinfff/godot-hsl-ohos, branch
# hsl-4.5.1-ohos) that carries the OpenHarmony port; nothing is patched into a
# copy any more.
#
# ENGINE_REPO is the tracked submodule worktree (provenance, engine_sync.py).
# ENGINE_SRC is the tree SCons compiles and defaults to the same path, so a clean
# clone builds in place; set HSL_ENGINE_SRC to build in an out-of-tree copy (an
# incremental tree) while still diffing it against the submodule.
ENGINE_REPO = _path("HSL_ENGINE_REPO", HSL / "engine" / "godot")
ENGINE_SRC = _path("HSL_ENGINE_SRC", ENGINE_REPO)

# Staged engine-side payload: FMOD + Spine GDExtensions and the FMOD SDK natives.
PAYLOAD = _path("HSL_PAYLOAD", BUILD / "hap-payload")

# The hvigor host project used when `host-template/` has no node_modules yet.
HOST_TEMPLATE: Path | None = _first_dir([_env("HSL_HOST_TEMPLATE")])

# ------------------------------------------------------------------- .NET ----
# The official `Microsoft.NETCore.App.Runtime.linux-musl-arm64` pack, extracted:
#   <HSL_DOTNET_FX>/managed    BCL
#   <HSL_DOTNET_FX>/native     pristine CoreCLR etc.
DOTNET_FX = _path("HSL_DOTNET_FX", HSL_BUILD / "fx-arm64")
DOTNET_FX_MANAGED = DOTNET_FX / "managed"
DOTNET_FX_NATIVE = DOTNET_FX / "native"

# The patched CoreCLR build (loader/coreclr/ohos-coreclr.patch) wins over the pack.
CORECLR_NATIVE = _path("HSL_CORECLR_NATIVE", HSL_BUILD / "runtime" / "native")

# The Steamworks.NET replacement (loader/coreclr/shims/steamworks).
STEAMWORKS_SHIM = _path(
    "HSL_STEAMWORKS_SHIM",
    HSL / "loader" / "coreclr" / "shims" / "steamworks" / "bin" / "Release"
    / "net9.0" / "Steamworks.NET.dll")


def _node() -> str:
    """hvigor still calls `fs.rmdirSync(dir, {recursive:true})`, which Node >= 26
    rejects (`ERR_INVALID_ARG_VALUE`) the moment it has to drop a stale native
    build dir -- e.g. the first release build after a debug one. Prefer the Node
    that ships with DevEco Studio (24.x, still accepts the call)."""
    override = _env("HSL_NODE")
    if override:
        return override
    for cand in (_env("DEVECO_NODE"),
                 str(_DEVECO_DEFAULT.parent / "tools" / "node" / "node.exe")
                 if _DEVECO_DEFAULT else ""):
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


def deveco_sdk_home() -> Path:
    """SDK root for hvigor / DevEco: the directory that holds `default/`.

    `DEVECO_SDK_HOME` when set (DevEco Studio's own `.../sdk`), else the parent of
    `OHOS_SDK` -- an API-versioned tree such as `.../sdk/ohos/23` is an SDK root
    too. Passed as `DEVECO_SDK_HOME` to hvigor and written into the generated
    `local.properties`.
    """
    return DEVECO_SDK_HOME or OHOS_SDK.parent


def write_local_properties(project: Path) -> Path:
    """Write `local.properties` for an hvigor project (git-ignored, generated).

    It used to be a tracked file with the author's SDK path in it; hvigor only
    needs `sdk.dir` to point at a directory holding `default/` (or an API dir).
    """
    p = Path(project) / "local.properties"
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(f"sdk.dir={gradle_quote(deveco_sdk_home())}\n", encoding="utf-8")
    return p


def missing(name: str, value: Path, hint: str) -> str:
    """One-line, actionable message for a path that is not configured."""
    return (f"!! {name}={value} missing\n"
            f"   set {name} in hsl.env (see hsl.env.example) -- {hint}")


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
    raw = _env("HSL_VERSION_CODE")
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
