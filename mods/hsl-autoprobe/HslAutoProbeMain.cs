// HslAutoProbe -- unattended reproduction harness for first-use hitches.
//
// WHY
// ---
// Every remaining hitch class needs something to *happen* first: a particle
// material that has never been compiled, a screen that has never been
// instantiated, a canvas pipeline for a new vertex/lcd combination. Those events
// only occur while somebody plays, which makes them expensive to reproduce and
// impossible to bisect.
//
// WHAT IT DOES
// ------------
// After a settle time it walks two scene trees:
//
//   res://scenes/screens/**   -- instantiated only (never added: each one owns the
//                                whole UI and would fight the live menu)
//   res://scenes/vfx/**       -- instantiated, added under a throwaway Node2D,
//                                held for `hold` frames, then freed
//
// Each step is timed with Stopwatch (OS monotonic clock, so stalls outside the
// engine loop are included) and written as one AUTO line carrying the engine
// frame number, so it can be lined up against the engine-side
// user://hsl_perf.log SPIKE entries (same frame counter).
//
// It repeats `cycles` times: cycle 1 is cold (pipeline creation), later cycles
// verify a fix does not regress. No Harmony, no input synthesis, no gameplay
// state touched.
//
// CONFIG  user://hsl_autoprobe.on
//   cycles=3          full passes
//   gap_ms=4000       pause between passes
//   hold=3            frames a VFX node stays in the tree
//   start_frame=240   frames to wait before the first pass
//   quit=1            Tree.Quit() when finished (for scripted runs)
//   max_ms=100        a step slower than this counts as `over_max`
//   The mod is armed only when that file exists (or HSL_AUTOPROBE=1), so a normal
//   launch is never perturbed.
//
// OUTPUT  user://hsl_autoprobe.log
//   AUTO c=1 i=3/62 f=12345 kind=vfx path=res://.. load=.. inst=.. add=.. free=..
//        dt_before=.. dt_step=..
//   AUTO-CYCLE c=1 kind=vfx steps=62 total=..ms over_max=.. worst=<path>:<ms>
//   AUTO-DONE cycles=3 frames=..
//
// SAFETY
// ------
// Every step is wrapped: a throwing scene is logged and skipped, the harness
// never propagates an exception into the game loop, and it disarms itself.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using Godot;
using MegaCrit.Sts2.Core.Logging;
using MegaCrit.Sts2.Core.Modding;

namespace HslAutoProbe;

[ModInitializer("Initialize")]
public static class HslAutoProbeMain
{
    public const string ModId = "HslAutoProbe";

    private const string ConfigPath = "user://hsl_autoprobe.on";
    private const string LogPath = "user://hsl_autoprobe.log";
    private const string TracerGatePath = "user://hsl_perf.on";

    private static readonly List<string> Screens = new();
    private static readonly List<string> Vfx = new();

    private static SceneTree? _tree;
    private static FileAccess? _log;
    private static bool _armed;

    private enum Phase { Warmup, Screens, Vfx, Gap, Done }

    private enum Wait { None, Step, Gap }

    // config
    private static int _cycles = 3;
    private static int _gapMs = 4000;
    private static int _hold = 3;
    private static int _startFrame = 240;
    private static bool _addToTree;
    private static bool _quitWhenDone;
    private static double _maxMs = 100.0;

    // state
    private static Phase _phase = Phase.Warmup;
    private static Wait _wait;
    private static int _waitFrames;
    private static int _frame;
    private static long _lastTs;
    private static int _index;
    private static int _cycle = 1;

    private static Node2D? _holder;
    private static Node? _live;

    // per-step
    private static string _curPath = string.Empty;
    private static string _curKind = string.Empty;
    private static double _loadMs, _instMs, _addMs, _freeMs;
    private static double _dtBefore, _dtStep, _frameDt;
    private static int _steps, _slowSteps, _fails;
    private static double _worstMs, _cycleTotalMs;
    private static string _worstPath = string.Empty;

    public static void Initialize()
    {
        try
        {
            if (!IsEnabled())
            {
                Log.Info($"[{ModId}] idle ({ConfigPath} or HSL_AUTOPROBE=1 required)");
                return;
            }

            _tree = Engine.GetMainLoop() as SceneTree;
            if (_tree == null)
            {
                Log.Warn($"[{ModId}] no SceneTree at init; disabled");
                return;
            }

            LoadConfig();
            _log = FileAccess.Open(LogPath, FileAccess.ModeFlags.Write);
            Write("# hsl_autoprobe start " + DateTime.UtcNow.ToString("s", CultureInfo.InvariantCulture));
            Write($"# cycles={_cycles} gap_ms={_gapMs} hold={_hold} add={(_addToTree ? 1 : 0)} start_frame={_startFrame} max_ms={_maxMs:0}");

            // The engine tracer must be on for the run: its SPIKE lines carry the
            // same frame numbers as our AUTO lines, which is what lets a slow step
            // be attributed to a section instead of guessed at.
            if (!FileAccess.FileExists(TracerGatePath))
            {
                FileAccess? gate = FileAccess.Open(TracerGatePath, FileAccess.ModeFlags.Write);
                gate?.StoreString("20");
                gate?.Flush();
                gate?.Close();
            }

            _lastTs = Stopwatch.GetTimestamp();
            _armed = true;
            _tree.ProcessFrame += OnProcessFrame;
            Log.Info($"[{ModId}] armed: cycles={_cycles} gap_ms={_gapMs} hold={_hold} start_frame={_startFrame}");
        }
        catch (Exception e)
        {
            Log.Warn($"[{ModId}] init failed: {e.Message}");
            _armed = false;
        }
    }

    private static bool IsEnabled()
    {
        if (FileAccess.FileExists(ConfigPath))
        {
            return true;
        }
        string v = OS.GetEnvironment("HSL_AUTOPROBE");
        return v == "1" || v == "true";
    }

    private static void LoadConfig()
    {
        if (!FileAccess.FileExists(ConfigPath))
        {
            return;
        }
        FileAccess? f = FileAccess.Open(ConfigPath, FileAccess.ModeFlags.Read);
        if (f == null)
        {
            return;
        }
        string text = f.GetAsText();
        f.Close();
        foreach (string raw in text.Split('\n'))
        {
            string line = raw.Trim();
            int eq = line.IndexOf('=');
            if (eq <= 0)
            {
                continue;
            }
            string k = line[..eq].Trim().ToLowerInvariant();
            string v = line[(eq + 1)..].Trim();
            switch (k)
            {
                case "cycles": _cycles = Clamp(v, _cycles, 1, 999); break;
                case "gap_ms": _gapMs = Clamp(v, _gapMs, 0, 600000); break;
                case "hold": _hold = Clamp(v, _hold, 1, 600); break;
                case "start_frame": _startFrame = Clamp(v, _startFrame, 0, 100000); break;
                case "quit": _quitWhenDone = v == "1" || v.Equals("true", StringComparison.OrdinalIgnoreCase); break;
                case "add": _addToTree = v == "1" || v.Equals("true", StringComparison.OrdinalIgnoreCase); break;
                case "max_ms": _maxMs = double.TryParse(v, NumberStyles.Float, CultureInfo.InvariantCulture, out double d) ? d : _maxMs; break;
            }
        }
    }

    private static int Clamp(string v, int fallback, int lo, int hi)
    {
        return int.TryParse(v, NumberStyles.Integer, CultureInfo.InvariantCulture, out int n) ? Math.Clamp(n, lo, hi) : fallback;
    }

    /// <summary>Wall-clock ms since the previous call (monotonic, includes time outside the loop).</summary>
    private static double TickMs()
    {
        long now = Stopwatch.GetTimestamp();
        double ms = (now - _lastTs) * 1000.0 / Stopwatch.Frequency;
        _lastTs = now;
        return ms;
    }

    private static double Elapsed(long sinceTs)
    {
        return (Stopwatch.GetTimestamp() - sinceTs) * 1000.0 / Stopwatch.Frequency;
    }

    private static void OnProcessFrame()
    {
        if (!_armed)
        {
            return;
        }
        try
        {
            _frame++;
            double dt = TickMs();
            _frameDt = dt;
            _dtStep = Math.Max(_dtStep, dt);

            if (_wait != Wait.None)
            {
                if (--_waitFrames > 0)
                {
                    return;
                }
                Wait done = _wait;
                _wait = Wait.None;
                if (done == Wait.Step)
                {
                    FinishStep();
                }
                else
                {
                    BeginCycle();
                }
                return;
            }

            switch (_phase)
            {
                case Phase.Warmup:
                    if (_frame < _startFrame || _tree?.CurrentScene == null)
                    {
                        return;
                    }
                    CollectScenes("res://scenes/screens", Screens);
                    CollectScenes("res://scenes/vfx", Vfx);
                    Write($"# collected screens={Screens.Count} vfx={Vfx.Count} at f={_frame}");
                    Log.Info($"[{ModId}] collected screens={Screens.Count} vfx={Vfx.Count}");
                    _index = 0;
                    _phase = Phase.Screens;
                    return;

                case Phase.Screens:
                case Phase.Vfx:
                    RunOne();
                    return;

                case Phase.Gap:
                    BeginCycle();
                    return;

                case Phase.Done:
                    return;
            }
        }
        catch (Exception e)
        {
            _fails++;
            Write($"# STEP-FAIL f={_frame} n={_fails} {e.GetType().Name}: {e.Message}");
            _live = null;
            if (_fails > 25)
            {
                Log.Warn($"[{ModId}] disarmed after {_fails} failures: {e.Message}");
                Disarm();
                return;
            }
            _wait = Wait.Step;
            _waitFrames = 1;
            _index++;
        }
    }

    private static void BeginCycle()
    {
        if (_cycle >= _cycles)
        {
            Write($"AUTO-DONE cycles={_cycle} frames={_frame}");
            Log.Info($"[{ModId}] done after {_cycle} cycles, {_frame} frames");
            if (_quitWhenDone)
            {
                _tree?.Quit();
            }
            _phase = Phase.Done;
            Disarm();
            return;
        }
        _cycle++;
        _index = 0;
        _phase = Phase.Screens;
    }

    private static void RunOne()
    {
        bool screens = _phase == Phase.Screens;
        List<string> list = screens ? Screens : Vfx;

        if (_index >= list.Count)
        {
            Write($"AUTO-CYCLE c={_cycle} kind={(screens ? "screen" : "vfx")} steps={_steps} " +
                  $"total={F(_cycleTotalMs)}ms over_max={_slowSteps} worst={_worstPath}:{F(_worstMs)}ms");
            _steps = 0;
            _slowSteps = 0;
            _cycleTotalMs = 0;
            _worstMs = 0;
            _worstPath = string.Empty;
            _index = 0;

            if (screens)
            {
                _phase = Phase.Vfx;
            }
            else
            {
                _phase = Phase.Gap;
                _wait = Wait.Gap;
                _waitFrames = Math.Max(1, _gapMs / 16);
            }
            return;
        }

        _curPath = list[_index];
        _curKind = screens ? "screen" : "vfx";
        _dtBefore = _frameDt;
        _dtStep = 0;
        _loadMs = _instMs = _addMs = _freeMs = 0;
        _index++;

        long t0 = Stopwatch.GetTimestamp();
        try
        {
            PackedScene? packed = ResourceLoader.Load<PackedScene>(_curPath);
            _loadMs = Elapsed(t0);
            if (packed == null)
            {
                Write($"AUTO c={_cycle} i={_index}/{list.Count} f={_frame} kind={_curKind} path={_curPath} load=FAIL");
                _wait = Wait.Step;
                _waitFrames = 1;
                return;
            }

            t0 = Stopwatch.GetTimestamp();
            Node? node = packed.Instantiate();
            _instMs = Elapsed(t0);

            if (!screens && node != null && _addToTree)
            {
                t0 = Stopwatch.GetTimestamp();
                Holder().AddChild(node);
                _addMs = Elapsed(t0);
                _live = node;
                _wait = Wait.Step;
                _waitFrames = _hold;
                return;
            }

            node?.Free();
            _wait = Wait.Step;
            _waitFrames = 1;
        }
        catch (Exception e)
        {
            Write($"AUTO c={_cycle} i={_index}/{list.Count} f={_frame} kind={_curKind} path={_curPath} " +
                  $"ERROR={e.GetType().Name}:{e.Message}");
            _wait = Wait.Step;
            _waitFrames = 1;
        }
    }

    private static void FinishStep()
    {
        if (_live != null && GodotObject.IsInstanceValid(_live))
        {
            Node dying = _live;
            _live = null;
            long t0 = Stopwatch.GetTimestamp();
            dying.GetParent()?.RemoveChild(dying);
            dying.Free();
            _freeMs = Elapsed(t0);
        }
        _live = null;

        double step = _loadMs + _instMs + _addMs;
        _steps++;
        _cycleTotalMs += step;
        if (step > _maxMs)
        {
            _slowSteps++;
        }
        if (step > _worstMs)
        {
            _worstMs = step;
            _worstPath = _curPath;
        }

        Write($"AUTO c={_cycle} i={_index} f={_frame} kind={_curKind} path={_curPath} " +
              $"load={F(_loadMs)} inst={F(_instMs)} add={F(_addMs)} free={F(_freeMs)} " +
              $"dt_before={F(_dtBefore)} dt_step={F(_dtStep)}");
    }

    private static Node Holder()
    {
        if (_holder != null && GodotObject.IsInstanceValid(_holder))
        {
            return _holder;
        }
        _holder = new Node2D { Name = "HslAutoProbeHolder", Visible = false };
        Node? parent = _tree?.CurrentScene;
        if (parent == null)
        {
            parent = _tree?.Root;
        }
        if (parent == null)
        {
            return _holder;
        }
        parent.AddChild(_holder);
        return _holder;
    }

    private static void CollectScenes(string dir, List<string> outList)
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
                CollectScenes(dir + "/" + sub, outList);
            }
        }
        catch
        {
            // an unreadable directory contributes nothing
        }
    }

    private static void Disarm()
    {
        if (!_armed)
        {
            return;
        }
        _armed = false;
        if (_tree != null)
        {
            _tree.ProcessFrame -= OnProcessFrame;
        }
        if (_holder != null && GodotObject.IsInstanceValid(_holder))
        {
            _holder.QueueFree();
        }
        _holder = null;
        _live = null;
        try
        {
            _log?.Flush();
            _log?.Close();
        }
        catch
        {
            // ignore
        }
        _log = null;
    }

    private static string F(double v) => v.ToString("0.0", CultureInfo.InvariantCulture);

    private static void Write(string line)
    {
        try
        {
            _log?.StoreLine(line);
            _log?.Flush();
        }
        catch
        {
            // never let logging take the game down
        }
    }
}
