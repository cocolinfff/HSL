// HslAutoSlay -- unattended, real-gameplay test driver.
//
// WHY
// ---
// The scene sweep (HslAutoProbe) proves which *scenes* are expensive to build,
// but it never plays a card: `process_material` is assigned by the combat code,
// and only a real fight exercises the combinations a player actually hits. The
// shipped game has a full auto-play bot (`MegaCrit.Sts2.Core.AutoSlay.AutoSlayer`,
// the one behind the `--autoslay` command line) that plays maps, combats, shops
// and rewards by itself.
//
// Its command-line entry is gated by `NGame.IsReleaseGame()`, which is hardcoded
// to `return true` in the shipped build, so the arg can never take effect. Calling
// `AutoSlayer.Start()` directly from a mod needs no patch and no arguments.
//
// ARMS ONLY WHEN user://hsl_autoslay.on EXISTS
//   content: optional seed, e.g. "HSL1234" (empty -> random seed)
//
// OUTPUT
//   log lines through MegaCrit's Log (visible in stderr.log / hilog)
//   user://hsl_autoslay.log           (AutoSlayer's own log file)
//   user://hsl_perf.log               (engine tracer, as usual)
//
// SAFETY
// ------
// Nothing is patched. AutoSlayer is the game's own code path; this mod only
// starts it after the main menu is up. Absent the marker file it does nothing.

using System;
using Godot;
using MegaCrit.Sts2.Core.AutoSlay;
using MegaCrit.Sts2.Core.Logging;
using MegaCrit.Sts2.Core.Modding;

namespace HslAutoSlay;

[ModInitializer("Initialize")]
public static class HslAutoSlayMain
{
    public const string ModId = "HslAutoSlay";

    private const string MarkerPath = "user://hsl_autoslay.on";
    private const string SlayLogPath = "user://hsl_autoslay.log";

    /// <summary>Frames to let the main menu settle before the bot takes over.</summary>
    private const int StartupFrames = 240;

    private static SceneTree? _tree;
    private static int _frames;
    private static bool _started;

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
            Log.Info($"[{ModId}] armed: AutoSlayer starts after the main menu settles");
        }
        catch (Exception e)
        {
            Log.Warn($"[{ModId}] init failed: {e.Message}");
        }
    }

    private static void OnProcessFrame()
    {
        if (_started || _tree == null)
        {
            return;
        }

        try
        {
            if (++_frames < StartupFrames || _tree.CurrentScene == null)
            {
                return;
            }

            string seed = string.Empty;
            FileAccess? f = FileAccess.Open(MarkerPath, FileAccess.ModeFlags.Read);
            if (f != null)
            {
                seed = f.GetAsText().StripEdges();
                f.Close();
            }

            _started = true;
            _tree.ProcessFrame -= OnProcessFrame;

            Log.Info($"[{ModId}] starting AutoSlayer (seed='{(seed.Length > 0 ? seed : "random")}')");
            // AutoSlayer's logFile goes through System.IO, which cannot resolve
            // user:// paths; its own logging already lands in stderr.log.
            new AutoSlayer().Start(seed, null, null, false);
        }
        catch (Exception e)
        {
            Log.Warn($"[{ModId}] disabled after exception: {e.Message}");
            _started = true;
            if (_tree != null)
            {
                _tree.ProcessFrame -= OnProcessFrame;
            }
        }
    }
}
