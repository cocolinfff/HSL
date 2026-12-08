#!/usr/bin/env python3
"""Build the merged-runtime probe as a HarmonyOS-target package for phones.

Why this exists
---------------
`loader/probe` is built with the OpenHarmony community SDK, whose device-define
set has no `phone` (only `default`). Two consequences made the earlier hand-repacked
HAP wrong on a HarmonyOS phone:

  * `module.deviceTypes` lost `phone`, so the package was not offered to phones;
  * the module metadata stayed OpenHarmony, and the phone's permission manager
    treated the declared kernel ACL as an unknown permission and prompted for it.

This script rebuilds the *same* probe sources (CoreCLR + JIT + engine all inside
`libs/arm64-v8a`, managed DLLs from `rawfile/`) against the DevEco HarmonyOS SDK,
with HTML-free package metadata:

  * bundle `com.sts2ohos.hsl`, versionCode 7000220, versionName 3.2.0.jit
  * deviceTypes phone/tablet/2in1 (HarmonyOS knows `phone`)
  * **no permission declarations at all** (A/B showed the declaration does not
    change the kernel decision, and declaring it is what triggered the prompt)
  * HSL's launcher icon

    py -3 -I scripts/build_merged_probe.py

Output: build/release/execmem-probe/hsl-jitprobe-merged-release-signed.hap
"""
from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_app as b  # noqa: E402

ROOT = b.env.ROOT
PROJECT = ROOT / "loader" / "probe"
OUT = ROOT / "build" / "release" / "execmem-probe"
SIGNING = ROOT / "build" / "huawei-test" / "signing"
RELEASE_HAP = ROOT / "build" / "release" / "v3.2.0" / "hsl-launcher-release-signed.hap"
TOOL = b.sdk_tool_dir() / "hap-sign-tool.jar"

APP = PROJECT / "AppScope" / "app.json5"
MODULE = PROJECT / "entry" / "src" / "main" / "module.json5"
PROFILE = PROJECT / "build-profile.json5"
ICONS = [
    PROJECT / "AppScope" / "resources" / "base" / "media" / "app_icon.png",
    PROJECT / "entry" / "src" / "main" / "resources" / "base" / "media" / "app_icon.png",
]
HSL_ICON = ROOT / "launcher" / "AppScope" / "resources" / "base" / "media" / "app_icon.png"


def packaged_icon(hap: Path) -> bytes:
    """The launcher icon exactly as it lands in a built HAP (hvigor re-encodes PNGs)."""
    with zipfile.ZipFile(hap) as z:
        for name in z.namelist():
            if name.endswith("/media/app_icon.png"):
                return z.read(name)
    raise SystemExit(f"no app_icon.png inside {hap}")

HARMONY_PRODUCT = '''{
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

PERMISSION_BLOCK = '''    "requestPermissions": [
      { "name": "ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY" }
    ],
'''


def patch_source() -> None:
    """Rewrite the probe sources in place. The caller snapshots and restores them."""
    app = APP.read_text(encoding="utf-8")
    app = app.replace("com.sts2ohos.hslprobe", "com.sts2ohos.hsl")
    app = app.replace('"versionCode": 7000066', '"versionCode": 7000220')
    app = app.replace("7.0.66-hslprobe", "3.2.0.jit")
    APP.write_text(app, encoding="utf-8")

    module = MODULE.read_text(encoding="utf-8").replace("\r\n", "\n")
    module = module.replace('"deviceTypes": ["2in1", "tablet"]', '"deviceTypes": ["phone", "tablet", "2in1"]')
    if PERMISSION_BLOCK in module:
        module = module.replace(PERMISSION_BLOCK, "")
    assert "requestPermissions" not in module, "permission block not removed"
    # Without a launcher skill the package has no home entry and the system shows
    # a launch-confirmation sheet instead of opening it like a normal app.
    if '"skills"' not in module:
        module = module.replace(
            '"exported": true,',
            '"exported": true,\n        "skills": [\n'
            '          { "entities": ["entity.system.home"], "actions": ["action.system.home"] }\n'
            '        ],', 1)
    assert '"entity.system.home"' in module, "home skill not injected"
    assert '"phone"' in module
    MODULE.write_text(module, encoding="utf-8")

    PROFILE.write_text(HARMONY_PRODUCT, encoding="utf-8")

    # The ArkTS compiler reads the .d.ts from oh_modules, not from cpp/types.
    types = PROJECT / "entry" / "src" / "main" / "cpp" / "types" / "libhslprobe" / "Index.d.ts"
    if types.is_file():
        shutil.copyfile(types, PROJECT / "entry" / "oh_modules" / "libhslprobe.so" / "Index.d.ts")
    for icon in ICONS:
        icon.write_bytes(HSL_ICON.read_bytes())


def build() -> Path:
    b.run([b.env.NODE, PROJECT / "node_modules/@ohos/hvigor/bin/hvigor.js", "assembleHap",
           "--mode", "module", "-p", "product=default", "-p", "buildMode=release", "--no-daemon"],
          cwd=PROJECT,
          env_extra={"DEVECO_SDK_HOME": str(b.env.deveco_sdk_home()),
                     "OHOS_BASE_SDK_HOME": str(b.env.OHOS_SDK.parent),
                     "JAVA_HOME": str(b.env.HOST_JDK.parent),
                     "PATH": str(b.env.HOST_JDK) + os.pathsep + os.environ.get("PATH", "")},
          capture=True)
    hap = PROJECT / "entry/build/default/outputs/default/entry-default-unsigned.hap"
    if not hap.is_file():
        raise SystemExit("hvigor produced no unsigned HAP")
    return hap


def check(hap: Path) -> dict:
    with zipfile.ZipFile(hap) as z:
        m = json.loads(z.read("module.json"))
        info = json.loads(z.read("pack.info"))
        icon = z.read("resources/base/media/app_icon.png")
        problems = []
        if m["app"]["bundleName"] != "com.sts2ohos.hsl":
            problems.append(f"bundle={m['app']['bundleName']}")
        if m["app"]["versionCode"] != 7000220:
            problems.append(f"versionCode={m['app']['versionCode']}")
        if m["app"]["buildMode"] != "release" or m["app"]["debug"] is not False:
            problems.append(f"buildMode={m['app']['buildMode']} debug={m['app']['debug']}")
        if m["app"].get("compileSdkType") != "HarmonyOS":
            problems.append(f"compileSdkType={m['app'].get('compileSdkType')}")
        if "phone" not in m["module"]["deviceTypes"]:
            problems.append(f"deviceTypes={m['module']['deviceTypes']}")
        if m["module"].get("requestPermissions"):
            problems.append(f"requestPermissions={m['module']['requestPermissions']}")
        if icon != packaged_icon(RELEASE_HAP):
            problems.append("icon differs from the launcher icon")
        pack_app = info["summary"]["app"]
        if pack_app["bundleName"] != "com.sts2ohos.hsl" or pack_app["version"]["code"] != 7000220:
            problems.append(f"pack.info app={pack_app}")
        pack_dev = info["summary"]["modules"][0]["deviceType"]
        if "phone" not in pack_dev:
            problems.append(f"pack.info deviceType={pack_dev}")
        if problems:
            raise SystemExit("package metadata is wrong: " + "; ".join(problems))
        return {"deviceTypes": m["module"]["deviceTypes"], "buildMode": m["app"]["buildMode"],
                "compileSdkType": m["app"].get("compileSdkType"), "packDeviceType": pack_dev}


def main() -> int:
    OUT.mkdir(parents=True, exist_ok=True)
    # Snapshot first: a failure half-way through patching must never leave the
    # tracked probe sources modified (that is how a stale versionCode got baked in).
    saved = {p: p.read_bytes() for p in (APP, MODULE, PROFILE, *ICONS)}
    try:
        patch_source()
        hap = build()
        print("built:", hap, hap.stat().st_size)
        print("metadata:", check(hap))
    finally:
        for path, data in saved.items():
            path.write_bytes(data)

    with tempfile.TemporaryDirectory(prefix="hsl-merged-") as td:
        work = Path(td)
        ref = work / "ref"; ref.mkdir()
        info = b.verify_signature(TOOL, RELEASE_HAP, ref)
        if info.get("type") != "release":
            raise SystemExit(f"reference profile is {info.get('type')}, expected release")
        pwd = (SIGNING / ".keystore.pwd").read_text().strip()
        signed = work / "hsl-jitprobe-merged-release-signed.hap"
        b.sign_artifact(TOOL, hap, signed, p12=SIGNING / "hsl-release.p12", cer=SIGNING / "HSL.cer",
                        p7b=ref / "verify-profile.p7b", alias="hslrelease",
                        alg=b._sign_alg(SIGNING / "HSL.cer", ""), store_pwd=pwd, key_pwd=pwd,
                        secrets=[pwd], in_form="zip", compatible_version=20)
        ver = work / "ver"; ver.mkdir()
        got = b.verify_signature(TOOL, signed, ver)
        if got.get("bundleName") != "com.sts2ohos.hsl":
            raise SystemExit(f"signed package bundle mismatch: {got}")
        with zipfile.ZipFile(signed) as z:
            if z.testzip() is not None:
                raise SystemExit("signed package failed its CRC check")
        check(signed)
        dest = OUT / signed.name
        shutil.copyfile(signed, dest)

    print("signed:", dest, dest.stat().st_size, b.sha256(dest))
    return 0


if __name__ == "__main__":
    sys.exit(main())
