// BacedDefaults.cs -- values baked at build time.
//
// Same idea as the host's HSTS_DEFAULT_MP_HOST: a development build should reach
// the relay on first launch, without depending on an environment variable
// surviving into managed code.
//
// The committed value is empty, which makes the shim fall back to the
// `HSTS_MP_HOST` environment variable at run time. Build with
// `HSTS_MP_HOST=<ip> dotnet build ...` (or rewrite `Value` by hand) to bake a
// relay address into the assembly instead; `scripts/stage_dotnet.py` copies
// whatever `HSL_STEAMWORKS_SHIM` points at, so a baked address is what ships.

namespace Steamworks;

internal static class BuiltHost
{
    public const string Value = "";
}
