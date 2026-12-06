// Api.cs -- the hand-written half of the Steamworks.NET replacement.
//
// These are the members that actually do something: they translate a Steam call
// into something the relay can answer. Everything else (streams, UGC, stats,
// inventory) is generated stubs that return defaults, because the port never
// uses them.
//
// The shape follows the original closely on purpose. The game was written
// against specific signatures, callback semantics and even specific oddities
// (a CallResult always fires on the next RunCallbacks, never inline), and
// diverging here is how you get a join that hangs instead of failing.
//
// MIT license; see LICENSE.

using System.Runtime.InteropServices;

namespace Steamworks;

public static class Shim
{
    /// <summary>
    /// Byte-wise equality for handle structs. Their only field is the handle, so
    /// this is what the original operator did, without generating one comparison
    /// operator per handle type.
    /// </summary>
    public static bool EqualsByBytes<T>(T a, T b) where T : unmanaged
    {
        var sa = MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in a));
        var sb = MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in b));
        return sa.SequenceEqual(sb);
    }
}

internal static class Dispatch
{
    private static readonly Queue<Action> Deferred = new();
    private static ulong _nextHandle = 1;

    public static ulong NextHandle() => _nextHandle++;

    /// <summary>Run later, from inside RunCallbacks, like a real async answer.</summary>
    public static void Queue(Action action) => Deferred.Enqueue(action);

    public static void RunDeferred()
    {
        // One bad callback must not unwind the game's frame: these run inside
        // SteamAPI.RunCallbacks(), which the game calls from its own update loop
        // and does not guard. An exception here aborts whatever join or menu
        // action queued it, leaving the UI stuck on its loading screen.
        int n = Deferred.Count;
        for (int i = 0; i < n; i++)
        {
            var action = Deferred.Dequeue();
            try { action(); }
            catch (Exception ex) { Bridge.Log("callback threw: " + ex.GetType().Name + ": " + ex.Message); }
        }
    }

    private static readonly List<Action> StashedCallbacks = new();

    /// <summary>
    /// Same reasoning as <see cref="Complete{T}"/>: a state change can arrive
    /// before the game has registered its Callback. Hold it instead of dropping
    /// it, and deliver on the next pump once a handler exists.
    /// </summary>
    internal static void ConnectionState(SteamNetConnectionStatusChangedCallback_t ev)
    {
        if (Callback<SteamNetConnectionStatusChangedCallback_t>.HasHandlers())
        {
            Callback<SteamNetConnectionStatusChangedCallback_t>.Fire(ev);
            return;
        }

        lock (StashedCallbacks)
            StashedCallbacks.Add(() => Callback<SteamNetConnectionStatusChangedCallback_t>.Fire(ev));
    }

    internal static void FlushStashedCallbacks()
    {
        Action[] pending;
        lock (StashedCallbacks)
        {
            if (StashedCallbacks.Count == 0) return;
            pending = StashedCallbacks.ToArray();
            StashedCallbacks.Clear();
        }

        Bridge.Log($"delivering {pending.Length} held steam callback(s)");
        foreach (var action in pending) Queue(action);
    }

    private static readonly Dictionary<ulong, Action> Stashed = new();

    /// <summary>
    /// Hand a result to whoever is waiting for it -- or hold it.
    ///
    /// The game does not register its CallResult in the same breath as the call
    /// that produces the handle: the join runs on a task, and the registration
    /// happens a few instructions later on that task's thread. Delivering on the
    /// next frame therefore races the registration, and losing that race used to
    /// drop the result entirely (the UI then waits forever on a join that already
    /// succeeded at the relay).
    /// </summary>
    internal static void Complete<T>(ulong handle, T value)
    {
        if (CallResult<T>.Has(handle))
        {
            Queue(() => CallResult<T>.Fire(handle, value));
            return;
        }

        lock (Stashed) Stashed[handle] = () => CallResult<T>.Fire(handle, value);
    }

    /// <summary>Called by CallResult.Set: deliver anything that arrived early.</summary>
    internal static void FlushStashed(ulong handle)
    {
        Action? action = null;
        lock (Stashed)
        {
            if (Stashed.TryGetValue(handle, out action)) Stashed.Remove(handle);
        }
        if (action is not null) Queue(action);
    }
}

/// <summary>
/// Steam's callback registration. One static list per payload type, filled by
/// <see cref="SteamAPI.RunCallbacks"/> through <see cref="Dispatch"/>.
/// </summary>
public sealed class Callback<T> : IDisposable
{
    public delegate void DispatchDelegate(T param);

    private static readonly List<DispatchDelegate> Handlers = new();
    private readonly bool _gameServer;
    private DispatchDelegate? _handler;

    // Real Steamworks.NET takes (handler, bGameServer). The game passes both, so
    // matching the two-argument shape is not optional: a one-argument ctor looks
    // identical in the call site and fails at load with MissingMethodException.
    public Callback(DispatchDelegate func, bool bGameServer)
    {
        _gameServer = bGameServer;
        _handler = func;
        lock (Handlers) Handlers.Add(func);
        Dispatch.FlushStashedCallbacks();
    }

    internal static bool HasHandlers()
    {
        lock (Handlers) return Handlers.Count > 0;
    }

    public Callback(DispatchDelegate func) : this(func, false) { }

    public static Callback<T> Create(DispatchDelegate func) => new(func, false);

    public static Callback<T> CreateGameServer(DispatchDelegate func) => new(func, true);

    public bool IsGameServer => _gameServer;

    public void Register(DispatchDelegate func)
    {
        _handler = func;
        lock (Handlers) Handlers.Add(func);
    }

    public void Unregister()
    {
        if (_handler is null) return;
        lock (Handlers) Handlers.Remove(_handler);
        _handler = null;
    }

    public void Dispose() => Unregister();

    internal static void Fire(T value)
    {
        DispatchDelegate[] copy;
        lock (Handlers) copy = Handlers.ToArray();
        foreach (var h in copy)
        {
            try { h(value); }
            catch (Exception ex) { Bridge.Log("callback threw: " + ex.GetType().Name + ": " + ex.Message); }
        }
    }
}

public sealed class CallResult<T> : IDisposable
{
    public delegate void APIDispatchDelegate(T param, bool bIOFailure);

    private static readonly Dictionary<ulong, APIDispatchDelegate> Pending = new();
    private ulong _handle;

    // The delegate lives on the instance, not in Set's arguments. The game does
    // CallResult<T>.Create(handler) and then Set(call, null): a Set that stored
    // its argument verbatim registered a null handler, so the result was
    // delivered to nobody and the join screen waited forever.
    private APIDispatchDelegate? _callback;

    public CallResult() { }
    public CallResult(APIDispatchDelegate func) => _callback = func;

    /// <summary>Real shape: Create takes only the handler, then Set binds a call.</summary>
    public static CallResult<T> Create(APIDispatchDelegate? func) =>
        func is null ? new CallResult<T>() : new CallResult<T>(func);

    public SteamAPICall_t Handle => new(_handle);

    public void Set(SteamAPICall_t hAPICall, APIDispatchDelegate? func)
    {
        if (func is not null) _callback = func;

        _handle = hAPICall.m_SteamAPICall;
        if (_callback is not null)
        {
            lock (Pending) Pending[_handle] = _callback;
        }

        Dispatch.FlushStashed(_handle);
    }

    internal static bool Has(ulong handle)
    {
        lock (Pending) return Pending.ContainsKey(handle);
    }

    public bool IsActive() => _handle != 0;

    public void Cancel()
    {
        lock (Pending) Pending.Remove(_handle);
        _handle = 0;
    }

    public void Dispose() => Cancel();

    internal static void Fire(ulong handle, T value)
    {
        APIDispatchDelegate? func = null;
        lock (Pending)
        {
            Pending.Remove(handle, out func);
        }

        if (func is null)
        {
            Bridge.Log($"no handler pending for steam call {handle}");
            return;
        }

        try { func(value, false); }
        catch (Exception ex) { Bridge.Log("call result threw: " + ex.GetType().Name + ": " + ex.Message); }
    }
}

public static class SteamAPI
{
    public static bool IsSteamRunning() => Bridge.IsConnected || Bridge.Connect(out _);

    public static ESteamAPIInitResult InitEx(out string error)
    {
        if (Bridge.Connect(out error)) return ESteamAPIInitResult.k_ESteamAPIInitResult_OK;
        return ESteamAPIInitResult.k_ESteamAPIInitResult_NoSteamClient;
    }

    public static void RunCallbacks()
    {
        Bridge.Pump();
        Dispatch.RunDeferred();
    }

    public static void Shutdown() => Bridge.Disconnect();
}

public static class SteamUser
{
    public static CSteamID GetSteamID() => new(Bridge.SelfId);
}

public static class SteamFriends
{
    public static string GetPersonaName() => Bridge.Persona;

    public static int GetFriendCount(EFriendFlags iFriendFlags) => Bridge.Friends.Length;

    public static CSteamID GetFriendByIndex(int iFriend, EFriendFlags iFriendFlags)
    {
        var friends = Bridge.Friends;
        return iFriend >= 0 && iFriend < friends.Length ? new CSteamID(friends[iFriend].Id) : CSteamID.Nil;
    }

    public static string GetFriendPersonaName(CSteamID steamIDFriend)
        => Bridge.FindFriend(steamIDFriend.m_SteamID)?.Name ?? string.Empty;

    public static EPersonaState GetFriendPersonaState(CSteamID steamIDFriend)
        => Bridge.FindFriend(steamIDFriend.m_SteamID)?.State ?? EPersonaState.k_EPersonaStateOffline;

    public static bool GetFriendGamePlayed(CSteamID steamIDFriend, out FriendGameInfo_t pFriendGameInfo)
    {
        pFriendGameInfo = default;
        var friend = Bridge.FindFriend(steamIDFriend.m_SteamID);
        if (friend is null || !friend.InApp) return false;

        pFriendGameInfo.m_gameID.m_GameID = Bridge.AppId;
        pFriendGameInfo.m_steamIDLobby = new CSteamID(friend.Lobby);
        return true;
    }

    public static bool SetRichPresence(string pchKey, string pchValue) => true;
    public static void ClearRichPresence() { }
    public static void ActivateGameOverlayInviteDialog(CSteamID steamIDLobby) { }
    public static void ActivateGameOverlayToWebPage(string pchURL, EActivateGameOverlayToWebPageMode eMode) { }
}

public static class SteamMatchmaking
{
    public static SteamAPICall_t JoinLobby(CSteamID steamIDLobby)
    {
        // Blocking on purpose: the game expects to know immediately after this
        // whether the lobby was joined, and the relay's answer is one round trip.
        bool ok = Bridge.JoinLobby(steamIDLobby.m_SteamID, out _, out var response);
        ulong handle = Dispatch.NextHandle();

        Dispatch.Queue(() => Dispatch.Complete(handle, new LobbyEnter_t
        {
            m_ulSteamIDLobby = steamIDLobby.m_SteamID,
            m_EChatRoomEnterResponse = ok ? response : 2u,
        }));

        return new SteamAPICall_t(handle);
    }

    public static void LeaveLobby(CSteamID steamIDLobby) => Bridge.LeaveLobby(steamIDLobby.m_SteamID);

    public static SteamAPICall_t CreateLobby(ELobbyType eLobbyType, int cMaxMembers)
    {
        Console.WriteLine("[hsts] SteamMatchmaking.CreateLobby is not supported yet (host from the PC)");
        ulong handle = Dispatch.NextHandle();
        Dispatch.Queue(() => Dispatch.Complete(handle, new LobbyCreated_t
        {
            m_eResult = EResult.k_EResultFail,
            m_ulSteamIDLobby = 0,
        }));
        return new SteamAPICall_t(handle);
    }

    public static CSteamID GetLobbyOwner(CSteamID steamIDLobby)
        => Bridge.GetLobby(steamIDLobby.m_SteamID) is { } lobby ? new CSteamID(lobby.Owner) : CSteamID.Nil;

    public static int GetNumLobbyMembers(CSteamID steamIDLobby)
        => Bridge.GetLobby(steamIDLobby.m_SteamID)?.Members.Length ?? 0;

    public static CSteamID GetLobbyMemberByIndex(CSteamID steamIDLobby, int iMember)
    {
        var lobby = Bridge.GetLobby(steamIDLobby.m_SteamID);
        return lobby is not null && iMember >= 0 && iMember < lobby.Members.Length
            ? new CSteamID(lobby.Members[iMember])
            : CSteamID.Nil;
    }

    public static bool SetLobbyType(CSteamID steamIDLobby, ELobbyType eLobbyType) => true;
}

public static class SteamNetworkingUtils
{
    public static void InitRelayNetworkAccess() { }
}

public static class SteamApps
{
    public static bool GetCurrentBetaName(out string pchName, int cchNameBufferSize)
    {
        // Matches BranchPatches.ReportPublicBeta: the port tracks the Steam
        // public-beta build, and the host compares branch names for equality.
        pchName = "public-beta";
        return true;
    }
}

public static class SteamUtils
{
    public static bool IsOverlayEnabled() => false;
    public static string GetSteamUILanguage() => "schinese";
    public static bool IsSteamInBigPictureMode() => false;
    public static bool IsSteamRunningOnSteamDeck() => false;
    public static bool ShowFloatingGamepadTextInput(EFloatingGamepadTextInputMode eKeyboardMode, int nTextFieldXPosition, int nTextFieldYPosition, int nTextFieldWidth, int nTextFieldHeight) => false;
    public static bool DismissFloatingGamepadTextInput() => true;
}

public static class SteamNetworkingSockets
{
    public static HSteamNetConnection ConnectP2P(
        ref SteamNetworkingIdentity identityRemote,
        int nRemoteVirtualPort,
        int nOptions,
        SteamNetworkingConfigValue_t[] pOptions)
    {
        uint connId = Bridge.Connect(identityRemote.GetSteamID64());
        Console.WriteLine($"[hsts] steam p2p connect {connId} -> {identityRemote.GetSteamID64()}");
        return new HSteamNetConnection(connId);
    }

    public static EResult AcceptConnection(HSteamNetConnection hConn) => EResult.k_EResultOK;

    public static bool CloseConnection(HSteamNetConnection hPeer, int nReason, string pszDebug, bool bEnableLinger)
    {
        Bridge.Close(hPeer.m_HSteamNetConnection, nReason, pszDebug ?? string.Empty);
        return true;
    }

    // Hosting from the port needs the relay to own the listen socket; until
    // then the only supported host is the PC, so this reports nothing usable.
    public static HSteamListenSocket CreateListenSocketP2P(int nLocalVirtualPort, int nOptions, SteamNetworkingConfigValue_t[] pOptions)
        => new(0);

    public static bool CloseListenSocket(HSteamListenSocket hSocket) => true;

    public static EResult SendMessageToConnection(
        HSteamNetConnection hConn, IntPtr pData, uint cbData, int nSendFlags, out long pOutMessageNumber)
    {
        var data = new byte[cbData];
        Marshal.Copy(pData, data, 0, (int)cbData);
        Bridge.Send(hConn.m_HSteamNetConnection, data, nSendFlags);
        pOutMessageNumber = 0;
        return EResult.k_EResultOK;
    }

    public static int ReceiveMessagesOnConnection(HSteamNetConnection hConn, IntPtr[] ppOutMessages, int nMaxMessages)
    {
        var conn = Bridge.GetConn(hConn.m_HSteamNetConnection);
        if (conn is null) return 0;

        int count = 0;
        lock (conn.Inbox)
        {
            while (count < nMaxMessages && conn.Inbox.Count > 0)
            {
                var msg = conn.Inbox.Dequeue();
                ppOutMessages[count++] = SteamNetworkingMessage_t.Allocate(msg, conn.RemoteId);
            }
        }
        return count;
    }
}

/// <summary>
/// Steam identity. Hand-written because <see cref="IsValid"/> is not a
/// declaration: the friends list drops every lobby whose SteamID reports
/// invalid, so a generated `default!` stub silently hides all joinable friends.
/// </summary>
public struct CSteamID : IEquatable<CSteamID>
{
    public static readonly CSteamID Nil = default;

    public ulong m_SteamID;

    public CSteamID(ulong value) { m_SteamID = value; }
    public CSteamID(AccountID_t accountId, EUniverse universe, EAccountType type)
    {
        m_SteamID = ((ulong)universe << 56) | ((ulong)type << 52) | accountId.m_AccountID;
    }

    public bool IsValid() => m_SteamID != 0;

    public bool BIndividualAccount() => GetEAccountType() == EAccountType.k_EAccountTypeIndividual;

    public uint GetAccountID() => (uint)(m_SteamID & 0xFFFFFFFF);

    public EAccountType GetEAccountType() => (EAccountType)((m_SteamID >> 52) & 0xF);

    public EUniverse GetEUniverse() => (EUniverse)(m_SteamID >> 56);

    public bool Equals(CSteamID other) => m_SteamID == other.m_SteamID;
    public override bool Equals(object? other) => other is CSteamID id && Equals(id);
    public override int GetHashCode() => m_SteamID.GetHashCode();
    public static bool operator ==(CSteamID a, CSteamID b) => a.m_SteamID == b.m_SteamID;
    public static bool operator !=(CSteamID a, CSteamID b) => a.m_SteamID != b.m_SteamID;
    public override string ToString() => m_SteamID.ToString();
}

public struct SteamNetworkingIdentity
{
    private ulong _steamId64;
    public ESteamNetworkingIdentityType m_eType;

    public void SetSteamID(CSteamID steamID) { _steamId64 = steamID.m_SteamID; m_eType = ESteamNetworkingIdentityType.k_ESteamNetworkingIdentityType_SteamID; }
    public CSteamID GetSteamID() => new(_steamId64);
    public void SetSteamID64(ulong steamID) { _steamId64 = steamID; m_eType = ESteamNetworkingIdentityType.k_ESteamNetworkingIdentityType_SteamID; }
    public ulong GetSteamID64() => _steamId64;

    internal static SteamNetworkingIdentity FromSteamId(ulong id) => new() { _steamId64 = id, m_eType = ESteamNetworkingIdentityType.k_ESteamNetworkingIdentityType_SteamID };
}

public struct SteamNetConnectionInfo_t
{
    public SteamNetworkingIdentity m_identityRemote;
    public ESteamNetworkingConnectionState m_eState;
    public int m_eEndReason;
    internal string m_szEndDebugValue;

    public string m_szEndDebug
    {
        get => m_szEndDebugValue ?? string.Empty;
        set => m_szEndDebugValue = value;
    }

    public string m_szConnectionDescription
    {
        get => m_eState.ToString();
        set { }
    }
}

public struct SteamNetConnectionStatusChangedCallback_t
{
    public HSteamNetConnection m_hConn;
    public SteamNetConnectionInfo_t m_info;
    public ESteamNetworkingConnectionState m_eOldState;
}

/// <summary>
/// A message received from the relay.
///
/// The game reads this with Marshal.PtrToStructure, so what
/// ReceiveMessagesOnConnection hands back has to be a real native structure whose
/// m_pData points at a separate payload buffer. Returning a bare payload pointer
/// (the obvious shortcut) makes the game interpret game bytes as a struct and
/// copy from a garbage address -- an access violation inside the frame loop.
/// </summary>
[StructLayout(LayoutKind.Sequential)]
public struct SteamNetworkingMessage_t
{
    public IntPtr m_pData;
    public int m_cbSize;
    public HSteamNetConnection m_conn;
    public SteamNetworkingIdentity m_identityPeer;
    public long m_nConnUserData;
    public long m_usecTimeReceived;
    public long m_nMessageNumber;
    public IntPtr m_pfnFreeData;
    public int m_nChannel;
    public int m_nFlags;
    public long m_nUserData;
    public ushort m_idxLane;
    public ushort _pad1__;

    public static SteamNetworkingMessage_t FromIntPtr(IntPtr pointer)
        => pointer == IntPtr.Zero ? default : Marshal.PtrToStructure<SteamNetworkingMessage_t>(pointer);

    internal static IntPtr Allocate(Bridge.Message message, ulong peerId)
    {
        var payload = Marshal.AllocHGlobal(message.Data.Length);
        Marshal.Copy(message.Data, 0, payload, message.Data.Length);

        var native = new SteamNetworkingMessage_t
        {
            m_pData = payload,
            m_cbSize = message.Data.Length,
            m_nChannel = message.Channel,
            m_nFlags = message.Flags,
            m_identityPeer = SteamNetworkingIdentity.FromSteamId(peerId),
        };

        var pointer = Marshal.AllocHGlobal(Marshal.SizeOf<SteamNetworkingMessage_t>());
        Marshal.StructureToPtr(native, pointer, false);
        return pointer;
    }

    /// <summary>Frees the payload, as Steam's instance Release does.</summary>
    public void Release()
    {
        if (m_pData != IntPtr.Zero) Marshal.FreeHGlobal(m_pData);
        m_pData = IntPtr.Zero;
        m_cbSize = 0;
    }

    /// <summary>Frees the payload and the message structure itself.</summary>
    public static void Release(IntPtr pointer)
    {
        if (pointer == IntPtr.Zero) return;

        var message = FromIntPtr(pointer);
        if (message.m_pData != IntPtr.Zero) Marshal.FreeHGlobal(message.m_pData);
        Marshal.FreeHGlobal(pointer);
    }
}
