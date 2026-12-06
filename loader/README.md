# Phase 0 — CoreCLR probe

Verifies the two assumptions the whole HSL refactor rests on, **without touching
the engine or the working AOT build**:

1. the official .NET 9 `linux-musl-arm64` **CoreCLR (JIT)** initializes inside
   the OpenHarmony app sandbox;
2. **0Harmony** can install a detour on arm64, i.e. writable+executable memory is
   actually granted to this bundle.

Both are logged through three channels: `hilog` tag `HslProbe`, the managed
`stdout`, and `<files>/probe.log`.

## What is in the box

```
probe/                     hvigor project (entry ability + NAPI probe)
  entry/src/main/cpp/probe.cpp     extract TPA, dlopen coreclr, initialize, call Run()
managed/                   HslProbe.dll: PatchAll + Target(21) == 42
../shim/hslshim.cpp        syscall interposition (NUMA/membarrier), secure_getenv,
                           pthread_getaffinity_np, abort trace
```

At build time `HSL/scripts/fetch_runtime.py` extracts the runtime pack from
`downloads/` into `build/hsl/runtime/{native,managed}` and
`HSL/scripts/build_shims.py` produces:

| shim | why |
|---|---|
| `libc.musl-aarch64.so.1` | empty DSO with the SONAME CoreCLR asks for; libc symbols resolve from the OHOS libc already in global scope |
| `libstdc++.so.6`, `libgcc_s.so.1` | Alpine aarch64 builds — OHOS ships libc++ only, CoreCLR is linked against GNU libstdc++ |
| `libhslshim.so` | OHOS seccomp traps `get_mempolicy`/`mbind`/`membarrier` (SIGSYS); also fills two missing libc symbols |

## Build

```
py -3 -I HSL/scripts/fetch_runtime.py
py -3 -I HSL/scripts/build_probe.py
```

Output: `build/hsl/probe/hsl-probe-unsigned.hap` (~94 MB).

## Sign, install, read

The HAP reuses the bundle that already has a HoKit debug provision, and its
versionCode climbs above the installed one, so `install -r` upgrades in place:

```
set HOKIT_P12_PWD=...            # HoKit keystore password (never committed)
py -3 scripts/sign_hap_hokit.py --hap build/hsl/probe/hsl-probe-unsigned.hap \
    --bundle com.sts2ohos.hslprobe --connect <device-ip>:40483

py -3 -I scripts/device.py --connect <device-ip>:40483     # prints target + udid
hdc -t <target> file send build/hsl/probe/hsl-probe-unsigned-hokit-signed.hap /data/local/tmp/
hdc -t <target> shell "bm install -r -g -p /data/local/tmp/hsl-probe-unsigned-hokit-signed.hap"
hdc -t <target> shell "aa start -b com.sts2ohos.hslprobe -a EntryAbility"
hdc -t <target> hilog | grep -i hslprobe              # live log
hdc -t <target> file recv <device path>/stderr.log .
```

`scripts/build_probe.py` prints the HAP it produced. `scripts/device.py` is the
single place the `hdc` binary is resolved (`HDC` in `hsl.env`, default
`<OHOS_SDK>/toolchains/hdc`).

## Reading the result

* `PASS  coreclr + Harmony detour` → `runProbe()` returned 49:
  CoreCLR up, `Target(21)` returned 42, prefix+postfix fired.
* `FAIL rc=-20` → `libcoreclr.so` did not load. `probe.log` has `dlerror()`
  (missing SONAME / symbol / namespace).
* `FAIL rc=-30` → `coreclr_initialize` failed. The `rc` hex is the CoreCLR
  `HRESULT`; typical causes: ACL (execmem), `/proc` or `TMPDIR` restrictions.
* `FAIL rc=3` → CoreCLR ran but `Harmony.PatchAll` threw (detour allocation).

If it fails on ACL, the bundle needs
`ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY` in its provision — that is a
HoKit/AGC re-provision, not a code change.

## Notes

* The probe installs over the current game because they share the bundle name
  (the only provision on this machine). Install the game HAP again afterwards.
* Nothing in this directory is required by the AOT pipeline; it can be deleted
  at any time.
