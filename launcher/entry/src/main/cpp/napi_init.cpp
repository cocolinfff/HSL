/**************************************************************************/
/*  napi_init.cpp                                                         */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#include "bridge_openharmony.h"
#include "crash_guard.h"
#include "hsl_engine_api.h"
#include "hsl_runtime.h"
#include "pck_format.h"

// HSL 3.0 has exactly one engine-loading mode: the engine is never linked into
// this HAP, every entry point comes from libgodot.so mapped out of the runtime
// zip by hsl_elf_loader. There is no linked-engine and no AOT variant any more,
// so the calls below are plain through-the-table calls with no #ifdef.
#define godot_init g_hsl_engine_api.godot_init
#define godot_touch g_hsl_engine_api.godot_touch
#define godot_mouse g_hsl_engine_api.godot_mouse
#define godot_key g_hsl_engine_api.godot_key
#define godot_resize g_hsl_engine_api.godot_resize
#define godot_window_event g_hsl_engine_api.godot_window_event
#include <hilog/log.h>
#include <napi/native_api.h>
#include <native_window/external_window.h>
#include <rawfile/raw_file_manager.h>
#include <dlfcn.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cerrno>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3200
#define LOG_TAG "LIB_ENTRY"

static NativeResourceManager *resourceManager = nullptr;
static OHNativeWindow *nativeWindow = nullptr;
static int32_t windowId = -1;
static uint32_t windowWidth = 0;
static uint32_t windowHeight = 0;
static bool initialized = false;

static napi_value NAPI_Global_setResourceManager(napi_env env, napi_callback_info info) {
	size_t argc = 1;
	napi_value args[1] = { nullptr };
	if (napi_ok != napi_get_cb_info(env, info, &argc, args, nullptr, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "GetContext napi_get_cb_info failed");
		return nullptr;
	}
	resourceManager = OH_ResourceManager_InitNativeResourceManager(env, args[0]);
	return nullptr;
}

static napi_value NAPI_Global_setWindowId(napi_env env, napi_callback_info info) {
	if (windowId != -1) {
		OH_LOG_ERROR(LOG_APP, "Window id already exists");
		return nullptr;
	}
	size_t argc = 1;
	napi_value args[1] = { nullptr };
	if (napi_ok != napi_get_cb_info(env, info, &argc, args, nullptr, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "GetContext napi_get_cb_info failed");
		return nullptr;
	}
	if (napi_ok != napi_get_value_int32(env, args[0], &windowId)) {
		OH_LOG_ERROR(LOG_APP, "Get window id failed");
		return nullptr;
	}
	return nullptr;
}

static napi_value NAPI_Global_setSurfaceId(napi_env env, napi_callback_info info) {
	if (nativeWindow != nullptr) {
		OH_LOG_ERROR(LOG_APP, "Native window already exists");
		return nullptr;
	}
	size_t argc = 1;
	napi_value args[1] = { nullptr };
	if (napi_ok != napi_get_cb_info(env, info, &argc, args, nullptr, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "GetContext napi_get_cb_info failed");
		return nullptr;
	}
	int64_t surfaceId = 0;
	bool lossless = true;
	if (napi_ok != napi_get_value_bigint_int64(env, args[0], &surfaceId, &lossless)) {
		OH_LOG_ERROR(LOG_APP, "Get surface id failed");
		return nullptr;
	}
	OH_NativeWindow_CreateNativeWindowFromSurfaceId(surfaceId, &nativeWindow);
	return nullptr;
}

static napi_value NAPI_Global_changeSurface(napi_env env, napi_callback_info info) {
	if (nativeWindow == nullptr) {
		OH_LOG_ERROR(LOG_APP, "Native window does not exists");
		return nullptr;
	}
	size_t argc = 3;
	napi_value args[3] = { nullptr };

	if (napi_ok != napi_get_cb_info(env, info, &argc, args, nullptr, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "GetContext napi_get_cb_info failed");
		return nullptr;
	}
	int64_t surfaceId = 0;
	bool lossless = true;
	if (napi_ok != napi_get_value_bigint_int64(env, args[0], &surfaceId, &lossless)) {
		OH_LOG_ERROR(LOG_APP, "Get surface id failed");
		return nullptr;
	}
	if (napi_ok != napi_get_value_uint32(env, args[1], &windowWidth)) {
		OH_LOG_ERROR(LOG_APP, "Get width failed");
		return nullptr;
	}
	if (napi_ok != napi_get_value_uint32(env, args[2], &windowHeight)) {
		OH_LOG_ERROR(LOG_APP, "Get height failed");
		return nullptr;
	}
	if (initialized) {
		godot_resize(windowWidth, windowHeight);
	}
	return nullptr;
}

static napi_value NAPI_Global_destroySurface(napi_env env, napi_callback_info info) {
	if (nativeWindow == nullptr) {
		return nullptr;
	}
	OH_NativeWindow_DestroyNativeWindow(nativeWindow);
	nativeWindow = nullptr;
	return nullptr;
}

// `"key": ["a", "b"]` -> {"a", "b"}. Tolerant on purpose: launch.json is
// written by our own ArkTS, but a malformed file must not take the app down.
static std::vector<std::string> json_string_array(const std::string &json, const char *key) {
	std::vector<std::string> out;
	const std::string needle = std::string(1, '"') + key + std::string(1, '"');
	size_t k = json.find(needle);
	if (k == std::string::npos) {
		return out;
	}
	const size_t open = json.find('[', k + needle.size());
	if (open == std::string::npos) {
		return out;
	}
	size_t at = open + 1;
	while (at < json.size()) {
		const size_t q1 = json.find('"', at);
		if (q1 == std::string::npos) {
			break;
		}
		// A ']' before the next quote closes the array.
		const size_t close = json.find(']', at);
		if (close != std::string::npos && close < q1) {
			break;
		}
		std::string item;
		size_t q = q1 + 1;
		for (; q < json.size() && json[q] != '"'; q++) {
			if (json[q] == '\\' && q + 1 < json.size()) {
				q++;
			}
			item.push_back(json[q]);
		}
		out.push_back(item);
		at = q + 1;
	}
	return out;
}

static std::string json_field(const std::string &json, const char *key) {
	std::string needle = std::string(1, '"') + key + std::string(1, '"');
	size_t k = json.find(needle);
	if (k == std::string::npos) {
		return std::string();
	}
	size_t colon = json.find(':', k + needle.size());
	if (colon == std::string::npos) {
		return std::string();
	}
	size_t q1 = json.find('"', colon);
	if (q1 == std::string::npos) {
		return std::string();
	}
	std::string out;
	for (size_t q = q1 + 1; q < json.size() && json[q] != '"'; q++) {
		if (json[q] == '\\' && q + 1 < json.size()) {
			q++;
		}
		out.push_back(json[q]);
	}
	return out;
}

// `launch.json`'s `extraArgs` is one whitespace-separated string that carries two
// different things:
//
//   * internal sentinels that only select a runtime flavour - `generic-godot`
//     (the launcher's "not STS2" marker) and an optional `engine=<kind>`;
//   * real engine arguments typed by the user, which must reach the engine.
//
// They are split here: the sentinels are consumed, every other token is forwarded
// verbatim into cl_args.txt. The previous code only tested the string for the
// sentinel and then dropped the WHOLE string, so on a generic launch every user
// argument silently disappeared.
struct HslExtraArgs {
	std::vector<std::string> user;
	bool generic_godot = false;
	std::string engine_kind;
};

static HslExtraArgs hsl_parse_extra_args(const std::string &p_extra) {
	HslExtraArgs out;
	size_t at = 0;
	while (at < p_extra.size()) {
		while (at < p_extra.size() && (p_extra[at] == ' ' || p_extra[at] == '\t' ||
										 p_extra[at] == '\n' || p_extra[at] == '\r')) {
			at++;
		}
		if (at >= p_extra.size()) {
			break;
		}
		const size_t start = at;
		while (at < p_extra.size() && p_extra[at] != ' ' && p_extra[at] != '\t' &&
				p_extra[at] != '\n' && p_extra[at] != '\r') {
			at++;
		}
		std::string token = p_extra.substr(start, at - start);
		// Tolerate a quoted sentinel; user arguments keep their exact spelling.
		std::string bare = token;
		if (bare.size() >= 2 && bare.front() == '"' && bare.back() == '"') {
			bare = bare.substr(1, bare.size() - 2);
		}
		if (bare == "generic-godot" || bare == "--generic-godot") {
			out.generic_godot = true;
			continue;
		}
		if (bare.rfind("engine=", 0) == 0 && bare.size() > 7) {
			out.engine_kind = bare.substr(7);
			continue;
		}
		out.user.push_back(token);
	}
	return out;
}

// Which runtime family this launch is for. An explicit `engineKind` field in
// launch.json wins, then an `engine=<kind>` token, then the legacy sentinel; no
// hint at all is the STS2/CoreCLR default this HAP was built around.
static std::string hsl_resolve_engine_kind(const std::string &p_explicit,
		const HslExtraArgs &p_extra) {
	if (!p_explicit.empty()) {
		return p_explicit;
	}
	if (!p_extra.engine_kind.empty()) {
		return p_extra.engine_kind;
	}
	return p_extra.generic_godot ? std::string("generic-godot") : std::string("sts2");
}

// godot4 / godot3 / generic-godot / sts2 all speak the Godot argv dialect. A
// future Ren'Py/RPG Maker kind must not inherit `--print-fps`.
static bool hsl_engine_is_godot(const std::string &p_kind) {
	return p_kind.find("godot") != std::string::npos || p_kind == "sts2";
}

static bool hsl_tokens_have_prefix(const std::vector<std::string> &p_tokens,
		const char *p_prefix) {
	const std::string prefix(p_prefix);
	for (const std::string &token : p_tokens) {
		if (token.rfind(prefix, 0) == 0) {
			return true;
		}
	}
	return false;
}


// Recursive mkdir; only <files>/ exists when the app starts, everything the
// runtime needs below it is ours to create.
static bool hsl_mkdir_p(const std::string &path) {
	if (path.empty()) {
		return false;
	}
	size_t pos = 0;
	while (pos != std::string::npos) {
		const size_t slash = path.find('/', pos + 1);
		const std::string cur = path.substr(0, slash == std::string::npos ? path.size() : slash);
		if (!cur.empty() && cur != "/" && mkdir(cur.c_str(), 0777) != 0 && errno != EEXIST) {
			return false;
		}
		pos = slash;
	}
	return true;
}

static bool hsl_dir_writable(const char *dir) {
	return dir != nullptr && dir[0] != 0 && access(dir, W_OK) == 0;
}

// Reads <files>/launch.json written by GameAbility and prepares the engine launch:
// command line (HSL_CL_ARGS_FILE) plus the HSL_* environment hooks.
// --- remote Steam / relay helpers -------------------------------------------
// `HstsRelay.exe` speaks plain TCP, so a 300 ms non-blocking connect is enough
// to tell "relay is up" from "nobody is listening" without ever blocking boot.
static void hsl_parse_host_port(const std::string &p_value, std::string &r_host, int &r_port) {
	r_host = p_value;
	r_port = 33772;
	const size_t colon = p_value.rfind(':');
	if (colon != std::string::npos && colon + 1 < p_value.size()) {
		const std::string port = p_value.substr(colon + 1);
		if (!port.empty() && port.find_first_not_of("0123456789") == std::string::npos) {
			const int parsed = atoi(port.c_str());
			if (parsed > 0 && parsed < 65536) {
				r_host = p_value.substr(0, colon);
				r_port = parsed;
			}
		}
	}
}

static bool hsl_tcp_probe(const std::string &p_host, int p_port, int p_timeout_ms) {
	struct sockaddr_in addr;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_port = htons((uint16_t)p_port);
	if (inet_pton(AF_INET, p_host.c_str(), &addr.sin_addr) != 1) {
		return false; // IPv6 literals and hostnames are not probed
	}
	const int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0) {
		return false;
	}
	const int flags = fcntl(fd, F_GETFL, 0);
	fcntl(fd, F_SETFL, flags | O_NONBLOCK);
	bool ok = false;
	if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
		ok = true;
	} else if (errno == EINPROGRESS) {
		struct pollfd pfd = { fd, POLLOUT, 0 };
		if (poll(&pfd, 1, p_timeout_ms) == 1) {
			int err = 0;
			socklen_t len = sizeof(err);
			if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0) {
				ok = true;
			}
		}
	}
	close(fd);
	return ok;
}

// Optional CoreCLR environment for a single on-device A/B run, so a runtime knob
// is a file write instead of a HAP rebuild: `<userdata>/hsl_dotnet.env`, one
// `KEY=VALUE` per line, `#` comments and blank lines ignored. `<userdata>` is
// HSL_USER_DATA_DIR -- the same directory the hsl_*.on markers live in. It is
// read AFTER the defaults below (and after crash_guard.cpp's GC caps), so a test
// can flip or drop any of them. Only DOTNET_*/COMPlus_ are accepted: the file
// must not be able to rewrite PATH or the loader environment of the process.
// A missing file costs one failed fopen.
static void hsl_apply_dotnet_env(const char *p_dir) {
	if (p_dir == nullptr || p_dir[0] == 0) {
		return;
	}
	const std::string path = std::string(p_dir) + "/hsl_dotnet.env";
	FILE *f = fopen(path.c_str(), "rb");
	if (f == nullptr) {
		return;
	}
	auto trim = [](const std::string &p_s) {
		static const char *kWs = " \t\r\n";
		const size_t first = p_s.find_first_not_of(kWs);
		if (first == std::string::npos) {
			return std::string();
		}
		return p_s.substr(first, p_s.find_last_not_of(kWs) - first + 1);
	};
	char buf[512];
	while (fgets(buf, sizeof(buf), f) != nullptr) {
		std::string line(buf);
		if (line.find('\n') == std::string::npos && !feof(f)) {
			// Overlong line: drop the remainder rather than half-apply it.
			int c;
			while ((c = fgetc(f)) != EOF && c != '\n') {
			}
			fprintf(stderr, "[hsl] DOTNET env: line > %u bytes, skipped\n",
					(unsigned)sizeof(buf));
			continue;
		}
		const size_t hash = line.find('#');
		if (hash != std::string::npos) {
			line.resize(hash);
		}
		const size_t eq = line.find('=');
		if (eq == std::string::npos) {
			continue;
		}
		const std::string key = trim(line.substr(0, eq));
		const std::string value = trim(line.substr(eq + 1));
		if (key.empty()) {
			continue;
		}
		if (key.rfind("DOTNET_", 0) != 0 && key.rfind("COMPlus_", 0) != 0) {
			fprintf(stderr, "[hsl] DOTNET env: ignoring %s (not DOTNET_/COMPlus_)\n",
					key.c_str());
			continue;
		}
		setenv(key.c_str(), value.c_str(), 1);
		fprintf(stderr, "[hsl] DOTNET env override: %s=%s\n", key.c_str(), value.c_str());
	}
	fclose(f);
	fflush(stderr);
}

// Reads <files>/launch.json written by GameAbility and prepares the engine
// launch: where the runtime payload is (hsl_runtime.cpp turns that into mapped
// libraries), the command line (HSL_CL_ARGS_FILE) and the HSL_* environment
// hooks the engine patches read.
//
// HSL 3.0 contract - every field is optional, empty means "use the default":
//   channel         runtime channel ("coreclr" | "universal" | ...); selects
//                   <filesDir>/runtimes/<channel> and hsl-runtime-<channel>.zip
//   engineKind      optional runtime family hint ("sts2" | "godot4" | "godot3" |
//                   "renpy" | "rpgmaker" | "generic-godot"); absent = "sts2"
//   pckPath         the game pack
//   modsDir         per-instance mods directory
//   saveDir         user data directory (saves, markers)
//   logDir          where hostfxr.log / engine logs land
//   runtimeDir      where libs/ + managed/ live (or are unpacked to)
//   runtimeZipPath  hsl-runtime-<channel>.zip to unpack into runtimeDir
//   clArgs          string[]; when present it IS the command line
//   extraArgs       single string: whitespace-separated tokens. The sentinels
//                   `generic-godot` and `engine=<kind>` are consumed here; every
//                   other token is appended to the derived command line.
//   mpHost/mpPort/mpClientId  LAN multiplayer, folded into HSTS_MP_HOST
HslLaunchConfig g_hsl_launch;

static void hsl_prepare_launch() {
	// context.filesDir is per-module (…/haps/entry/files) even for a single-module
	// app, so probe both locations.
	static const char *kCandidates[] = {
		"/data/storage/el2/base/haps/entry/files/launch.json",
		"/data/storage/el2/base/files/launch.json",
	};
	FILE *f = nullptr;
	std::string launch_path;
	std::string engine_kind_field;
	for (const char *cand : kCandidates) {
		f = fopen(cand, "rb");
		if (f != nullptr) {
			launch_path = cand;
			break;
		}
	}
	if (f != nullptr) {
		std::string json;
		char buf[1024];
		size_t n;
		while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
			json.append(buf, n);
		}
		fclose(f);
		g_hsl_launch.instanceId = json_field(json, "instanceId");
		g_hsl_launch.channel = json_field(json, "channel");
		g_hsl_launch.pckPath = json_field(json, "pckPath");
		g_hsl_launch.modsDir = json_field(json, "modsDir");
		g_hsl_launch.saveDir = json_field(json, "saveDir");
		g_hsl_launch.logDir = json_field(json, "logDir");
		g_hsl_launch.extraArgs = json_field(json, "extraArgs");
		engine_kind_field = json_field(json, "engineKind");
		g_hsl_launch.runtimeDir = json_field(json, "runtimeDir");
		g_hsl_launch.runtimeZipPath = json_field(json, "runtimeZipPath");
		g_hsl_launch.mpHost = json_field(json, "mpHost");
		g_hsl_launch.mpPort = json_field(json, "mpPort");
		g_hsl_launch.mpClientId = json_field(json, "mpClientId");
		for (const std::string &arg : json_string_array(json, "clArgs")) {
			if (arg.empty()) {
				continue;
			}
			if (!g_hsl_launch.clArgs.empty()) {
				g_hsl_launch.clArgs += "\n";
			}
			g_hsl_launch.clArgs += arg;
		}
	} else {
		fprintf(stderr, "[hsl] launch.json not found, using defaults\n");
		fflush(stderr);
	}

	// One channel in 3.0. An old launch.json that still says "beta" is treated as
	// coreclr instead of silently starting nothing.
	if (g_hsl_launch.channel.empty() || g_hsl_launch.channel == "beta") {
		g_hsl_launch.channel = "coreclr";
	}

	std::string args_dir;
	if (!launch_path.empty()) {
		args_dir = launch_path.substr(0, launch_path.rfind('/'));
	} else {
		static const char *kFilesCandidates[] = {
			"/data/storage/el2/base/haps/entry/files",
			"/data/storage/el2/base/files",
		};
		for (const char *cand : kFilesCandidates) {
			if (access(cand, W_OK) == 0) {
				args_dir = cand;
				break;
			}
		}
	}

	const std::string &mods = g_hsl_launch.modsDir;
	const std::string &save = g_hsl_launch.saveDir;
	const std::string &logs = g_hsl_launch.logDir;

	// Runtime family plus the actionable part of `extraArgs`. The engine kind only
	// gates argv/environment decisions that do not apply to every runtime; it never
	// makes us drop a user argument.
	const HslExtraArgs extra = hsl_parse_extra_args(g_hsl_launch.extraArgs);
	const std::string engine_kind = hsl_resolve_engine_kind(engine_kind_field, extra);
	const bool sts2 = engine_kind == "sts2";
	const bool godot_argv = hsl_engine_is_godot(engine_kind);

	if (!mods.empty()) {
		setenv("HSL_MODS_DIR", mods.c_str(), 1);
		// The game resolves its mods folder relative to the working directory /
		// executable path, so run from the instance directory.
		const std::string instance_root = mods.substr(0, mods.rfind('/'));
		if (!instance_root.empty()) {
			// The C# game derives its mods directory from the executable path.
			const std::string fake_exe = instance_root + "/SlayTheSpire2.ohos";
			setenv("HSL_EXEC_PATH", fake_exe.c_str(), 1);
		}
		if (!instance_root.empty() && chdir(instance_root.c_str()) == 0) {
			fprintf(stderr, "[hsl] cwd=%s\n", instance_root.c_str());
			fflush(stderr);
		}
	}
	if (!save.empty()) {
		setenv("HSL_USER_DATA_DIR", save.c_str(), 1);
	}
	if (!logs.empty()) {
		setenv("HSL_LOG_DIR", logs.c_str(), 1);
	}
	if (!args_dir.empty()) {
		// The Steam Relay shim logs to $HSTS_FILES_DIR/steam_shim.log.
		setenv("HSTS_FILES_DIR", args_dir.c_str(), 1);
	}

	// LAN / HstsRelay multiplayer target. HslLanMultiplayer (built-in mod) and the
	// pure-C# Steam Relay shim read `HSTS_MP_HOST` as one `host[:port]` string, so
	// fold the separate port field into it here (IPv6 literals already carry a
	// colon and are left alone).
	std::string effective_mp_host = g_hsl_launch.mpHost;
	if (!effective_mp_host.empty() && !g_hsl_launch.mpPort.empty() &&
			effective_mp_host.find(':') == std::string::npos) {
		effective_mp_host += ":" + g_hsl_launch.mpPort;
	}
	if (!effective_mp_host.empty()) {
		setenv("HSL_MP_HOST", effective_mp_host.c_str(), 1);
		setenv("HSTS_MP_HOST", effective_mp_host.c_str(), 1);
	}
	if (!g_hsl_launch.mpPort.empty()) {
		setenv("HSL_MP_PORT", g_hsl_launch.mpPort.c_str(), 1);
		setenv("HSTS_MP_PORT", g_hsl_launch.mpPort.c_str(), 1);
	}
	if (!g_hsl_launch.mpClientId.empty()) {
		setenv("HSL_MP_CLIENT_ID", g_hsl_launch.mpClientId.c_str(), 1);
	}
	if (!effective_mp_host.empty() || !g_hsl_launch.mpPort.empty() ||
			!g_hsl_launch.mpClientId.empty()) {
		fprintf(stderr, "[hsl] mp host=%s port=%s clientId=%s\n", effective_mp_host.c_str(),
				g_hsl_launch.mpPort.c_str(), g_hsl_launch.mpClientId.c_str());
		fflush(stderr);
	}

	// CoreCLR scratch space. hostfxr and the runtime create temp files, and the
	// sandbox has nothing pointing at a writable TMPDIR by default. <files>/tmp is
	// what loader/probe proved writable and is per-instance, so concurrent
	// instances do not collide.
	if (!args_dir.empty()) {
		const std::string tmp_dir = args_dir + "/tmp";
		if (hsl_mkdir_p(tmp_dir)) {
			setenv("TMPDIR", tmp_dir.c_str(), 1);
			setenv("TMP", tmp_dir.c_str(), 1);
			setenv("TEMP", tmp_dir.c_str(), 1);
		} else {
			fprintf(stderr, "[hsl] WARN: tmp dir %s not creatable (%s)\n", tmp_dir.c_str(),
					strerror(errno));
		}
		if (!hsl_dir_writable(getenv("HOME"))) {
			setenv("HOME", args_dir.c_str(), 1);
		}
	}

	// The env block loader/probe proved on device (coreclr_initialize + managed
	// delegate ran), minus the probe's 512 MiB heap caps. The real cap is set
	// earlier, in crash_guard.cpp hsts_host_boot() (DOTNET_GCHeapHardLimit /
	// GCRegionRange = 100000000 hex = 4 GiB), because the region GC's default
	// 256 GB reservation is what the sandbox refuses. Nothing here overrides it.
	// Only the STS2/CoreCLR runtime has managed assemblies for this to force. A
	// pure GDScript Godot runtime (or a future Ren'Py/RPG Maker runtime) must not
	// inherit it, or gd_mono would try to bring up hostfxr that is not there.
	if (sts2) {
		setenv("HSL_FORCE_DOTNET", "1", 1);
	} else {
		unsetenv("HSL_FORCE_DOTNET");
	}
	fprintf(stderr, "[hsl] engine kind=%s sts2=%d godot_argv=%d user-extra=%u\n",
			engine_kind.c_str(), sts2 ? 1 : 0, godot_argv ? 1 : 0,
			(unsigned)extra.user.size());
	fflush(stderr);
	setenv("DOTNET_SYSTEM_GLOBALIZATION_INVARIANT", "1", 1); // OHOS ships no ICU
	// In invariant mode .NET still rejects culture *names* it cannot find
	// ("en-US is an invalid culture identifier.") because PredefinedCulturesOnly
	// defaults to on. A fresh instance starts on en-US, the game throws, its
	// error dialog throws again (CultureNotFoundException) and the app exits.
	// Allowing arbitrary names keeps them usable as invariant placeholders.
	setenv("DOTNET_SYSTEM_GLOBALIZATION_PREDEFINED_CULTURES_ONLY", "0", 1);
	setenv("DOTNET_EnableDiagnostics", "0", 1);       // no EventPipe/IPC socket
	setenv("DOTNET_EnableWriteXorExecute", "0", 1);   // double-map/memfd path is refused
	setenv("DOTNET_gcServer", "0", 1);                // workstation GC
	setenv("DOTNET_gcConcurrent", "0", 1);            // no background GC threads
	setenv("DOTNET_GCNoAffinitize", "1", 1);          // no affinity probing
	setenv("DOTNET_GCHeapCount", "1", 1);
	// LAST, and only when a test asked for it: <userdata>/hsl_dotnet.env can
	// flip/undo everything above without rebuilding this HAP (see the helper).
	hsl_apply_dotnet_env(getenv("HSL_USER_DATA_DIR"));

	// hostfxr/hostpolicy's own trace: the only way to see why runtime resolution
	// fails. Opt-in (HSL_DOTNET_TRACE=1) - a verbosity-4 trace costs a few MB of
	// log and start-up time on every launch - and it lands in the instance log dir
	// so it survives the run.
	{
		const char *trace_env = getenv("HSL_DOTNET_TRACE");
		const bool trace = trace_env != nullptr && trace_env[0] != 0 && strcmp(trace_env, "0") != 0;
		if (trace && !args_dir.empty()) {
			const std::string log_dir = hsl_dir_writable(logs.c_str()) ? logs : args_dir;
			const std::string trace_path = log_dir + "/hostfxr.log";
			setenv("COREHOST_TRACE", "1", 1);
			setenv("COREHOST_TRACE_VERBOSITY", "4", 1);
			setenv("COREHOST_TRACEFILE", trace_path.c_str(), 1);
			fprintf(stderr, "[hsl] COREHOST_TRACE=1 -> %s\n", trace_path.c_str());
		} else {
			unsetenv("COREHOST_TRACE");
			unsetenv("COREHOST_TRACEFILE");
		}
	}
	fprintf(stderr, "[hsl] runtime dir=%s zip=%s\n", g_hsl_launch.runtimeDir.c_str(),
			g_hsl_launch.runtimeZipPath.c_str());
	fprintf(stderr, "[hsl] dotnet tmp=%s\n",
			getenv("TMPDIR") != nullptr ? getenv("TMPDIR") : "(unset)");
	fflush(stderr);

	if (args_dir.empty()) {
		fprintf(stderr, "[hsl] no writable files dir, engine command line not written\n");
		fflush(stderr);
		return;
	}

	const std::string args_path = args_dir + "/cl_args.txt";
	FILE *out = fopen(args_path.c_str(), "wb");
	if (out != nullptr) {
		if (!g_hsl_launch.clArgs.empty()) {
			// launch.json named the command line: use it verbatim, one argv entry
			// per line (the engine's HSL_CL_ARGS_FILE reader is line based).
			fprintf(out, "%s\n", g_hsl_launch.clArgs.c_str());
		} else {
			if (!g_hsl_launch.pckPath.empty()) {
				fprintf(out, "--main-pack\n%s\n", g_hsl_launch.pckPath.c_str());
			}
			// `--print-fps` is a Godot engine flag; Ren'Py/RPG Maker runtimes would
			// only choke on it.
			if (godot_argv) {
				fprintf(out, "--print-fps\n");
			}
			if (sts2) {
				// Steam bring-up. CoreCLR loads the pure C# Steam Relay shim
				// (Steamworks.NET.dll), which drives `HstsRelay.exe` over TCP. With no
				// relay configured the missing `steam_api64` native would abort startup,
				// so the offline switch is the safe default; with a relay configured we
				// let the game try for real.
				bool force_steam_off = true;
				if (hsl_tokens_have_prefix(extra.user, "--force-steam")) {
					force_steam_off = false; // the caller (launch.json extraArgs) decided
				} else if (!effective_mp_host.empty()) {
					// Probe first: a dead relay must not turn into a Steam error modal.
					std::string relay_host;
					int relay_port = 33772;
					hsl_parse_host_port(effective_mp_host, relay_host, relay_port);
					const bool relay_up = hsl_tcp_probe(relay_host, relay_port, 300);
					fprintf(stderr, "[hsl] steam relay %s:%d %s; %s\n", relay_host.c_str(), relay_port,
							relay_up ? "reachable" : "unreachable",
							relay_up ? "Steam enabled" : "falling back to --force-steam=off");
					fflush(stderr);
					force_steam_off = !relay_up;
				}
				if (force_steam_off) {
					fprintf(out, "--force-steam=off\n");
				}
			}
			// Every real user argument, whatever the runtime family.
			for (const std::string &arg : extra.user) {
				fprintf(out, "%s\n", arg.c_str());
			}
		}
		fclose(out);
		setenv("HSL_CL_ARGS_FILE", args_path.c_str(), 1);
		fprintf(stderr, "[hsl] cl_args -> %s\n", args_path.c_str());
	}
	fprintf(stderr, "[hsl] launch pck=%s mods=%s save=%s\n", g_hsl_launch.pckPath.c_str(),
			g_hsl_launch.modsDir.c_str(), g_hsl_launch.saveDir.c_str());
	fflush(stderr);
}

// Returns "" on success, or a human-readable error string. The ArkTS side shows
// that string instead of a bare black screen / hard crash, and godot_init() is
// never entered unless the whole runtime (zip unpack + ELF loader + RW->RX) came
// up cleanly.
static napi_value NAPI_Global_setup(napi_env env, napi_callback_info info) {
	auto fail = [env](const char *msg) -> napi_value {
		napi_value out = nullptr;
		napi_create_string_utf8(env, msg != nullptr ? msg : "setup failed", NAPI_AUTO_LENGTH, &out);
		return out;
	};
	size_t argc = 1;
	napi_value args[1] = { nullptr };
	if (napi_ok != napi_get_cb_info(env, info, &argc, args, nullptr, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "GetContext napi_get_cb_info failed");
		return fail("napi_get_cb_info failed");
	}
	if (argc < 1 || args[0] == nullptr) {
		OH_LOG_ERROR(LOG_APP, "setup called without arguments");
		return fail("missing setup arguments");
	}
	char allowed_permissions[2048];
	if (napi_ok != napi_get_value_string_utf8(env, args[0], &allowed_permissions[0], 2048, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "Get array length failed");
		return fail("allowed_permissions is not a string");
	}
	hsts_host_boot();
	hsl_prepare_launch();

	// HSL 3.0: the engine is never linked in. hsl_runtime.cpp resolves the
	// runtime directory (or unpacks the runtime zip into it), maps every library
	// with hsl_elf_loader and fills g_hsl_engine_api.
	{
		char pack_err[512] = { 0 };
		if (!hsl_engine_load_pack(pack_err, sizeof(pack_err))) {
			OH_LOG_ERROR(LOG_APP, "HSL runtime unusable: %{public}s", pack_err);
			return fail(pack_err[0] != 0 ? pack_err : "HSL runtime unusable");
		}
		OH_LOG_INFO(LOG_APP, "HSL engine from %{public}s", hsl_engine_pack_id());
	}

	if (godot_init == nullptr) {
		OH_LOG_ERROR(LOG_APP, "the runtime entry library did not export godot_init");
		return fail("the runtime entry library did not export godot_init");
	}
	godot_init(resourceManager, nativeWindow, windowId, windowWidth, windowHeight, &allowed_permissions[0]);
	initialized = true;
	napi_value out = nullptr;
	napi_create_string_utf8(env, "", 0, &out);
	return out;
}

static napi_value NAPI_Global_inputTouch(napi_env env, napi_callback_info info) {
	if (!initialized) {
		return nullptr;
	}
	size_t argc = 1;
	napi_value args[1] = { nullptr };
	if (napi_ok != napi_get_cb_info(env, info, &argc, args, nullptr, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "GetContext napi_get_cb_info failed");
		return nullptr;
	}
	uint32_t array_length = 0;
	if (napi_ok != napi_get_array_length(env, args[0], &array_length)) {
		OH_LOG_ERROR(LOG_APP, "Get array length failed");
		return nullptr;
	}

	std::vector<GodotTouchEvent> events;

	for (int i = 0; i < array_length; i++) {
		napi_value element;
		if (napi_ok != napi_get_element(env, args[0], i, &element)) {
			OH_LOG_ERROR(LOG_APP, "Get array element failed");
			return nullptr;
		}

		napi_value event_type;
		if (napi_ok != napi_get_named_property(env, element, "type", &event_type)) {
			OH_LOG_ERROR(LOG_APP, "Get event type failed");
			return nullptr;
		}

		int32_t event_type_int;
		if (napi_ok != napi_get_value_int32(env, event_type, &event_type_int)) {
			OH_LOG_ERROR(LOG_APP, "Get event type int failed");
			return nullptr;
		}

		napi_value event_id;
		if (napi_ok != napi_get_named_property(env, element, "id", &event_id)) {
			OH_LOG_ERROR(LOG_APP, "Get event id failed");
			return nullptr;
		}

		int32_t event_id_int;
		if (napi_ok != napi_get_value_int32(env, event_id, &event_id_int)) {
			OH_LOG_ERROR(LOG_APP, "Get event id int failed");
			return nullptr;
		}

		napi_value event_x;
		if (napi_ok != napi_get_named_property(env, element, "x", &event_x)) {
			OH_LOG_ERROR(LOG_APP, "Get event x failed");
			return nullptr;
		}

		double event_x_double;
		if (napi_ok != napi_get_value_double(env, event_x, &event_x_double)) {
			OH_LOG_ERROR(LOG_APP, "Get event x double failed");
			return nullptr;
		}

		napi_value event_y;
		if (napi_ok != napi_get_named_property(env, element, "y", &event_y)) {
			OH_LOG_ERROR(LOG_APP, "Get event y failed");
			return nullptr;
		}

		double event_y_double;
		if (napi_ok != napi_get_value_double(env, event_y, &event_y_double)) {
			OH_LOG_ERROR(LOG_APP, "Get event y double failed");
			return nullptr;
		}

		GodotTouchEvent event;
		event.type = event_type_int;
		event.id = event_id_int;
		event.x = event_x_double;
		event.y = event_y_double;
		events.push_back(event);
	}
	godot_touch(&events[0], events.size());
	return nullptr;
}

static napi_value NAPI_Global_sendWindowEvent(napi_env env, napi_callback_info info) {
	if (!initialized) {
		return nullptr;
	}

	size_t argc = 1;
	napi_value args[1] = { nullptr };

	if (napi_ok != napi_get_cb_info(env, info, &argc, args, nullptr, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "GetContext napi_get_cb_info failed");
		return nullptr;
	}
	int32_t event = 0;
	if (napi_ok != napi_get_value_int32(env, args[0], &event)) {
		OH_LOG_ERROR(LOG_APP, "Get event id failed");
		return nullptr;
	}
	godot_window_event(event);
	return nullptr;
}

static napi_value NAPI_Global_inputKey(napi_env env, napi_callback_info info) {
	if (!initialized) {
		return nullptr;
	}
	size_t argc = 1;
	napi_value args[1] = { nullptr };
	if (napi_ok != napi_get_cb_info(env, info, &argc, args, nullptr, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "GetContext napi_get_cb_info failed");
		return nullptr;
	}

	napi_value element = args[0];

	napi_value code;
	if (napi_ok != napi_get_named_property(env, element, "code", &code)) {
		OH_LOG_ERROR(LOG_APP, "Get code failed");
		return nullptr;
	}

	uint32_t code_uint;
	if (napi_ok != napi_get_value_uint32(env, code, &code_uint)) {
		OH_LOG_ERROR(LOG_APP, "Get code int failed");
		return nullptr;
	}

	napi_value unicode;
	if (napi_ok != napi_get_named_property(env, element, "unicode", &unicode)) {
		OH_LOG_ERROR(LOG_APP, "Get unicode failed");
		return nullptr;
	}

	uint32_t unicode_uint;
	if (napi_ok != napi_get_value_uint32(env, unicode, &unicode_uint)) {
		OH_LOG_ERROR(LOG_APP, "Get unicode int failed");
		return nullptr;
	}

	napi_value pressed;
	if (napi_ok != napi_get_named_property(env, element, "pressed", &pressed)) {
		OH_LOG_ERROR(LOG_APP, "Get pressed failed");
		return nullptr;
	}

	bool pressed_bool;
	if (napi_ok != napi_get_value_bool(env, pressed, &pressed_bool)) {
		OH_LOG_ERROR(LOG_APP, "Get pressed bool failed");
		return nullptr;
	}

	napi_value alt;
	if (napi_ok != napi_get_named_property(env, element, "alt", &alt)) {
		OH_LOG_ERROR(LOG_APP, "Get alt failed");
		return nullptr;
	}

	bool alt_bool;
	if (napi_ok != napi_get_value_bool(env, alt, &alt_bool)) {
		OH_LOG_ERROR(LOG_APP, "Get alt bool failed");
		return nullptr;
	}

	napi_value ctrl;
	if (napi_ok != napi_get_named_property(env, element, "ctrl", &ctrl)) {
		OH_LOG_ERROR(LOG_APP, "Get ctrl failed");
		return nullptr;
	}

	bool ctrl_bool;
	if (napi_ok != napi_get_value_bool(env, ctrl, &ctrl_bool)) {
		OH_LOG_ERROR(LOG_APP, "Get ctrl bool failed");
		return nullptr;
	}

	napi_value shift;
	if (napi_ok != napi_get_named_property(env, element, "shift", &shift)) {
		OH_LOG_ERROR(LOG_APP, "Get shift failed");
		return nullptr;
	}

	bool shift_bool;
	if (napi_ok != napi_get_value_bool(env, shift, &shift_bool)) {
		OH_LOG_ERROR(LOG_APP, "Get shift bool failed");
		return nullptr;
	}

	napi_value meta;
	if (napi_ok != napi_get_named_property(env, element, "meta", &meta)) {
		OH_LOG_ERROR(LOG_APP, "Get meta failed");
		return nullptr;
	}

	bool meta_bool;
	if (napi_ok != napi_get_value_bool(env, meta, &meta_bool)) {
		OH_LOG_ERROR(LOG_APP, "Get meta bool failed");
		return nullptr;
	}

	GodotKeyEvent event;
	event.code = code_uint;
	event.unicode = unicode_uint;
	event.pressed = pressed_bool;
	event.alt = alt_bool;
	event.ctrl = ctrl_bool;
	event.shift = shift_bool;
	event.meta = meta_bool;
	godot_key(&event);
	return nullptr;
}

static napi_value NAPI_Global_inputMouse(napi_env env, napi_callback_info info) {
	if (!initialized) {
		return nullptr;
	}
	size_t argc = 1;
	napi_value args[1] = { nullptr };
	if (napi_ok != napi_get_cb_info(env, info, &argc, args, nullptr, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "GetContext napi_get_cb_info failed");
		return nullptr;
	}

	napi_value element = args[0];

	napi_value type;
	if (napi_ok != napi_get_named_property(env, element, "type", &type)) {
		OH_LOG_ERROR(LOG_APP, "Get type failed");
		return nullptr;
	}

	uint32_t type_uint;
	if (napi_ok != napi_get_value_uint32(env, type, &type_uint)) {
		OH_LOG_ERROR(LOG_APP, "Get type int failed");
		return nullptr;
	}

	napi_value button;
	if (napi_ok != napi_get_named_property(env, element, "button", &button)) {
		OH_LOG_ERROR(LOG_APP, "Get button failed");
		return nullptr;
	}

	uint32_t button_uint;
	if (napi_ok != napi_get_value_uint32(env, button, &button_uint)) {
		OH_LOG_ERROR(LOG_APP, "Get button int failed");
		return nullptr;
	}

	napi_value mask;
	if (napi_ok != napi_get_named_property(env, element, "mask", &mask)) {
		OH_LOG_ERROR(LOG_APP, "Get mask failed");
		return nullptr;
	}

	uint32_t mask_uint;
	if (napi_ok != napi_get_value_uint32(env, mask, &mask_uint)) {
		OH_LOG_ERROR(LOG_APP, "Get mask int failed");
		return nullptr;
	}

	napi_value x;
	if (napi_ok != napi_get_named_property(env, element, "x", &x)) {
		OH_LOG_ERROR(LOG_APP, "Get x failed");
		return nullptr;
	}

	double x_double;
	if (napi_ok != napi_get_value_double(env, x, &x_double)) {
		OH_LOG_ERROR(LOG_APP, "Get x double failed");
		return nullptr;
	}

	napi_value y;
	if (napi_ok != napi_get_named_property(env, element, "y", &y)) {
		OH_LOG_ERROR(LOG_APP, "Get y failed");
		return nullptr;
	}

	double y_double;
	if (napi_ok != napi_get_value_double(env, y, &y_double)) {
		OH_LOG_ERROR(LOG_APP, "Get y double failed");
		return nullptr;
	}

	GodotMouseEvent event;
	event.type = type_uint;
	event.button = button_uint;
	event.mask = mask_uint;
	event.x = x_double;
	event.y = y_double;
	if (type_uint != 2) {
		OH_LOG_INFO(LOG_APP, "hsts mouse type=%{public}u button=%{public}u mask=%{public}u x=%{public}d y=%{public}d",
				type_uint, button_uint, mask_uint, (int)x_double, (int)y_double);
	}
	godot_mouse(&event);
	return nullptr;
}

// <path> size in bytes, -1 when it does not exist. Used by the launcher UI to
// size the install/space checks without another ArkTS file-system round trip.
// The engine patch (libgodot.so) is used when the runtime has already booted;
// before that - and on builds without the patch - libentry.so answers the same
// question with a plain POSIX stat(), so the UI never sees a spurious -1.
static napi_value NAPI_Global_hslPathSize(napi_env env, napi_callback_info info) {
	size_t argc = 1;
	napi_value args[1] = { nullptr };
	napi_value out = nullptr;
	double size = -1.0;
	if (napi_ok == napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) && argc >= 1 &&
			args[0] != nullptr) {
		char path[4096] = { 0 };
		size_t len = 0;
		if (napi_ok == napi_get_value_string_utf8(env, args[0], path, sizeof(path), &len)) {
			if (g_hsl_engine_api.hsl_path_size != nullptr) {
				size = (double)g_hsl_engine_api.hsl_path_size(path);
			} else {
				struct stat st {};
				if (stat(path, &st) == 0 && S_ISREG(st.st_mode)) size = (double)st.st_size;
			}
		}
	}
	napi_create_double(env, size, &out);
	return out;
}

// "astc" | "desktop" | "unknown" for a game PCK, in a few milliseconds even on a
// 1.6 GB pack (header + directory + ~16 `.ctex` headers only).
static napi_value NAPI_Global_hslInspectPckTextureFormat(napi_env env, napi_callback_info info) {
	size_t argc = 1;
	napi_value args[1] = { nullptr };
	napi_value out = nullptr;
	std::string verdict = "unknown";
	if (napi_ok == napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) && argc >= 1) {
		char path[4096] = { 0 };
		size_t len = 0;
		if (napi_ok == napi_get_value_string_utf8(env, args[0], path, sizeof(path), &len)) {
			verdict = hsl::pck_texture_format(path);
		}
	}
	napi_create_string_utf8(env, verdict.c_str(), verdict.size(), &out);
	return out;
}

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
	napi_property_descriptor desc[] = {
		{ "setResourceManager", nullptr, NAPI_Global_setResourceManager, nullptr, nullptr, nullptr, napi_default,
				nullptr },
		{ "setSurfaceId", nullptr, NAPI_Global_setSurfaceId, nullptr, nullptr, nullptr, napi_default, nullptr },
		{ "changeSurface", nullptr, NAPI_Global_changeSurface, nullptr, nullptr, nullptr, napi_default, nullptr },
		{ "destroySurface", nullptr, NAPI_Global_destroySurface, nullptr, nullptr, nullptr, napi_default, nullptr },
		{ "setup", nullptr, NAPI_Global_setup, nullptr, nullptr, nullptr, napi_default, nullptr },
		{ "inputTouch", nullptr, NAPI_Global_inputTouch, nullptr, nullptr, nullptr, napi_default, nullptr },
		{ "hslPathSize", nullptr, NAPI_Global_hslPathSize, nullptr, nullptr, nullptr, napi_default, nullptr },
		{ "hslInspectPckTextureFormat", nullptr, NAPI_Global_hslInspectPckTextureFormat, nullptr, nullptr,
				nullptr, napi_default, nullptr },
		{ "setWindowId", nullptr, NAPI_Global_setWindowId, nullptr, nullptr, nullptr, napi_default, nullptr },
		{ "sendWindowEvent", nullptr, NAPI_Global_sendWindowEvent, nullptr, nullptr, nullptr, napi_default, nullptr },
		{ "inputKey", nullptr, NAPI_Global_inputKey, nullptr, nullptr, nullptr, napi_default, nullptr },
		{ "inputMouse", nullptr, NAPI_Global_inputMouse, nullptr, nullptr, nullptr, napi_default, nullptr }
	};
	napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
	return exports;
}
EXTERN_C_END

static napi_module demoModule = {
	.nm_version = 1,
	.nm_flags = 0,
	.nm_filename = nullptr,
	.nm_register_func = Init,
	.nm_modname = "entry",
	.nm_priv = ((void *)0),
	.reserved = { 0 },
};

extern "C" __attribute__((constructor)) void RegisterEntryModule(void) {
	napi_module_register(&demoModule);
}
