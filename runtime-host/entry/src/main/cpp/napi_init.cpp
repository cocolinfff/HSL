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
#ifdef HSL_PACKED_ENGINE
#include "hsl_engine_api.h"
// The engine is not linked into the HAP in this build: every entry point comes
// from the runtime pack through hsl_elf.
#define godot_init g_hsl_engine_api.godot_init
#define godot_touch g_hsl_engine_api.godot_touch
#define godot_mouse g_hsl_engine_api.godot_mouse
#define godot_key g_hsl_engine_api.godot_key
#define godot_resize g_hsl_engine_api.godot_resize
#define godot_window_event g_hsl_engine_api.godot_window_event
#endif
#include <hilog/log.h>
#include <napi/native_api.h>
#include <native_window/external_window.h>
#include <rawfile/raw_file_manager.h>
#include <dlfcn.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cstdint>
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


// Extracts resources/rawfile/dotnet/* into <dir>/dotnet once per payload build,
// so the CoreCLR channel installs as a single HAP.
static bool hsl_extract_dotnet(const std::string &files_dir) {
	const std::string marker_path = files_dir + "/dotnet.version";
	const std::string target = files_dir + "/dotnet";
	RawDir *raw = OH_ResourceManager_OpenRawDir(resourceManager, "rawfile/dotnet");
	if (raw == nullptr) {
		return false;
	}
	int count = OH_ResourceManager_GetRawFileCount(raw);
	std::string want = std::to_string(count);
	std::string have;
	FILE *mf = fopen(marker_path.c_str(), "rb");
	if (mf != nullptr) {
		char mb[32] = { 0 };
		size_t mn = fread(mb, 1, sizeof(mb) - 1, mf);
		fclose(mf);
		have.assign(mb, mn);
	}
	if (have == want) {
		OH_ResourceManager_CloseRawDir(raw);
		return true;
	}
	mkdir(target.c_str(), 0777);
	for (int i = 0; i < count; i++) {
		const char *name = OH_ResourceManager_GetRawFileName(raw, i);
		if (name == nullptr) {
			continue;
		}
		RawFile *rf = OH_ResourceManager_OpenRawFile(resourceManager, (std::string("rawfile/dotnet/") + name).c_str());
		if (rf == nullptr) {
			continue;
		}
		const std::string out_path = target + "/" + name;
		FILE *out = fopen(out_path.c_str(), "wb");
		if (out != nullptr) {
			char buf[65536];
			int rd = 0;
			while ((rd = OH_ResourceManager_ReadRawFile(rf, buf, sizeof(buf))) > 0) {
				fwrite(buf, 1, (size_t)rd, out);
			}
			fclose(out);
		}
		OH_ResourceManager_CloseRawFile(rf);
	}
	OH_ResourceManager_CloseRawDir(raw);
	FILE *mw = fopen(marker_path.c_str(), "wb");
	if (mw != nullptr) {
		fwrite(want.data(), 1, want.size(), mw);
		fclose(mw);
	}
	fprintf(stderr, "[hsl] dotnet payload extracted: %d files -> %s\n", count, target.c_str());
	fflush(stderr);
	return true;
}

// Reads <files>/launch.json written by GameAbility and prepares the engine launch:
// command line (HSL_CL_ARGS_FILE) plus the HSL_* environment hooks.
static void hsl_prepare_launch() {
	// context.filesDir is per-module (…/haps/entry/files) even for a single-module
	// app, so probe both locations.
	static const char *kFiles = "/data/storage/el2/base/files";
	static const char *kCandidates[] = {
		"/data/storage/el2/base/haps/entry/files/launch.json",
		"/data/storage/el2/base/files/launch.json",
	};
	FILE *f = nullptr;
	std::string launch_path;
	for (const char *cand : kCandidates) {
		f = fopen(cand, "rb");
		if (f != nullptr) {
			launch_path = cand;
			break;
		}
	}
	if (f == nullptr) {
		fprintf(stderr, "[hsl] launch.json not found\n");
		fflush(stderr);
		return;
	}
	std::string json;
	char buf[1024];
	size_t n;
	while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
		json.append(buf, n);
	}
	fclose(f);

	const std::string pck = json_field(json, "pckPath");
	const std::string mods = json_field(json, "modsDir");
	const std::string save = json_field(json, "saveDir");
	const std::string logs = json_field(json, "logDir");
	const std::string extra = json_field(json, "extraArgs");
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
	std::string args_dir = launch_path.substr(0, launch_path.rfind('/'));
	const std::string args_path = args_dir + "/cl_args.txt";
	// directory the engine can hand to hostfxr.
	// CoreCLR channel: the managed payload and the .NET natives ship together in
	// the HAP libs directory (OHOS only allows dlopen from there).
	const std::string channel = json_field(json, "channel");
	if (channel == "coreclr" || channel == "beta") {
		static const char *kDotnetLibs = "/data/storage/el1/bundle/libs/arm64";
		setenv("HSL_MANAGED_DIR", kDotnetLibs, 1);
		setenv("HSL_DOTNET_LIBS", kDotnetLibs, 1);
		setenv("HSL_FORCE_DOTNET", "1", 1);
		// hostpolicy resolves libcoreclr.so by soname, and OHOS' loader does not
		// search the HAP libs dir for bare names. Promote the .NET natives here so
		// the name lookup hits an already-mapped library.
		static const char *kPreload[] = {
			"libstdc++.so.6", "libgcc_s.so.1", "libhostfxr.so", "libhostpolicy.so",
			"libclrjit.so", "libclrgc.so", "libclrgcexp.so", "libcoreclr.so",
			"libSystem.Native.so", "libSystem.Globalization.Native.so",
			"libSystem.IO.Compression.Native.so", "libSystem.Net.Security.Native.so",
			"libSystem.Security.Cryptography.Native.OpenSsl.so",
		};
		for (const char *lib : kPreload) {
			const std::string path = std::string(kDotnetLibs) + "/" + lib;
			if (dlopen(path.c_str(), RTLD_NOW | RTLD_GLOBAL) == nullptr) {
				fprintf(stderr, "[hsl] preload %s: %s\n", lib, dlerror());
			}
		}
		{
			const std::string probe = std::string(kDotnetLibs) + "/sts2.dll";
			fprintf(stderr, "[hsl] managed probe %s -> %d\n", probe.c_str(),
					access(probe.c_str(), R_OK) == 0 ? 1 : 0);
		}
		// hostfxr/hostpolicy own diagnostics (COREHOST_TRACE) are the only way to
		// see why runtime resolution fails.
		{
			const std::string trace = args_dir + "/hostfxr.log";
			setenv("COREHOST_TRACE", "1", 1);
			setenv("COREHOST_TRACE_VERBOSITY", "4", 1);
			setenv("COREHOST_TRACEFILE", trace.c_str(), 1);
		}
		fflush(stderr);
		fprintf(stderr, "[hsl] dotnet dir=%s\n", kDotnetLibs);
		fflush(stderr);
	}
	FILE *out = fopen(args_path.c_str(), "wb");
	if (out != nullptr) {
		if (!pck.empty()) {
			fprintf(out, "--main-pack\n%s\n", pck.c_str());
		}
		fprintf(out, "--print-fps\n");
		if (!extra.empty()) {
			fprintf(out, "%s\n", extra.c_str());
		}
		fclose(out);
		setenv("HSL_CL_ARGS_FILE", args_path.c_str(), 1);
	}
	fprintf(stderr, "[hsl] launch pck=%s mods=%s save=%s\n", pck.c_str(), mods.c_str(), save.c_str());
}

static napi_value NAPI_Global_setup(napi_env env, napi_callback_info info) {
	size_t argc = 1;
	napi_value args[1] = { nullptr };
	if (napi_ok != napi_get_cb_info(env, info, &argc, args, nullptr, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "GetContext napi_get_cb_info failed");
		return nullptr;
	}
	char allowed_permissions[2048];
	if (napi_ok != napi_get_value_string_utf8(env, args[0], &allowed_permissions[0], 2048, nullptr)) {
		OH_LOG_ERROR(LOG_APP, "Get array length failed");
		return nullptr;
	}
	hsts_host_boot();
	hsl_prepare_launch();

#ifdef HSL_PACKED_ENGINE
	{
		char pack_err[256] = { 0 };
		if (!hsl_engine_load_pack(pack_err, sizeof(pack_err))) {
			OH_LOG_ERROR(LOG_APP, "HSL runtime pack unusable: %{public}s", pack_err);
			return nullptr;
		}
		OH_LOG_INFO(LOG_APP, "HSL engine from pack %{public}s", hsl_engine_pack_id());
	}
#endif

	godot_init(resourceManager, nativeWindow, windowId, windowWidth, windowHeight, &allowed_permissions[0]);
	initialized = true;
	return nullptr;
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
