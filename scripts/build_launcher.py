#!/usr/bin/env python3
"""Build the HSL 3.0 launcher HAP: ONE module, ONE native library (libentry.so).

HSL 3.0 ships two artifacts and nothing else:

    hsl-launcher.hap          ~6-8 MB   ArkTS launcher UI + GameAbility +
                                        `libs/arm64-v8a/libentry.so` ONLY
    hsl-runtime-coreclr.zip   ~70 MB    the engine + CoreCLR + FMOD + Spine +
                                        every managed assembly
                                        (scripts/build_runtime_zip.py)

There is no runtime module, no engine `libgodot.so` inside the HAP, no `sts2.so`,
no `.dll`, no FMOD/Spine library and no external runtime pack. The zip is pushed
to the device once; `hsl_runtime.cpp` unpacks it into el2 and maps it.

Usage
    py -3 -I scripts/build_launcher.py                  # debug HAP, unsigned
    py -3 -I scripts/build_launcher.py --release         # release HAP
    py -3 -I scripts/build_launcher.py --sign            # + HoKit sign (com.sts2ohos.hsl)
    py -3 -I scripts/build_launcher.py --release --sign   # what a release build does

`HOKIT_P12_PWD` is needed for --sign (see scripts/sign_hap_hokit.py). Signing is
fully offline: the `com.sts2ohos.hsl` provision is already cached in
build/hokit-provision/.

Output
    build/hsl/launcher/hsl-launcher-unsigned.hap             (or -release-)
    build/hsl/launcher/hsl-launcher-hokit-signed.hap         (with --sign)
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

PROJECT = env.HSL / "launcher"
ENTRY_CPP = PROJECT / "entry" / "src" / "main" / "cpp"
ENTRY_LIBS = PROJECT / "entry" / "libs" / "arm64-v8a"
HAP_BUILD = (PROJECT / "entry" / "build" / "default" / "outputs" / "default"
             / "entry-default-unsigned.hap")
BUNDLE = env.BUNDLE_LAUNCHER
SIGN_PROFILE = env.HSL_BUILD.parent / "hokit-provision" / f"{BUNDLE}.p7b"
ACL = "ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY"

# `libs/` of the built HAP may hold this and nothing else.
ALLOWED_LIB = "libentry.so"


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


def run(cmd: list, cwd: Path | None = None, env_extra: dict | None = None,
        fatal: bool = True) -> subprocess.CompletedProcess:
    print("  $ " + " ".join(str(c) for c in cmd))
    e = None
    if env_extra:
        e = dict(os.environ)
        e.update(env_extra)
    r = subprocess.run([str(c) for c in cmd], cwd=str(cwd) if cwd else None, env=e)
    if r.returncode != 0 and fatal:
        sys.exit(f"!! command failed ({r.returncode})")
    return r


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
        "compileSdkVersion": "26.0.1",
        "targetSdkVersion": "6.1.0(23)",
        "compatibleSdkVersion": "6.0.0(20)",
        "runtimeOS": "HarmonyOS",
        "buildOption": {
          "strictMode": { "caseSensitiveCheck": true, "useNormalizedOHMUrl": true }
        }
      }
    ],
    "buildModeSet": [ { "name": "debug" }, { "name": "release" } ]
  },
  "modules": [
    { "name": "entry", "srcPath": "./entry",
      "targets": [ { "name": "default", "applyToProducts": ["default"] } ] }
  ]
}
'''


def ensure_headers() -> None:
    """The C++ build needs `include/bridge_openharmony.h`, which is *engine* glue
    and therefore not tracked here. Copy it from the engine tree when it is
    missing; the two HSL headers next to it are tracked."""
    inc = ENTRY_CPP / "include"
    inc.mkdir(parents=True, exist_ok=True)
    bridge = inc / "bridge_openharmony.h"
    if bridge.is_file():
        return
    src = env.ENGINE_SRC / "platform" / "openharmony" / "bridge_openharmony.h"
    if src.is_file():
        shutil.copyfile(src, bridge)
        print(f"  include/bridge_openharmony.h <- {src}")
        return
    sys.exit(f"!! {bridge} missing and not available at {src}")


def prepare_project() -> None:
    """One module. The launcher UI and the GameAbility (own `:game` process) live
    in `entry`; the engine comes from the runtime zip, so there is nothing else to
    keep in sync."""
    ensure_headers()
    (PROJECT / "build-profile.json5").write_text(BUILD_PROFILE, encoding="utf-8")

    template = env.ROOT / "host-template"
    for name in ("package.json", ".npmrc", "local.properties", "hvigorfile.ts"):
        copy_if_different(template / name, PROJECT / name)
    copy_if_different(template / "hvigor" / "hvigor-config.json5",
                      PROJECT / "hvigor" / "hvigor-config.json5")

    nm_src, nm_dst = template / "node_modules", PROJECT / "node_modules"
    if not nm_src.is_dir():
        alt = os.environ.get("HSL_HOST_TEMPLATE")
        if alt:
            nm_src = Path(alt) / "node_modules"
    marker = Path("@ohos/hvigor/src/base/boot/hooks/exit.js")
    if nm_src.is_dir() and not (nm_dst / marker).is_file():
        if nm_dst.exists():
            shutil.rmtree(nm_dst)
        shutil.copytree(nm_src, nm_dst)
        print("  node_modules reused from host-template")

    # The ArkTS types for libentry.so are generated from the C++ headers by hand;
    # keep the module's copy in step with the source of truth.
    types = ENTRY_CPP / "types" / "libentry"
    for dst in (PROJECT / "entry" / "oh_modules" / "libentry.so",):
        if dst.exists():
            shutil.rmtree(dst)
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(types, dst)

    ver = env.bump_versions("launcher")
    app = PROJECT / "AppScope" / "app.json5"
    s = app.read_text(encoding="utf-8")
    s = re.sub(r'"bundleName": "[^"]*"', f'"bundleName": "{BUNDLE}"', s)
    s = re.sub(r'"versionCode": \d+', f'"versionCode": {ver["launcher"]}', s)
    # 3.1.0 is a plain semantic version so upgrade checks compare honestly against
    # v3.0.1 / 3.0.0. versionCode still bumps monotonically (install -r needs it).
    s = re.sub(r'"versionName": "[^"]*"', '"versionName": "3.1.0"', s)
    app.write_text(s, encoding="utf-8")
    print(f"  bundle={BUNDLE} versionCode={ver['launcher']}")
    return ver


def purge_stale_native_outputs() -> None:
    """Nothing but the CMake-built libentry.so may end up in the HAP.

    A .so left behind in entry/libs/ (from the 2.x pipeline, which staged
    libgodot.so/sts2.so/FMOD there) is copied into the HAP verbatim, which is
    exactly how a 300 MB "launcher" used to happen. Delete them, and drop the
    native build directory so hvigor cannot reuse a stale .so either.
    """
    removed = []
    if ENTRY_LIBS.is_dir():
        for p in sorted(ENTRY_LIBS.rglob("*")):
            if p.is_file():
                removed.append(p.name)
                p.unlink()
    for stale in (PROJECT / "entry" / "libs", PROJECT / "entry" / ".cxx"):
        if stale == ENTRY_LIBS:
            continue
        if stale.is_dir():
            shutil.rmtree(stale)
        elif stale.is_file():
            stale.unlink()
    if removed:
        print(f"  removed stale prebuilt libs: {', '.join(sorted(set(removed)))}")
    ENTRY_LIBS.mkdir(parents=True, exist_ok=True)


def _deveco_sdk_home() -> str:
    override = os.environ.get("DEVECO_SDK_HOME", "").strip()
    if override and Path(override).is_dir():
        return override
    cand = Path("C:/Program Files/Huawei/DevEco Studio/sdk")
    if cand.is_dir():
        return str(cand)
    return str(env.OHOS_SDK.parent)


def build_hap() -> Path:
    hvigor = PROJECT / "node_modules" / "@ohos" / "hvigor" / "bin" / "hvigor.js"
    if not hvigor.is_file():
        sys.exit(f"!! {hvigor} missing")
    if HAP_BUILD.is_file():
        HAP_BUILD.unlink()
    deveco_sdk = _deveco_sdk_home()
    run([env.NODE, hvigor, "assembleHap", "-p", "product=default",
         "-p", f"buildMode={BUILD_MODE}", "--no-daemon"],
        cwd=PROJECT,
        env_extra={
            "DEVECO_SDK_HOME": deveco_sdk,
            "OHOS_BASE_SDK_HOME": str(env.OHOS_SDK.parent),
            "PATH": str(env.HOST_JDK) + os.pathsep + os.environ.get("PATH", ""),
        })
    if not HAP_BUILD.is_file():
        sys.exit(f"!! {HAP_BUILD} not produced")
    return HAP_BUILD


def verify_single_hap(hap: Path) -> dict:
    """The 3.0 property, checked on the artifact itself: libs/ is libentry.so and
    nothing else, and no managed payload rode along."""
    with zipfile.ZipFile(hap) as z:
        names = z.namelist()
        libs = [(i.filename, i.file_size) for i in z.infolist()
                if i.filename.startswith("libs/") and not i.is_dir()]
        stray = [(n, s) for n, s in libs if n.rsplit("/", 1)[-1] != ALLOWED_LIB]
        dll = [n for n in names if n.endswith(".dll")]
        info = {}
        if "module.json" in names:
            mod = json.loads(z.read("module.json"))
            app = mod.get("app", {})
            info = {"versionCode": app.get("versionCode"),
                    "versionName": app.get("versionName"),
                    "bundleName": app.get("bundleName")}

    print(f"  libs/ in HAP: {len(libs)} entr{'y' if len(libs) == 1 else 'ies'}")
    for name, size in libs:
        print(f"    {size / 1048576.0:9.2f} MiB  {name}")
    if stray:
        sys.exit("!! libs/ must contain libentry.so only, found "
                 + ", ".join(n for n, _ in stray))
    if not libs:
        sys.exit("!! libs/ is empty: the CMake build of libentry.so did not run")
    if dll:
        sys.exit(f"!! {len(dll)} managed assemblies inside the HAP ({dll[:3]}); "
                 "they belong in hsl-runtime-coreclr.zip")
    return info


def sign(hap: Path) -> Path:
    pwd = os.environ.get("HOKIT_P12_PWD", "")
    if not pwd:
        print("  HOKIT_P12_PWD unset -> leaving the HAP unsigned")
        return hap
    cmd = [sys.executable, "-I", str(env.HSL / "scripts" / "sign_hap_hokit.py"),
           "--hap", str(hap), "--bundle", BUNDLE, "--acl", ACL]
    if SIGN_PROFILE.is_file():
        cmd += ["--profile", str(SIGN_PROFILE)]
    run(cmd, env_extra={"HOKIT_P12_PWD": pwd})
    signed = hap.with_name(hap.stem + "-hokit-signed.hap")
    if not signed.is_file():
        sys.exit(f"!! signing produced no {signed.name}")
    return signed


def main() -> int:
    print(f"== HSL 3.0 launcher HAP (bundle={BUNDLE}, buildMode={BUILD_MODE})")
    version = prepare_project()
    purge_stale_native_outputs()
    hap = build_hap()

    OUT.mkdir(parents=True, exist_ok=True)
    dst = OUT / f"hsl-launcher{SUFFIX}-unsigned.hap"
    shutil.copyfile(hap, dst)
    info = verify_single_hap(dst)
    print(f"  {dst} ({dst.stat().st_size / 1048576.0:.1f} MB)")
    if info:
        print(f"  versionCode={info.get('versionCode')} versionName={info.get('versionName')} "
              f"bundleName={info.get('bundleName')}")

    if "--sign" in sys.argv[1:]:
        signed = sign(dst)
        if signed != dst:
            verify_single_hap(signed)
            print(f"  {signed} ({signed.stat().st_size / 1048576.0:.1f} MB)")
    elif not os.environ.get("HOKIT_P12_PWD"):
        print("  (use --sign with HOKIT_P12_PWD set to produce an installable HAP)")

    print(f"  runtime: build/hsl/runtime-zip/hsl-runtime-coreclr.zip "
          f"(scripts/build_runtime_zip.py)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
