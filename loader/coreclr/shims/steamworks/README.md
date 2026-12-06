# `Steamworks.NET.dll` shim (pure C#)

The game's own `Steamworks.NET.dll` is a win-x64 wrapper that P/Invokes
`steam_api64.dll`. There is no `steam_api64.dll` on OpenHarmony, so `NGame`
aborts during Steam bring-up. This project builds a **drop-in replacement with
the same assembly identity** (`Steamworks.NET, Version=1.0.0.0,
PublicKeyToken=null`) that speaks the HSL relay wire protocol over TCP instead,
so the game's IL binds to it unchanged.

| File | What it is |
|---|---|
| `Shim.csproj` | `net9.0` library, `AssemblyName=Steamworks.NET`, no package references, no absolute paths |
| `Api.cs` | the hand-written half: the Steam calls the game actually uses, translated into relay frames |
| `Bridge.cs` | the transport: a reader thread parses frames, `Pump()` raises callbacks on the game's thread inside `RunCallbacks` |
| `BacedDefaults.cs` | build-time baked relay address (`""` = read `HSTS_MP_HOST` at run time) |
| `gen/Types.g.cs`, `gen/Stubs.g.cs` | declarations (enum values, field names, handle types) and returning-defaults stubs for everything else |

`gen/` is machine output: it was emitted once from the declarations in the
game's real `Steamworks.NET.dll` (enum values, field names, struct layouts and
handle types), then checked in so a clean checkout builds without the game
installed. Regenerate it only when the game's copy of Steamworks.NET changes.

## Build

```bash
dotnet build loader/coreclr/shims/steamworks/Shim.csproj -c Release
# -> loader/coreclr/shims/steamworks/bin/Release/net9.0/Steamworks.NET.dll
```

`bin/` and `obj/` are git-ignored. `scripts/stage_dotnet.py` picks the DLL up
from `HSL_STEAMWORKS_SHIM` (default: the path above) and overwrites the
game's copy in the staged payload; neither the project nor the built DLL is
part of a release zip's managed set until that happens.

## Relay

The shim never talks to Valve. Every call becomes a request/response over TCP to
the HSL relay (`HSTS_MP_HOST`, default port `33772`), which is the same value
the direct ENet path uses — one setting covers both transports.

## License

MIT, same as HSL (`LICENSE` at the repository root). The declarations in `gen/`
were extracted from Steamworks.NET (MIT, © Riley Labrecque) as shipped inside
the user's own copy of the game; the hand-written halves and the transport are
HSL's. Nothing here contains or redistributes Valve's `steam_api64.dll`.
