// HslPerfProbeTimers -- Harmony method timers for the asset-loading path.
//
// WHY
// ---
// The engine-side tracer (scripts/hsl_perf_trace.py) already attributes frame
// time to process / draw / vsync / GDExtension / audio. What it cannot see is
// *which managed method* burned the time inside `SceneTree::process`. In a
// card-play hitch we measured `proc=1412ms` with `ld=0.3ms`, `tex=0B`,
// `sh=0` and `GC pause=0`, i.e. a synchronous block that never enters
// ResourceLoader::load() and never waits on ShaderRD.
//
// `MegaCrit.Sts2.Core.Assets.AssetLoadingSession` drains finished threaded
// loads on the main thread (`FinalizeLoading`: `while (_finalizing.Count != 0)
// AddToCache(ResourceLoader.LoadThreadedGet(path), path)`) and
// `AssetCache.LoadAsset` falls back to a fully synchronous
// `ResourceLoader.Load<Resource>(path, null, CacheMode.Reuse)`. Both are
// invisible to the engine tracer, so we time them here.
//
// HOW
// ---
// Harmony prefix/postfix pair per target method; every call slower than
// `HSL_PERF_PROBE_METHOD_MS` (default 4 ms) is appended to the same
// `user://hsl_perf_probe.log` as a `METHOD` line carrying the live frame index,
// so it lines up with the engine tracer's `f=` numbers.
//
// Diagnostic only: no game state is touched, all failures are swallowed.

using System;
using System.Diagnostics;
using System.Reflection;
using System.Text;
using HarmonyLib;

namespace HslPerfProbe;

internal static class HslPerfProbeTimers
{
    private const double DefaultMethodThresholdMs = 4.0;

    private static readonly (string TypeName, string[] Methods)[] Targets =
    {
        ("MegaCrit.Sts2.Core.Assets.AssetLoadingSession",
            new[] { "Process", "ProcessVfxQueue", "FinalizeLoading", "ProcessLoadingQueue", "CheckLoadingStatus", "AddToCache" }),
        ("MegaCrit.Sts2.Core.Assets.AssetCache",
            new[] { "LoadAsset", "GetAsset" }),
        ("MegaCrit.Sts2.Core.Nodes.NAssetLoader",
            new[] { "_Process" }),
        ("Godot.ResourceLoader",
            new[] { "LoadThreadedGet", "LoadThreadedRequest", "Load" }),
        // Card-play VFX path: a 1.43 s main-thread stall with no engine-side
        // counter (no loads, no textures, no shader wait) has to be one of these.
        ("MegaCrit.Sts2.Core.Commands.VfxCmd",
            new[] { "PlayVfx", "PlayFullScreenInCombat", "PlayVfxOnCreature" }),
        ("MegaCrit.Sts2.Core.Assets.PreloadManager",
            new[] { "GetScene", "GetMaterial", "EnsureAtlasesLoaded", "LoadRoomCombatAssets", "LoadCommonAndMainMenuAssets" }),
        ("MegaCrit.Sts2.Core.Assets.AtlasManager",
            new[] { "LoadAllAtlases", "LoadAtlas", "EnsureAtlasLoaded" }),
        ("MegaCrit.Sts2.Core.Bindings.MegaSpine.MegaSpineBinding",
            new[] { "Call" }),
        ("MegaCrit.Sts2.Core.Nodes.Combat.NCreatureVisuals",
            new[] { "SetScaleAndHue" }),
        // First card play of a session costs ~300 ms with no loads, no textures and
        // no shader wait -> first-call (JIT/lazy init) cost inside the play chain.
        ("MegaCrit.Sts2.Core.GameActions.PlayCardAction",
            new[] { "ExecuteAction", "Execute" }),
        ("MegaCrit.Sts2.Core.GameActions.GameAction",
            new[] { "Execute" }),
    };

    private static readonly StringBuilder Scratch = new StringBuilder(256);
    private static readonly object EmitLock = new object();

    /// <summary>Per-frame aggregate: method name -> ms spent in it this frame.</summary>
    private static readonly System.Collections.Generic.Dictionary<string, double> FrameMs =
        new System.Collections.Generic.Dictionary<string, double>(64);
    private static readonly object FrameLock = new object();

    private static Harmony? _harmony;
    private static double _thresholdMs = DefaultMethodThresholdMs;
    private static bool _installed;
    private static bool _broken;
    private static int _patchedCount;
    private static long _callCount;
    private static long _slowCount;

    internal static bool Installed => _installed;
    internal static int PatchedCount => _patchedCount;

    internal static void Install()
    {
        if (_installed || _broken)
        {
            return;
        }

        try
        {
            string raw = (System.Environment.GetEnvironmentVariable("HSL_PERF_PROBE_METHOD_MS") ?? string.Empty).Trim();
            if (raw.Length != 0 &&
                double.TryParse(raw, System.Globalization.NumberStyles.Float,
                    System.Globalization.CultureInfo.InvariantCulture, out double v) &&
                v >= 0.1 && v < 10000.0)
            {
                _thresholdMs = v;
            }

            _harmony = new Harmony("hsl.perf.probe.timers");
            MethodInfo prefix = typeof(HslPerfProbeTimers).GetMethod(nameof(Prefix), BindingFlags.Public | BindingFlags.Static)!;
            MethodInfo postfix = typeof(HslPerfProbeTimers).GetMethod(nameof(Postfix), BindingFlags.Public | BindingFlags.Static)!;

            for (int t = 0; t < Targets.Length; t++)
            {
                (string typeName, string[] methods) = Targets[t];
                Type? type = AccessTools.TypeByName(typeName);
                if (type == null)
                {
                    continue;
                }

                for (int m = 0; m < methods.Length; m++)
                {
                    string methodName = methods[m];
                    MethodInfo[] candidates;
                    try
                    {
                        candidates = type.GetMethods(BindingFlags.Public | BindingFlags.NonPublic |
                                                     BindingFlags.Instance | BindingFlags.Static |
                                                     BindingFlags.DeclaredOnly);
                    }
                    catch
                    {
                        continue;
                    }

                    for (int c = 0; c < candidates.Length; c++)
                    {
                        MethodInfo mi = candidates[c];
                        if (mi.Name != methodName || mi.IsAbstract || mi.IsGenericMethodDefinition)
                        {
                            continue;
                        }
                        if (mi.GetMethodBody() == null)
                        {
                            continue;
                        }
                        try
                        {
                            _harmony.Patch(mi,
                                prefix: new HarmonyMethod(prefix),
                                postfix: new HarmonyMethod(postfix));
                            _patchedCount++;
                        }
                        catch
                        {
                            // Already patched / refused: not fatal.
                        }
                    }
                }
            }

            _installed = true;
            HslPerfProbeMain.WriteMethodLine(
                "TIMERS installed=" + _patchedCount + " method_threshold_ms=" +
                _thresholdMs.ToString("0.0", System.Globalization.CultureInfo.InvariantCulture));
        }
        catch (Exception e)
        {
            _broken = true;
            try { HslPerfProbeMain.WriteMethodLine("TIMERS failed: " + e.GetType().Name + ": " + e.Message); } catch { }
        }
    }

    /// <summary>Top-N methods by aggregate time this frame ("name=ms,..."); empty when idle.</summary>
    internal static string TakeFrameSummary(int p_top)
    {
        if (!_installed || _broken)
        {
            return string.Empty;
        }

        lock (FrameLock)
        {
            if (FrameMs.Count == 0)
            {
                return string.Empty;
            }

            var list = new System.Collections.Generic.List<System.Collections.Generic.KeyValuePair<string, double>>(FrameMs);
            FrameMs.Clear();
            list.Sort((a, b) => b.Value.CompareTo(a.Value));

            StringBuilder sb = new StringBuilder(192);
            int n = System.Math.Min(p_top, list.Count);
            for (int i = 0; i < n; i++)
            {
                if (list[i].Value < 0.5)
                {
                    break;
                }
                if (sb.Length != 0)
                {
                    sb.Append(',');
                }
                sb.Append(list[i].Key);
                sb.Append('=');
                sb.Append(list[i].Value.ToString("0.0", System.Globalization.CultureInfo.InvariantCulture));
            }
            return sb.ToString();
        }
    }

    /// <summary>Runs before the patched method; `__state` carries the start tick to the postfix.</summary>
    public static void Prefix(out long __state)
    {
        __state = Stopwatch.GetTimestamp();
    }

    /// <summary>Runs after the patched method and reports anything over the threshold.</summary>
    public static void Postfix(MethodBase __originalMethod, long __state)
    {
        if (!_installed || _broken)
        {
            return;
        }

        long calls = System.Threading.Interlocked.Increment(ref _callCount);
        long now = Stopwatch.GetTimestamp();
        double ms = (now - __state) * HslPerfProbeMain.MsPerTickF;

        string key = __originalMethod.DeclaringType != null
            ? __originalMethod.DeclaringType!.Name + "." + __originalMethod.Name
            : __originalMethod.Name;
        lock (FrameLock)
        {
            FrameMs.TryGetValue(key, out double acc);
            FrameMs[key] = acc + ms;
        }

        if (ms < _thresholdMs)
        {
            return;
        }

        System.Threading.Interlocked.Increment(ref _slowCount);
        try
        {
            string name = key;

            lock (EmitLock)
            {
                Scratch.Clear();
                Scratch.Append("METHOD f=");
                Scratch.Append(HslPerfProbeMain.CurrentFrameI64);
                Scratch.Append(" t_ms=");
                Scratch.Append((now - HslPerfProbeMain.StartTsI64) * HslPerfProbeMain.MsPerTickF);
                Scratch.Append(" ms=");
                Scratch.Append(ms);
                Scratch.Append(" calls=");
                Scratch.Append(calls);
                Scratch.Append(" thr=0x");
                Scratch.Append(System.Environment.CurrentManagedThreadId.ToString("x"));
                Scratch.Append(' ');
                Scratch.Append(name);
                Scratch.Append('\n');
                HslPerfProbeMain.WriteMethodRaw(Scratch);
            }
        }
        catch
        {
            _broken = true;
        }
    }
}
