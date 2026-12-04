// HslPerfProbe -- diagnostic-only managed frame-time probe.
//
// WHAT IT DOES
// ------------
// One wall-clock sample per rendered frame (SceneTree.ProcessFrame), timed with
// System.Diagnostics.Stopwatch (high resolution, monotonic). Frames that take
// longer than the threshold are written as one structured SPIKE line; a
// HEARTBEAT line every 300 frames shows the steady state. Nothing is patched,
// no node is created, no gameplay state is touched.
//
// WHERE THE DATA GOES
// -------------------
//   user://hsl_perf_probe.log   -> <instance>/save/hsl_perf_probe.log
// plus a handful of summary lines through MegaCrit's Log so the mod is visible
// in stderr.log. NEVER one stderr line per frame.
//
// WHY STOPWATCH INSTEAD OF Time.GetTicksUsec()
// --------------------------------------------
// Time.GetTicksUsec() is Godot's own frame clock. A stalled process (scheduler,
// GC, driver, file I/O) can under-report there. Stopwatch reads the OS monotonic
// clock, so the measured delta also covers time spent outside the engine loop.
//
// COST PER FRAME
// --------------
// Stopwatch.GetTimestamp(), GC.CollectionCount x3, GC.GetTotalAllocatedBytes,
// GC.GetTotalPauseDuration, plus one 3-field ring-buffer entry: no managed
// allocation, no formatting.
//
// Anything expensive -- StringBuilder formatting, GC.GetGCMemoryInfo(),
// Performance.GetMonitor(), file I/O -- runs ONLY on a SPIKE/HEARTBEAT frame.
// No LINQ, no string interpolation on the normal path.
//
// SAFETY
// ------
// Every entry point is wrapped: an exception disarms the probe and unhooks the
// signal, so a bug here can never take the game down. HSL_PERF_PROBE=0 disables
// it entirely.

using System;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using Godot;
using MegaCrit.Sts2.Core.Logging;
using MegaCrit.Sts2.Core.Modding;

namespace HslPerfProbe;

[ModInitializer("Initialize")]
public static class HslPerfProbeMain
{
    public const string ModId = "HslPerfProbe";

    /// <summary>Shared userdata dir on device: &lt;instance&gt;/save/hsl_perf_probe.log.</summary>
    private const string LogResPath = "user://hsl_perf_probe.log";

    /// <summary>Cap for the live file; on overflow it is renamed to .log.1 (or truncated).</summary>
    private const long MaxLogBytes = 2L * 1024L * 1024L;

    /// <summary>Steady-state line cadence (frames). ~5 s at 60 fps.</summary>
    private const int HeartbeatFrames = 300;

    /// <summary>How many recent frame deltas go into a line.</summary>
    private const int DtHistory = 8;

    /// <summary>Ring of per-frame samples; 1024 frames is ~7 s at 144 fps, enough for "1 s ago".</summary>
    private const int SampleCapacity = 1024;

    private const double DefaultThresholdMs = 24.0;

    private static readonly double MsPerTick = 1000.0 / Stopwatch.Frequency;
    private static readonly double MsPerSecond = Stopwatch.Frequency;

    // --- hooks used by HslPerfProbeTimers (Harmony method timers) ----------
    internal static double MsPerTickF => MsPerTick;
    internal static long StartTsI64 => _startTs;
    internal static long CurrentFrameI64 => _frame;

    private static readonly StringBuilder MethodLine = new StringBuilder(256);
    private static readonly object MethodWriteLock = new object();

    /// <summary>Writes one pre-formatted line from the timer module (thread-safe).</summary>
    internal static void WriteMethodLine(string line)
    {
        lock (MethodWriteLock)
        {
            MethodLine.Clear();
            MethodLine.Append(line);
            MethodLine.Append('\n');
            WriteToFile(MethodLine);
        }
    }

    internal static void WriteMethodRaw(StringBuilder sb)
    {
        lock (MethodWriteLock)
        {
            WriteToFile(sb);
        }
    }

    /// <summary>One raw sample. Struct array, never reallocated.</summary>
    private struct Sample
    {
        public long Ts;
        public long AllocBytes;
        public long PauseTicks;
    }

    private static SceneTree? _tree;
    private static bool _armed;
    private static bool _firstFrame = true;
    private static double _thresholdMs = DefaultThresholdMs;
    private static string _thresholdRaw = string.Empty;

    private static long _startTs;
    private static long _prevTs;
    private static long _prevAllocBytes;
    private static long _prevPauseTicks;
    private static long _frame;

    private static readonly float[] DtHistoryBuf = new float[DtHistory];
    private static int _dtCursor;

    private static readonly Sample[] Ring = new Sample[SampleCapacity];
    private static int _ringCursor;

    private static readonly StringBuilder Line = new StringBuilder(1024);

    private static FileAccess? _file;
    private static bool _fileErrorLogged;

    // counters for the occasional stderr summary (never per frame)
    private static long _spikes;
    private static long _beats;
    private static double _maxDtSinceBeat;
    private static double _dtSumSinceBeat;
    private static int _framesSinceBeat;

    // ------------------------------------------------------------- init / off

    public static void Initialize()
    {
        if (_armed)
        {
            return; // ModManager only calls us once; stay idempotent anyway.
        }

        try
        {
            if (IsEnvDisabled())
            {
                Log.Info($"[{ModId}] disabled by HSL_PERF_PROBE");
                return;
            }

            ReadThresholdFromEnv();

            _tree = Engine.GetMainLoop() as SceneTree;
            if (_tree == null)
            {
                Log.Warn($"[{ModId}] no SceneTree at init; probe disabled (game unaffected)");
                return;
            }

            _startTs = Stopwatch.GetTimestamp();
            _prevTs = _startTs;
            _prevAllocBytes = GC.GetTotalAllocatedBytes(true);
            _prevPauseTicks = GC.GetTotalPauseDuration().Ticks;

            // The START line is string-heavy on purpose: it runs once.
            WriteStartupLine();

            // Do not attribute startup allocations to the first measured frame.
            _prevAllocBytes = GC.GetTotalAllocatedBytes(true);
            _prevPauseTicks = GC.GetTotalPauseDuration().Ticks;

            _armed = true;
            _tree.ProcessFrame += OnProcessFrame;

            HslPerfProbeTimers.Install();
            HslPerfProbeVerbose.Install();

            Log.Info($"[{ModId}] armed: threshold {_thresholdMs.ToString("0.###", CultureInfo.InvariantCulture)} ms, " +
                     $"heartbeat every {HeartbeatFrames} frames, log {LogResPath} " +
                     $"(diagnostic only, affects_gameplay=false)");
        }
        catch (Exception e)
        {
            _armed = false;
            TryUnhook();
            CloseFile();
            try { Log.Error($"[{ModId}] init failed; probe disabled (game unaffected): {e}"); } catch { }
        }
    }

    private static bool IsEnvDisabled()
    {
        string v = (System.Environment.GetEnvironmentVariable("HSL_PERF_PROBE") ?? string.Empty).Trim();
        return v == "0"
               || v.Equals("off", StringComparison.OrdinalIgnoreCase)
               || v.Equals("false", StringComparison.OrdinalIgnoreCase);
    }

    private static void ReadThresholdFromEnv()
    {
        _thresholdRaw = (System.Environment.GetEnvironmentVariable("HSL_PERF_PROBE_MS") ?? string.Empty).Trim();
        if (_thresholdRaw.Length == 0)
        {
            return;
        }

        if (double.TryParse(_thresholdRaw, NumberStyles.Float, CultureInfo.InvariantCulture, out double ms)
            && ms > 0.0 && ms < 60000.0)
        {
            _thresholdMs = ms;
            return;
        }

        try { Log.Warn($"[{ModId}] ignoring HSL_PERF_PROBE_MS='{_thresholdRaw}' (want 0<x<60000); using {DefaultThresholdMs} ms"); }
        catch { }
    }

    /// <summary>Runtime failure: unhook everything, log once, keep the game untouched.</summary>
    private static void Fail(Exception e)
    {
        if (!_armed)
        {
            return;
        }

        _armed = false;
        TryUnhook();
        CloseFile();
        try { Log.Error($"[{ModId}] probe disabled after error (game unaffected): {e}"); } catch { }
    }

    private static void TryUnhook()
    {
        try
        {
            if (_tree != null) _tree.ProcessFrame -= OnProcessFrame;
        }
        catch { }
        _tree = null;
    }

    // --------------------------------------------------------------- hot path

    private static void OnProcessFrame()
    {
        if (!_armed)
        {
            return;
        }

        try
        {
            long now = Stopwatch.GetTimestamp();

            // One-shot VFX instantiate benchmark once the game is up (~4 s in).
            if (_frame == 240)
            {
                HslPerfProbeVerbose.MaybeRunInstantiateBench();
            }

            // ProcessFrame can fire before the tree has settled; skip that frame
            // so its delta does not include init time.
            if (_firstFrame)
            {
                _firstFrame = false;
                _prevTs = now;
                return;
            }

            long dtTicks = now - _prevTs;
            if (dtTicks < 0)
            {
                dtTicks = 0;
            }
            _prevTs = now;
            double dtMs = dtTicks * MsPerTick;

            _frame++;
            DtHistoryBuf[_dtCursor] = (float)dtMs;
            _dtCursor++;
            if (_dtCursor >= DtHistory) _dtCursor = 0;

            // Per-frame samples: cheap, no allocation.
            long allocBytes = GC.GetTotalAllocatedBytes(true);
            long pauseTicks = GC.GetTotalPauseDuration().Ticks;

            Ring[_ringCursor].Ts = now;
            Ring[_ringCursor].AllocBytes = allocBytes;
            Ring[_ringCursor].PauseTicks = pauseTicks;
            _ringCursor++;
            if (_ringCursor >= SampleCapacity) _ringCursor = 0;

            // stats for the occasional stderr heartbeat summary
            _dtSumSinceBeat += dtMs;
            _framesSinceBeat++;
            if (dtMs > _maxDtSinceBeat) _maxDtSinceBeat = dtMs;

            if (dtMs >= _thresholdMs)
            {
                Emit("SPIKE", now, dtMs, allocBytes, pauseTicks);
            }
            else if (HeartbeatFrames > 0 && _frame % HeartbeatFrames == 0)
            {
                Emit("HEARTBEAT", now, dtMs, allocBytes, pauseTicks);
            }

            // Deltas are relative to the previous frame, so update after emitting.
            _prevAllocBytes = allocBytes;
            _prevPauseTicks = pauseTicks;
        }
        catch (Exception e)
        {
            Fail(e);
        }
    }

    // ------------------------------------------------------------ line writer

    /// <summary>
    /// Builds and appends one structured line. Only called on SPIKE/HEARTBEAT, so
    /// the expensive counters and formatting are paid a handful of times per
    /// minute, never per frame.
    /// </summary>
    private static void Emit(string kind, long now, double dtMs, long allocBytes, long pauseTicks)
    {
        long allocFrame = allocBytes - _prevAllocBytes;
        long pauseFrameTicks = pauseTicks - _prevPauseTicks;

        long alloc1s = -1;
        long pause1sTicks = -1;
        if (TryFindSampleAtOrBefore(now - (long)MsPerSecond, out Sample old))
        {
            alloc1s = allocBytes - old.AllocBytes;
            pause1sTicks = pauseTicks - old.PauseTicks;
        }

        StringBuilder sb = Line;
        sb.Clear();
        sb.Append(kind);

        sb.Append(" f="); AppendI64(sb, _frame);
        sb.Append(" t_ms="); AppendF(sb, (now - _startTs) * MsPerTick, 3);
        sb.Append(" ts="); AppendI64(sb, now);
        sb.Append(" utc=").Append(DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ss.fffZ", CultureInfo.InvariantCulture));
        sb.Append(" dt_ms="); AppendF(sb, dtMs, 3);

        // oldest -> newest; the last value is the frame that triggered the line
        sb.Append(" last8_dt_ms=");
        for (int i = 0; i < DtHistory; i++)
        {
            int idx = _dtCursor + i;
            if (idx >= DtHistory) idx -= DtHistory;
            if (i != 0) sb.Append(',');
            AppendF(sb, DtHistoryBuf[idx], 2);
        }

        sb.Append(" gc0="); AppendI64(sb, GC.CollectionCount(0));
        sb.Append(" gc1="); AppendI64(sb, GC.CollectionCount(1));
        sb.Append(" gc2="); AppendI64(sb, GC.CollectionCount(2));

        sb.Append(" alloc_frame_b="); AppendI64(sb, allocFrame);
        sb.Append(" alloc_1s_b="); AppendI64(sb, alloc1s);
        sb.Append(" pause_frame_ms="); AppendF(sb, pauseFrameTicks / 10000.0, 3);
        sb.Append(" pause_1s_ms="); AppendF(sb, pause1sTicks < 0 ? -1.0 : pause1sTicks / 10000.0, 3);

        GCMemoryInfo mem = GC.GetGCMemoryInfo();
        ReadOnlySpan<GCGenerationInfo> gens = mem.GenerationInfo;
        sb.Append(" gen0_b="); AppendI64(sb, GenSize(gens, 0));
        sb.Append(" gen1_b="); AppendI64(sb, GenSize(gens, 1));
        sb.Append(" gen2_b="); AppendI64(sb, GenSize(gens, 2));
        sb.Append(" mem_total_mb="); AppendF(sb, GC.GetTotalMemory(false) / 1048576.0, 2);

        sb.Append(" mon_proc_ms="); AppendF(sb, Mon(Performance.Monitor.TimeProcess) * 1000.0, 2);
        sb.Append(" mon_physics_ms="); AppendF(sb, Mon(Performance.Monitor.TimePhysicsProcess) * 1000.0, 2);
        sb.Append(" mon_objects="); AppendF(sb, Mon(Performance.Monitor.ObjectCount), 0);
        sb.Append(" mon_nodes="); AppendF(sb, Mon(Performance.Monitor.ObjectNodeCount), 0);
        sb.Append(" mon_draw_calls="); AppendF(sb, Mon(Performance.Monitor.RenderTotalDrawCallsInFrame), 0);
        sb.Append(" mon_objects_frame="); AppendF(sb, Mon(Performance.Monitor.RenderTotalObjectsInFrame), 0);
        sb.Append(" mon_primitives_frame="); AppendF(sb, Mon(Performance.Monitor.RenderTotalPrimitivesInFrame), 0);
        sb.Append(" mon_mem_static_mb="); AppendF(sb, Mon(Performance.Monitor.MemoryStatic) / 1048576.0, 2);

        // Aggregate Harmony method time for the frame that just ended: the only
        // view into *managed* process time the engine tracer cannot see.
        string methods = HslPerfProbeTimers.TakeFrameSummary(5);
        if (methods.Length != 0)
        {
            sb.Append(" methods=");
            sb.Append(methods);
        }
        sb.Append('\n');

        WriteToFile(sb);

        if (kind == "SPIKE")
        {
            _spikes++;
            LogSpikeSummary(dtMs);
        }
        else
        {
            _beats++;
            LogBeatSummary();
        }
    }

    private static long GenSize(ReadOnlySpan<GCGenerationInfo> gens, int index)
    {
        return (uint)index < (uint)gens.Length ? gens[index].SizeAfterBytes : -1L;
    }

    /// <summary>Godot monitor read; a missing monitor must not take the probe down.</summary>
    private static double Mon(Performance.Monitor monitor)
    {
        try
        {
            return Performance.GetMonitor(monitor);
        }
        catch
        {
            return -1.0;
        }
    }

    /// <summary>Newest sample at least <paramref name="cutoffTs"/> old, for the "1 s ago" deltas.</summary>
    private static bool TryFindSampleAtOrBefore(long cutoffTs, out Sample sample)
    {
        sample = default;
        int idx = _ringCursor - 1;
        if (idx < 0) idx = SampleCapacity - 1;

        for (int i = 0; i < SampleCapacity; i++)
        {
            int j = idx - i;
            if (j < 0) j += SampleCapacity;

            Sample s = Ring[j];
            if (s.Ts <= 0)
            {
                return false; // ring not filled yet
            }
            if (s.Ts <= cutoffTs)
            {
                sample = s;
                return true;
            }
        }

        return false;
    }

    // ------------------------------------------------------------ file output

    private static void WriteToFile(StringBuilder sb)
    {
        try
        {
            FileAccess? f = EnsureOpen();
            if (f == null)
            {
                return;
            }

            // Enforce the cap in-session, not only at startup.
            if (f.GetLength() >= MaxLogBytes)
            {
                CloseFile();
                f = EnsureOpen();
                if (f == null)
                {
                    return;
                }
            }

            f.SeekEnd(0);
            f.StoreString(sb.ToString());
            f.Flush();
        }
        catch (Exception e)
        {
            NoteFileError(e.GetType().Name + ": " + e.Message);
        }
    }

    /// <summary>Lazily opens (and when needed rotates) the log file.</summary>
    private static FileAccess? EnsureOpen()
    {
        if (_file != null)
        {
            if (_file.IsOpen())
            {
                return _file;
            }
            try { _file.Dispose(); } catch { }
            _file = null;
        }

        try
        {
            bool rotated = false;
            bool truncated = false;

            if (FileAccess.FileExists(LogResPath) && FileAccess.GetSize(LogResPath) >= MaxLogBytes)
            {
                if (TryRotate())
                {
                    rotated = true;
                }
                else
                {
                    truncated = true;
                }
            }

            FileAccess.ModeFlags mode = truncated ? FileAccess.ModeFlags.Write : FileAccess.ModeFlags.WriteRead;
            FileAccess? f = FileAccess.Open(LogResPath, mode);
            if (f == null)
            {
                NoteFileError("FileAccess.Open failed: " + FileAccess.GetOpenError());
                return null;
            }

            // Publish the handle immediately so a formatting/IO failure below is
            // cleaned up by NoteFileError instead of leaking it.
            _file = f;

            if (rotated)
            {
                f.StoreString("# rotated: previous content renamed to hsl_perf_probe.log.1\n");
            }
            else if (truncated)
            {
                f.StoreString("# rotated: previous content exceeded 2 MiB and could not be renamed; truncated\n");
            }
            else
            {
                f.SeekEnd(0);
            }

            f.Flush();
            _fileErrorLogged = false;
            return _file;
        }
        catch (Exception e)
        {
            NoteFileError(e.GetType().Name + ": " + e.Message);
            return null;
        }
    }

    /// <summary>Renames the live log to .log.1; false means caller must truncate instead.</summary>
    private static bool TryRotate()
    {
        try
        {
            string abs = ProjectSettings.GlobalizePath(LogResPath);
            if (string.IsNullOrEmpty(abs))
            {
                return false;
            }

            string oldAbs = abs + ".1";
            if (FileAccess.FileExists(LogResPath + ".1"))
            {
                DirAccess.RemoveAbsolute(oldAbs);
            }

            return DirAccess.RenameAbsolute(abs, oldAbs) == Error.Ok;
        }
        catch
        {
            return false;
        }
    }

    private static void CloseFile()
    {
        FileAccess? f = _file;
        _file = null;
        if (f == null)
        {
            return;
        }

        try { f.Flush(); } catch { }
        try { f.Close(); } catch { }
        try { f.Dispose(); } catch { }
    }

    private static void NoteFileError(string reason)
    {
        if (_file != null)
        {
            try { _file.Dispose(); } catch { }
            _file = null;
        }

        if (_fileErrorLogged)
        {
            return;
        }
        _fileErrorLogged = true;

        try { Log.Error($"[{ModId}] {LogResPath} unavailable (probe keeps sampling; file lines lost): {reason}"); }
        catch { }
    }

    // --------------------------------------------------------------- startup

    private static void WriteStartupLine()
    {
        StringBuilder sb = Line;
        sb.Clear();
        sb.Append("START t_ms=0 ts="); AppendI64(sb, _startTs);
        sb.Append(" utc=").Append(DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ss.fffZ", CultureInfo.InvariantCulture));
        sb.Append(" mod=").Append(ModId);
        sb.Append(" engine=").Append(EngineVersionString());
        sb.Append(" dotnet=").Append(RuntimeInformation.FrameworkDescription);
        sb.Append(" os=").Append(System.Environment.OSVersion.VersionString);
        sb.Append(" arch=").Append(RuntimeInformation.ProcessArchitecture.ToString());
        sb.Append(" pid="); AppendI64(sb, System.Environment.ProcessId);
        sb.Append(" threshold_ms="); AppendF(sb, _thresholdMs, 3);
        sb.Append(" heartbeat_frames="); AppendI64(sb, HeartbeatFrames);
        sb.Append(" log_cap_bytes="); AppendI64(sb, MaxLogBytes);
        sb.Append(" sw_freq="); AppendI64(sb, Stopwatch.Frequency);
        sb.Append(" env_hsl_perf_probe_ms=").Append(_thresholdRaw.Length == 0 ? "<unset>" : _thresholdRaw);
        sb.Append(" user_dir=").Append(SafeGlobalize("user://"));
        sb.Append('\n');

        WriteToFile(sb);
    }

    private static string EngineVersionString()
    {
        try
        {
            Godot.Collections.Dictionary info = Engine.GetVersionInfo();
            if (info.ContainsKey("string"))
            {
                string s = info["string"].AsString();
                if (!string.IsNullOrEmpty(s))
                {
                    return s;
                }
            }
            return info.ToString() ?? "unknown";
        }
        catch
        {
            return "unknown";
        }
    }

    private static string SafeGlobalize(string path)
    {
        try
        {
            return ProjectSettings.GlobalizePath(path);
        }
        catch
        {
            return "?";
        }
    }

    // --------------------------------------------------------- stderr summary

    /// <summary>First few spikes, then every 25th: enough for stderr.log, no spam.</summary>
    private static void LogSpikeSummary(double dtMs)
    {
        if (_spikes > 5 && _spikes % 25 != 0)
        {
            return;
        }

        try
        {
            Log.Warn($"[{ModId}] spike #{_spikes} f={_frame} dt={dtMs.ToString("0.0", CultureInfo.InvariantCulture)} ms " +
                     $"(detail in {LogResPath})");
        }
        catch { }
    }

    /// <summary>First few heartbeats, then roughly every 5 minutes at 60 fps.</summary>
    private static void LogBeatSummary()
    {
        if (_beats <= 3 || _beats % 60 == 0)
        {
            double seconds = _dtSumSinceBeat / 1000.0;
            double fps = seconds > 0.0 ? _framesSinceBeat / seconds : 0.0;
            try
            {
                Log.Info($"[{ModId}] heartbeat #{_beats} f={_frame} " +
                         $"avg_fps={fps.ToString("0.0", CultureInfo.InvariantCulture)} " +
                         $"max_dt={_maxDtSinceBeat.ToString("0.0", CultureInfo.InvariantCulture)} ms " +
                         $"spikes={_spikes} (detail in {LogResPath})");
            }
            catch { }
        }

        _maxDtSinceBeat = 0.0;
        _dtSumSinceBeat = 0.0;
        _framesSinceBeat = 0;
    }

    // -------------------------------------------------------------- formatting

    /// <summary>Allocation-free double append (only used on SPIKE/HEARTBEAT).</summary>
    private static void AppendF(StringBuilder sb, double value, int decimals)
    {
        Span<char> buf = stackalloc char[64];
        ReadOnlySpan<char> format = decimals switch
        {
            0 => "F0",
            1 => "F1",
            2 => "F2",
            _ => "F3",
        };

        if (value.TryFormat(buf, out int written, format, CultureInfo.InvariantCulture))
        {
            sb.Append(buf.Slice(0, written));
        }
        else
        {
            sb.Append('?');
        }
    }

    /// <summary>Allocation-free long append.</summary>
    private static void AppendI64(StringBuilder sb, long value)
    {
        Span<char> buf = stackalloc char[32];
        if (value.TryFormat(buf, out int written, ReadOnlySpan<char>.Empty, CultureInfo.InvariantCulture))
        {
            sb.Append(buf.Slice(0, written));
        }
        else
        {
            sb.Append('?');
        }
    }
}
