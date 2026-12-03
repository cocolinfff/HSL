# CoreCLR probe (DLL mods, step 1)

The runtime is NativeAOT, so `Assembly.LoadFrom` / `Harmony.PatchAll` cannot
exist there. Before designing the managed runtime we need one fact: **can
CoreCLR initialise inside the OHOS sandbox?** A standalone probe app answers it
without touching HSL or the launcher.

Bundle: `com.sts2ohos.hslprobe` (separate app, installable alongside HSL).

## Build

```bash
py -3 -I scripts/build_shims.py            # musl libc/libstdc++/libgcc + syscall shim
HSL_HOST_TEMPLATE=D:/py/Hsts1/poc/host \
  py -3 -I scripts/build_probe.py          # -> build/hsl/probe/hsl-probe-unsigned.hap
```

Payload inside the HAP: `libcoreclr.so`, `libclrjit.so`, the `libSystem.*`
native libs, the shims, and a **minimal** BCL subset gzipped into
`rawfile/dotnet` (28.5 MB HAP, not 67 MB).

## What it does on launch

1. Extracts the managed payload into `<files>/dotnet`, sets `TMPDIR`/`HOME`
   into the sandbox, and applies the GC knobs
   (`GCHeapHardLimit`, `GCgen0size`, `GCNoAffinitize`, `EnableWriteXorExecute=0`,
   `EnableDiagnostics=0`, …).
2. **`probe_memory()`** — exercises the mappings the PAL/GC depend on and logs
   each result: 512 MiB / 4 GiB `PROT_NONE` reserve, a fixed-address hint at
   `0x2000000000` (PAL verifies the address is honoured), a 64 MiB RW→RX flip,
   and a `memfd_create` mapping.
3. Loads the shim, then `libcoreclr.so`, then calls `coreclr_initialize` and
   `coreclr_create_delegate("HslProbe", "HslProbe.Entry", "Run")`.
4. `HslProbe.Entry.Run()` does `Harmony.PatchAll` + invokes the patched method;
   `rc == 49` means CoreCLR initialised, JIT ran and the detour fired.

`<files>/probe.cfg` is read before init (`KEY=VALUE` per line), so knobs can be
changed without rebuilding the HAP. CoreCLR's own trace channel is on by
default (`DOTNET_LogEnable=1`) and lands in `stderr.log`.

## Run and collect

```bash
py -3 scripts/sign_hap_hokit.py --hap build/hsl/probe/hsl-probe-unsigned.hap \
  --bundle com.sts2ohos.hslprobe --connect <ip>:<port>
hdc file send build/hsl/probe/hsl-probe-unsigned-hokit-signed.hap /data/local/tmp/probe
hdc shell "bm install -r -g -p /data/local/tmp/probe/hsl-probe-unsigned-hokit-signed.hap"
hdc shell "aa start -a EntryAbility -b com.sts2ohos.hslprobe"
# results
hdc file recv /data/app/el2/100/base/com.sts2ohos.hslprobe/files/probe.log  build/probe.log
hdc file recv /data/app/el2/100/base/com.sts2ohos.hslprobe/files/stderr.log build/probe.err
```

The app also prints the result on screen: `PASS coreclr + Harmony detour` or
`FAIL rc=<n>` (negative `rc` = our stage numbers, `0x800701E7` = PAL
`VirtualAlloc` got back a different address than requested).

## Reading the result

| Observation | Meaning |
|---|---|
| `[mem] reserve … FAILED` | sandbox memory limits (cgroup/rlimit), tune `GCHeapHardLimit` |
| `[mem] hinted reserve -> … honoured=0` | PAL will fail with `ERROR_INVALID_ADDRESS`; needs a PAL patch to accept the real address |
| `[mem] … RW->RX mprotect=-1` | W^X blocked; check `ALLOW_WRITABLE_CODE_MEMORY` in the provision |
| `[mem] memfd mmap=FAILED` | no `memfd_create`; keep `EnableWriteXorExecute=0` |
| `rc=0x800701E7` with all `[mem]` lines green | failure is elsewhere in GC/EE init — read the `DOTNET_LogFacility` trace in `stderr.log` |

## Next step once init succeeds

Swap the probe's delegate for the real host: load `sts2.dll` + `GodotSharp.dll`,
run the game's `ModManager` in-process, and ship the engine + CoreCLR together in
the beta runtime pack (`staging/07-hybrid`). That is the D1 design in
`docs/05-runtime-hybrid.md`; DLL mods then load exactly as on PC.
