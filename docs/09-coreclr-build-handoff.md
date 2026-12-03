# Handoff: building a patched CoreCLR for OpenHarmony (WSL work)

Audience: the agent taking over the Linux side. The Windows side (device
deployment, probe app, launcher) stays with us; **your deliverable is a set of
`.so` files** built from dotnet/runtime with the patch described in §4.

## 1. Why

Slay the Spire 2 ships as a **NativeAOT** image (`sts2.so`): no
`AssemblyLoadContext`, no JIT, no Harmony. To let the community's `.dll` mods
run we need a real CoreCLR in-process. The stock `linux-musl-arm64` CoreCLR
cannot initialise on OpenHarmony; the reason is understood (§3) and it is a
*PAL source* problem, not a kernel capability problem.

## 2. Environment already prepared (WSL, Ubuntu 26.04, user `colin`, **no
sudo, no docker**)

| Path | Contents |
|---|---|
| `~/runtime` | `git clone --depth 1 --branch release/9.0 https://github.com/dotnet/runtime`, HEAD `f883accb1` |
| `~/crossrootfs` | Alpine 3.20.3 aarch64 minirootfs + `musl-dev 1.2.5-r4`, `zlib-dev 1.3.2-r0`, `linux-headers 6.6-r0`, `libgcc`/`libstdc++ 13.2.1` (extracted with `tar`, no `apk`) |
| `~/llvmroot` | clang/lld/llvm 18.1.8 Ubuntu `.deb`s extracted with `dpkg -x` |
| `~/llvmbin` | unversioned symlinks: `clang`, `clang++`, `ld.lld`, `llvm-ar`, `llvm-nm`, `llvm-objcopy`, `llvm-strip`, `llvm-ranlib`, `llvm-readelf`, … |
| `~/bin/ninja` | ninja 1.12.1 |
| `~/build-clr.sh` | wrapper that exports the env and calls `build.sh` |
| `~/clr-build.log` | log of the last attempt |

Toolchain env (must be exported in every shell):

```bash
export PATH=$HOME/.local/bin:$HOME/bin:$HOME/llvmbin:$PATH
export LD_LIBRARY_PATH=$HOME/llvmroot/usr/lib/x86_64-linux-gnu:$LD_LIBRARY_PATH
export ROOTFS_DIR=$HOME/crossrootfs
export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1   # no libicu on this box
```

Python 3.12 is installed via `uv` (`uv python install 3.12`, so
`~/.local/bin/python3.12`); the system python is 3.14 and the arcade scripts
dislike it. `cmake` is **4.2.3** (system), `gcc` 15.2 — watch for CMake-4
rejections of `cmake_minimum_required(<3.5)` in third-party subprojects.

## 3. What the device tells us (measured, do not re-derive)

Device: MateBook Pro S (MOR-M1), aarch64, OpenHarmony 7.0.0.130, API 26.
The probe app runs CoreCLR from the HAP with a 56-assembly BCL subset.

| Mapping request | Result |
|---|---|
| anonymous `PROT_NONE` reserve (512 MiB / 4 GiB) | OK |
| anonymous **RWX** `mmap` | **OK** |
| anonymous `PROT_NONE` → `mprotect(RWX)` | **OK** |
| anonymous RW → RX / RX → RW | OK |
| file-backed (memfd) `MAP_SHARED`/`MAP_PRIVATE` → RX | **EACCES** |

So the kernel allows anonymous RWX; only *file-backed* executability is denied.

Two failure modes of the stock runtime:

1. `DOTNET_EnableWriteXorExecute=0` → PAL commits executable memory with
   `mprotect(addr, 0x1000, RWX)` **on an address that `/proc/self/maps` shows as
   inside libcoreclr's own `r-xp` segment** → `EINVAL` →
   `coreclr_initialize` returns `0x800701E7` (`ERROR_INVALID_ADDRESS`).
2. `DOTNET_EnableWriteXorExecute=1` → `DoubleMapper` memfd + RX → `EACCES` →
   `0x8007000E` (`ERROR_OUTOFMEMORY`).

Other verified details: `get_mempolicy` is seccomp-trapped (SIGSYS); emulating it
as `-ENOSYS` is correct (GC then disables NUMA) **but on arm64 the trap's `pc`
already points past `svc #0`, so a handler must only set `x0`** — advancing `pc`
again skips musl's errno conversion (we hit that bug). `membarrier(QUERY)` returns
`0x19` (global + private expedited) and works; do not fake it.

## 4. Patch plan (the actual work)

Goal: make every executable allocation come from **anonymous memory with RWX**,
and stop PAL from ever committing over an image-backed page.

Candidate edits in `src/coreclr/pal/src/map/virtual.cpp`:

* `VIRTUALReserveMemory` / `VirtualAlloc`: when `MEM_RESERVE_EXECUTABLE` is set,
  `mmap(NULL, size, PROT_READ|PROT_WRITE|PROT_EXEC, MAP_PRIVATE|MAP_ANONYMOUS|MAP_NORESERVE, -1, 0)`
  up front and record the region as already-executable, so no later
  `mprotect(RWX)` is needed.
* `VIRTUALCommitMemory` (≈line 1 690 in release/9.0): skip the `mprotect` when
  the region was mapped RWX at reserve time; keep the `madvise(MADV_DODUMP)`.
* Make sure `CreateDoubleMapping` (used when
  `DOTNET_EnableWriteXorExecute=1`) is never selected: the OHOS build should
  hard-disable W^X (`PAL_…DoubleMappingSupported` → false) so the runtime always
  takes the anonymous RWX path.
* **First, instrument before patching:** add an `fprintf(stderr, …)` in
  `VIRTUALCommitMemory` on `mprotect` failure printing `lpAddress`, `dwSize`,
  `flProtect`, `flAllocationType`, and whether `VIRTUALFindRegionInformation`
  found a region and what that region's `MEM_RESERVE_EXECUTABLE`/flags were.
  The failing address landing inside libcoreclr's own image smells like
  `vm/executableallocator.cpp` handing out a block from a range that overlaps the
  image (`PAL_VirtualReserveFromExecutableMemoryAllocatorWithinRange`,
  `g_executableMemoryAllocator.GetPreferredRange`). Confirm that with the log
  before choosing the final fix — the fix differs depending on whether the range
  is a PAL-owned reservation or an image page.

Recommended build variant to keep it simple: **stay on `--os linux-musl`** (the
device is musl ABI-compatible; our current binaries prove it) and put the
platform changes behind a define such as `TARGET_OHOS` or an env-gated
`#if defined(__linux__)` check so the patch is reviewable.

## 5. Build command (currently fails very early; fix the plumbing)

```bash
cd ~/runtime
./build.sh --subset clr.runtime --configuration Release -arch arm64 --cross \
    --os linux-musl /m:6
```

Failures hit so far and their fixes:

| Symptom | Fix |
|---|---|
| `Couldn't find a valid ICU package` from the freshly installed SDK | export `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1` (already in `~/build-clr.sh`) |
| `-j 6` passed through to MSBuild → `Switch: -j` error | use `/m:6`; ninja parallelises on its own (`NINJAFLAGS=-j6` if needed) |
| `The process cannot access …microsoft.dotnet.xharness.cli…nupkg because it is being used by another process` | stale process from an aborted run: `pkill -9 -f dotnet`, delete that version dir under `~/.nuget/packages`, re-run |
| restore/build appears idle at low CPU | check `~/clr-build.log` and `ps aux | grep dotnet`; the earlier run was killed before it reached the native build |

`clr.runtime` builds `libcoreclr.so`, `libclrjit.so`, `libclrgc.so`, `libclrjit`
and the `libSystem.*.so` natives. Managed assemblies are **not** needed: the
device already has a matching BCL subset (and a `Microsoft.NETCore.App`
linux-musl-arm64 runtime pack), so we only need the native outputs.

Toolchain sanity check before blaming the source tree:

```bash
clang --target=aarch64-linux-musl --sysroot=$ROOTFS_DIR --print-target-triple
"$HOME/llvmbin/ld.lld" --version
```

## 6. Acceptance / how the artefacts are consumed

Deliverables: `libcoreclr.so`, `libclrjit.so`, `libclrgc.so`, `libSystem.Native.so`,
`libSystem.Globalization.Native.so`, `libSystem.IO.Compression.Native.so`,
`libSystem.Security.Cryptography.Native.OpenSsl.so` (whatever `clr.runtime`
emits; strip them).

On Windows they are staged into the probe app and pushed to the device:

```powershell
# drop the new libs here (replaces the NuGet ones)
D:\py\HSL\build\hsl\runtime\native\
py -3 -I scripts/build_probe.py                       # rebuild probe HAP
py -3 scripts/sign_hap_hokit.py --hap build/hsl/probe/hsl-probe-unsigned.hap `
    --bundle com.sts2ohos.hslprobe --connect <device-ip>:40483
hdc file send build/hsl/probe/hsl-probe-unsigned-hokit-signed.hap /data/local/tmp/probe
hdc shell "bm install -r -g -p /data/local/tmp/probe/hsl-probe-unsigned-hokit-signed.hap"
hdc shell "aa start -a ProbeAbility -b com.sts2ohos.hslprobe"
hdc file recv /data/app/el2/100/base/com.sts2ohos.hslprobe/files/probe.log build\probe.log
```

Success criterion for this phase: `coreclr_initialize rc=0x0` and
`managed Run() returned 49` in `probe.log` (the probe's managed side runs
`Harmony.PatchAll` and checks a prefix/postfix detour). Logs:
`probe.log`, `stderr.log`, `sys.log` (ptrace syscall trace,
`HSL_TRACE_SYSCALL`), `mm.log`.

If init succeeds but `create_delegate` or Harmony fails, the PAL work is done and
the remaining issue is managed-host level — tell us and we take it from there.

## 7. Open questions worth resolving first (cheap)

1. Is `clr.runtime` the right subset, or does it drag in `libs` (managed) — we
   only need natives.
2. Does CMake 4.2.3 accept the tree? If not, install CMake 3.29 into `~/bin`
   from a prebuilt tarball (no root needed).
3. `ROOTFS_DIR=$HOME/crossrootfs` may need `libgcc.a`/`crt` objects from
   `libgcc-dev` (currently only the runtime `libgcc_s.so`); add `libgcc-dev` if
   the link step complains.
4. Whether `PAL_VirtualReserveFromExecutableMemoryAllocatorWithinRange` is the
   real culprit (§4) — the instrumentation log answers this in one run.
