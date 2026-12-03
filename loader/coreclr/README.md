# CoreCLR for OpenHarmony (patched build)

`ohos-coreclr.patch` is the only source change needed to make .NET 9 CoreCLR start
on OpenHarmony. It was applied to `dotnet/runtime` `release/9.0` and cross-built
for `linux-musl-arm64`; the resulting libraries live outside git in
`build/hsl/runtime/native/` and are shipped by the `sts2-beta` runtime pack.

## Why these four hunks

| File | Change | Reason (measured on device) |
|---|---|---|
| `src/coreclr/gc/unix/numasupport.cpp` | skip the NUMA probe when `TARGET_LINUX_MUSL` | OHOS seccomp traps `get_mempolicy` (SIGSYS); returning ENOSYS is not enough because the probe runs before any handler is installed |
| `src/coreclr/minipal/Unix/doublemapping.cpp` | `CreateDoubleMemoryMapper()` returns false on musl | the double mapper needs `PROT_EXEC` on a memfd mapping, which OHOS refuses with `EACCES` |
| `src/coreclr/vm/threads.h` | `IsWriteBarrierCopyEnabled()` returns true on musl | forces the write barrier to be copied into `ExecutableAllocator` memory instead of `mprotect(RWX)`-ing libcoreclr’s own file-backed `.text` (which fails `EINVAL` — the original `0x800701E7`) |
| `src/coreclr/pal/src/map/virtual.cpp` | `fprintf` diagnostics on commit/protect failures | release PAL compiles `ERROR()` out; without this the failure is silent |

Net effect: every executable allocation comes from **anonymous** memory, which
this kernel does allow (anonymous RWX and RW↔RX both verified).

## Build recipe (WSL, no root)

```bash
# toolchain: clang/lld 18 extracted under ~/llvmroot, ninja in ~/bin,
# python 3.12 via uv, Alpine aarch64 minirootfs in ~/crossrootfs
export PATH=$HOME/.local/bin:$HOME/bin:$HOME/llvmbin:$PATH
export LD_LIBRARY_PATH=$HOME/llvmroot/usr/lib/x86_64-linux-gnu:$LD_LIBRARY_PATH
export ROOTFS_DIR=$HOME/crossrootfs
export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1

cd runtime                     # dotnet/runtime release/9.0
git apply /path/to/ohos-coreclr.patch
./build.sh --subset clr.runtime --configuration Release -arch arm64 --cross \
    --os linux-musl /m:6
# outputs: artifacts/bin/coreclr/linux-musl.arm64.Release/{dlls/mscoree/coreclr/libcoreclr.so,
#          jit/libclrjit.so, gc/libclrgc*.so, ...}
```

Copy `libcoreclr.so`, `libclrjit.so`, `libclrgc.so`, `libclrgcexp.so`,
`libhostfxr.so`, `libhostpolicy.so` and the `libSystem.*` natives into
`build/hsl/runtime/native/`, then

```bash
py -3 -I scripts/build_probe.py                     # probe app picks them up
py -3 -I scripts/build_runtime_pack.py --id sts2-beta --version <ver> \
    --with-coreclr --with-managed                   # beta runtime pack
```

## Artifacts (patched, sha256 prefix)

| File | Size | sha256 |
|---|---|---|
| `libcoreclr.so` | 7.12 MB | `fabd960a46485c73…` |
| `libclrjit.so` | 2.94 MB | `821fd2bfc60b27cf…` |
| `libclrgc.so` | 0.78 MB | `048dbbc0e1068751…` |
| `libclrgcexp.so` | 0.84 MB | `65b4920d9dec804b…` |
| `libhostfxr.so` | 0.29 MB | `5c7ac3b147d5c26c…` |
| `libhostpolicy.so` | 0.30 MB | `f2dc887a33a1854f…` |

## Verification status

- Linux-side build: done (798 objects, `libcoreclr.so` linked and stripped).
- **Device verification: passed.** These libraries are what the CoreCLR runtime HAP ships;
  the game boots the managed `sts2.dll` on device and `0Harmony` patches apply
  (BaseLib `287/287`). See `docs/building.md` for how the payload is staged and gated,
  and `docs/modding.md` for the Harmony/ARM64 compatibility layer.
