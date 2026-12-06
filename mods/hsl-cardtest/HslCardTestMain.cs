// HslCardTest -- play specific cards on demand, to reproduce "first time I play
// this card" hitches without waiting for a natural draw.
//
// WHY
// ---
// The auto-play harness only plays whatever it happens to draw, so a hitch tied to
// one card (e.g. the first SOVEREIGN_BLADE or BIG_BANG of a session) is hard to
// hit. This mod puts the named cards into the hand during combat and plays them
// through the same path the UI uses (`CardCmd.AutoPlay`), then logs the frame
// number and the time each step took, so it lines up with the engine tracer.
//
// ARMS ONLY WHEN user://hsl_cardtest.on EXISTS
//   content: comma/space separated card ids, e.g.
//       SOVEREIGN_BLADE,BIG_BANG
//   optional lines: "repeat=2" (play each card N times), "gap=30" (frames between plays)
//
// SAFETY
// ------
// Diagnostic only, and only during an ongoing combat. Cards are added to the hand
// and auto-played, which is exactly what a player does; no other state is touched.
// Every step is wrapped and logged; on exception the run stops.

using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using Godot;
using MegaCrit.Sts2.Core.Combat;
using MegaCrit.Sts2.Core.Commands;
using MegaCrit.Sts2.Core.Context;
using MegaCrit.Sts2.Core.DevConsole;
using MegaCrit.Sts2.Core.Entities.Cards;
using MegaCrit.Sts2.Core.Entities.Players;
using MegaCrit.Sts2.Core.GameActions.Multiplayer;
using MegaCrit.Sts2.Core.Logging;
using MegaCrit.Sts2.Core.Models;
using MegaCrit.Sts2.Core.Modding;
using MegaCrit.Sts2.Core.Runs;

namespace HslCardTest;

[ModInitializer("Initialize")]
public static class HslCardTestMain
{
    public const string ModId = "HslCardTest";

    private const string MarkerPath = "user://hsl_cardtest.on";
    private const string LogPath = "user://hsl_cardtest.log";

    private static FileAccess? _log;

    private static readonly List<string> Cards = new();
    private static int _repeat = 1;
    private static int _gapFrames = 30;

    private static SceneTree? _tree;
    private static int _frame;
    private static int _nextFrame;
    private static int _index;
    private static int _pass;
    private static bool _busy;
    private static bool _done;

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
                Log.Warn($"[{ModId}] no SceneTree; disabled");
                return;
            }

            ReadConfig();
            if (Cards.Count == 0)
            {
                Log.Warn($"[{ModId}] no card ids in {MarkerPath}; disabled");
                return;
            }

            _log = FileAccess.Open(LogPath, FileAccess.ModeFlags.Write);
            Write($"# cardtest {DateTime.UtcNow:O} cards={string.Join(",", Cards)} repeat={_repeat} gap={_gapFrames}");
            _tree.ProcessFrame += OnProcessFrame;
            Log.Info($"[{ModId}] armed: {string.Join(",", Cards)} repeat={_repeat} gap={_gapFrames}f");
        }
        catch (Exception e)
        {
            Log.Warn($"[{ModId}] init failed: {e.Message}");
        }
    }

    private static void Write(string line)
    {
        try
        {
            _log?.StoreLine(line);
            _log?.Flush();
        }
        catch
        {
            // never let logging break the game
        }
    }

    private static void ReadConfig()
    {
        FileAccess? f = FileAccess.Open(MarkerPath, FileAccess.ModeFlags.Read);
        if (f == null)
        {
            return;
        }
        string text = f.GetAsText();
        f.Close();

        foreach (string raw in text.Replace("\r", "").Split('\n'))
        {
            string line = raw.Trim();
            if (line.Length == 0)
            {
                continue;
            }
            int eq = line.IndexOf('=');
            if (eq > 0)
            {
                string k = line[..eq].Trim().ToLowerInvariant();
                string v = line[(eq + 1)..].Trim();
                if (k == "repeat" && int.TryParse(v, out int r))
                {
                    _repeat = Math.Clamp(r, 1, 20);
                }
                else if (k == "gap" && int.TryParse(v, out int g))
                {
                    _gapFrames = Math.Clamp(g, 1, 600);
                }
                continue;
            }
            foreach (string id in line.Split(new[] { ',', ' ', ';' }, StringSplitOptions.RemoveEmptyEntries))
            {
                Cards.Add(id.Trim().ToUpperInvariant());
            }
        }
    }

    private static void OnProcessFrame()
    {
        if (_done || _busy || _tree == null)
        {
            return;
        }
        _frame++;
        if (_frame < _nextFrame)
        {
            return;
        }
        if (!CombatManager.Instance.IsInProgress)
        {
            return; // wait for a combat
        }

        _busy = true;
        int frame = _frame;
        string id = Cards[_index];
        TaskHelper(() => PlayOne(id, frame));
    }

    private static async void TaskHelper(Func<Task> action)
    {
        ulong start = Time.GetTicksUsec();
        try
        {
            await action();
        }
        catch (Exception e)
        {
            Write($"FAILED {e.GetType().Name}: {e.Message} | {e.StackTrace}");
            Log.Warn($"[{ModId}] failed: {e.GetType().Name}: {e.Message}");
            _done = true;
        }
        finally
        {
            double ms = ((long)Time.GetTicksUsec() - (long)start) / 1000.0;
            Write($"step total {ms:0.0} ms");
            Log.Info($"[{ModId}] step total {ms:0.0} ms");
            _busy = false;
            Advance();
        }
    }

    private static void Advance()
    {
        _index++;
        if (_index >= Cards.Count)
        {
            _index = 0;
            _pass++;
            if (_pass >= _repeat)
            {
                _done = true;
                Write($"complete after {_pass} pass(es)");
                Log.Info($"[{ModId}] complete after {_pass} pass(es)");
                if (_tree != null)
                {
                    _tree.ProcessFrame -= OnProcessFrame;
                }
                return;
            }
        }
        _nextFrame = _frame + _gapFrames;
    }

    private static async Task PlayOne(string id, int frame)
    {
        Write($"f={frame} step: begin");
        RunState? state = RunManager.Instance.DebugOnlyGetState();
        Write($"f={frame} step: state={(state == null ? "null" : "ok")}");
        Player? player = null;
        if (state != null)
        {
            try
            {
                player = state.Players.FirstOrDefault();
            }
            catch (Exception e1)
            {
                Write($"f={frame} Players[0] threw {e1.GetType().Name}");
            }
            if (player == null)
            {
                try
                {
                    player = LocalContext.GetMe(state);
                }
                catch (Exception e2)
                {
                    Write($"f={frame} GetMe threw {e2.GetType().Name}: {e2.Message}");
                }
            }
        }
        if (player == null)
        {
            Log.Warn($"[{ModId}] no local player");
            return;
        }

        CardPile? hand = PileType.Hand.GetPile(player);
        CardModel? card = hand?.Cards.FirstOrDefault(c => string.Equals(c.Id.Entry, id, StringComparison.OrdinalIgnoreCase));

        if (card == null)
        {
            // The game's own console command does the model creation correctly
            // (CardPileCmd from a cloned ModelDb template throws NullReferenceException
            // because the clone is not bound to the running combat).
            long t0 = (long)Time.GetTicksUsec();
            DevConsole console = new DevConsole(true);
            CmdResult res = console.ProcessCommand($"card {id}");
            Write($"f={frame} console 'card {id}' -> {res} in {((long)Time.GetTicksUsec() - t0) / 1000.0:0.0} ms");
            hand = PileType.Hand.GetPile(player);
            string ids = hand == null ? "null" : string.Join("|", hand.Cards.Select(c => c.Id.Entry));
            Write($"f={frame} hand now: {ids}");
            card = hand?.Cards.LastOrDefault(c => string.Equals(c.Id.Entry, id, StringComparison.OrdinalIgnoreCase));
        }

        if (card == null)
        {
            Write($"f={frame} {id} did not land in hand");
            Log.Warn($"[{ModId}] {id} did not land in hand");
            return;
        }

        long t1 = (long)Time.GetTicksUsec();
        Write($"f={frame} play {id}"); Log.Info($"[{ModId}] f={frame} play {id}");
        await CardCmd.AutoPlay(new BlockingPlayerChoiceContext(), card, null);
        Write($"f={frame} play {id} took {((long)Time.GetTicksUsec() - t1) / 1000.0:0.0} ms"); Log.Info($"[{ModId}] f={frame} play {id} took {((long)Time.GetTicksUsec() - t1) / 1000.0:0.0} ms");
    }
}
