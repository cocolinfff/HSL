#!/usr/bin/env python3
"""Build the two native shims the official linux-musl CoreCLR needs on OHOS.

  libc.musl-aarch64.so.1  empty DSO whose SONAME satisfies CoreCLR's NEEDED;
                          libc symbols themselves resolve from the OHOS libc
                          that is already in the global scope.
  libstdc++.so.6          Alpine aarch64 libstdc++ (CoreCLR is built against
  libgcc_s.so.1           GNU libstdc++, OHOS ships libc++ only).
  libhslshim.so           syscall interposition + secure_getenv +
                          pthread_getaffinity_np + abort trace.

Alpine packages are fetched from dl-cdn.alpinelinux.org and cached under
build/hsl/downloads.  Run standalone:
    py -3 -I HSL/scripts/build_shims.py
"""
from __future__ import annotations

import io
import shutil
import subprocess
import sys
import tarfile
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _hsl_env as env  # noqa: E402

ALPINE = "https://dl-cdn.alpinelinux.org/alpine/v3.20/main/aarch64"
PKGS = [
    ("libgcc", "libgcc-13.2.1_git20240309-r1.apk", "usr/lib/libgcc_s.so.1"),
    ("libstdc++", "libstdc%2B%2B-13.2.1_git20240309-r1.apk", "usr/lib/libstdc++.so.6.0.32"),
]

CLANG = env.OHOS_SDK / "native" / "llvm" / "bin" / "clang.exe"
CLANGXX = env.OHOS_SDK / "native" / "llvm" / "bin" / "clang++.exe"
SYSROOT = env.OHOS_SDK / "native" / "sysroot"


def run(cmd: list[str], what: str) -> None:
    print("  $ " + " ".join(str(c) for c in cmd))
    r = subprocess.run([str(c) for c in cmd])
    if r.returncode != 0:
        sys.exit(f"!! {what} failed ({r.returncode})")


def fetch(url: str, dst: Path) -> None:
    if dst.is_file() and dst.stat().st_size > 0:
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    print(f"  fetch {url}")
    with urllib.request.urlopen(url, timeout=120) as r:
        dst.write_bytes(r.read())


def extract_apk(apk: Path, member: str, dst: Path) -> None:
    with tarfile.open(apk, "r:gz") as tf:
        for m in tf.getmembers():
            if m.name.lstrip("./") == member and m.isfile():
                f = tf.extractfile(m)
                if f is None:
                    break
                dst.write_bytes(f.read())
                return
    sys.exit(f"!! {member} not found in {apk.name}")


def main() -> int:
    out = env.HSL_BUILD / "shim"
    out.mkdir(parents=True, exist_ok=True)
    cache = env.HSL_BUILD / "downloads"
    musl = out / "musl"
    musl.mkdir(exist_ok=True)

    for _, name, member in PKGS:
        apk = cache / name.replace("%2B", "+")
        fetch(f"{ALPINE}/{name}", apk)
        target = musl / Path(member).name
        extract_apk(apk, member, target)
        print(f"  {target.name:<24} {target.stat().st_size/1e6:6.2f} MB")

    shutil.copyfile(musl / "libstdc++.so.6.0.32", musl / "libstdc++.so.6")
    (musl / "libstdc++.so.6.0.32").unlink()

    # Stand-in for the SONAME CoreCLR links against. No longer empty: it owns
    # mmap/mprotect/munmap so PAL's address-hint contract can be honoured (see
    # loader/shim/libc_openharmony.cpp).
    libc_src = env.HSL / "loader" / "shim" / "libc_openharmony.cpp"
    libc_shim = out / "libc.musl-aarch64.so.1"
    run([CLANGXX, "--target=aarch64-linux-ohos", f"--sysroot={SYSROOT}", "-shared", "-fPIC",
         "-O2", "-fno-builtin", "-nostdlib++", "-fuse-ld=lld",
         "-Wl,-soname,libc.musl-aarch64.so.1", "-o", libc_shim, libc_src],
        "libc shim")

    shim_src = env.HSL / "loader" / "shim" / "hslshim.cpp"
    shim_so = out / "libhslshim.so"
    # -fno-builtin avoids clang rewriting getenv/abort calls back to itself.
    run([CLANGXX, "--target=aarch64-linux-ohos", f"--sysroot={SYSROOT}", "-shared", "-fPIC",
         "-O2", "-fno-builtin", "-nostdlib++", "-fuse-ld=lld", "-o", shim_so, shim_src],
        "libhslshim")

    print("\n  shims -> " + str(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
