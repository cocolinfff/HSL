#!/usr/bin/env python3
"""Build the AppGallery Connect `.app` (App Pack) for HSL.

What AppGallery Connect wants
-----------------------------
AGC does not take a `.hap`.  It takes a `.app` (App Pack): a zip whose root holds
exactly one `pack.info` and the module package(s) beside it:

    pack.info                    project-level metadata (app + module summary)
    entry-default.hap            the module package, byte for byte as built
    pac.json                     privacy statement (only when the module has one)

`hvigor assembleApp` produces that file.  `-p buildMode=release` makes the inner
`module.json` carry `"debug": false`, which is what a release submission needs.
(When signing is configured, hvigor renames the module package inside the pack
to `entry-default-signed.hap`; unsigned it is `entry-default.hap`.)

Two modes
---------
    py -3 -I scripts/build_app.py
        Unsigned release .app  ->  build/release/<version>/hsl-launcher-release-unsigned.app
                                    build/hsl/launcher/hsl-launcher-release-unsigned.app

    HSL_STORE_PWD=... HSL_KEY_PWD=... py -3 -I scripts/build_app.py \\
        --p12 app-release.p12 --cer app-release.cer --p7b app-release.p7b \\
        --alias "hsl release"
        Signed release .app    ->  .../hsl-launcher-release-signed.app
        (the inner HAP is signed first, then the outer .app -- see below)

Why signing is done with `hap-sign-tool.jar` and not `signingConfigs`
--------------------------------------------------------------------
`hvigor-ohos-plugin` *does* natively sign both artifacts (tasks `SignHap` and
`SignApp`, both `java -jar hap-sign-tool.jar sign-app ...`).  But it never uses
the password text found in `build-profile.json5`: `getKeyStorePwd()` /
`getKeyPwd()` always run it through `DecipherUtil.decryptPwd()` (see
`node_modules/@ohos/hvigor-ohos-plugin/src/tasks/sign/command-builder-impl/
common-sign-command-builder.js`), which requires

  * a hex string of >= 32 chars (plain text is rejected outright:
    `INVALID_DATA` / `INVALID_PASSWORD_LENGTH`), and
  * a `material/` directory holding `fd`, `ac`, `ce` beside the `.p12`
    (AES-128-GCM data key wrapped by a PBKDF2 key derived from those files),

i.e. the encrypted blobs DevEco Studio itself writes.  A password handed over in
an environment variable cannot be fed to `signingConfigs` at all.

So this script does what hvigor would have done, with the same SDK tool, and the
same flag set (`sign-app -mode localSign ...`), in the official App Pack order:

    1. hvigor assembleApp                -> launcher-default-unsigned.app
    2. sign-app  (inner HAP)             -> entry-default-signed.hap
    3. app_packing_tool --mode app       -> re-packed .app with the signed HAP
    4. sign-app  (outer .app, inForm zip)-> launcher-default-signed.app
    5. verify-app (outer .app)           -> chain + profile checked, printed

Passwords come from `HSL_STORE_PWD` / `HSL_KEY_PWD` and are never printed (the
echoed command line is masked).  `--hvigor-sign` is kept as an escape hatch for
people who *do* have DevEco's encrypted material: it injects `signingConfigs`
into `launcher/build-profile.json5` (restored in a `finally`) and lets hvigor
sign both packages itself, using the encrypted strings from
`HSL_STORE_PWD_ENC` / `HSL_KEY_PWD_ENC`.

Everything under `launcher/` is snapshotted and restored, so `git status` stays
clean.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402
import build_launcher as launcher  # noqa: E402

PROJECT = launcher.PROJECT
APP_JSON5 = PROJECT / "AppScope" / "app.json5"
BUILD_PROFILE = PROJECT / "build-profile.json5"
PROJECT_OUT = PROJECT / "build" / "outputs" / "default"
UNSIGNED_APP = PROJECT_OUT / "launcher-default-unsigned.app"
SIGNED_APP = PROJECT_OUT / "launcher-default-signed.app"

ALLOWED_LIB = launcher.ALLOWED_LIB          # libentry.so
# Known device classes. A build may ship any non-empty subset: devices
# outside the measured working set (docs/device-matrix.md) must not be
# offered a package that cannot run.
DEVICE_TYPES = ["phone", "tablet", "2in1"]
DEFAULT_BUNDLE = env.BUNDLE_LAUNCHER


# --------------------------------------------------------------------------- #
# helpers
# --------------------------------------------------------------------------- #

def die(msg: str) -> None:
    sys.exit(f"!! {msg}")


def sdk_tool_dir() -> Path:
    """`<devEco>/sdk/default/<openharmony|hms>/toolchains/lib` -- the directory
    that holds hap-sign-tool.jar / app_packing_tool.jar.

    The SDK root comes from `DEVECO_SDK_HOME` (hsl.env or env); no path is
    assumed beyond what that variable names.
    """
    for root in dict.fromkeys((env.deveco_sdk_home(), env.OHOS_SDK.parent)):
        for flavour in ("openharmony", "hms"):
            d = root / "default" / flavour / "toolchains" / "lib"
            if (d / "hap-sign-tool.jar").is_file():
                return d
    die("hap-sign-tool.jar not found (set DEVECO_SDK_HOME to DevEco Studio's sdk dir, "
        "docs/building.md section 1.1)")


def java() -> Path:
    for cand in (env.HOST_JDK / "java.exe", env.HOST_JDK / "java"):
        if cand.is_file():
            return cand
    die(f"java not found (set HOST_JDK to a JDK 21 bin directory; now {env.HOST_JDK})")


def mask(cmd: list, secrets: list) -> str:
    out = []
    for c in cmd:
        c = str(c)
        for s in secrets:
            if s and s in c:
                c = c.replace(s, "***")
        out.append(c)
    return " ".join(out)


def run(cmd: list, cwd: Path | None = None, env_extra: dict | None = None,
        secrets: list | None = None, fatal: bool = True,
        capture: bool = False) -> subprocess.CompletedProcess:
    print("  $ " + mask(cmd, secrets or []))
    e = None
    if env_extra:
        e = dict(os.environ)
        e.update(env_extra)
    r = subprocess.run([str(c) for c in cmd], cwd=str(cwd) if cwd else None, env=e,
                       capture_output=capture, text=capture,
                       encoding="utf-8" if capture else None,
                       errors="replace" if capture else None)
    if capture:
        seen = []
        for line in (r.stdout or "").splitlines():
            body = line.split(" - ")[-1].strip()
            if any(k in body for k in ("Signature Algorithm", "Key length",
                                       "verify-app success", "ERROR", "Error Message",
                                       "verify: ")) and body not in seen:
                seen.append(body)
                print("    " + body)
    if r.returncode != 0 and fatal:
        die(f"command failed ({r.returncode})")
    return r


def sha256(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def rel(p: Path) -> str:
    try:
        return str(p.relative_to(env.HSL)).replace("\\", "/")
    except ValueError:
        return str(p)


def mib(n: int) -> str:
    return f"{n / 1048576.0:.2f} MiB"


def find_version_code(app_json5: Path) -> int:
    m = re.search(r'"versionCode":\s*(\d+)', app_json5.read_text(encoding="utf-8"))
    return int(m.group(1)) if m else 0


def find_version_name(app_json5: Path) -> str:
    m = re.search(r'"versionName":\s*"([^"]*)"', app_json5.read_text(encoding="utf-8"))
    return m.group(1) if m else "0.0.0"


# --------------------------------------------------------------------------- #
# build
# --------------------------------------------------------------------------- #

def assemble(version_code: int | None, bundle: str | None,
             version_name: str | None) -> dict:
    """Run `hvigor assembleApp` with a temporarily edited manifest."""
    original_app = APP_JSON5.read_text(encoding="utf-8")
    original_profile = BUILD_PROFILE.read_text(encoding="utf-8")
    keep_code = find_version_code(APP_JSON5)
    keep_name = find_version_name(APP_JSON5)
    try:
        # prepare_project() syncs node_modules/headers/types, writes the canonical
        # build-profile.json5, pins bundle + versionName=3.1.0 and bumps versionCode.
        launcher.ensure_headers()
        launcher.prepare_project()
        launcher.purge_stale_native_outputs()

        s = APP_JSON5.read_text(encoding="utf-8")
        code = version_code if version_code is not None else keep_code
        if code:
            s = re.sub(r'"versionCode":\s*\d+', f'"versionCode": {code}', s)
        if bundle:
            s = re.sub(r'"bundleName":\s*"[^"]*"', f'"bundleName": "{bundle}"', s)
        if version_name:
            s = re.sub(r'"versionName":\s*"[^"]*"', f'"versionName": "{version_name}"', s)
        APP_JSON5.write_text(s, encoding="utf-8")
        print(f"  app.json5: bundle={bundle or 'unchanged'} "
              f"versionName={version_name or keep_name} versionCode={code}")

        if UNSIGNED_APP.is_file():
            UNSIGNED_APP.unlink()
        hvigor = PROJECT / "node_modules" / "@ohos" / "hvigor" / "bin" / "hvigor.js"
        if not hvigor.is_file():
            die(f"{hvigor} missing (run scripts/build_launcher.py once)")
        run([env.NODE, hvigor, "assembleApp", "-p", "product=default",
             "-p", "buildMode=release", "--no-daemon"],
            cwd=PROJECT,
            env_extra={
                "DEVECO_SDK_HOME": str(env.deveco_sdk_home()),
                "OHOS_BASE_SDK_HOME": str(env.OHOS_SDK.parent),
                "PATH": str(env.HOST_JDK) + os.pathsep + os.environ.get("PATH", ""),
            })
        if not UNSIGNED_APP.is_file():
            die(f"{UNSIGNED_APP} not produced")
    finally:
        APP_JSON5.write_text(original_app, encoding="utf-8")
        BUILD_PROFILE.write_text(original_profile, encoding="utf-8")
    return {"versionCode": code, "versionName": version_name or keep_name}


# --------------------------------------------------------------------------- #
# verification
# --------------------------------------------------------------------------- #

def verify_app(app: Path, want_debug: bool = False) -> dict:
    """Inspect the App Pack the way AppGallery Connect will: pack.info, one
    module HAP, a release (non-debug) module manifest, and a `libs/` that holds
    libentry.so and nothing else."""
    print(f"\n== verify {app.name} ({mib(app.stat().st_size)})")
    with zipfile.ZipFile(app) as z:
        infos = [i for i in z.infolist() if not i.is_dir()]
        names = [i.filename for i in infos]
        print("  entries:")
        for i in infos:
            print(f"    {mib(i.file_size):>11}  {i.filename}")

        if "pack.info" not in names:
            die("pack.info missing from the App Pack root (AGC rejects it)")
        pack_info = json.loads(z.read("pack.info"))
        summary = pack_info.get("summary", {})
        sapp = summary.get("app", {})
        sver = sapp.get("version", {})
        modules = [m.get("distro", {}).get("moduleName")
                   for m in summary.get("modules", [])]
        pkgs = [p.get("name") for p in pack_info.get("packages", [])]
        print(f"  pack.info: bundleName={sapp.get('bundleName')} "
              f"bundleType={sapp.get('bundleType')} "
              f"version={sver.get('name')}({sver.get('code')}) "
              f"modules={modules} packages={pkgs} "
              f"misc={[i.filename for i in infos if not i.filename.endswith(('.hap', '.info'))]}")

        haps = [n for n in names if n.endswith(".hap")]
        if len(haps) != 1:
            die(f"expected exactly one .hap in the App Pack, found {haps}")
        hap_name = haps[0]
        hap_bytes = z.read(hap_name)
        print(f"  inner HAP: {hap_name} ({mib(len(hap_bytes))})")

    # the HAP is itself a zip -> inspect it from memory
    import io
    with zipfile.ZipFile(io.BytesIO(hap_bytes)) as h:
        hnames = [i.filename for i in h.infolist() if not i.is_dir()]
        if "module.json" not in hnames:
            die("module.json missing from the inner HAP")
        mod = json.loads(h.read("module.json"))
        app_block = mod.get("app", {})
        module = mod.get("module", {})
        libs = [(i.filename, i.file_size) for i in h.infolist()
                if i.filename.startswith("libs/") and not i.is_dir()]
        dll = [n for n in hnames if n.endswith(".dll")]

    fields = {
        "bundleName": app_block.get("bundleName"),
        "versionName": app_block.get("versionName"),
        "versionCode": app_block.get("versionCode"),
        "minAPIVersion": app_block.get("minAPIVersion"),
        "targetAPIVersion": app_block.get("targetAPIVersion"),
        "compileSdkVersion": app_block.get("compileSdkVersion"),
        "compileSdkType": app_block.get("compileSdkType"),
        "debug": app_block.get("debug"),
        "deviceTypes": module.get("deviceTypes"),
        "requestPermissions": [p.get("name") for p in module.get("requestPermissions", [])],
        "abilities": [a.get("name") for a in module.get("abilities", [])],
        "moduleType": module.get("type"),
    }
    print("  module.json:")
    for k, v in fields.items():
        print(f"    {k:18} {v}")
    print(f"  libs/ in HAP ({len(libs)}):")
    for n, s in libs:
        print(f"    {mib(s):>11}  {n}")

    if fields["debug"] is not want_debug:
        die(f"module.json debug={fields['debug']!r}, expected {want_debug!r} "
            f"(buildMode=release is required for AGC)")
    if fields["compileSdkType"] != "HarmonyOS":
        die(f"compileSdkType={fields['compileSdkType']!r}, expected 'HarmonyOS'")
    types = fields["deviceTypes"] or []
    unknown = [t for t in types if t not in DEVICE_TYPES]
    if not types or unknown:
        die(f"deviceTypes={types} is not a usable subset of {DEVICE_TYPES}")
    print(f"  deviceTypes        {types}")
    if [n for n, _ in libs] != [f"libs/arm64-v8a/{ALLOWED_LIB}"]:
        die(f"libs/ must be exactly libs/arm64-v8a/{ALLOWED_LIB}, found {[n for n, _ in libs]}")
    if dll:
        die(f"{len(dll)} managed .dll inside the HAP ({dll[:3]}) -- they belong in the runtime zip")

    lib_size = libs[0][1]
    if lib_size < 100_000:
        die(f"{ALLOWED_LIB} is only {lib_size} bytes -- the CMake build did not really run")

    print(f"  sha256 {sha256(app)}")
    return {"pack_info": pack_info, "module": fields, "hap_name": hap_name,
            "hap_size": len(hap_bytes), "libs": libs, "entries": names,
            "sha256": sha256(app), "size": app.stat().st_size}


# --------------------------------------------------------------------------- #
# signing (hap-sign-tool.jar, plain passwords from the environment)
# --------------------------------------------------------------------------- #

def _sign_alg(cer: Path, override: str) -> str:
    """AGC issues either an ECC or an RSA app certificate; `sign-app -signAlg`
    must match, otherwise the tool errors out with a cryptic key error."""
    if override:
        return override
    blob = cer.read_bytes()
    # PEM -> DER, then look for the SubjectPublicKeyInfo algorithm OID.
    if b"-----BEGIN" in blob:
        import base64
        body = b"".join(l for l in blob.splitlines() if not l.startswith(b"-----"))
        try:
            blob = base64.b64decode(body)
        except Exception:
            pass
    ecc = bytes.fromhex("06072a8648ce3d0201")     # id-ecPublicKey
    rsa = bytes.fromhex("06092a864886f70d010101")  # rsaEncryption
    if ecc in blob:
        return "SHA256withECDSA"
    if rsa in blob:
        return "SHA256withRSA"
    return "SHA256withECDSA"


def sign_artifact(tool: Path, src: Path, dst: Path, *, p12: Path, cer: Path,
                  p7b: Path, alias: str, alg: str, store_pwd: str,
                  key_pwd: str, in_form: str = "", sign_code: int = 1,
                  compatible_version: int = 0, secrets: list | None = None) -> None:
    cmd = [java(), "-jar", tool, "sign-app",
           "-mode", "localSign",
           "-keystoreFile", str(p12),
           "-keystorePwd", store_pwd,
           "-keyAlias", alias,
           "-keyPwd", key_pwd,
           "-signAlg", alg,
           "-appCertFile", str(cer),
           "-profileFile", str(p7b),
           "-profileSigned", "1",
           "-inFile", str(src),
           "-outFile", str(dst),
           "-signCode", str(sign_code)]
    if in_form:
        cmd += ["-inForm", in_form]
    if compatible_version:
        cmd += ["-compatibleVersion", str(compatible_version)]
    if dst.is_file():
        dst.unlink()
    run(cmd, secrets=secrets)
    if not dst.is_file():
        die(f"sign-app produced no {dst.name}")


def _embedded_json(blob: bytes) -> dict:
    """`verify-app -outProfile` writes a PKCS#7 container with the provision JSON
    in its content; pull that object out with a brace walk (the padding around it
    is binary)."""
    start = blob.find(b'{"version')
    if start < 0:
        start = blob.find(b"{")
    if start < 0:
        raise ValueError("no JSON object in profile blob")
    depth = 0
    for i in range(start, len(blob)):
        if blob[i] == 0x7B:
            depth += 1
        elif blob[i] == 0x7D:
            depth -= 1
            if depth == 0:
                return json.loads(blob[start:i + 1].decode("utf-8"))
    raise ValueError("unterminated JSON object in profile blob")


def verify_signature(tool: Path, app: Path, workdir: Path) -> dict:
    chain = workdir / "verify-chain.cer"
    profile = workdir / "verify-profile.p7b"
    run([java(), "-jar", tool, "verify-app", "-inFile", str(app),
         "-inForm", "zip", "-outCertChain", str(chain), "-outProfile", str(profile)],
        capture=True)
    info = {"certChain": chain.is_file(), "profile": profile.is_file()}
    if profile.is_file():
        try:
            j = _embedded_json(profile.read_bytes())
            c = j.get("content", j)
            info.update({
                "type": c.get("type"),
                "bundleName": c.get("bundle-info", {}).get("bundle-name"),
                "versionName": c.get("version-name"),
                "versionCode": c.get("version-code"),
                "apl": c.get("bundle-info", {}).get("apl"),
                "allowedAcls": (c.get("acls") or {}).get("allowed-acls"),
            })
        except Exception as exc:  # noqa: BLE001
            info["profileParseError"] = str(exc)
    return info


def sign_app(app: Path, args) -> tuple[Path, dict]:
    tools = sdk_tool_dir()
    tool = tools / "hap-sign-tool.jar"
    pack_tool = tools / "app_packing_tool.jar"
    p12, cer, p7b = Path(args.p12), Path(args.cer), Path(args.p7b)
    for p, what in ((p12, "--p12"), (cer, "--cer"), (p7b, "--p7b")):
        if not p.is_file():
            die(f"{what} {p} does not exist")
    store_pwd = os.environ.get(args.store_pwd_env, "")
    key_pwd = os.environ.get(args.key_pwd_env, "")
    if not store_pwd or not key_pwd:
        die(f"set {args.store_pwd_env} and {args.key_pwd_env} "
            "(passwords are read from the environment only, never from flags)")
    secrets = [store_pwd, key_pwd]

    alg = _sign_alg(cer, args.sign_alg)
    print(f"\n== sign with {tool.name} "
          f"(alias={args.alias}, signAlg={alg}, profile={p7b.name})")

    work = Path(tempfile.mkdtemp(prefix="hsl-app-sign-"))
    try:
        with zipfile.ZipFile(app) as z:
            names = [i.filename for i in z.infolist() if not i.is_dir()]
            hap_name = next(n for n in names if n.endswith(".hap"))
            for name in names:
                if name == hap_name:
                    continue
                # pack.info + pac.json (privacy profile) must survive re-packing
                z.extract(name, work)
            hap_unsigned = work / hap_name
            with z.open(hap_name) as src, hap_unsigned.open("wb") as dst:
                shutil.copyfileobj(src, dst)
            extras = [n for n in names if n != hap_name]
        with zipfile.ZipFile(hap_unsigned) as h:
            mod = json.loads(h.read("module.json"))
        compat = int(mod.get("app", {}).get("minAPIVersion") or 0)

        stem = hap_unsigned.stem
        for tag in ("-unsigned", "-signed"):
            if stem.endswith(tag):
                stem = stem[: -len(tag)]
        hap_signed = work / f"{stem}-signed.hap"
        print(f"  1/3 inner HAP  {hap_unsigned.name} -> {hap_signed.name} "
              f"(compatibleVersion={compat})")
        sign_artifact(tool, hap_unsigned, hap_signed, p12=p12, cer=cer, p7b=p7b,
                      alias=args.alias, alg=alg, store_pwd=store_pwd,
                      key_pwd=key_pwd, compatible_version=compat, secrets=secrets)

        packed = work / "packed.app"
        print(f"  2/3 app_packing_tool --mode app -> packed.app")
        pack_cmd = [java(), "-jar", pack_tool, "--mode", "app",
                    "--hap-path", str(hap_signed),
                    "--pack-info-path", str(work / "pack.info"),
                    "--out-path", str(packed), "--force", "true",
                    "--replace-pack-info", "false"]
        if (work / "pac.json").is_file():
            pack_cmd += ["--pac-json-path", str(work / "pac.json")]
        run(pack_cmd)

        with zipfile.ZipFile(packed) as z:
            got = sorted(n for n in z.namelist() if not n.endswith(".hap"))
        want = sorted(n for n in extras if not n.endswith(".hap"))
        if got != want:
            die(f"re-packed .app lost entries: got {got}, expected {want}")

        print(f"  3/3 outer .app  packed.app -> {SIGNED_APP.name} (inForm=zip)")
        sign_artifact(tool, packed, SIGNED_APP, p12=p12, cer=cer, p7b=p7b,
                      alias=args.alias, alg=alg, store_pwd=store_pwd,
                      key_pwd=key_pwd, in_form="zip", secrets=secrets)

        # Rewriting the HAP's pack.info during repacking strips its signing block.
        with zipfile.ZipFile(SIGNED_APP) as z:
            if z.read(hap_signed.name) != hap_signed.read_bytes():
                die("signed App Pack did not preserve the signed HAP")
        info = verify_signature(tool, SIGNED_APP, work)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return SIGNED_APP, info


def sign_via_hvigor(version_code: int, args, bundle: str) -> Path:
    """Escape hatch: let hvigor's own SignHap/SignApp tasks do both packages.

    Only works with DevEco-encrypted password blobs (>=32 hex chars) and a
    `material/{fd,ac,ce}` directory beside the .p12 -- see the module docstring.
    """
    enc_store = os.environ.get("HSL_STORE_PWD_ENC", "")
    enc_key = os.environ.get("HSL_KEY_PWD_ENC", "")
    if not enc_store or not enc_key:
        die("--hvigor-sign needs HSL_STORE_PWD_ENC / HSL_KEY_PWD_ENC "
            "(DevEco-encrypted strings); plain passwords cannot be used here")
    original_app = APP_JSON5.read_text(encoding="utf-8")
    original_profile = BUILD_PROFILE.read_text(encoding="utf-8")
    try:
        profile = json.loads(BUILD_PROFILE.read_text(encoding="utf-8"))
        name = "hslRelease"
        profile["app"]["signingConfigs"] = [{
            "name": name,
            "type": "HarmonyOS",
            "material": {
                "storeFile": str(Path(args.p12).resolve()),
                "storePassword": enc_store,
                "keyAlias": args.alias,
                "keyPassword": enc_key,
                "signAlg": _sign_alg(Path(args.cer), args.sign_alg),
                "profile": str(Path(args.p7b).resolve()),
                "certpath": str(Path(args.cer).resolve()),
            },
        }]
        for product in profile["app"]["products"]:
            if product.get("name") == "default":
                product["signingConfig"] = name
        BUILD_PROFILE.write_text(json.dumps(profile, indent=2) + "\n", encoding="utf-8")

        s = APP_JSON5.read_text(encoding="utf-8")
        s = re.sub(r'"versionCode":\s*\d+', f'"versionCode": {version_code}', s)
        if bundle:
            s = re.sub(r'"bundleName":\s*"[^"]*"', f'"bundleName": "{bundle}"', s)
        APP_JSON5.write_text(s, encoding="utf-8")

        hvigor = PROJECT / "node_modules" / "@ohos" / "hvigor" / "bin" / "hvigor.js"
        for stale in (SIGNED_APP,):
            if stale.is_file():
                stale.unlink()
        run([env.NODE, hvigor, "assembleApp", "-p", "product=default",
             "-p", "buildMode=release", "--no-daemon"],
            cwd=PROJECT,
            env_extra={
                "DEVECO_SDK_HOME": str(env.deveco_sdk_home()),
                "OHOS_BASE_SDK_HOME": str(env.OHOS_SDK.parent),
                "PATH": str(env.HOST_JDK) + os.pathsep + os.environ.get("PATH", ""),
            },
            secrets=[enc_store, enc_key])
        if not SIGNED_APP.is_file():
            die(f"{SIGNED_APP} not produced by hvigor")
    finally:
        APP_JSON5.write_text(original_app, encoding="utf-8")
        BUILD_PROFILE.write_text(original_profile, encoding="utf-8")
    return SIGNED_APP


# --------------------------------------------------------------------------- #
# main
# --------------------------------------------------------------------------- #

def main() -> int:
    ap = argparse.ArgumentParser(
        description="Build (and optionally AGC-sign) the HSL .app App Pack.")
    ap.add_argument("--bundle", default="", help="bundleName to build "
                    f"(default: whatever AppScope/app.json5 pins, {DEFAULT_BUNDLE})")
    ap.add_argument("--version-code", type=int, default=None,
                    help="versionCode for this build (default: keep the repo value)")
    ap.add_argument("--bump", action="store_true",
                    help="monotonically bump versionCode (build/hsl/versions.json)")
    ap.add_argument("--version-name", default="", help="versionName (default 3.1.0)")
    ap.add_argument("--reuse", action="store_true",
                    help="skip hvigor if the unsigned .app already exists")
    ap.add_argument("--out-dir", default="", help="extra copy destination")
    # signing
    ap.add_argument("--p12", default="", help="AGC release keystore (.p12)")
    ap.add_argument("--cer", default="", help="AGC release certificate (.cer)")
    ap.add_argument("--p7b", default="", help="AGC release provision profile (.p7b)")
    ap.add_argument("--alias", default="", help="keystore key alias")
    ap.add_argument("--sign-alg", default="",
                    help="SHA256withECDSA / SHA256withRSA (default: from the .cer)")
    ap.add_argument("--store-pwd-env", default="HSL_STORE_PWD",
                    help="env var holding the keystore password")
    ap.add_argument("--key-pwd-env", default="HSL_KEY_PWD",
                    help="env var holding the key password")
    ap.add_argument("--hvigor-sign", action="store_true",
                    help="let hvigor sign instead (needs DevEco-encrypted passwords)")
    args = ap.parse_args()

    want_sign = bool(args.p12 or args.cer or args.p7b or args.hvigor_sign)
    if want_sign and not all((args.p12, args.cer, args.p7b, args.alias)):
        die("signing needs --p12, --cer, --p7b and --alias (plus "
            f"{args.store_pwd_env} / {args.key_pwd_env} in the environment)")

    bundle = args.bundle or DEFAULT_BUNDLE
    repo_code = find_version_code(APP_JSON5)
    code = args.version_code
    if args.bump:
        code = env.bump_versions("launcher")["launcher"]
    print(f"== HSL .app (bundle={bundle}, versionCode={code or repo_code}, "
          f"versionName={args.version_name or find_version_name(APP_JSON5)})")

    if args.reuse and UNSIGNED_APP.is_file():
        print(f"  --reuse: keeping {UNSIGNED_APP.name}")
        built = {"versionCode": code or repo_code,
                 "versionName": args.version_name or find_version_name(APP_JSON5)}
    else:
        built = assemble(code, args.bundle, args.version_name or None)

    version = built["versionName"]
    out_dirs = [env.BUILD / "release" / f"v{version}", env.LAUNCHER_OUT]
    if args.out_dir:
        out_dirs.append(Path(args.out_dir))

    info = verify_app(UNSIGNED_APP, want_debug=False)

    suffix = "-release-signed" if want_sign else "-release-unsigned"
    produced: list[Path] = []

    sign_info: dict = {}
    signed_info: dict = {}
    if not want_sign:
        for d in out_dirs:
            d.mkdir(parents=True, exist_ok=True)
            dst = d / f"hsl-launcher{suffix}.app"
            shutil.copyfile(UNSIGNED_APP, dst)
            produced.append(dst)
            print(f"  -> {dst} ({mib(dst.stat().st_size)})")
    else:
        if args.hvigor_sign:
            print("\n== hvigor-native signing (DevEco-encrypted passwords + material/)")
            signed = sign_via_hvigor(built["versionCode"], args, args.bundle)
            with tempfile.TemporaryDirectory(prefix="hsl-app-verify-") as td:
                sign_info = verify_signature(sdk_tool_dir() / "hap-sign-tool.jar",
                                             signed, Path(td))
        else:
            signed, sign_info = sign_app(UNSIGNED_APP, args)
        print(f"  verify-app: {sign_info}")
        signed_info = verify_app(signed, want_debug=False)
        for d in out_dirs:
            d.mkdir(parents=True, exist_ok=True)
            dst = d / f"hsl-launcher{suffix}.app"
            shutil.copyfile(signed, dst)
            produced.append(dst)
            print(f"  -> {dst} ({mib(dst.stat().st_size)})")

    summ = info["pack_info"].get("summary", {})
    sapp = summ.get("app", {})
    mod = info["module"]
    print("\n== AGC submission checklist")
    rows = [
        ("artifact", ", ".join(rel(p) for p in produced)),
        ("format", "App Pack .app = zip(pack.info + 1 module .hap"
                   + (" + pac.json)" if "pac.json" in info["entries"] else ")")),
        ("bundleName", f"{sapp.get('bundleName')} (must match the AGC app record)"),
        ("bundleType", str(sapp.get("bundleType"))),
        ("version", f"{sapp.get('version', {}).get('name')} "
                     f"({sapp.get('version', {}).get('code')}) > previous AGC upload"),
        ("buildMode", f"release  (module.json debug={mod.get('debug')})"),
        ("runtimeOS/compileSdk", f"{mod.get('compileSdkType')} {mod.get('compileSdkVersion')}"),
        ("api", f"min={mod.get('minAPIVersion')} target={mod.get('targetAPIVersion')}"),
        ("deviceTypes", ", ".join(mod.get("deviceTypes") or [])),
        ("abilities", ", ".join(mod.get("abilities") or [])),
        ("permissions", ", ".join(mod.get("requestPermissions") or [])),
        ("native libs", f"{', '.join(n.split('libs/')[-1] for n, _ in info['libs'])}"
                        f" -- no .dll"),
        ("signed", "yes" if want_sign else "NO -- AGC uploads must be signed"),
    ]
    if sign_info:
        rows.append(("provision", f"type={sign_info.get('type')} "
                                   f"bundle={sign_info.get('bundleName')} "
                                   f"apl={sign_info.get('apl')}"))
        rows.append(("acls", ", ".join(sign_info.get("allowedAcls") or [])))
    for k, v in rows:
        print(f"  {k:22} {v}")

    if not want_sign:
        print("\n  unsigned: AGC only accepts a signed .app -- rerun with "
              "--p12/--cer/--p7b/--alias (+ HSL_STORE_PWD / HSL_KEY_PWD)")

    print(f"\n== done: hap={info['hap_name']} ({mib(info['hap_size'])}) "
          f"sha256={info['sha256'][:16]}..."
          + (f" signed_sha256={signed_info.get('sha256', '')[:16]}..." if signed_info else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
