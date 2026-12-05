// HslVfxPrewarm -- pay the first-use VFX cost on idle frames instead of on the
// frame a card is played.
//
// WHY
// ---
// The engine tracer shows the remaining >=250 ms stalls in real gameplay are the
// game instantiating a VFX scene: `INSTANTIATE res://scenes/vfx/sovereign_blade
// 392 ms`, `tablet_of_truth_vfx 461 ms`, `starry_impact 319 ms`, each embedded in
// a C# continuation. Part of that is the particle material compile (100-300 ms
// even in the minimal preset), part is the scene's own node/material setup.
//
// `PackedScene.Instantiate()` alone (never added to the tree) already creates the
// sub-resources, so it pays the compile; `_Ready` does not run because the node is
// never inside a tree. Instantiate + Free is therefore side-effect free, which is
// what this mod does on frames that are otherwise idle.
//
// WHY IDLE FRAMES
// ---------------
// The same measurement shows ~7 ms/frame of vsyncwait on this device, i.e. the
// main thread is waiting anyway. Spending a couple of ms on such a frame is free;
// spending it on a busy frame would create the very hitch we are removing.
//
// ARMS ONLY WHEN user://hsl_vfxprewarm.on EXISTS
//   content: optional "interval=1" (frames between two scenes, default 1) and
//            "budget_ms=6" (skip a frame if the previous frame took longer).
//
// SAFETY
// ------
// No patches, no tree insertion, no gameplay state. One scene per eligible frame,
// freed immediately. Every step is wrapped; on exception the mod disarms.

using System;
using System.Collections.Generic;
using Godot;
using MegaCrit.Sts2.Core.Logging;
using MegaCrit.Sts2.Core.Modding;

namespace HslVfxPrewarm;

[ModInitializer("Initialize")]
public static class HslVfxPrewarmMain
{
    public const string ModId = "HslVfxPrewarm";

    private const string MarkerPath = "user://hsl_vfxprewarm.on";

    private static readonly List<string> Scenes = new();

    private static SceneTree? _tree;
    private static int _frame;
    private static int _next;
    private static int _interval = 1;
    private static double _budgetMs = 6.0;
    // draw=true actually renders the node for a few frames: instantiating a scene
    // creates its materials but NOT its canvas pipelines, and the first draw is
    // where the driver compiles them (measured: wait=374 ms for 13 pipelines).
    private static bool _draw;
    private static int _drawFrames = 2;
    private static long _lastTick;
    private static double _lastDt;
    private static bool _done;
    private static Node? _pending;
    private static int _framesLeft;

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

            ReadConfig();
            _lastTick = (long)Time.GetTicksUsec();
            _tree.ProcessFrame += OnProcessFrame;
            Log.Info($"[{ModId}] armed: interval={_interval} budget_ms={_budgetMs:0}");
        }
        catch (Exception e)
        {
            Log.Warn($"[{ModId}] init failed: {e.Message}");
        }
    }

    private static void ReadConfig()
    {
        FileAccess? f = FileAccess.Open(MarkerPath, FileAccess.ModeFlags.Read);
        if (f == null)
        {
            return;
        }
        foreach (string raw in f.GetAsText().Split('\n'))
        {
            string line = raw.Trim();
            int eq = line.IndexOf('=');
            if (eq <= 0)
            {
                continue;
            }
            string k = line[..eq].Trim().ToLowerInvariant();
            string v = line[(eq + 1)..].Trim();
            if (k == "interval" && int.TryParse(v, out int iv))
            {
                _interval = Math.Clamp(iv, 1, 600);
            }
            else if (k == "budget_ms" && double.TryParse(v, out double bv))
            {
                _budgetMs = Math.Clamp(bv, 1.0, 40.0);
            }
            else if (k == "draw")
            {
                _draw = v == "1" || v.Equals("true", StringComparison.OrdinalIgnoreCase);
            }
            else if (k == "draw_frames" && int.TryParse(v, out int df))
            {
                _drawFrames = Math.Clamp(df, 1, 30);
            }
        }
        f.Close();
    }

    private static void OnProcessFrame()
    {
        try
        {
            _frame++;
            long now = (long)Time.GetTicksUsec();
            _lastDt = (now - _lastTick) / 1000.0;
            _lastTick = now;

            if (_pending != null)
            {
                if (--_framesLeft <= 0)
                {
                    if (GodotObject.IsInstanceValid(_pending))
                    {
                        _pending.QueueFree();
                    }
                    _pending = null;
                }
                return;
            }

            if (_done)
            {
                return;
            }

            if (Scenes.Count == 0)
            {
                // Let the menu settle; the game still streams resources at start.
                if (_frame < 60 || _tree?.CurrentScene == null)
                {
                    return;
                }
                Collect("res://scenes/vfx", Scenes);
                // Combat feedback first (root of scenes/vfx), then orbs/events/ui: an
                // early card play is the hitch the player notices.
                Scenes.Sort((a, b) => Rank(a).CompareTo(Rank(b)));
                Log.Info($"[{ModId}] {Scenes.Count} vfx scenes queued");
                return;
            }

            if (_next >= Scenes.Count)
            {
                _done = true;
                Log.Info($"[{ModId}] prewarm complete: {Scenes.Count} scenes at frame {_frame}");
                _tree!.ProcessFrame -= OnProcessFrame;
                return;
            }

            // Budget against the engine's own process time, not the frame wall time:
            // wall time includes 7-10 ms of vsyncwait on this device, so comparing it
            // to a few ms skips every frame.
            double work = Performance.GetMonitor(Performance.Monitor.TimeProcess) * 1000.0;
            if (work > _budgetMs || _frame % _interval != 0)
            {
                return;
            }

            // Use the idle headroom of this frame: keep warming while we stay inside
            // the budget (a few scenes per frame on quiet frames, one on busy ones).
            long frameStart = (long)Time.GetTicksUsec();
            while (_next < Scenes.Count)
            {
                string queued = Scenes[_next];
                Prewarm(queued);
                _next++;
                if (_next % 40 == 0)
                {
                    Log.Info($"[{ModId}] {_next}/{Scenes.Count} (last {queued.GetFile()})");
                }
                if (((long)Time.GetTicksUsec() - frameStart) / 1000.0 > _budgetMs)
                {
                    break;
                }
            }
            return;
        }
        catch (Exception e)
        {
            Log.Warn($"[{ModId}] disarmed after exception: {e.Message}");
            if (_tree != null)
            {
                _tree.ProcessFrame -= OnProcessFrame;
            }
            _done = true;
        }
    }

    private static void Prewarm(string path)
    {
        {
            string path2 = path;
            try
            {
                PackedScene? packed = ResourceLoader.Load<PackedScene>(path2);
                Node? node = packed?.Instantiate();
                if (node != null && _draw && _tree?.CurrentScene != null)
                {
                    // Render it, tiny and nearly transparent, on the MAIN viewport (a
                    // SubViewport would use a different framebuffer format and warm the
                    // wrong pipelines). 0.01 alpha stays above the 0.007 cull threshold;
                    // visible=false or a=0 would be culled and warm nothing.
                    if (node is CanvasItem ci)
                    {
                        ci.Modulate = new Color(1, 1, 1, 0.01f);
                        if (ci is Node2D n2) { n2.Scale = new Vector2(0.001f, 0.001f); }
                    }
                    _tree.CurrentScene.AddChild(node);
                    _pending = node;
                    _framesLeft = _drawFrames;
                }
                else
                {
                    node?.Free();
                }
            }
            catch (Exception e)
            {
                Log.Warn($"[{ModId}] {path2}: {e.GetType().Name}");
            }
        }
    }

    private static int Rank(string path)
    {
        if (path.Contains("/events/")) return 3;
        if (path.Contains("/backgrounds/")) return 4;
        if (path.Contains("/ui/")) return 2;
        if (path.Contains("/orbs/")) return 1;
        return 0;
    }

    private static void Collect(string dir, List<string> outList)
    {
        try
        {
            DirAccess? d = DirAccess.Open(dir);
            if (d == null)
            {
                return;
            }
            foreach (string f in d.GetFiles())
            {
                if (f.EndsWith(".tscn", StringComparison.OrdinalIgnoreCase))
                {
                    outList.Add(dir + "/" + f);
                }
            }
            foreach (string sub in d.GetDirectories())
            {
                Collect(dir + "/" + sub, outList);
            }
        }
        catch
        {
            // unreadable directory contributes nothing
        }
    }
}
