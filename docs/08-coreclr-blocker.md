# CoreCLR on OpenHarmony: current blocker (hand-off summary)

## Goal

Slay the Spire 2 ships as a **NativeAOT** image (`sts2.so`), which cannot load
assemblies (`AssemblyLoadContext.LoadFromAssemblyPath` is unsupported) and cannot
run Harmony. To support the community's `.dll` mods we need a real managed
runtime inside the app process. Everything below is about getting **CoreCLR
(.NET 9) to initialise on OpenHarmony**.

## Environment

| | |
|---|---|
| Device | MateBook Pro S (MOR-M1), aarch64, OpenHarmony 7.0.0.130, API 26 |
| App | normal HAP, `:game`-style UIAbility process, sandbox at `/data/storage/el2/base/files` |
| Runtime | `libcoreclr.so` 6.8 MB, "9.0.17", `NEEDED libgcc_s.so.1, libstdc++.so.6, libc.musl-aarch64.so.1` (linux-musl-arm64 build; OHOS has no musl, so we ship stubs) |
| Provision | `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY` granted |
| Probe | standalone app `com.*.hslprobe`, loads coreclr from HAP `libs/arm64-v8a`, extracts a 56-assembly BCL subset to the sandbox, calls `coreclr_initialize` + `coreclr_create_delegate` |

`syscall()` is interposed by our `libhslshim.so` (RTLD_GLOBAL, loaded first):
`get_mempolicy` → `-ENOSYS`, `mbind`/`set_mempolicy`/`migrate_pages` → 0,
`membarrier` passes through, plus `secure_getenv` and
`pthread_getaffinity_np` shims.

## What has been measured (on device)

1. **Basic mappings are fine.** 512 MiB and 4 GiB `PROT_NONE` reserves succeed; a
   fixed-address hint at `0x2000000000` is honoured **exactly**; 64 MiB
   `mprotect(RW→RX)` succeeds; `memfd_create` + `mmap` succeed.
2. **GC sizing knobs change nothing.** `DOTNET_GCHeapHardLimit` (0 / 512 MiB),
   `GCgen0size`, `GCRegionSize`, `GCConserveMemory`, `GCHeapCount`,
   `GCNoAffinitize`, `gcServer=0`, `gcConcurrent=0` all produce the same result.
3. **No diagnostics from CoreCLR.** `LogToFile/LogFile/LogFlushFile` are
   DEBUG-only config knobs (`clrconfigvalues.h`), and `LogToConsole=1` produced
   nothing on stderr → the failure happens before `InitLogging()`, in PAL/early
   EE init. PAL's `ERROR()` output is compiled out in release.
4. **We wrote an in-process ptrace syscall tracer** (no `strace` on device; the
   probe forks a child and uses `PTRACE_SYSCALL`). Findings:
   * with the original settings the **last failing syscall was**
     `mprotect(addr, 0x1000, PROT_READ|PROT_WRITE|PROT_EXEC)` → **EINVAL**:
     OHOS refuses **RWX** mappings. That produced `coreclr_initialize =
     0x800701E7` (`ERROR_INVALID_ADDRESS`), because PAL's `VirtualCommit`
     treats the `mprotect` failure as an invalid address.
   * after switching to `DOTNET_EnableWriteXorExecute=1` (the W^X double
     mapping / memfd path, i.e. never asking for RWX) initialisation gets **much
     further** — the JIT/code-heap setup completes.
5. **New blocker:** the process takes **SIGSYS (signal 31)** inside the musl
   loader at `get_mempolicy` (syscall 236), from GC's NUMA probe. Our SIGSYS
   handler emulates the syscall and returns `-38` (ENOSYS), after which:

   ```
   [fatal] signal 31 ... syscall=236
   [syssys] emulate syscall 236 -> -38
   coreclr_initialize rc=0x8007000e   (HRESULT_FROM_WIN32(14) = ERROR_OUTOFMEMORY)
   ```

   `membarrier` also returns EINVAL from the kernel; `sched_getaffinity` works.

## Questions for the expert

1. **`get_mempolicy` emulation on a single-NUMA-node OHOS kernel**: what is the
   correct behaviour so the GC NumaInfo probe succeeds? Return `MPOL_DEFAULT`
   (1) with an all-zeros nodemask and 0 on success, instead of `ENOSYS`? Which
   arguments does .NET 9 GC pass (`maxnode`, `addr`, `flags`)?
2. **After that**, is `E_OUTOFMEMORY` (`0x8007000E`) expected from a failed GC
   segment reserve on OHOS, and which combination of
   `DOTNET_GCHeapHardLimit` / `GCgen0size` / `GCRegionSize` / `GCName` is known
   to work when **RWX is denied** but RW→RX is allowed?
3. **W^X path**: is `DOTNET_EnableWriteXorExecute=1` the intended setting on a
   platform that denies RWX? Any known requirement (e.g.
   `/proc/sys/vm/...`, `memfd` sealing, `MADV_*`) for the double mapping to work?
4. **membarrier returning EINVAL**: does CoreCLR require a working
   `membarrier(MEMBARRIER_CMD_*)` for startup, or only for
   `FlushProcessWriteBuffers` (in which case a mprotect-based fallback exists)?
5. **Is there a known-good CoreCLR-on-OpenHarmony port** for the *JIT* runtime
   (not AOT)? The public fork we have (`ohos-dotnet-runtime`) only builds
   `--subset clr.aot+libs --os openharmony`; we could not find a source-level
   PAL patch list for OHOS.
6. **Alternative worth evaluating**: Godot's mono module (`module_mono_enabled`)
   plus **Mono** (`libmonosgen-2.0.so`) cross-built for OHOS, hosting the same
   net9.0 assemblies. The game's assemblies are plain .NET 9 IL (NativeAOT is a
   publishing mode, not a language change), so a Mono host could load both the
   game and the mods. Is that materially easier than patching CoreCLR/PAL for
   OHOS, and does Mono need RWX too (it JITs into RWX by default, with
   `--enable-minimal`/`mprotect` fallbacks)?

## Files

* `loader/probe/entry/src/main/cpp/probe.cpp` — probe, env knobs, memory tests
* `loader/probe/entry/src/main/cpp/sys_trace.cpp` — ptrace syscall tracer
* `loader/shim/hslshim.cpp` — `syscall()` interposition, signal handling
* `loader/shim/libc_openharmony.cpp` — stub for `libc.musl-aarch64.so.1`
  (owns `mmap/mprotect/munmap`, retries fixed-address hints)
* `docs/07-coreclr-probe.md` — how to build/run the probe

---

## Follow-up: decisive measurements (device, 2026-12-03)

| Mapping | Result |
|---|---|
| anonymous `PROT_NONE` 512 MiB / 4 GiB reserve | OK |
| anonymous RW → RX `mprotect` | OK |
| anonymous RWX `mprotect` (W^X disabled path) | **EINVAL** |
| memfd `MAP_SHARED` RW → RX `mprotect` (W^X enabled path) | **EACCES** |
| memfd `MAP_SHARED` RX via `MAP_FIXED` re-map | **EACCES** |
| memfd `MAP_PRIVATE` RW → RX `mprotect` | **EACCES** |

Conclusion: on this kernel **only anonymous pages may become executable**, and only
through an RW→RX flip (never RWX, never file-backed). Both native CoreCLR
strategies are therefore closed:

* `DOTNET_EnableWriteXorExecute=0` → `VirtualCommit` asks for RWX → `EINVAL` →
  PAL reports `0x800701E7` (`ERROR_INVALID_ADDRESS`).
* `DOTNET_EnableWriteXorExecute=1` → `DoubleMapper` uses a memfd and flips it to
  RX → `EACCES` → executable-heap allocation fails → `coreclr_initialize`
  returns `0x8007000E` (`ERROR_OUTOFMEMORY`), which is exactly what the probe
  now reports after the `get_mempolicy` emulation was fixed to not advance `pc`
  (arm64 already advances ELR past `svc #0`; the earlier `pc += 4` was a bug).

So the runtime needs either a CoreCLR/PAL patch that puts all code in anonymous
pages with an explicit RW→RX flip (a third "single mapping" mode that upstream
does not implement), or a runtime that never needs writable-executable pages at
all — the MonoVM interpreter.

## Mapping capabilities, final matrix (device)

| Request | Result |
|---|---|
| anonymous `PROT_NONE` reserve (512 MiB / 4 GiB) | OK |
| anonymous **RWX** `mmap` (fresh) | **OK** |
| anonymous `PROT_NONE` → `mprotect(RWX)` | **OK** |
| anonymous `RX` → `mprotect(RW)` | OK |
| anonymous RW → RX | OK |
| file-backed memfd `MAP_SHARED`/`PRIVATE` → RX | **EACCES** |

So the kernel does allow anonymous read-write-execute pages; only *file-backed*
executability is blocked. That rules out the earlier "W^X impossible" reading and
narrows the remaining CoreCLR failure.

## Where it actually fails now

With `DOTNET_EnableWriteXorExecute=0` the process dies at

```
mprotect(0x…c000, 0x1000, PROT_READ|PROT_WRITE|PROT_EXEC) -> EINVAL
```

and `/proc/self/maps` dumped right before `coreclr_initialize` shows that address
inside libcoreclr's **own file-backed executable segment**
(`…-…c000 r-xp … /libs/arm64/libcoreclr.so`). In other words PAL commits
executable memory at an address that is still backed by the image, then fails to
make it RWX. That is an executable-allocator bookkeeping assumption from the
Windows/macOS ports, not a kernel capability limit.

Conclusion for route A: a **CoreCLR/PAL source patch** is required (anonymous
RWX executable allocator + no double mapping + `TARGET_OHOS` NUMA/telemetry
trim), which is exactly the patch list in item 5 above. The kernel-side data now
shows this patch is sufficient in principle: anonymous RWX works.
