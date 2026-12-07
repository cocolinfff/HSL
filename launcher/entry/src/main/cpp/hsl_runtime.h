// hsl_runtime.h — HSL 3.0: the whole runtime is one zip in the app sandbox.
//
// The HAP that ships with this file contains *libentry.so and nothing else*: no
// libgodot.so, no CoreCLR, no FMOD, no Spine, no .dll. Everything the game needs
// arrives as one plain zip:
//
//     <Download>/HSL/coreclr/hsl-runtime-coreclr.zip        (pushed once)
//         libs/     23 native libraries (stripped engine, CoreCLR, FMOD, Spine)
//         managed/  187 .dll + 4 .json (sts2.dll, GodotSharp, 0Harmony, BCL)
//
// On first launch the zip is unpacked to `<runtimeDir>` (el2 by default) and
// every native library is mapped by hsl_elf_loader (anonymous RW -> RX) because
// OHOS refuses dlopen() of a .so that did not come from a signed HAP. Subsequent
// launches skip the unpack (one stat pair against the `.ready` stamp) and go
// straight to mapping: 0 ms extraction, ~212 ms to a running engine.
#pragma once

#include <cstddef>
#include <string>

// Filled from GameAbility's launch.json (napi_init.cpp: hsl_prepare_launch).
// Only what the runtime itself needs lives here; every other field is turned
// into an environment variable or a command-line file by napi_init.cpp.
struct HslLaunchConfig {
	std::string instanceId;
	std::string channel;          // runtime channel: "coreclr" | "universal" | ...
	std::string pckPath;
	std::string modsDir;
	std::string saveDir;
	std::string logDir;
	std::string extraArgs;
	std::string runtimeDir;       // <userdata>/runtime/<channel>: holds libs/ + managed/
	std::string runtimeZipPath;   // archive to unpack into runtimeDir ("" = probe)
	std::string clArgs;           // verbatim argv from launch.json, '\n' separated
	std::string mpHost;           // LAN multiplayer target, folded into HSTS_MP_HOST
	std::string mpPort;
	std::string mpClientId;
};

// Defined in napi_init.cpp, filled before hsl_engine_load_pack() is called.
extern HslLaunchConfig g_hsl_launch;

// hsl_engine_load_pack() / hsl_engine_ready() / hsl_engine_pack_id() are declared
// in hsl_engine_api.h and implemented here (or by engine_loader.cpp in the legacy
// `HSL_LEGACY_RUNTIME_PACK` build), so napi_init.cpp is identical in both modes.
