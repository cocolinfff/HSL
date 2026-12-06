// HslGcTune -- remove the game's explicit blocking GC.Collect() calls.
//
// WHY
// ---
// The C# probe recorded 13 gen2 collections with 64-104 ms pauses inside a few
// minutes at a ~4 MB/s allocation rate, which is far too often for allocation-
// triggered collections. Decompiling the game found the cause: `PreloadManager`
// calls `GC.Collect()` five times (after each room / act / save prewarm). The
// zero-argument overload is a blocking, full-heap, usually compacting gen2 -- on
// this device one costs 64-104 ms on the main thread.
//
// WHAT
// ----
// A transpiler drops the `call void [System.Private.CoreLib]System.GC::Collect()`
// instruction from every `MoveNext` of `PreloadManager`'s nested compiler-
// generated state machines. `GC.Collect()` is `void` with no by-ref arguments, so
// removing the call leaves the evaluation stack consistent.
//
// Collection still happens on its own (around 4 MB/s of allocation); this only
// removes the forced full-heap pauses. Everything else about preloading is
// unchanged.
//
// ARMS ONLY WHEN user://hsl_gctune.on EXISTS (same file the launcher writes).
//
// VERIFY
// ------
// `user://hsl_perf_probe.log`: `gc2=` must stop incrementing once per room and
// `pause_frame_ms` peaks must drop below ~20 ms.

using System;
using System.Collections.Generic;
using System.Reflection;
using System.Reflection.Emit;
using Godot;
using HarmonyLib;
using MegaCrit.Sts2.Core.Logging;
using MegaCrit.Sts2.Core.Modding;

namespace HslGcTune;

[ModInitializer("Initialize")]
public static class HslGcTuneMain
{
    public const string ModId = "HslGcTune";

    private const string MarkerPath = "user://hsl_gctune.on";

    private static Harmony? _harmony;

    public static void Initialize()
    {
        try
        {
            if (!FileAccess.FileExists(MarkerPath))
            {
                Log.Info($"[{ModId}] idle (no {MarkerPath})");
                return;
            }

            _harmony = new Harmony("hsl.gctune");
            _harmony.PatchAll(typeof(HslGcTuneMain).Assembly);

            // Durable proof: hilog rotates, the file does not.
            int removed = DropPreloadCollectPatch.RemovedCount;
            using FileAccess? f = FileAccess.Open("user://hsl_gctune.log", FileAccess.ModeFlags.Write);
            f?.StoreLine($"armed: removed {removed} GC.Collect() call(s) from PreloadManager");
            Log.Info($"[{ModId}] armed: removed {removed} explicit GC.Collect() calls");
        }
        catch (Exception e)
        {
            Log.Warn($"[{ModId}] init failed: {e.Message}");
        }
    }
}

/// <summary>Drops `GC.Collect()` from PreloadManager's state machines.</summary>
[HarmonyPatch]
internal static class DropPreloadCollectPatch
{
    private static readonly MethodInfo CollectMethod =
        AccessTools.Method(typeof(GC), nameof(GC.Collect), Type.EmptyTypes)!;

    public static int RemovedCount => _removed;

    private static int _removed;

    private static IEnumerable<MethodBase> TargetMethods()
    {
        Type? pm = AccessTools.TypeByName("MegaCrit.Sts2.Core.Assets.PreloadManager");
        if (pm == null)
        {
            Log.Warn("[HslGcTune] PreloadManager not found; nothing patched");
            yield break;
        }
        foreach (Type nested in pm.GetNestedTypes(BindingFlags.Public | BindingFlags.NonPublic))
        {
            MethodInfo? moveNext = AccessTools.Method(nested, "MoveNext");
            if (moveNext != null)
            {
                yield return moveNext;
            }
        }
    }

    private static IEnumerable<CodeInstruction> Transpiler(IEnumerable<CodeInstruction> instructions)
    {
        foreach (CodeInstruction ci in instructions)
        {
            if (ci.opcode == OpCodes.Call && Equals(ci.operand, CollectMethod))
            {
                _removed++;
                continue;
            }
            yield return ci;
        }
    }
}
