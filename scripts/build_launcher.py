#!/usr/bin/env python3
"""Build the Phase-4 launcher as two HAPs in one bundle.

  entry    (shell)   pure ArkTS/ArkUI launcher: ~3 MB, no native libraries,
                     no libgodot, no game assets
  runtime  (feature) Godot + payload + crash guard: the heavy static part,
                     installed once, signed once

They share the bundle sandbox (filesDir), so the shell imports data into
versions/, symlinks active/game.pck, and the runtime ability reads it through
rawfile/_cl_.  Splitting modules is what keeps the shell at shell size instead
of dragging 225 MB of engine into every build.

    py -3 -I HSL/scripts/build_launcher.py

Output:
    build/hsl/launcher/hsl-shell-unsigned.hap
    build/hsl/launcher/hsl-runtime-unsigned.hap
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

PROJECT = env.HSL / "launcher"
PAYLOAD = env.PAYLOAD


def _arg(name: str, default: str = "") -> str:
    argv = sys.argv[1:]
    if name in argv and argv.index(name) + 1 < len(argv):
        return argv[argv.index(name) + 1]
    return default


# --release builds with `-p buildMode=release`, which is what Huawei's cloud /
# remote devices require (`module.json` then carries debug:false). Together with
# a 发布证书 + 发布Profile it produces an installable release package.
BUILD_MODE = "release" if "--release" in sys.argv[1:] else "debug"
OUT = Path(_arg("--out-dir", str(env.LAUNCHER_OUT)))
SUFFIX = "-release" if BUILD_MODE == "release" else ""

SHELL_HAP = PROJECT / "entry" / "build" / "default" / "outputs" / "default" / "entry-default-unsigned.hap"
RUNTIME_HAP = PROJECT / "runtime" / "build" / "default" / "outputs" / "default" / "runtime-default-unsigned.hap"

ENGINE_LIBS = [
    "libgodot.so",
    "sts2.so",
    "libGodotFmod.android.template_release.arm64.so",
    "libfmod.so",
    "libfmodstudio.so",
    "libspine_godot.android.template_release.arm64.so",
]


def run(cmd: list, cwd: Path | None = None, env_extra: dict | None = None) -> None:
    print("  $ " + " ".join(str(c) for c in cmd))
    e = None
    if env_extra:
        e = dict(os.environ)
        e.update(env_extra)
    r = subprocess.run([str(c) for c in cmd], cwd=str(cwd) if cwd else None, env=e)
    if r.returncode != 0:
        sys.exit(f"!! command failed ({r.returncode})")


def copy_if_different(src: Path, dst: Path) -> None:
    if dst.is_file() and dst.stat().st_size == src.stat().st_size:
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)


BUILD_PROFILE = '''{
  "app": {
    "signingConfigs": [],
    "products": [
      {
        "name": "default",
        "compileSdkVersion": 23,
        "compatibleSdkVersion": 20,
        "runtimeOS": "OpenHarmony",
        "buildOption": {
          "strictMode": { "caseSensitiveCheck": true, "useNormalizedOHMUrl": true }
        }
      }
    ],
    "buildModeSet": [ { "name": "debug" }, { "name": "release" } ]
  },
  "modules": [
    { "name": "entry", "srcPath": "./entry",
      "targets": [ { "name": "default", "applyToProducts": ["default"] } ] }%s
  ]
}
'''

RUNTIME_MODULE = ''',
    { "name": "runtime", "srcPath": "./runtime",
      "targets": [ { "name": "default", "applyToProducts": ["default"] } ] }'''


def write_build_profile(with_devhost: bool) -> None:
    # One module: the launcher UI and the game ability (own process) live in
    # `entry`; the engine comes from a runtime pack, so there is no second HAP to
    # keep in sync any more.
    (PROJECT / "build-profile.json5").write_text(BUILD_PROFILE % "", encoding="utf-8")


RUNTIME_PROFILE = (env.HSL / "launcher" / "runtime" / "build-profile.json5")


def write_runtime_profile(packed_engine: bool) -> None:
    """Toggles the runtime module between 'engine linked into the HAP' (default,
    what ships today) and 'engine comes from the runtime pack' (hsl_elf)."""
    args = "-DHSL_PACKED_ENGINE=ON" if packed_engine else ""
    s = RUNTIME_PROFILE.read_text(encoding="utf-8")
    import re as _re
    s = _re.sub(r'"arguments": "[^"]*"', f'"arguments": "{args}"', s)
    RUNTIME_PROFILE.write_text(s, encoding="utf-8")


def prepare_project(with_devhost: bool, packed_engine: bool = False) -> None:
    write_build_profile(with_devhost)
    poc = env.ROOT / "host-template"
    for name in ("package.json", ".npmrc", "local.properties", "hvigorfile.ts"):
        copy_if_different(poc / name, PROJECT / name)
    copy_if_different(poc / "hvigor" / "hvigor-config.json5", PROJECT / "hvigor" / "hvigor-config.json5")

    nm_src, nm_dst = poc / "node_modules", PROJECT / "node_modules"
    if not nm_src.is_dir():
        alt = os.environ.get("HSL_HOST_TEMPLATE")
        if alt:
            nm_src = Path(alt) / "node_modules"
    marker = Path("@ohos/hvigor/src/base/boot/hooks/exit.js")
    if nm_src.is_dir() and not (nm_dst / marker).is_file():
        if nm_dst.exists():
            shutil.rmtree(nm_dst)
        shutil.copytree(nm_src, nm_dst)
        print("  node_modules reused from poc/host")

    # The runtime module builds libentry from its own copy of the host sources;
    # keep it in sync so host-side features (LAN host export, crash guard) are
    # not lost to a stale copy.
    host_cpp = env.BUILD / "host" / "entry" / "src" / "main" / "cpp"
    rt_cpp = PROJECT / "entry" / "src" / "main" / "cpp"
    for name in ("crash_guard.cpp", "crash_guard.h", "napi_init.cpp"):
        if (host_cpp / name).is_file():
            copy_if_different(host_cpp / name, rt_cpp / name)

    types = PROJECT / "entry" / "src" / "main" / "cpp" / "types" / "libentry"
    dst = PROJECT / "runtime" / "oh_modules" / "libentry.so"
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(types, dst)

    ver = env.bump_versions("launcher")
    app = PROJECT / "AppScope" / "app.json5"
    s = app.read_text(encoding="utf-8")
    s = re.sub(r'"bundleName": "[^"]*"', f'"bundleName": "{env.BUNDLE_LAUNCHER}"', s)
    s = re.sub(r'"versionCode": \d+', f'"versionCode": {ver["launcher"]}', s)
    s = re.sub(r'"versionName": "[^"]*"',
               f'"versionName": "7.1.{ver["launcher"] - env.VERSION_CODE}-hsllauncher"', s)
    app.write_text(s, encoding="utf-8")
    print(f"  bundle={env.BUNDLE_LAUNCHER} versionCode={ver['launcher']}")


def stage_libs(packed_engine: bool = False) -> None:
    if not (PROJECT / "runtime").is_dir():
        print("  single-module build: engine comes from the runtime pack")
        return
    libs = PROJECT / "runtime" / "libs" / "arm64-v8a"
    if libs.is_dir():
        shutil.rmtree(libs)
    libs.mkdir(parents=True)
    if packed_engine:
        # The engine and its GDExtensions come from the runtime pack; the HAP
        # only carries libentry. hvigor packages whatever is in the module's
        # intermediates, so drop any previously built/staged native outputs.
        for stale in (PROJECT / "runtime" / "build", PROJECT / "runtime" / ".cxx",
                      PROJECT / "runtime" / "libs"):
            if stale.exists():
                shutil.rmtree(stale)
        print("  packed engine: no native libs staged into the HAP")
        return
    total = 0
    for name in ENGINE_LIBS:
        src = PAYLOAD / name
        if not src.is_file():
            sys.exit(f"!! {src} missing -- run root scripts/stage_payload.py first")
        copy_if_different(src, libs / name)
        total += src.stat().st_size
    print(f"  runtime libs: {len(ENGINE_LIBS)} files, {total/1e6:.1f} MB")


def stage_rawfile() -> None:
    raw = PROJECT / "entry" / "src" / "main" / "resources" / "rawfile"
    raw.mkdir(parents=True, exist_ok=True)
    cl = raw / "_cl_"
    cl.write_text(
        "--main-pack\n"
        "/data/storage/el2/base/files/games/dev/game.pck\n"
        "--print-fps\n",
        encoding="utf-8")
    print("  rawfile/_cl_ -> active/game.pck")


def build_modules() -> None:
    hvigor = PROJECT / "node_modules" / "@ohos" / "hvigor" / "bin" / "hvigor.js"
    if not hvigor.is_file():
        sys.exit(f"!! {hvigor} missing")
    run([env.NODE, hvigor, "assembleHap", "-p", "product=default", "-p", f"buildMode={BUILD_MODE}", "--no-daemon"],
        cwd=PROJECT,
        env_extra={
            "DEVECO_SDK_HOME": str(env.OHOS_SDK.parent),
            "OHOS_BASE_SDK_HOME": str(env.OHOS_SDK.parent),
            "PATH": str(env.HOST_JDK) + ";" + os.environ.get("PATH", ""),
        })
    for hap, name in ((SHELL_HAP, f"hsl-shell{SUFFIX}-unsigned.hap"),):
        if not hap.is_file():
            sys.exit(f"!! {hap} not produced")
        OUT.mkdir(parents=True, exist_ok=True)
        dst = OUT / name
        shutil.copyfile(hap, dst)
        print(f"  {dst} ({dst.stat().st_size/1e6:.1f} MB)")


def main() -> int:
    with_devhost = "--with-devhost" in sys.argv[1:]
    packed_engine = "--packed-engine" in sys.argv[1:]
    prepare_project(with_devhost, packed_engine)
    if with_devhost:
        stage_libs(packed_engine)
        stage_rawfile()
        build_modules()
    else:
        print("  shell-only build (use --with-devhost for the Godot dev host HAP)")
        build_shell_only()
    return 0


def build_shell_only() -> None:
    hvigor = PROJECT / "node_modules" / "@ohos" / "hvigor" / "bin" / "hvigor.js"
    if not hvigor.is_file():
        sys.exit(f"!! {hvigor} missing")
    run([env.NODE, hvigor, "assembleHap", "-p", "product=default", "-p", f"buildMode={BUILD_MODE}", "--no-daemon"],
        cwd=PROJECT,
        env_extra={
            "DEVECO_SDK_HOME": str(env.OHOS_SDK.parent),
            "OHOS_BASE_SDK_HOME": str(env.OHOS_SDK.parent),
            "PATH": str(env.HOST_JDK) + ";" + os.environ.get("PATH", ""),
        })
    if not SHELL_HAP.is_file():
        sys.exit("!! shell HAP not produced")
    OUT.mkdir(parents=True, exist_ok=True)
    dst = OUT / f"hsl-shell{SUFFIX}-unsigned.hap"
    shutil.copyfile(SHELL_HAP, dst)
    print(f"  {dst} ({dst.stat().st_size/1e6:.1f} MB)")


if __name__ == "__main__":
    sys.exit(main())
