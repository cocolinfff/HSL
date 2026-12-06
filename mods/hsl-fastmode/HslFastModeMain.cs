// HslFastMode -- keep FastModeType.Instant alive in a release build.
//
// WHY THIS EXISTS
// ---------------
// StS2 ships three fast-mode values (None/Normal/Fast/Instant) but a release
// build throws Instant away at startup:
//
//     if (!OS.HasFeature("editor") && PrefsSave.FastMode == FastModeType.Instant)
//         PrefsSave.FastMode = FastModeType.Fast;        // NGame.Init, NGame.cs:461
//
// The settings UI cannot select it either (NFastModeTickbox only writes
// Normal/Fast). Instant is the "super speed" mode: NCreature skips intent
// animations entirely and death delays stop waiting on IDeathDelayer tweens
// (NCreature.cs:487, :906), so short of that the game never runs it.
//
// What this mod does is put the value back *after* that downgrade, from the
// first processed frame, and only when the launcher asked for it:
//
//     user://hsl_fast_instant.on   (written by the HSL launcher)
//
// No Harmony, no method patching: the save object is a plain property.
//
// SAFETY
// ------
// Observes only. If the marker file is absent nothing happens. Any exception
// disarms the mod and leaves the game on its own Fast/Normal setting.

using System;
using Godot;
using MegaCrit.Sts2.Core.Logging;
using MegaCrit.Sts2.Core.Modding;
using MegaCrit.Sts2.Core.Saves;
using MegaCrit.Sts2.Core.Settings;

namespace HslFastMode;

[ModInitializer("Initialize")]
public static class HslFastModeMain
{
    public const string ModId = "HslFastMode";

    private const string MarkerPath = "user://hsl_fast_instant.on";

    private static SceneTree? _tree;
    private static int _frames;

    public static void Initialize()
    {
        try
        {
            if (!FileAccess.FileExists(MarkerPath))
            {
                Log.Info($"[{ModId}] idle (no {MarkerPath})");
                return;
            }

            _tree = Engine.GetMainLoop() as SceneTree;
            if (_tree == null)
            {
                Log.Warn($"[{ModId}] no SceneTree at init; disabled");
                return;
            }

            _tree.ProcessFrame += OnProcessFrame;
            Log.Info($"[{ModId}] armed: will restore FastModeType.Instant after game init");
        }
        catch (Exception e)
        {
            Log.Warn($"[{ModId}] init failed: {e.Message}");
        }
    }

    private static void OnProcessFrame()
    {
        // NGame.Init is async and finishes on an early frame; a handful of frames
        // of slack avoids racing its own write.
        if (++_frames < 5)
        {
            return;
        }

        try
        {
            SaveManager? saves = SaveManager.Instance;
            if (saves?.PrefsSave == null)
            {
                return;
            }

            if (saves.PrefsSave.FastMode != FastModeType.Instant)
            {
                saves.PrefsSave.FastMode = FastModeType.Instant;
                Log.Info($"[{ModId}] FastMode restored to Instant");
            }

            Disarm();
        }
        catch (Exception e)
        {
            Log.Warn($"[{ModId}] disabled after exception: {e.Message}");
            Disarm();
        }
    }

    private static void Disarm()
    {
        if (_tree != null)
        {
            _tree.ProcessFrame -= OnProcessFrame;
        }
        _tree = null;
    }
}
