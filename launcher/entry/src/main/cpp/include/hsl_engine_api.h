// The engine entry-point table.
//
// HSL 3.0 never links libgodot.so into the HAP: hsl_runtime.cpp maps it out of
// the runtime zip (via hsl_elf_loader) and fills this table, and every `godot_*`
// call in napi_init.cpp goes through it. Adding an entry is how the NAPI surface
// grows without ever touching the linker again.

#pragma once

#include "bridge_openharmony.h"

#include <cstddef>
#include <cstdint>

struct HslEngineApi {
	int64_t (*godot_init)(NativeResourceManager *, void *, int32_t, int64_t, int64_t, const char *);
	void (*godot_touch)(GodotTouchEvent *, int);
	void (*godot_mouse)(GodotMouseEvent *);
	void (*godot_key)(GodotKeyEvent *);
	void (*godot_resize)(uint32_t, uint32_t);
	void (*godot_window_event)(int32_t);

	// Engine-side helper reached from ArkTS (<path> size in bytes, -1 = missing).
	// Optional: it is an engine patch, so a plain upstream libgodot.so does not
	// export it and the NAPI wrapper has to answer -1 instead of crashing.
	long long (*hsl_path_size)(const char *path);
};

extern HslEngineApi g_hsl_engine_api;

// Resolves the runtime directory (or unpacks the runtime zip into it), maps every
// library with hsl_elf_loader and fills g_hsl_engine_api.
// Returns false and fills `err` when no usable runtime is installed.
bool hsl_engine_load_pack(char *err, size_t err_len);
bool hsl_engine_ready();
// The runtime that was loaded, e.g. "zip:/data/storage/el2/base/files/runtime/coreclr".
const char *hsl_engine_pack_id();
