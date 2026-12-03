// HslLanMultiplayer -- CoreCLR LAN / HstsRelay multiplayer for the HSL runtime.
//
// WHY THIS EXISTS
// ---------------
// The AOT channel bakes D:/py/Hsts1/patches/STS2Ohos/LanMultiplayerPatches.cs
// into sts2.so. That patch is a single Harmony prefix on
//   MegaCrit.Sts2.Core.Multiplayer.Connection.ENetClientConnectionInitializer..ctor
// which rewrites the address the game hardcodes in
//   NJoinFriendScreen.FastMpJoin():
//       new ENetClientConnectionInitializer(netId, "127.0.0.1", 33771)
// The CoreCLR channel runs the *unpatched* sts2.dll, so "Join Friend" dials
// loopback and LAN/relay multiplayer is dead. This mod restores the behaviour.
//
// HANDSHAKE SAFETY (deliberate, do not "improve")
// -----------------------------------------------
// * manifest:            "affects_gameplay": false
//     -> ModManager.GetNonGameplayRelevantModNameList() bucket => a peer that
//        does not have this mod only logs a warning (HandshakeManager.cs:126-131),
//        it never returns HandshakeStatus.ModMismatch.
//     -> ModelIdSerializationCache.Init() skips every model of a non-gameplay
//        mod when hashing (ModelIdSerializationCache.cs:78,88) => Hash unchanged.
// * this assembly registers NO ModelDb entries and no ArchaicTooth/etc, so
//   _netIdToEntryNameMap / _netIdToCategoryNameMap do not grow and
//   EntryIdBitSize / CategoryIdBitSize stay identical to vanilla => the wire
//   layout is byte-for-byte the same.
// * we touch no PeerVersionInfo field. version/idDatabaseHash/mod lists are
//   produced by the game exactly as before.
// * the ENet initializer rewrite is client-transport only: it changes which
//   UDP address we dial, never what we announce.

using System;
using System.Collections.Generic;
using System.IO;
using System.Reflection;
// NOTE: no `using Godot;` -- Godot.Environment would make System.Environment
// ambiguous. The single engine call below is fully qualified instead.
using HarmonyLib;
using MegaCrit.Sts2.Core.Logging;
using MegaCrit.Sts2.Core.Modding;
using MegaCrit.Sts2.Core.Multiplayer;
using MegaCrit.Sts2.Core.Multiplayer.Connection;
using MegaCrit.Sts2.Core.Platform.Steam;

namespace HslLanMultiplayer;

[ModInitializer("Initialize")]
public static class HslLanMultiplayerMain
{
    public const string ModId = "HslLanMultiplayer";

    /// <summary>Game default (NJoinFriendScreen / StartENetHost).</summary>
    internal const ushort DefaultPort = 33771;

    /// <summary>Hardcoded loopback the vanilla FastMpJoin dials; kept as a sentinel.</summary>
    internal const string DefaultHost = "127.0.0.1";

    internal const ulong DefaultClientId = 1000UL;

    private static readonly string[] HostEnvNames = { "HSL_MP_HOST", "HSTS_MP_HOST" };
    private static readonly string[] PortEnvNames = { "HSL_MP_PORT", "HSTS_MP_PORT" };
    private static readonly string[] ClientIdEnvNames = { "HSL_MP_CLIENT_ID", "HSTS_MP_CLIENT_ID" };

    private static Harmony? _harmony;

    /// <summary>Resolved target host (empty = leave the game's default alone).</summary>
    internal static string Host = string.Empty;

    /// <summary>Resolved target port (0 = leave the game's default alone).</summary>
    internal static int Port;

    /// <summary>Resolved local net id (0 = leave the game's default alone).</summary>
    internal static ulong ClientId;

    /// <summary>Where Host/Port came from, for logging.</summary>
    internal static string Source = "(none)";

    // Resolved lazily: the assembly must load even if Steamworks.NET.dll is absent
    // from the payload, so the Steam probe is bound at call time, not at init time.
    private static MethodInfo? _isSteamRunning;
    private static bool _steamProbeResolved;

    private static bool _ready;

    public static void Initialize()
    {
        // Never let a config problem take the boot down: ModManager calls this
        // from OneTimeInitialization.ExecuteVeryEarly before the main menu.
        try
        {
            Resolve();
            ApplyHarmonyPatches();

            _ready = true;

            if (Host.Length == 0)
            {
                Log.Info($"[{ModId}] initialized (no target configured; the game keeps its default " +
                         $"{DefaultHost}:{DefaultPort}). Set HSL_MP_HOST=ip[:port] or create mp_host.txt.");
            }
            else
            {
                Log.Info($"[{ModId}] initialized. ENet join target -> {Host}:" +
                         $"{(Port != 0 ? Port : DefaultPort)} (from {Source})" +
                         $"{(ClientId != 0 ? $", client net id -> {ClientId}" : string.Empty)}");
            }
        }
        catch (Exception e)
        {
            try { Log.Error($"[{ModId}] initialization failed (multiplayer stays vanilla): {e}"); }
            catch { /* logging must never throw from here */ }
        }
    }

    // ------------------------------------------------------------------ config

    private static void Resolve()
    {
        foreach (string name in ClientIdEnvNames)
        {
            string raw = Environment.GetEnvironmentVariable(name) ?? string.Empty;
            if (ulong.TryParse(raw.Trim(), out ulong id) && id != 0 && id != 1)
            {
                // 1 is the ENet host id (ENetClientConnectionInitializer.GetHostId),
                // so a client asking for 1 would collide with the host.
                ClientId = id;
                break;
            }
        }

        int envPort = 0;
        foreach (string name in PortEnvNames)
        {
            string raw = Environment.GetEnvironmentVariable(name) ?? string.Empty;
            if (ushort.TryParse(raw.Trim(), out ushort p) && p != 0)
            {
                envPort = p;
                break;
            }
        }

        string value = string.Empty;
        string source = string.Empty;
        foreach (string name in HostEnvNames)
        {
            string raw = (Environment.GetEnvironmentVariable(name) ?? string.Empty).Trim();
            if (raw.Length > 0)
            {
                value = raw;
                source = "env " + name;
                break;
            }
        }

        if (value.Length == 0)
        {
            foreach (string candidate in CandidateFiles())
            {
                string line = FirstNonEmptyLine(candidate);
                if (line.Length > 0)
                {
                    value = line;
                    source = "file " + candidate;
                    break;
                }
            }
        }

        if (value.Length == 0)
        {
            // No host: still honour an explicit port override for the host side.
            if (envPort != 0)
            {
                Port = envPort;
                Source = "env port only";
            }
            return;
        }

        SplitHostPort(value, out string ip, out int inlinePort);
        Host = ip;
        // "ip" + separate HSL_MP_PORT works exactly like "ip:port": an inline
        // port wins, otherwise the split env var supplies it.
        Port = inlinePort != 0 ? inlinePort : envPort;
        Source = source;
    }

    /// <summary>
    /// Same semantics as the AOT patch: "ip", "ip:port", "[v6]", "[v6]:port".
    /// Unparsable text is ignored so a typo leaves the game default in place.
    /// </summary>
    internal static void SplitHostPort(string value, out string ip, out int port)
    {
        ip = string.Empty;
        port = 0;
        if (string.IsNullOrWhiteSpace(value))
        {
            return;
        }

        value = value.Trim();

        // Bracketed IPv6, optionally followed by ":port".
        if (value[0] == '[')
        {
            int close = value.IndexOf(']');
            if (close <= 0)
            {
                return; // malformed -> ignore entirely
            }
            ip = value.Substring(1, close - 1);
            string rest = value.Substring(close + 1);
            if (rest.Length > 1 && rest[0] == ':' &&
                ushort.TryParse(rest.Substring(1), out ushort bracketedPort) && bracketedPort != 0)
            {
                port = bracketedPort;
            }
            return;
        }

        int colon = value.LastIndexOf(':');
        if (colon <= 0)
        {
            ip = value; // bare host
            return;
        }

        // More than one colon and no brackets => bare IPv6 literal, no port.
        if (value.IndexOf(':') != colon)
        {
            ip = value;
            return;
        }

        string hostPart = value.Substring(0, colon);
        string portPart = value.Substring(colon + 1);
        if (ushort.TryParse(portPart, out ushort parsed) && parsed != 0)
        {
            ip = hostPart;
            port = parsed;
            return;
        }

        // "ip:garbage" -- keep the address, leave the port alone.
        ip = hostPart;
    }

    private static List<string> CandidateFiles()
    {
        // Built as a plain list: yield return is illegal inside try/catch and
        // every one of these probes needs to be individually guarded.
        List<string> paths = new List<string>();

        void Add(string? dir)
        {
            if (string.IsNullOrEmpty(dir))
            {
                return;
            }
            try
            {
                string trimmed = dir.TrimEnd('/');
                paths.Add(trimmed + "/mp_host.txt");
            }
            catch
            {
                // ignore
            }
        }

        string userData = (Environment.GetEnvironmentVariable("HSL_USER_DATA_DIR") ?? string.Empty).Trim();
        if (userData.Length > 0)
        {
            // HSL_USER_DATA_DIR = <instance>/save  => instance root holds mp_host.txt
            Add(userData);
            try
            {
                Add(Path.GetDirectoryName(userData.TrimEnd('/')));
            }
            catch
            {
                // ignore
            }
        }

        // Directory of the (possibly faked) executable == instance root, because
        // napi_init.cpp sets HSL_EXEC_PATH to <instance>/SlayTheSpire2.ohos.
        try
        {
            Add(Path.GetDirectoryName(Godot.OS.GetExecutablePath()));
        }
        catch
        {
            // ignore
        }

        // AOT host layout (crash_guard.cpp reads/writes <filesDir>/mp_host.txt).
        paths.Add("/data/storage/el2/base/files/mp_host.txt");
        paths.Add("/data/storage/el2/base/haps/entry/files/mp_host.txt");
        paths.Add("/data/storage/el2/base/files/HSL/mp_host.txt");

        try
        {
            Add(Directory.GetCurrentDirectory());
        }
        catch
        {
            // ignore
        }

        return paths;
    }

    private static string FirstNonEmptyLine(string path)
    {
        try
        {
            if (string.IsNullOrEmpty(path) || !File.Exists(path))
            {
                return string.Empty;
            }
            foreach (string raw in File.ReadAllLines(path))
            {
                string line = raw.Trim();
                if (line.Length == 0 || line[0] == '#')
                {
                    continue;
                }
                return line;
            }
        }
        catch
        {
            // unreadable / missing / permission: fall through to the next probe
        }
        return string.Empty;
    }

    // ----------------------------------------------------------------- patches

    private static void ApplyHarmonyPatches()
    {
        _harmony = new Harmony("hsl.lanmp");

        MethodInfo? ctorPrefix = typeof(HslLanMultiplayerMain).GetMethod(
            nameof(PrefixEnetClientConnectionInitializer),
            BindingFlags.Static | BindingFlags.NonPublic);

        MethodInfo? hostPrefix = typeof(HslLanMultiplayerMain).GetMethod(
            nameof(PrefixStartENetHost),
            BindingFlags.Static | BindingFlags.NonPublic);

        MethodInfo? steamPrefix = typeof(HslLanMultiplayerMain).GetMethod(
            nameof(PrefixSteamInitialize),
            BindingFlags.Static | BindingFlags.NonPublic);

        // 1) The join target. This is the one and only AOT patch.
        try
        {
            ConstructorInfo? ctor = AccessTools.Constructor(
                typeof(ENetClientConnectionInitializer),
                new[] { typeof(ulong), typeof(string), typeof(ushort) });

            if (ctor != null && ctorPrefix != null)
            {
                _harmony.Patch(ctor, prefix: new HarmonyMethod(ctorPrefix));
                Log.Info($"[{ModId}] patched {ctor.FullDescription()}");
            }
            else
            {
                Log.Error($"[{ModId}] ENetClientConnectionInitializer(ulong,string,ushort) not found; " +
                          "LAN join target will stay at the game default.");
            }
        }
        catch (Exception e)
        {
            Log.Error($"[{ModId}] could not patch the ENet client initializer: {e}");
        }

        // 3) Steam bring-up: run it for real when the relay/Steam is reachable,
        //    otherwise report success so the game continues offline. Mirrors
        //    D:/py/Hsts1/patches/STS2Ohos/PlatformPatches.cs:57-66.
        try
        {
            MethodInfo? steamInit = AccessTools.Method(
                typeof(SteamInitializer), "Initialize", new[] { typeof(Godot.Node) });

            if (steamInit != null && steamPrefix != null)
            {
                _harmony.Patch(steamInit, prefix: new HarmonyMethod(steamPrefix));
                Log.Info($"[{ModId}] patched {steamInit.FullDescription()}");
            }
            else
            {
                Log.Warn($"[{ModId}] SteamInitializer.Initialize(Node) not found; " +
                         "Steam failures will keep their vanilla quit-modal behaviour.");
            }
        }
        catch (Exception e)
        {
            Log.Error($"[{ModId}] could not patch SteamInitializer.Initialize: {e}");
        }

        // 2) Optional: host port override. Vanilla passes 33771; only touched when
        //    HSL_MP_PORT/HSTS_MP_PORT is set.
        try
        {
            MethodInfo? startHost = AccessTools.Method(
                typeof(NetHostGameService), "StartENetHost", new[] { typeof(ushort), typeof(int) });

            if (startHost != null && hostPrefix != null)
            {
                _harmony.Patch(startHost, prefix: new HarmonyMethod(hostPrefix));
                Log.Info($"[{ModId}] patched {startHost.FullDescription()}");
            }
            else
            {
                Log.Warn($"[{ModId}] NetHostGameService.StartENetHost(ushort,int) not found; " +
                         "host port override disabled (default 33771 still works).");
            }
        }
        catch (Exception e)
        {
            Log.Error($"[{ModId}] could not patch StartENetHost: {e}");
        }
    }

    /// <summary>
    /// Port of LanMultiplayerPatches.OverrideHostAddress. Parameter names MUST
    /// stay netId/ip/port: Harmony binds ref arguments by parameter name.
    /// The AOT patch has no netId argument; we add HSL_MP_CLIENT_ID on top so
    /// two non-Steam peers cannot both announce net id 1000.
    /// </summary>
    private static void PrefixEnetClientConnectionInitializer(
        ref ulong netId, ref string ip, ref ushort port)
    {
        try
        {
            if (!_ready || Host.Length == 0)
            {
                // Host override not configured; still apply a client-id override
                // (it is independent of the address and safe on its own).
                if (ClientId != 0)
                {
                    netId = ClientId;
                }
                return;
            }

            Log.Info($"[{ModId}] ENet join target: {ip}:{port} -> " +
                     $"{Host}:{(Port != 0 ? Port : port)} (from {Source})");

            ip = Host;
            if (Port != 0)
            {
                port = checked((ushort)Port);
            }
            if (ClientId != 0)
            {
                netId = ClientId;
            }
        }
        catch (Exception e)
        {
            // A throw here would abort the join flow; log and fall back to the
            // game's own values.
            try { Log.Error($"[{ModId}] ENet target rewrite failed: {e}"); }
            catch { }
        }
    }

    /// <summary>Optional host-port override (vanilla hardcodes 33771).</summary>
    private static void PrefixStartENetHost(ref ushort port)
    {
        try
        {
            if (Port != 0)
            {
                Log.Info($"[{ModId}] ENet host port: {port} -> {Port} (from {Source})");
                port = checked((ushort)Port);
            }
        }
        catch (Exception e)
        {
            try { Log.Error($"[{ModId}] host port override failed: {e}"); }
            catch { }
        }
    }

    /// <summary>
    /// Port of STS2Ohos's SteamInitialize patch (PlatformPatches.cs:57-66).
    ///
    /// Vanilla treats "Steam did not initialise" as fatal: NGame.InitializePlatform
    /// shows a modal whose only button quits. On HSL the relay PC may simply not
    /// be running, and the right answer then is to continue offline. When the relay
    /// IS reachable we return true so the game runs its real Steam bring-up against
    /// the Steamworks.NET relay shim.
    ///
    /// LIMITATION (documented, not a bug here): Steam init runs in
    /// NGame.GameStartupWrapper -> InitializePlatform, which executes BEFORE
    /// GameStartup -> OneTimeInitialization.ExecuteVeryEarly -> ModManager.Initialize.
    /// A mod therefore cannot patch it in time for the first, only, call. This is
    /// kept as defence in depth and as the exact semantic mirror of the AOT weave;
    /// the working switch for "start without Steam" remains --force-steam=off.
    /// </summary>
    private static bool PrefixSteamInitialize(ref bool __result)
    {
        try
        {
            if (IsSteamRunning())
            {
                Log.Info($"[{ModId}] steam relay reachable -- running the game's Steam bring-up");
                return true;                       // run the original Initialize
            }

            Log.Info($"[{ModId}] no steam relay reachable -- continuing offline");
            __result = true;                       // pretend it succeeded
            return false;                          // skip the original body
        }
        catch (Exception e)
        {
            try
            {
                Log.Warn($"[{ModId}] Steam probe failed ({e.GetType().Name}); continuing offline");
            }
            catch { }
            __result = true;
            return false;
        }
    }

    /// <summary>
    /// Steamworks.SteamAPI.IsSteamRunning() by reflection, so this assembly needs no
    /// hard reference to Steamworks.NET.dll and still loads if the shim is absent.
    /// Any failure (DllNotFoundException for a missing steam_api64, a null shim,
    /// a removed method) means "not running".
    /// </summary>
    private static bool IsSteamRunning()
    {
        if (!_steamProbeResolved)
        {
            _steamProbeResolved = true;
            try
            {
                _isSteamRunning = AccessTools.Method("Steamworks.SteamAPI:IsSteamRunning");
                if (_isSteamRunning == null)
                {
                    Log.Warn($"[{ModId}] Steamworks.SteamAPI.IsSteamRunning not found " +
                             "(no relay shim in this payload?)");
                }
            }
            catch (Exception e)
            {
                Log.Warn($"[{ModId}] Steamworks probe unavailable: {e.GetType().Name}");
            }
        }

        if (_isSteamRunning == null)
        {
            return false;
        }

        object? result = _isSteamRunning.Invoke(null, null);
        return result is bool running && running;
    }
}
