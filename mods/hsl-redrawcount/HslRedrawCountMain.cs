// HslRedrawCount -- measurement only, no behaviour change.
//
// WHY
// ---
// The engine tracer's MQTOP report names the hot deferred call per window:
//   MQTOP 1093.8ms n=74321 SpineMesh2D::
// i.e. ~124 redraw messages per frame on Spine meshes alone, 1.8 ms/frame of
// message-queue flushing. Before changing anything, find out where those calls
// come from: the game's managed code (a mod can coalesce them) or the native
// Spine GDExtension (must be fixed in the engine).
//
// WHAT
// ----
// Harmony prefix on Godot.CanvasItem.QueueRedraw(): increments a counter and
// lets the call through unchanged. Every 600 frames it appends one line with the
// per-frame distribution, split by whether the node's class name contains
// "Spine".
//
// ARMS ONLY WHEN user://hsl_redrawcount.on EXISTS. Output: user://hsl_redrawcount.log

using System;
using System.Collections.Generic;
using System.Globalization;
using Godot;
using HarmonyLib;
using MegaCrit.Sts2.Core.Logging;
using MegaCrit.Sts2.Core.Modding;

namespace HslRedrawCount;

[ModInitializer("Initialize")]
public static class HslRedrawCountMain
{
    public const string ModId = "HslRedrawCount";
    private const string MarkerPath = "user://hsl_redrawcount.on";
    private const string LogPath = "user://hsl_redrawcount.log";
    private const int WindowFrames = 600;

    private static bool _armed;
    private static Harmony? _harmony;
    private static FileAccess? _log;

    private static ulong _frame;
    private static int _frameAll;
    private static int _frameSpine;
    private static int _lastAll;
    private static int _lastSpine;
    private static long _sumAll;
    private static long _sumSpine;
    private static int _maxAll;
    private static bool _firstSeen;
    private static long _calls;

    public static void Initialize()
    {
        try
        {
            if (!FileAccess.FileExists(MarkerPath))
            {
                Log.Info($"[{ModId}] idle (no {MarkerPath})");
                return;
            }
            _log = FileAccess.Open(LogPath, FileAccess.ModeFlags.Write);
            _frame = Engine.GetProcessFrames();
            _harmony = new Harmony("hsl.redrawcount");
            _harmony.PatchAll(typeof(HslRedrawCountMain).Assembly);
            _armed = true;
            Line($"# {ModId} armed, counting CanvasItem.QueueRedraw() calls");
            Log.Info($"[{ModId}] armed");
        }
        catch (Exception e)
        {
            Log.Warn($"[{ModId}] init failed: {e.Message}");
            _armed = false;
        }
    }

    /// <summary>Prefix: count and let the original run.</summary>
    public static void CountPrefix(CanvasItem __instance)
    {
        if (!_armed)
        {
            return;
        }
        ulong now = Engine.GetProcessFrames();
        if (now != _frame)
        {
            Flush();
            _frame = now;
        }
        _calls++;
        if (!_firstSeen)
        {
            _firstSeen = true;
            Line("# first QueueRedraw() intercepted from managed code");
        }
        _frameAll++;
        if (IsSpine(__instance))
        {
            _frameSpine++;
        }
    }

    private static bool IsSpine(CanvasItem item)
    {
        try
        {
            return item.GetClass().ToString().Contains("Spine", StringComparison.Ordinal);
        }
        catch
        {
            return false;
        }
    }

    private static void Flush()
    {
        _sumAll += _frameAll;
        _sumSpine += _frameSpine;
        if (_frameAll > _maxAll)
        {
            _maxAll = _frameAll;
        }
        _lastAll = _frameAll;
        _lastSpine = _frameSpine;
        _frameAll = 0;
        _frameSpine = 0;

        // Log every 600 frames, and also every 20000 intercepted calls so a
        // silent patch failure is distinguishable from "the game never calls it".
        if (_frame % WindowFrames != 0 && _calls < 20000)
        {
            return;
        }
        if (_calls >= 20000)
        {
            _calls = 0;
        }
        double perFrame = _sumAll / (double)WindowFrames;
        double spinePerFrame = _sumSpine / (double)WindowFrames;
        Line($"WINDOW f={_frame} total={_sumAll} ({perFrame:0.0}/frame) " +
             $"spine={_sumSpine} ({spinePerFrame:0.0}/frame) max={_maxAll}/frame " +
             $"last={_lastAll}/{_lastSpine}");
        _sumAll = 0;
        _sumSpine = 0;
        _maxAll = 0;
    }

    private static void Line(string text)
    {
        _log?.StoreLine(text);
        _log?.Flush();
    }
}

[HarmonyPatch(typeof(CanvasItem), nameof(CanvasItem.QueueRedraw))]
internal static class QueueRedrawPatch
{
    private static void Prefix(CanvasItem __instance) => HslRedrawCountMain.CountPrefix(__instance);
}
