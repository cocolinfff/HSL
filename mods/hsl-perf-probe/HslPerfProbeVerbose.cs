// HslPerfProbeVerbose -- pinpoint the 1.2 s card-play stall.
//
// FINDING SO FAR
// --------------
// `scriptframe` (my engine-side section around ScriptServer::frame()) peaks at
// 1.4-1.8 s while the player is playing cards, and that section is:
//
//   CSharpLanguage::frame()  ->  ScriptManagerBridge_FrameCallback()
//                            ->  Dispatcher.DefaultGodotTaskScheduler.Activate()
//
// i.e. it pumps **C# await continuations** on the main thread. Game work that
// runs there is invisible to process/draw instrumentation.
//
// `VfxCmd.PlayVfx` is synchronous and does
//   PreloadManager.Cache.GetScene(path).Instantiate<Node2D>(...)
// and measured 1229 ms, so the next question is: is that a *load* (cache miss,
// ResourceLoader.Load) or the *instantiate* itself? ResourceLoader.Load is
// already timed by HslPerfProbeTimers; this file adds the other two.
//
// Diagnostic only, never ships.

using System;
using System.Diagnostics;
using System.Reflection;
using System.Text;
using HarmonyLib;
using Godot;

namespace HslPerfProbe;

internal static class HslPerfProbeVerbose
{
    private const double InstantiateThresholdMs = 2.0;
    private const double PumpThresholdMs = 3.0;

    private static Harmony? _harmony;
    private static bool _installed;
    private static bool _broken;
    private static readonly object EmitLock = new object();
    private static readonly StringBuilder Sb = new StringBuilder(192);

    internal static void Install()
    {
        if (_installed || _broken)
        {
            return;
        }

        try
        {
            _harmony = new Harmony("hsl.perf.probe.verbose");

            Patch("Godot.PackedScene", "Instantiate",
                nameof(Pre), nameof(PostInstantiate));
            // NOT patched: ScriptManagerBridge.FrameCallback is called from
            // native code through a cached [UnmanagedCallersOnly] pointer.
            // Harmony-patching it aborts the runtime (SIGABRT on HSL_GameThread,
            // musl abort) -- do not re-enable. The pump time is already visible
            // as the engine tracer's `scriptframe` section.

            _installed = true;
            HslPerfProbeMain.WriteMethodLine("VERBOSE installed (Instantiate, FrameCallback)");
        }
        catch (Exception e)
        {
            _broken = true;
            try { HslPerfProbeMain.WriteMethodLine("VERBOSE failed: " + e.GetType().Name + ": " + e.Message); } catch { }
        }
    }

    private static void Patch(string typeName, string methodName, string prefixName, string postfixName)
    {
        Type? type = AccessTools.TypeByName(typeName);
        if (type == null || _harmony == null)
        {
            HslPerfProbeMain.WriteMethodLine("VERBOSE missing type " + typeName);
            return;
        }

        MethodInfo prefix = typeof(HslPerfProbeVerbose).GetMethod(prefixName, BindingFlags.Public | BindingFlags.Static)!;
        MethodInfo postfix = typeof(HslPerfProbeVerbose).GetMethod(postfixName, BindingFlags.Public | BindingFlags.Static)!;

        MethodInfo[] methods = type.GetMethods(BindingFlags.Public | BindingFlags.NonPublic |
                                               BindingFlags.Instance | BindingFlags.Static |
                                               BindingFlags.DeclaredOnly);
        int patched = 0;
        for (int i = 0; i < methods.Length; i++)
        {
            MethodInfo mi = methods[i];
            if (mi.Name != methodName || mi.IsAbstract || mi.IsGenericMethodDefinition || mi.GetMethodBody() == null)
            {
                continue;
            }
            try
            {
                _harmony.Patch(mi, prefix: new HarmonyMethod(prefix), postfix: new HarmonyMethod(postfix));
                patched++;
            }
            catch
            {
                // already patched / refused
            }
        }
        HslPerfProbeMain.WriteMethodLine("VERBOSE " + typeName + "." + methodName + " patched=" + patched);
    }

    public static void Pre(out long __state)
    {
        __state = Stopwatch.GetTimestamp();
    }

    /// <summary>PackedScene.Instantiate: how long to build the node tree from a loaded scene.</summary>
    public static void PostInstantiate(PackedScene __instance, long __state)
    {
        if (!_installed || _broken)
        {
            return;
        }

        double ms = (Stopwatch.GetTimestamp() - __state) * HslPerfProbeMain.MsPerTickF;
        if (ms < InstantiateThresholdMs)
        {
            return;
        }

        string path = string.Empty;
        try { path = __instance?.ResourcePath ?? string.Empty; } catch { }
        Emit("INSTANTIATE", path, ms);
    }

    /// <summary>GodotTaskScheduler pump: total managed continuation time per frame.</summary>
    public static void PostPump(long __state)
    {
        if (!_installed || _broken)
        {
            return;
        }

        double ms = (Stopwatch.GetTimestamp() - __state) * HslPerfProbeMain.MsPerTickF;
        if (ms < PumpThresholdMs)
        {
            return;
        }

        Emit("PUMP", "await-continuations", ms);
    }

    private static bool _benchDone;

    /// <summary>
    /// One-shot: instantiate the same VFX scene twice and compare. If run 2 is
    /// cheap, the 20-40 ms is one-time shader/pipeline work inside the material
    /// sub-resources; if both are expensive, it is per-instantiate cost.
    /// Runs off-tree (no AddChild) so no gameplay state is touched.
    /// </summary>
    internal static void MaybeRunInstantiateBench()
    {
        if (_benchDone || !_installed || _broken)
        {
            return;
        }
        _benchDone = true;

        string[] paths =
        {
            "res://scenes/vfx/vfx_attack_blunt.tscn",
            "res://scenes/vfx/vfx_big_slash_impact.tscn",
            "res://scenes/vfx/hit_spark_vfx.tscn",
        };

        for (int i = 0; i < paths.Length; i++)
        {
            try
            {
                // Split load vs instantiate: the 1.2 s could be the resource load
                // (PCK read + parse + sub-resource construction) rather than the
                // node tree build, and the fix differs completely.
                long t0 = Stopwatch.GetTimestamp();
                Resource? res = ResourceLoader.Load(paths[i], "", ResourceLoader.CacheMode.Reuse);
                double loadMs = (Stopwatch.GetTimestamp() - t0) * HslPerfProbeMain.MsPerTickF;

                PackedScene? ps = res as PackedScene;
                if (ps == null)
                {
                    Emit("BENCH", "missing " + paths[i], 0);
                    continue;
                }

                double run1 = InstantiateOnce(ps);
                double run2 = InstantiateOnce(ps);
                Emit("BENCH", paths[i] + " load=" + loadMs.ToString("0.00") +
                    "ms run1=" + run1.ToString("0.00") + "ms run2=" + run2.ToString("0.00") + "ms", 0);
            }
            catch (Exception e)
            {
                Emit("BENCH", "failed " + paths[i] + ": " + e.GetType().Name, 0);
            }
        }

        // Is a bare ParticleProcessMaterial expensive? These scenes carry 2-3 of
        // them, and every distinct feature tuple builds its own particles shader.
        try
        {
            long t0 = Stopwatch.GetTimestamp();
            ParticleProcessMaterial m1 = new ParticleProcessMaterial();
            double newMs = (Stopwatch.GetTimestamp() - t0) * HslPerfProbeMain.MsPerTickF;

            t0 = Stopwatch.GetTimestamp();
            m1.EmissionShape = ParticleProcessMaterial.EmissionShapeEnum.Sphere;
            m1.Spread = 45.0f;
            double setMs = (Stopwatch.GetTimestamp() - t0) * HslPerfProbeMain.MsPerTickF;

            t0 = Stopwatch.GetTimestamp();
            ParticleProcessMaterial m2 = new ParticleProcessMaterial();
            double new2Ms = (Stopwatch.GetTimestamp() - t0) * HslPerfProbeMain.MsPerTickF;

            Emit("MAT", "new=" + newMs.ToString("0.00") + "ms set=" + setMs.ToString("0.00") +
                "ms new2=" + new2Ms.ToString("0.00") + "ms", 0);
            m1.Dispose();
            m2.Dispose();
        }
        catch (Exception e)
        {
            Emit("MAT", "failed: " + e.GetType().Name, 0);
        }
    }

    private static double InstantiateOnce(PackedScene ps)
    {
        long t0 = Stopwatch.GetTimestamp();
        Node n = ps.Instantiate(PackedScene.GenEditState.Disabled);
        double ms = (Stopwatch.GetTimestamp() - t0) * HslPerfProbeMain.MsPerTickF;
        n.Free();
        return ms;
    }

    private static void Emit(string tag, string detail, double ms)
    {
        try
        {
            lock (EmitLock)
            {
                Sb.Clear();
                Sb.Append(tag);
                Sb.Append(" f=");
                Sb.Append(HslPerfProbeMain.CurrentFrameI64);
                Sb.Append(" t_ms=");
                Sb.Append((Stopwatch.GetTimestamp() - HslPerfProbeMain.StartTsI64) * HslPerfProbeMain.MsPerTickF);
                Sb.Append(" ms=");
                Sb.Append(ms);
                if (detail.Length != 0)
                {
                    Sb.Append(' ');
                    Sb.Append(detail);
                }
                Sb.Append('\n');
                HslPerfProbeMain.WriteMethodRaw(Sb);
            }
        }
        catch
        {
            _broken = true;
        }
    }
}
