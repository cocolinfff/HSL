// Bridge.cs -- the port's end of the Steam relay.
//
// Every Steamworks call the game makes ends up here as one of three things:
// a request/response over TCP, a fire-and-forget data frame, or nothing at all
// (the stubs that the generated half of this assembly already returns defaults
// for).
//
// The game's threading model is the constraint worth naming. Steamworks is a
// poll API: callbacks only happen inside SteamAPI.RunCallbacks, which the game
// calls once per frame on the main thread. So this class keeps a reader thread
// that parses frames into queues, and a Pump() that runs on the game's thread
// and turns those queues into callbacks. Nothing Steam-visible ever executes on
// the reader thread, which is why the game cannot observe a callback in the
// middle of its own frame logic.
//
// Blocking requests (join lobby, connect) intentionally block: they happen once
// per join, and the alternative -- an async API the game was never written
// against -- would mean guessing when the game is ready for the answer.
//
// MIT license; see LICENSE.

using System.Collections.Concurrent;
using System.Net.Sockets;

namespace Steamworks;

internal static class Bridge
{
    public const uint AppId = 2868840;

    // The relay listens here; HSTS_MP_HOST points at the PC, the same variable
    // the direct ENet path uses, so one setting covers both transports.
    private const int DefaultRelayPort = 33772;

    private static TcpClient? _tcp;
    private static NetworkStream? _net;
    private static Thread? _reader;
    private static volatile bool _up;
    private static readonly object _writeLock = new();

    private static uint _nextRequest = 1;
    private static readonly ConcurrentDictionary<uint, TaskCompletionSource<byte[]?>> _pending = new();

    private static readonly ConcurrentQueue<Action> _events = new();

    private static readonly object _logLock = new();

    /// <summary>
    /// stdout is redirected to a file by the host, but a shim that fails before
    /// the engine starts is exactly when that file is not there yet. Everything
    /// also goes to a rotating file next to crash.txt.
    /// </summary>
    public static void Log(string message)
    {
        Console.Error.WriteLine("[hsts steam] " + message);
        try
        {
            var dir = Environment.GetEnvironmentVariable("HSTS_FILES_DIR");
            if (string.IsNullOrEmpty(dir)) return;
            lock (_logLock)
                File.AppendAllText(Path.Combine(dir, "steam_shim.log"), message + "\n");
        }
        catch { }
    }

    public static ulong SelfId;
    public static string Persona = string.Empty;
    public static bool IsConnected => _up;

    // ---- friends -----------------------------------------------------------

    public sealed class Friend
    {
        public ulong Id;
        public string Name = string.Empty;
        public EPersonaState State;
        public bool InApp;
        public ulong Lobby;
        public ulong LobbyOwner;
        public int LobbyMembers;
    }

    private static Friend[] _friends = Array.Empty<Friend>();
    private static long _friendsFetchedAt;

    // ---- lobbies -----------------------------------------------------------

    public sealed class LobbyState
    {
        public ulong Id;
        public ulong Owner;
        public ulong[] Members = Array.Empty<ulong>();
        public bool Joined;
    }

    private static readonly Dictionary<ulong, LobbyState> _lobbies = new();

    // ---- connections -------------------------------------------------------

    public sealed class Message
    {
        public byte[] Data = Array.Empty<byte>();
        public int Channel;
        public int Flags;
    }

    public sealed class Conn
    {
        public uint Id;
        public ulong RemoteId;
        public ESteamNetworkingConnectionState State = ESteamNetworkingConnectionState.k_ESteamNetworkingConnectionState_Connecting;
        public readonly Queue<Message> Inbox = new();
    }

    private static readonly Dictionary<uint, Conn> _conns = new();
    private static uint _nextConnId = 1;

    // ---- lifecycle ---------------------------------------------------------

    private static long _lastAttempt;

    public static bool Connect(out string error)
    {
        if (_up) { error = string.Empty; return true; }

        // The game probes for Steam up to three times while booting. Without
        // throttling and a short timeout, a PC that is simply switched off turns
        // into a multi-second stall on every probe.
        if (Environment.TickCount64 - Interlocked.Read(ref _lastAttempt) < 1000)
        {
            error = "steam relay not reachable (retry pending)";
            return false;
        }
        Interlocked.Exchange(ref _lastAttempt, Environment.TickCount64);

        var (host, port) = RelayEndpoint();
        try
        {
            // A dedicated thread rather than ConnectAsync: the timeout has to be
            // enforceable, and a refused or black-holed port must not stall the
            // game's boot for the kernel's full SYN retry schedule.
            var socket = new System.Net.Sockets.Socket(
                System.Net.Sockets.AddressFamily.InterNetwork,
                System.Net.Sockets.SocketType.Stream,
                System.Net.Sockets.ProtocolType.Tcp);
            Exception? failure = null;
            var dial = new Thread(() =>
            {
                try { socket.Connect(host, port); }
                catch (Exception ex) { failure = ex; }
            }) { IsBackground = true, Name = "hsts-relay-dial" };
            dial.Start();

            if (!dial.Join(1500) || !socket.Connected)
            {
                try { socket.Dispose(); } catch { }
                error = failure is null
                    ? $"relay at {host}:{port} did not answer"
                    : $"relay at {host}:{port}: {failure.Message}";
                Log("connect failed: " + error);
                return false;
            }

            _tcp = new TcpClient { NoDelay = true };
            _tcp.Client = socket;
            _net = _tcp.GetStream();
            _up = true;

            _reader = new Thread(ReaderLoop) { IsBackground = true, Name = "hsts-steam-relay" };
            _reader.Start();

            var reply = Request(Op.Hello, w => { }, timeoutMs: 4000);
            if (reply is null)
            {
                Disconnect();
                error = $"relay at {host}:{port} did not answer hello";
                return false;
            }

            using var r = new BinaryReader(new MemoryStream(reply));
            SelfId = r.ReadUInt64();
            Persona = r.ReadShortString();
            Log($"connected {host}:{port} as {SelfId} ({Persona})");
            error = string.Empty;
            return true;
        }
        catch (Exception ex)
        {
            _up = false;
            error = $"relay: {ex.GetType().Name}: {ex.Message}";
            Log("connect failed: " + error);
            return false;
        }
    }

    public static void Disconnect()
    {
        _up = false;
        try { _net?.Dispose(); } catch { }
        try { _tcp?.Dispose(); } catch { }
        _net = null;
        _tcp = null;
    }

    // Baked at shim build time from HSTS_MP_HOST, so a dev build reaches the
    // relay even when the environment variable never makes it across.
    private const string DefaultHost = BuiltHost.Value;

    private static (string Host, int Port) RelayEndpoint()
    {
        var raw = Environment.GetEnvironmentVariable("HSTS_MP_HOST") ?? string.Empty;
        if (raw.Length == 0) raw = ReadHostFile();
        if (raw.Length == 0) raw = DefaultHost;
        if (raw.Length == 0) raw = "127.0.0.1";
        Log($"endpoint {raw} (env={(Environment.GetEnvironmentVariable("HSTS_MP_HOST") ?? "unset")}, default={DefaultHost})");

        var colon = raw.LastIndexOf(':');
        if (colon > 0 && int.TryParse(raw[(colon + 1)..], out var port))
            return (raw[..colon], port);

        return (raw, DefaultRelayPort);
    }

    /// <summary>mp_host.txt next to the game's files, written by the HAP shell.</summary>
    private static string ReadHostFile()
    {
        var dir = Environment.GetEnvironmentVariable("HSTS_FILES_DIR");
        if (string.IsNullOrEmpty(dir)) return string.Empty;
        try
        {
            var path = Path.Combine(dir, "mp_host.txt");
            return File.Exists(path) ? File.ReadAllText(path).Trim() : string.Empty;
        }
        catch { return string.Empty; }
    }

    // ---- pump (game thread) ------------------------------------------------

    public static void Pump()
    {
        while (_events.TryDequeue(out var action))
        {
            try { action(); }
            catch (Exception ex) { Log("event threw: " + ex.Message); }
        }

        // Wrapped: a refresh failure is worth a log line, not a broken frame.
        if (Environment.TickCount64 - _friendsFetchedAt > 2000)
        {
            try { RefreshFriends(); }
            catch (Exception ex) { Log("friends refresh failed: " + ex.GetType().Name + ": " + ex.Message); }
        }
    }

    // ---- protocol ----------------------------------------------------------

    private enum Op : byte
    {
        Hello = 1,
        Friends = 2,
        JoinLobby = 3,
        LeaveLobby = 4,
        Connect = 5,
        Send = 6,
        Close = 7,
    }

    private enum FrameType : byte
    {
        Request = 1,
        Reply = 2,
        Data = 3,
        Event = 4,
    }

    private enum EventKind : byte
    {
        ConnectionState = 1,
    }

    private static byte[]? Request(Op op, Action<BinaryWriter> body, int timeoutMs = 3000)
    {
        if (!_up || _net is null) return null;

        uint id = _nextRequest++;
        var tcs = new TaskCompletionSource<byte[]?>(TaskCreationOptions.RunContinuationsAsynchronously);
        _pending[id] = tcs;

        var payload = new MemoryStream();
        using (var w = new BinaryWriter(payload, System.Text.Encoding.UTF8, leaveOpen: true))
        {
            w.Write(id);
            w.Write((byte)op);
            body(w);
        }
        SendFrame(FrameType.Request, payload.GetBuffer().AsSpan(0, (int)payload.Length));

        if (!tcs.Task.Wait(timeoutMs))
        {
            _pending.TryRemove(id, out _);
            Log($"relay request {op} timed out");
            return null;
        }

        return tcs.Task.Result;
    }

    private static void SendFrame(FrameType type, ReadOnlySpan<byte> body)
    {
        if (_net is null) return;

        var frame = new byte[5 + body.Length];
        frame[0] = (byte)type;
        BitConverter.TryWriteBytes(frame.AsSpan(1), (uint)body.Length);
        body.CopyTo(frame.AsSpan(5));

        lock (_writeLock)
        {
            try { _net.Write(frame, 0, frame.Length); }
            catch (Exception) { _up = false; }
        }
    }

    private static void ReaderLoop()
    {
        var header = new byte[5];
        try
        {
            while (_up)
            {
                if (!ReadExact(header, 5)) break;
                int len = (int)BitConverter.ToUInt32(header, 1);
                var body = new byte[len];
                if (!ReadExact(body, len)) break;

                switch ((FrameType)header[0])
                {
                    case FrameType.Reply:
                        HandleReply(body);
                        break;
                    case FrameType.Data:
                        HandleData(body);
                        break;
                    case FrameType.Event:
                        HandleEvent(body);
                        break;
                }
            }
        }
        catch (Exception) { }
        finally
        {
            _up = false;
            foreach (var kv in _pending) kv.Value.TrySetResult(null);
            Log("relay connection lost");
        }
    }

    private static bool ReadExact(byte[] buffer, int count)
    {
        int read = 0;
        while (read < count)
        {
            int n = _net!.Read(buffer, read, count - read);
            if (n <= 0) return false;
            read += n;
        }
        return true;
    }

    private static void HandleReply(byte[] body)
    {
        using var r = new BinaryReader(new MemoryStream(body));
        uint id = r.ReadUInt32();
        bool error = r.ReadBoolean();
        var rest = r.ReadBytes((int)(r.BaseStream.Length - r.BaseStream.Position));
        if (error)
            Log("relay error: " + System.Text.Encoding.UTF8.GetString(rest));

        if (_pending.TryRemove(id, out var tcs)) tcs.TrySetResult(error ? null : rest);
    }

    private static void HandleData(byte[] body)
    {
        using var r = new BinaryReader(new MemoryStream(body));
        uint connId = r.ReadUInt32();
        int channel = r.ReadInt32();
        int flags = r.ReadInt32();
        var data = r.ReadBytes(r.ReadInt32());

        lock (_conns)
        {
            if (!_conns.TryGetValue(connId, out var conn)) return;
            conn.Inbox.Enqueue(new Message { Data = data, Channel = channel, Flags = flags });
        }
    }

    private static void HandleEvent(byte[] body)
    {
        using var r = new BinaryReader(new MemoryStream(body));
        var kind = (EventKind)r.ReadByte();
        if (kind != EventKind.ConnectionState) return;

        uint connId = r.ReadUInt32();
        var oldState = (ESteamNetworkingConnectionState)r.ReadInt32();
        var newState = (ESteamNetworkingConnectionState)r.ReadInt32();
        ulong remote = r.ReadUInt64();
        int endReason = r.ReadInt32();

        // Queued, not invoked: the game must see this from inside
        // RunCallbacks like it would see a real Steam callback.
        _events.Enqueue(() =>
        {
            Conn? conn;
            lock (_conns)
            {
                if (!_conns.TryGetValue(connId, out conn)) return;
                conn.State = newState;
            }

            var info = new SteamNetConnectionInfo_t
            {
                m_identityRemote = SteamNetworkingIdentity.FromSteamId(remote),
                m_eState = newState,
                m_eEndReason = endReason,
                m_szEndDebugValue = EndReasonText(endReason),
            };

            Dispatch.ConnectionState(new SteamNetConnectionStatusChangedCallback_t
            {
                m_hConn = new HSteamNetConnection(connId),
                m_info = info,
                m_eOldState = oldState,
            });
        });
    }

    private static string EndReasonText(int reason) => reason switch
    {
        1000 => "Closed by peer",
        1001 => "Connection closed by local host",
        1106 => "Application closed connection",
        1205 => "Player is not in the lobby!",
        _ => "Reason " + reason,
    };

    // ---- requests used by the API surface ----------------------------------

    public static void RefreshFriends()
    {
        _friendsFetchedAt = Environment.TickCount64;
        var reply = Request(Op.Friends, w => { });
        if (reply is null) return;

        using var r = new BinaryReader(new MemoryStream(reply));
        int count = r.ReadInt32();
        var list = new Friend[count];
        for (int i = 0; i < count; i++)
        {
            list[i] = new Friend
            {
                Id = r.ReadUInt64(),
                Name = r.ReadShortString(),
                State = (EPersonaState)r.ReadInt32(),
                InApp = r.ReadBoolean(),
                Lobby = r.ReadUInt64(),
                LobbyOwner = r.ReadUInt64(),
                LobbyMembers = r.ReadInt32(),
            };
        }

        var previous = _friends;
        _friends = list;
        if (previous.Length == 0)
            Log($"friends: {list.Length} ({list.Count(f => f.Lobby != 0)} in a lobby)");
    }

    public static Friend[] Friends => _friends;

    public static Friend? FindFriend(ulong id)
    {
        foreach (var f in _friends)
            if (f.Id == id) return f;
        return null;
    }

    public static bool JoinLobby(ulong lobbyId, out LobbyState? state, out uint response)
    {
        state = null;
        response = 0;

        var reply = Request(Op.JoinLobby, w => w.Write(lobbyId));
        if (reply is null) return false;

        using var r = new BinaryReader(new MemoryStream(reply));
        response = r.ReadByte();
        var owner = r.ReadUInt64();
        int members = r.ReadInt32();
        var ids = new ulong[members];
        for (int i = 0; i < members; i++) ids[i] = r.ReadUInt64();

        state = new LobbyState { Id = lobbyId, Owner = owner, Members = ids, Joined = true };
        _lobbies[lobbyId] = state;
        Log($"joined lobby {lobbyId}: owner {owner}, {members} member(s)");
        return true;
    }

    public static void LeaveLobby(ulong lobbyId)
    {
        _lobbies.Remove(lobbyId);
        Request(Op.LeaveLobby, w => w.Write(lobbyId));
    }

    public static LobbyState? GetLobby(ulong lobbyId)
        => _lobbies.TryGetValue(lobbyId, out var s) ? s : null;

    public static uint Connect(ulong peerId)
    {
        uint connId;
        lock (_conns)
        {
            connId = _nextConnId++;
            _conns[connId] = new Conn { Id = connId, RemoteId = peerId };
        }

        // The id is chosen here, not by the relay, so connection events that
        // arrive before the reply still have somewhere to land.
        Request(Op.Connect, w =>
        {
            w.Write(connId);
            w.Write(peerId);
        });
        return connId;
    }

    public static void Send(uint connId, byte[] data, int flags)
    {
        SendFrame(FrameType.Data, Channel(connId, 0, flags, data));
    }

    private static byte[] Channel(uint connId, int channel, int flags, byte[] data)
    {
        var buf = new byte[16 + data.Length];
        BitConverter.TryWriteBytes(buf.AsSpan(0), connId);
        BitConverter.TryWriteBytes(buf.AsSpan(4), channel);
        BitConverter.TryWriteBytes(buf.AsSpan(8), flags);
        BitConverter.TryWriteBytes(buf.AsSpan(12), data.Length);
        data.CopyTo(buf.AsSpan(16));
        return buf;
    }

    public static void Close(uint connId, int reason, string debug)
    {
        lock (_conns) _conns.Remove(connId);
        Request(Op.Close, w =>
        {
            w.Write(connId);
            w.Write(reason);
            w.WriteString(debug);
        }, timeoutMs: 2000);
    }

    public static Conn? GetConn(uint connId)
    {
        lock (_conns) return _conns.TryGetValue(connId, out var c) ? c : null;
    }

    public static void WriteString(this BinaryWriter w, string? s)
    {
        var bytes = System.Text.Encoding.UTF8.GetBytes(s ?? string.Empty);
        w.Write((ushort)Math.Min(bytes.Length, ushort.MaxValue));
        w.Write(bytes, 0, Math.Min(bytes.Length, ushort.MaxValue));
    }

    public static string ReadShortString(this BinaryReader r)
    {
        int n = r.ReadUInt16();
        return System.Text.Encoding.UTF8.GetString(r.ReadBytes(n));
    }
}
