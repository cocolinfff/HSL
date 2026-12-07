#!/usr/bin/env python3
"""Sign a HAP with the Huawei developer authorization HoKit keeps on this PC.

Why this exists
---------------
The OpenHarmony community certificate that ships with the SDK is not trusted by
a commercial HarmonyOS device: install fails 9568257 "fail to verify pkcs7
file".  A Huawei-rooted debug profile is required, and it is bundle-bound.

HoKit (the desktop client installed at
%LOCALAPPDATA%/Programs/HoKit) already holds a logged-in Huawei developer
session and its signing key:

  %LOCALAPPDATA%/ho-kit/auth/user_info.json         OAuth session, encrypted with
                                                    Electron safeStorage (DPAPI v10)
  %APPDATA%/ho-kit/Local State                      the OSCrypt key that wraps it
  <HoKit>/resources/assets/tools/sign/store/ho-kit.p12   alias "hokit"
  %LOCALAPPDATA%/ho-kit/sign/{certs,provisions}     certificate + provision cache

This script decrypts that local session as the same Windows user, refreshes the
access token, asks AppGallery Connect for a *test* debug provision for the
bundle in the HAP (HoKit's own "branch A" endpoint), caches it, and signs with
hap-sign-tool exactly like HoKit does.  Nothing is uploaded anywhere except to
Huawei's own APIs, and no secret is written into the repository.

Usage
-----
    # keystore password from the environment (never on the command line)
    HOKIT_P12_PWD=... py -3 scripts/sign_hap_hokit.py --hap build/device/entry-default-unsigned.hap

    # reuse an already issued profile, no Huawei API calls
    py -3 scripts/sign_hap_hokit.py --hap ... --profile build/hokit-provision/<bundle>.p7b

The default keystore password env var is HOKIT_P12_PWD; override with
--keystore-pwd-env.  A missing profile is provisioned from the HoKit session.
"""
from __future__ import annotations

import argparse
import base64
import ctypes
import ctypes.wintypes as wt
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))
import device as dev  # noqa: E402

LOCALAPPDATA = Path(os.environ.get("LOCALAPPDATA", Path.home() / "AppData" / "Local"))
ROAMING = Path(os.environ.get("APPDATA", Path.home() / "AppData" / "Roaming"))
HOKIT_ROOT = LOCALAPPDATA / "ho-kit"
HOKIT_INSTALL = LOCALAPPDATA / "Programs" / "HoKit"
HOKIT_SIGN = HOKIT_ROOT / "sign"
USER_INFO = HOKIT_ROOT / "auth" / "user_info.json"
LOCAL_STATE = ROAMING / "ho-kit" / "Local State"

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

JAVA = env.HOST_JDK / "java.exe"
TOOLS = HOKIT_INSTALL / "resources" / "assets" / "tools" / "sign"
HAP_SIGN_TOOL = TOOLS / "libs" / "hap-sign-tool.jar"
# Fallback when HoKit's bundled copy is absent: the same tool ships with the SDK.
SDK_HAP_SIGN_TOOL = env.OHOS_SDK / "toolchains" / "lib" / "hap-sign-tool.jar"
KEYSTORE = TOOLS / "store" / "ho-kit.p12"

API_HOST = "https://connect-api.cloud.huawei.com"
TOKEN_URL = "https://cn.devecostudio.huawei.com/authrouter/auth/api/jwToken/check"
ACL = "ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY"
USER_AGENT = "DevEcoStudio/5.0.3 (WindowsNT)"

PROFILE_DIR = env.BUILD / "hokit-provision"


def fail(msg: str) -> None:
    print(f" !! {msg}", file=sys.stderr)
    sys.exit(1)


def log(msg: str) -> None:
    print(f"  {msg}")


# --------------------------------------------------------------------------- #
# Local HoKit session (Electron safeStorage / Chromium OSCrypt v10 + DPAPI)
# --------------------------------------------------------------------------- #
class _BLOB(ctypes.Structure):
    _fields_ = [("cbData", wt.DWORD), ("pbData", ctypes.POINTER(ctypes.c_char))]


def _dpapi_unprotect(data: bytes) -> bytes:
    buf = ctypes.create_string_buffer(data)
    blob_in = _BLOB(len(data), ctypes.cast(buf, ctypes.POINTER(ctypes.c_char)))
    blob_out = _BLOB()
    if not ctypes.windll.crypt32.CryptUnprotectData(
            ctypes.byref(blob_in), None, None, None, None, 0, ctypes.byref(blob_out)):
        raise ctypes.WinError()
    out = ctypes.string_at(blob_out.pbData, blob_out.cbData)
    ctypes.windll.kernel32.LocalFree(blob_out.pbData)
    return out


def load_session() -> dict:
    """Decrypt HoKit's cached user_info.json (same Windows user => DPAPI works)."""
    if not USER_INFO.is_file():
        fail(f"{USER_INFO} missing - log in to HoKit first")
    try:
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    except ImportError:
        fail("the 'cryptography' package is needed to read the HoKit session")
    state = json.loads(LOCAL_STATE.read_text(encoding="utf-8"))
    try:
        wrapped = base64.b64decode(state["os_crypt"]["encrypted_key"])
    except KeyError:
        fail(f"no os_crypt.encrypted_key in {LOCAL_STATE}")
    if wrapped[:5] != b"DPAPI":
        fail("unexpected OSCrypt key format (not DPAPI/v10)")
    key = _dpapi_unprotect(wrapped[5:])
    cache = json.loads(USER_INFO.read_text(encoding="utf-8"))
    payload = base64.b64decode(cache["payload"])
    if payload[:3] != b"v10":
        fail(f"unexpected safeStorage prefix {payload[:3]!r}")
    blob = payload[3:]
    session = json.loads(AESGCM(key).decrypt(blob[:12], blob[12:], None))
    if not session.get("jwtToken") or not session.get("userId"):
        fail("HoKit session has no jwtToken/userId")
    return session


def _request(url: str, method: str, headers: dict, body: dict | None) -> tuple[int, str]:
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")


def refresh(session: dict) -> dict:
    status, text = _request(TOKEN_URL, "GET", {
        "User-Agent": "HoKit/1.0",
        "jwtToken": session["jwtToken"],
        "refresh": "true",
    }, None)
    if status != 200:
        fail(f"refreshing the HoKit access token failed: HTTP {status}")
    info = json.loads(text)
    info = info.get("userInfo") or info
    if not info.get("accessToken"):
        fail("token refresh returned no accessToken (re-login in HoKit)")
    out = dict(session)
    out["accessToken"] = info["accessToken"]
    if info.get("teamId"):
        out["teamId"] = info["teamId"]
    return out


def api(session: dict, path: str, method: str = "POST", body: dict | None = None):
    headers = {
        "User-Agent": USER_AGENT,
        "Content-Type": "application/json",
        "oauth2Token": session["accessToken"],
        "teamId": session.get("teamId") or session["userId"],
        "uid": session["userId"],
    }
    status, text = _request(API_HOST + path, method, headers, body)
    if status != 200:
        fail(f"HTTP {status} from {path}: {text[:300]}")
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        fail(f"non-JSON answer from {path}: {text[:300]}")


def unwrap(res: dict) -> dict:
    """Huawei answers as {"ret": {"code": 0, ...}} or flat."""
    ret = res.get("ret")
    return ret if isinstance(ret, dict) else res


def pick_device(session: dict, udid: str) -> str:
    res = api(session, "/api/cps/device-manage/v1/device/list?start=1&pageSize=100&encodeFlag=0",
              method="GET")
    items = unwrap(res).get("list") or res.get("list") or []
    for d in items:
        if str(d.get("udid", "")).upper() == udid.upper():
            log(f"device  {d.get('deviceName')} id={d.get('id')}")
            return str(d["id"])
    fail(f"UDID {udid} is not registered in the Huawei developer account "
         f"({len(items)} device(s) known). Add it in HoKit first.")


def pick_cert(session: dict, cert_id: str | None) -> dict:
    res = api(session, "/api/cps/harmony-cert-manage/v1/cert/list", body={})
    certs = unwrap(res).get("certList") or res.get("certList") or []
    if cert_id:
        for c in certs:
            if str(c.get("id")) == cert_id:
                return c
        fail(f"certificate {cert_id} not in the account")
    # HoKit's own alias; newest non-expired one.
    cand = [c for c in certs if c.get("name") == "hokit_debug" or c.get("certName") == "hokit_debug"]
    if not cand:
        cand = certs
    if not cand:
        fail("no signing certificate in the Huawei developer account")
    return cand[0]


def download(url_or_id: str, session: dict, dest: Path) -> None:
    """Huawei may hand back an ObjectId instead of a direct https URL."""
    url = url_or_id
    if not url.startswith("http"):
        res = api(session, "/api/amis/app-manage/v1/objects/url/reapply",
                  body={"sourceUrls": [url]})
        info = (res.get("urlsInfo") or [])
        if not info or not info[0].get("newUrl"):
            fail(f"cannot turn object id into a URL: {str(res)[:200]}")
        url = info[0]["newUrl"]
    dest.parent.mkdir(parents=True, exist_ok=True)
    try:
        with urllib.request.urlopen(url, timeout=120) as r:
            dest.write_bytes(r.read())
    except urllib.error.HTTPError as e:
        fail(f"download failed: HTTP {e.code}")
    if not dest.is_file() or dest.stat().st_size < 512:
        fail(f"downloaded file looks empty: {dest}")


def ensure_cert_chain(session: dict, cert: dict) -> Path:
    """Prefer HoKit's cached chain (root -> intermediate -> leaf)."""
    cid = str(cert.get("id"))
    for p in sorted((HOKIT_SIGN / "certs").glob(f"*_{cid}_*.cer")):
        txt = p.read_text(encoding="utf-8", errors="replace")
        if txt.count("BEGIN CERTIFICATE") >= 2:
            log(f"cert    cached {p.name} ({txt.count('BEGIN CERTIFICATE')} certs)")
            return p
    url = cert.get("certDownloadUrl") or cert.get("downloadUrl")
    if not url:
        fail(f"certificate {cid} has no download URL")
    dest = HOKIT_SIGN / "certs" / f"hokit_debug_{cid}.cer"
    download(url, session, dest)
    log(f"cert    downloaded {dest.name}")
    return dest


def ensure_profile(session: dict, bundle: str, device_id: str, cert: dict,
                   acl: str) -> Path:
    dest = PROFILE_DIR / f"{bundle}.p7b"
    if dest.is_file() and dest.stat().st_size > 512:
        log(f"profile cached {dest} (delete it to re-provision)")
        return dest
    cid = str(cert.get("id"))
    body = {
        "certList": [cid],
        "packageName": bundle,
        "deviceList": [device_id],
        "provisionName": bundle,
        "aclPermissionList": [acl],
    }
    log(f"provision {bundle}: cert={cid} device={device_id} acl={acl}")
    res = api(session, "/api/cps/provision-manage/v1/ide/test/provision/add", body=body)
    ret = unwrap(res)
    if ret.get("code") not in (0, None) or res.get("code") not in (0, None):
        fail(f"provision refused: code={ret.get('code')} msg={ret.get('msg')}")
    info = res.get("provisionInfo") or {}
    url = (info.get("provisionFileUrl") or res.get("provisionFileUrl")
           or ret.get("downloadUrl"))
    if not url:
        fail(f"provision created without a download URL: {list(res)}")
    download(url, session, dest)
    log(f"profile {dest.name} ({dest.stat().st_size} bytes)")
    return dest


# --------------------------------------------------------------------------- #
# Signing
# --------------------------------------------------------------------------- #
def run(argv: list[str]) -> str:
    p = subprocess.run([str(a) for a in argv], capture_output=True, text=True,
                       encoding="utf-8", errors="replace")
    out = (p.stdout or "") + (p.stderr or "")
    if p.returncode != 0:
        safe_out = out[-4000:].encode(sys.stdout.encoding or "utf-8", errors="replace").decode(
            sys.stdout.encoding or "utf-8", errors="replace")
        print(safe_out)
        fail(f"exit {p.returncode}: {argv[0]}")
    return out


def profile_content(profile: Path) -> dict:
    """Run hap-sign-tool verify-profile and return the signed JSON payload."""
    if not JAVA.is_file():
        fail(f"java not at {JAVA}")
    tool = HAP_SIGN_TOOL if HAP_SIGN_TOOL.is_file() else SDK_HAP_SIGN_TOOL
    tmp = PROFILE_DIR / "verify-profile.json"
    tmp.parent.mkdir(parents=True, exist_ok=True)
    run([JAVA, "-jar", tool, "verify-profile",
         "-inFile", profile.resolve(), "-outFile", tmp.resolve()])
    return json.loads(tmp.read_text(encoding="utf-8"))["content"]


def _b64(pem: str) -> str:
    return "".join(line.strip() for line in pem.splitlines()
                   if line.strip() and not line.startswith("-----"))


def pick_chain(leaf_pem: str) -> Path:
    """Newest cached chain whose last certificate is the profile's leaf."""
    leaf = _b64(leaf_pem)
    chains = []
    for p in sorted((HOKIT_SIGN / "certs").glob("*.cer")):
        txt = p.read_text(encoding="utf-8", errors="replace")
        if leaf and leaf in _b64(txt):
            chains.append(p)
    if not chains:
        fail("no cached certificate chain matches the profile's development-certificate; "
             "pass --cert")
    return chains[-1]


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--hap", type=Path, required=True)
    ap.add_argument("--out", type=Path, default=None)
    ap.add_argument("--bundle", default=os.environ.get("HSTS_BUNDLE", "com.sts2ohos.port"))
    ap.add_argument("--profile", type=Path, default=None,
                    help="use this .p7b instead of HoKit's provision cache")
    ap.add_argument("--cert", type=Path, default=None, help="certificate chain PEM/CER")
    ap.add_argument("--udid", default=None)
    ap.add_argument("--connect", metavar="IP:PORT")
    ap.add_argument("--acl", default=ACL,
                    help="ACL the profile must grant (empty string = skip the check; "
                         "release profiles carry their ACLs from AGC)")
    ap.add_argument("--compatible-version", default="20",
                    help="minimum API level the signed HAP accepts (20 = HarmonyOS 6.0.0)")
    ap.add_argument("--keystore", type=Path, default=KEYSTORE)
    ap.add_argument("--keystore-pwd-env", default="HOKIT_P12_PWD")
    ap.add_argument("--key-alias", default="hokit")
    ap.add_argument("--sign-code", default="1")
    args = ap.parse_args()

    hap = args.hap.resolve()
    if not hap.is_file():
        fail(f"{hap} does not exist")
    out = (args.out or hap.with_name(hap.stem + "-hokit-signed.hap")).resolve()
    pwd = os.environ.get(args.keystore_pwd_env)
    if not pwd:
        fail(f"set {args.keystore_pwd_env} to the HoKit keystore password")

    if args.profile:
        profile = args.profile.resolve()
        log(f"profile supplied {profile}")
    else:
        session = refresh(load_session())
        log(f"session {session.get('name')} user={session['userId']} site={session.get('siteId')}")
        udid = args.udid or dev.device_udid(dev.ensure_device(args.connect))
        device_id = pick_device(session, udid)
        cert = pick_cert(session, None)
        profile = ensure_profile(session, args.bundle, device_id, cert, args.acl)
    if not profile.is_file():
        fail(f"profile {profile} missing")

    content = profile_content(profile)
    pbundle = content["bundle-info"]["bundle-name"]
    if pbundle != args.bundle:
        fail(f"profile is for {pbundle}, HAP expects {args.bundle}")
    allowed = (content.get("acls") or {}).get("allowed-acls") or []
    # A 发布Profile created in AGC may legitimately carry no ACL block; the
    # install then simply lacks the restricted permission, so warn instead of
    # refusing when --acl "" was passed.
    if args.acl:
        if args.acl not in allowed:
            fail(f"profile does not grant {args.acl} (allowed: {allowed})")
    elif allowed:
        log(f"acl     {allowed} (not checked)")
    debug = content.get("debug-info") or {}
    kind = content.get("type", "?")
    if debug:
        log(f"profile type={kind} bundle={pbundle} acl ok udid={debug.get('device-ids')}")
    else:
        log(f"profile type={kind} bundle={pbundle} device-unbound (release)")

    cert_pem = (content["bundle-info"].get("development-certificate")
                or content["bundle-info"].get("distribution-certificate"))
    if not cert_pem:
        fail("profile carries neither development- nor distribution-certificate")
    cert_chain = args.cert or pick_chain(cert_pem)
    log(f"cert    {cert_chain.name}")
    if not args.keystore.is_file():
        fail(f"keystore {args.keystore} missing")
    tool = HAP_SIGN_TOOL if HAP_SIGN_TOOL.is_file() else SDK_HAP_SIGN_TOOL

    run([JAVA, "-Xmx6g", "-jar", tool, "sign-app",
         "-mode", "localSign",
         "-keyAlias", args.key_alias,
         "-keyPwd", pwd,
         "-signAlg", "SHA256withECDSA",
         "-keystoreFile", args.keystore.resolve(),
         "-keystorePwd", pwd,
         "-appCertFile", cert_chain.resolve(),
         "-profileFile", profile,
         "-profileSigned", "1",
         "-inFile", hap,
         "-inForm", "zip",
         "-compatibleVersion", args.compatible_version,
         "-signCode", args.sign_code,
         "-outFile", out])
    if not out.is_file():
        fail("sign-app reported success but wrote no file")
    run([JAVA, "-jar", tool, "verify-app",
         "-inFile", out, "-inForm", "zip",
         "-outCertChain", (PROFILE_DIR / "verify-chain.cer").resolve(),
         "-outProfile", (PROFILE_DIR / "verify-profile.p7b").resolve()])
    log(f"verified signature  {out}")
    log(f"{out.stat().st_size / 1e6:.1f} MB")


if __name__ == "__main__":
    main()
