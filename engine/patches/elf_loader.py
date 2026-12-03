#!/usr/bin/env python3
"""Route the engine's dynamic-library handling through hsl_elf when asked.

The runtime module can start the engine from a runtime pack (see
launcher/runtime/src/main/cpp/engine_loader.cpp). The engine itself still loads
GDExtensions (`sts2.so`, FMOD, Spine) with dlopen(), which OHOS refuses for
files outside the signed HAP. This patch adds an env-gated detour:

    HSL_ELF_LOADER=1  ->  open_dynamic_library / symbol lookup / close go
                          through the `hsl_elf_*` symbols exported by the host

Everything is resolved with dlsym(RTLD_DEFAULT) at call time, so a host that does
not export the symbols (the normal HAP build) keeps using dlopen unchanged.

Idempotent. Run before scripts/build_engine.py.
"""
from pathlib import Path
import os
import sys

ROOT = Path(__file__).resolve().parents[2]
ENGINE = Path(os.environ.get("HSL_ENGINE_SRC", ROOT / "build" / "engine-src"))
SRC = ENGINE / "drivers" / "unix" / "os_unix.cpp"

HELPERS = r'''
#if defined(OPENHARMONY_ENABLED)
// HSL runtime-pack support: the host may provide hsl_elf_* so libraries stored
// in the app sandbox can be loaded (OHOS refuses file-backed executable maps).
static bool hsl_elf_enabled() {
	static int cached = -1;
	if (cached == -1) {
		const char *v = getenv("HSL_ELF_LOADER");
		if ((v == nullptr || v[0] != '1') && getenv("HSL_PACK_LIBS") != nullptr) {
			cached = 1;
		} else {
			cached = (v != nullptr && v[0] == '1') ? 1 : 0;
		}
	}
	return cached == 1;
}

// libentry.so is loaded as a NAPI module, so its symbols are not in the global
// scope; resolve the hooks through an explicit handle (soname, then HAP path).
static void *hsl_elf_sym(const char *p_name) {
	void *sym = dlsym(RTLD_DEFAULT, p_name);
	if (sym != nullptr) {
		return sym;
	}
	static void *hsl_entry = nullptr;
	static bool hsl_tried = false;
	if (!hsl_tried) {
		hsl_tried = true;
		hsl_entry = dlopen("libentry.so", RTLD_NOW | RTLD_GLOBAL);
		if (hsl_entry == nullptr) {
			hsl_entry = dlopen("/data/storage/el1/bundle/libs/arm64/libentry.so", RTLD_NOW | RTLD_GLOBAL);
		}
	}
	return hsl_entry != nullptr ? dlsym(hsl_entry, p_name) : nullptr;
}

static void *hsl_elf_open(const char *p_path) {
	static void *(*fn)(const char *, char *, size_t) = nullptr;
	if (fn == nullptr) {
		fn = (void *(*)(const char *, char *, size_t))hsl_elf_sym("hsl_elf_open_dynamic_library");
	}
	if (fn == nullptr) {
		return nullptr;
	}
	char err[256] = {0};
	void *h = fn(p_path, err, sizeof(err));
	if (h == nullptr && err[0] != 0) {
		ERR_PRINT(vformat("HSL elf loader: %s", err));
	}
	return h;
}

static bool hsl_elf_owns(void *p_handle) {
	static int (*fn)(void *) = nullptr;
	if (fn == nullptr) {
		fn = (int (*)(void *))hsl_elf_sym("hsl_elf_handle_ok");
	}
	return fn != nullptr && fn(p_handle) == 1;
}

static void *hsl_elf_symbol(void *p_handle, const char *p_name) {
	static void *(*fn)(void *, const char *) = nullptr;
	if (fn == nullptr) {
		fn = (void *(*)(void *, const char *))hsl_elf_sym("hsl_elf_get_dynamic_library_symbol_handle");
	}
	return fn != nullptr ? fn(p_handle, p_name) : nullptr;
}
#endif
'''


def main() -> int:
    if not SRC.is_file():
        sys.exit(f"!! {SRC} missing")
    s = SRC.read_text(encoding="utf-8", errors="surrogateescape")
    if "hsl_elf_open" in s:
        print("  already patched")
        return 0

    anchor = "Error OS_Unix::open_dynamic_library("
    if anchor not in s:
        sys.exit("!! open_dynamic_library not found")
    s = s.replace(anchor, HELPERS + "\n" + anchor, 1)

    # Libraries shipped in the runtime pack are resolved by basename first.
    path_anchor = "	String path = p_path;\n"
    if path_anchor not in s:
        sys.exit("!! open_dynamic_library path init changed")
    s = s.replace(path_anchor, path_anchor + """
#if defined(OPENHARMONY_ENABLED)
	const char *hsl_pack_libs = getenv("HSL_PACK_LIBS");
	if (hsl_pack_libs != nullptr && hsl_elf_enabled()) {
		String hsl_candidate = String(hsl_pack_libs).path_join(p_path.get_file());
		if (FileAccess::exists(hsl_candidate)) {
			path = hsl_candidate;
		}
	}
#endif""", 1)

    # open_dynamic_library: try the loader first when enabled.
    open_anchor = "	ERR_FAIL_COND_V(!FileAccess::exists(path), ERR_FILE_NOT_FOUND);"
    if open_anchor not in s:
        sys.exit("!! open_dynamic_library body changed")
    s = s.replace(open_anchor, open_anchor + """
#if defined(OPENHARMONY_ENABLED)
	if (hsl_elf_enabled()) {
		void *hsl_handle = hsl_elf_open(path.utf8().get_data());
		if (hsl_handle != nullptr) {
			p_library_handle = hsl_handle;
			if (p_data != nullptr && p_data->r_resolved_path != nullptr) {
				*p_data->r_resolved_path = path;
			}
			return OK;
		}
	}
#endif""", 1)

    # close_dynamic_library: our handles are not dlopen handles.
    close_anchor = "Error OS_Unix::close_dynamic_library(void *p_library_handle) {"
    if close_anchor not in s:
        sys.exit("!! close_dynamic_library not found")
    s = s.replace(close_anchor, close_anchor + """
#if defined(OPENHARMONY_ENABLED)
	if (hsl_elf_owns(p_library_handle)) {
		// The loader keeps its objects alive for the process lifetime.
		return OK;
	}
#endif""", 1)

    # symbol lookup: same split.
    sym_anchor = "Error OS_Unix::get_dynamic_library_symbol_handle(void *p_library_handle, const String &p_name, void *&p_symbol_handle, bool p_optional) {"
    if sym_anchor not in s:
        sys.exit("!! get_dynamic_library_symbol_handle not found")
    s = s.replace(sym_anchor, sym_anchor + """
#if defined(OPENHARMONY_ENABLED)
	if (hsl_elf_owns(p_library_handle)) {
		void *hsl_symbol = hsl_elf_symbol(p_library_handle, p_name.utf8().get_data());
		if (hsl_symbol != nullptr) {
			p_symbol_handle = hsl_symbol;
			return OK;
		}
		if (!p_optional) {
			ERR_FAIL_V_MSG(ERR_CANT_OPEN, vformat("Symbol \\"%s\\" not found in library.", p_name));
		}
		p_symbol_handle = nullptr;
		return OK;
	}
#endif""", 1)

    SRC.write_text(s, encoding="utf-8", errors="surrogateescape")
    print(f"  patched {SRC}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
