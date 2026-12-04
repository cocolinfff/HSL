# HslPerfProbe — managed frame-time spike probe (diagnostic only)

Times every rendered frame from managed code with `System.Diagnostics.Stopwatch`
(the OS monotonic clock), appends one structured line to `user://hsl_perf_probe.log`
whenever a frame exceeds a threshold, plus a heartbeat line every 300 frames and a
startup line.

> **Diagnostic mod only. Never ship it in a release.**
> It is harmless by design (`affects_gameplay: false`, no Harmony, no nodes, no
> game state), but it writes a log file, samples GC counters every frame, and
> exists purely to collect data on a dev/QA device. Remove it from
> `mods/` before packaging.

## What it measures

| Line | When | Contents |
|---|---|---|
| `START` | once, at mod init | engine version, .NET runtime, OS/arch, pid, threshold, heartbeat cadence, stopwatch frequency, `user://` absolute path, raw `HSL_PERF_PROBE_MS` |
| `SPIKE` | frame `dt_ms >= threshold` | monotonic timestamp, `dt`, last 8 frame deltas, GC counts/alloc/pause deltas (last frame and last 1 s), gen0/1/2 sizes, managed heap size, all `Performance.Monitor` counters listed below |
| `HEARTBEAT` | every 300 frames (≈5 s @60fps) | same fields, for the steady-state baseline |

Timing uses `Stopwatch` rather than `Time.GetTicksUsec()` on purpose: the engine
clock is exactly what under-reports when the process (not the engine loop) is
stalled — scheduler, GC, driver, file I/O. `dt_ms` therefore also covers time
spent outside the engine's own frame accounting, which is why it can differ from
`mon_proc_ms`.

Fields in `SPIKE` / `HEARTBEAT`:

| Field | Meaning |
|---|---|
| `f` | frame index since the probe armed (first frame is skipped) |
| `t_ms` | monotonic time since probe start, milliseconds |
| `ts` | raw `Stopwatch.GetTimestamp()` value (monotonic, no wall-clock jumps) |
| `utc` | wall-clock UTC ISO-8601, for cross-referencing stderr.log / hilog |
| `dt_ms` | wall delta since the previous `ProcessFrame` |
| `last8_dt_ms` | previous 7 deltas + this one, comma-separated, oldest → newest |
| `gc0/gc1/gc2` | `GC.CollectionCount(0/1/2)` (cumulative) |
| `alloc_frame_b` | `GC.GetTotalAllocatedBytes(true)` delta since the previous frame |
| `alloc_1s_b` | same, delta over the last ≈1 s (`-1` = less than 1 s of samples) |
| `pause_frame_ms` | `GC.GetTotalPauseDuration()` delta since the previous frame |
| `pause_1s_ms` | same, delta over the last ≈1 s (`-1` = not enough history) |
| `gen0_b/gen1_b/gen2_b` | `GC.GetGCMemoryInfo().GenerationInfo[i].SizeAfterBytes` (bytes) |
| `mem_total_mb` | `GC.GetTotalMemory(false)` in MiB |
| `mon_proc_ms` | `Performance.Monitor.TimeProcess` × 1000 (Godot reports seconds) |
| `mon_physics_ms` | `Performance.Monitor.TimePhysicsProcess` × 1000 |
| `mon_objects` | `Monitor.ObjectCount` (live Godot `Object` instances; the C# binding has no `GodotObject.GetInstanceCount`) |
| `mon_nodes` | `Monitor.ObjectNodeCount` |
| `mon_draw_calls` | `Monitor.RenderTotalDrawCallsInFrame` |
| `mon_objects_frame` | `Monitor.RenderTotalObjectsInFrame` |
| `mon_primitives_frame` | `Monitor.RenderTotalPrimitivesInFrame` |
| `mon_mem_static_mb` | `Monitor.MemoryStatic` in MiB |

Counters of the *previous* frame deltas are seeded at init, so the first `SPIKE`
does not include mod startup allocations.

## Env vars

| Variable | Default | Meaning |
|---|---|---|
| `HSL_PERF_PROBE` | unset | `0` / `off` / `false` disables the probe completely |
| `HSL_PERF_PROBE_MS` | `24.0` | spike threshold in milliseconds (must be `0 < x < 60000`; invalid values are ignored with a warning) |

On device these are set by the runtime from the launcher's instance parameters;
for a one-off run export them before starting the game.

## Where the log lives

`user://hsl_perf_probe.log` → `<instance>/save/hsl_perf_probe.log`
(`HSL_USER_DATA_DIR`, e.g. `/storage/media/100/local/files/Docs/Download/HSL/instances/<id>/save/`).

Pull it from the device:

```bash
hdc file recv /storage/media/100/local/files/Docs/Download/HSL/instances/<id>/save/hsl_perf_probe.log .
```

The file is opened lazily and flushed after every line, so it is safe to pull
while the game runs. Cap is 2 MiB: on overflow the file is renamed to
`hsl_perf_probe.log.1` and a `# rotated:` comment starts the new file (if the
rename fails the file is truncated instead, with a comment). A few summary lines
(first spikes, first heartbeats, then every 25th spike / ~5 min) also go through
`MegaCrit.Sts2.Core.Logging.Log`, so they appear in `logs/stderr.log`.

## Reading it

1. `START` gives the environment. Check `engine=`, `dotnet=`, `arch=`, and
   `threshold_ms=`.
2. `HEARTBEAT` lines are the baseline: normal `dt_ms`, GC rate, object/node
   counts, draw calls.
3. For a `SPIKE`, compare:
   - `dt_ms` vs `mon_proc_ms`: a large gap means the stall was **outside** the
     engine's script processing (render thread, driver/PSO, I/O, scheduler, GC).
   - `pause_frame_ms` / `gc0..gc2`: a pause (or collection) in the same frame
     points at GC.
   - `alloc_frame_b` / `alloc_1s_b`: large allocation bursts just before or in
     the spike point at managed garbage churn.
   - `mon_draw_calls` / `mon_objects_frame` / `mon_primitives_frame`: jumps mean
     many new draw submissions in that frame (e.g. first draw of a new pipeline
     or a big UI spawn).
   - `mon_nodes` / `mon_objects`: node/object growth around the spike.
   - `last8_dt_ms`: whether it is a single hitch or the start of a stutter run.

Example (fields elided):

```
START t_ms=0 ts=123456789 utc=2026-02-14T10:00:00.000Z mod=HslPerfProbe engine=4.5.1.stable ... threshold_ms=24.000 heartbeat_frames=300 ...
SPIKE f=1234 t_ms=20563.412 ts=234567890 utc=2026-02-14T10:00:20.563Z dt_ms=41.902 last8_dt_ms=12.10,11.88,12.04,12.33,11.97,12.41,12.08,41.90 gc0=812 gc1=4 gc2=0 alloc_frame_b=1835008 alloc_1s_b=9338880 pause_frame_ms=0.412 pause_1s_ms=1.870 gen0_b=... mem_total_mb=742.13 mon_proc_ms=12.02 mon_physics_ms=0.31 mon_objects=... mon_nodes=... mon_draw_calls=... mon_objects_frame=... mon_primitives_frame=... mon_mem_static_mb=...
HEARTBEAT f=1500 ... dt_ms=12.44 ...
```

## Build and install

```bash
cd mods/hsl-perf-probe
dotnet build -c Release -o bin
```

Produces a single `bin/HslPerfProbe.dll` (no dependency copies; all game/framework
references are `Private=false`). Install as a directory mod:

```
<instance>/mods/HslPerfProbe/HslPerfProbe.dll
<instance>/mods/HslPerfProbe/HslPerfProbe.json
```

Requires the CoreCLR channel (`has_dll: true` mods cannot load on the AOT channel)
and mods enabled in the game's mod settings.

## Cost / caveats

- Per frame: one `Stopwatch` timestamp, three `GC.CollectionCount` reads, one
  `GC.GetTotalAllocatedBytes(true)` sample, one `GC.GetTotalPauseDuration` read,
  one 3-field ring-buffer write. No managed allocation, no formatting, no I/O.
- `GC.GetTotalAllocatedBytes(true)` is the "precise" variant and is the most
  expensive per-frame item; it is required for trustworthy per-frame deltas, but
  it is not free. If you suspect the probe itself perturbs a measurement, raise
  the threshold and compare against a build with the probe disabled.
- Formatting, `GC.GetGCMemoryInfo()`, `Performance.GetMonitor()` and the file
  write all happen only on `SPIKE`/`HEARTBEAT` frames. The file write/flush after
  a spike is ~sub-millisecond and lands in the *next* frame's `dt`.
- Everything is wrapped in `try/catch`; a probe failure disarms it, unhooks
  `SceneTree.ProcessFrame` and logs once — it cannot take the game down.
- No Harmony patches, no nodes, no `ModelDb`/`ModManager` registrations;
  `affects_gameplay: false`.
