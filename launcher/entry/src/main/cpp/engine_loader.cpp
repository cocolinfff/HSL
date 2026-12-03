// Starts the engine from a runtime pack.
//
// The pack lives in the public HSL directory (the shell installs it there), so
// this module stays ~1 MB: nothing but the loader, the OHOS platform bindings and
// this file are installed. Libraries are mapped into anonymous memory by
// hsl_elf, because OHOS refuses file-backed executable mappings outside the HAP.
//
// Two hooks are exported for the engine patch (`engine/patches/elf_loader.py`):
// `hsl_elf_open_dynamic_library` / `hsl_elf_get_dynamic_library_symbol_handle`,
// which make the engine's GDExtension loading (`sts2.so`, FMOD, Spine) use the
// same loader instead of dlopen().

#include "hsl_engine_api.h"
#include "hsl_elf.h"

#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

HslEngineApi g_hsl_engine_api = {};

namespace {

char g_pack_id[128] = {0};
char g_pack_libs[512] = {0};
bool g_ready = false;

const char *kCandidateRoots[] = {
	"/storage/Users/currentUser/Download/HSL/runtimes",
	"/storage/media/100/local/files/Docs/Download/HSL/runtimes",
	"/data/storage/el2/base/files/runtimes",
};

bool file_exists(const char *p)
{
	struct stat st {};
	return stat(p, &st) == 0 && S_ISREG(st.st_mode);
}

std::string read_file(const std::string &path, size_t limit = 8192)
{
	std::string out;
	FILE *f = fopen(path.c_str(), "rb");
	if (f == nullptr) {
		return out;
	}
	char buf[1024];
	size_t n;
	while ((n = fread(buf, 1, sizeof(buf), f)) > 0 && out.size() < limit) {
		out.append(buf, n);
	}
	fclose(f);
	return out;
}

// Minimal `"id" : "value"` extraction; active.json is a tiny fixed-shape file.
std::string json_id(const std::string &text)
{
	size_t k = text.find("\"id\"");
	if (k == std::string::npos) {
		return std::string();
	}
	size_t colon = text.find(':', k);
	if (colon == std::string::npos) {
		return std::string();
	}
	size_t q1 = text.find('"', colon);
	if (q1 == std::string::npos) {
		return std::string();
	}
	size_t q2 = text.find('"', q1 + 1);
	if (q2 == std::string::npos) {
		return std::string();
	}
	return text.substr(q1 + 1, q2 - q1 - 1);
}

} // namespace

bool hsl_engine_ready()
{
	return g_ready;
}

const char *hsl_engine_pack_id()
{
	return g_pack_id;
}

// Temporary: verify whether the public Download directory is usable through
// plain POSIX open() for files at/above 1 GiB (the media library hides them from
// the ArkTS fs API). Triggered by Download/HSL/.fsprobe, prints and aborts.
static void hsl_fs_probe() {
	const char *paths[] = {
		"/storage/Users/currentUser/Download/HSL/1000m.bin",
		"/storage/Users/currentUser/Download/HSL/1024m.bin",
		"/storage/Users/currentUser/Download/HSL/diet1090m.bin/SlayTheSpire2.diet.pck",
		"/storage/Users/currentUser/Download/HSL/2200m.bin",
		"/storage/Users/currentUser/Download/HSL/runtimes/sts2-managed/libs/libgodot.so",
	};
	for (const char *p : paths) {
		struct stat st {};
		int rc = stat(p, &st);
		fprintf(stderr, "[fsprobe] stat %s rc=%d errno=%d size=%lld\n", p, rc,
				rc == 0 ? 0 : errno, rc == 0 ? (long long)st.st_size : -1LL);
		int fd = open(p, O_RDONLY);
		fprintf(stderr, "[fsprobe] open %s fd=%d errno=%d\n", p, fd, fd < 0 ? errno : 0);
		if (fd >= 0) {
			unsigned char head[4] = {0};
			ssize_t n = read(fd, head, sizeof(head));
			off_t end = lseek(fd, (off_t)(st.st_size - 4), SEEK_SET);
			unsigned char tail[4] = {0};
			ssize_t m = read(fd, tail, sizeof(tail));
			fprintf(stderr, "[fsprobe]   read head=%zd errno=%d seek_end=%lld read_tail=%zd\n",
					n, n < 0 ? errno : 0, (long long)end, m);
			close(fd);
		}
		fflush(stderr);
	}
}

bool hsl_engine_load_pack(char *err, size_t err_len)
{
	if (g_ready) {
		return true;
	}
	for (const char *root : kCandidateRoots) {
		std::string flag = std::string(root).substr(0, std::string(root).rfind("/runtimes")) + "/.fsprobe";
		if (file_exists(flag.c_str())) {
			hsl_fs_probe();
			snprintf(err, err_len, "fsprobe");
			return false;
		}
	}
	std::string libs;
	std::string id;
	for (const char *root : kCandidateRoots) {
		std::string active = std::string(root) + "/active.json";
		std::string raw = read_file(active);
		std::string found = json_id(raw);
		if (!found.empty()) {
			std::string candidate = std::string(root) + "/" + found + "/libs";
			if (file_exists((candidate + "/libgodot.so").c_str())) {
				libs = candidate;
				id = found;
				break;
			}
		}
	}
	if (libs.empty()) {
		snprintf(err, err_len, "no runtime pack with libs/libgodot.so found");
		return false;
	}
	snprintf(g_pack_libs, sizeof(g_pack_libs), "%s", libs.c_str());
	snprintf(g_pack_id, sizeof(g_pack_id), "%s", id.c_str());
	// The engine resolves platform APIs (rawfile, vsync, audio, pasteboard, ...)
	// through dlsym(RTLD_DEFAULT). Those libraries are DT_NEEDED of libentry and
	// therefore only in its local scope, so promote them to global before the
	// engine is mapped, otherwise the symbols resolve to null and the first call
	// jumps to address 0.
	static const char *kPlatformLibs[] = {
		"librawfile.z.so", "libnative_window.so", "libnative_vsync.so",
		"libohaudio.so", "libpasteboard.so", "libace_napi.z.so",
		"libace_ndk.z.so", "libudmf.so", "libnative_display_manager.so",
		"libnative_window_manager.so", "libnative_drawing.so",
		"libohinputmethod.so", "libhilog_ndk.z.so", "libability_runtime.so",
	};
	for (const char *lib : kPlatformLibs) {
		if (dlopen(lib, RTLD_NOW | RTLD_GLOBAL) == nullptr) {
			fprintf(stderr, "[hsl] platform lib %s not loadable: %s\n", lib, dlerror());
		}
	}

	hsl_elf::add_search_dir(libs.c_str());
	// The engine patch (engine/patches/elf_loader.py) keys off these: sandbox
	// libraries must go through hsl_elf, and GDExtension basenames are looked up
	// in the pack before the usual exe_dir probing.
	setenv("HSL_ELF_LOADER", "1", 1);
	// Temporary: the OHOS audio driver hands a callback into the engine, which is
	// not in the CFI shadow (see docs/14-cfi-shadow.md). Dummy audio keeps the
	// rest of the engine usable until callbacks are routed through the HAP shim.
	setenv("HSL_AUDIO_DUMMY", "1", 1);
	// The project lists only "C#" in application/config/features, so the mono
	// module skips initialization. Forcing it currently crashes inside
	// GDMono::initialize (see docs/13), so it stays opt-in via this env var.
	setenv("HSL_FORCE_DOTNET", "1", 1);
	// Managed payload (sts2.dll + BCL) lives next to the engine in the pack.
	std::string managed = libs + "/../managed";
	if (file_exists((managed + "/sts2.dll").c_str())) {
		setenv("HSL_MANAGED_DIR", managed.c_str(), 1);
	}
	// Diagnose: which GDExtensions load, and which weak symbols end up as null.
	setenv("HSL_ELF_VERBOSE", "1", 1);
	setenv("HSL_PACK_LIBS", libs.c_str(), 1);

	hsl_elf::begin_batch();
	std::string lerr;
	// Order matters only for the loader's symbol table; relocation waits for
	// the whole batch.
	const char *order[] = {"libc++_shared.so", "libfmod.so", "libfmodstudio.so", "libgodot.so"};
	for (const char *name : order) {
		std::string p = libs + "/" + name;
		if (!file_exists(p.c_str())) {
			continue;
		}
		hsl_elf::LoadedObject *o = hsl_elf::load(p.c_str(), &lerr);
		if (o == nullptr) {
			snprintf(err, err_len, "load %s: %s", name, lerr.c_str());
			return false;
		}
	}
	hsl_elf::end_batch(&lerr);

	std::string engine_path = libs + "/libgodot.so";
	std::string dummy;
	hsl_elf::LoadedObject *engine = hsl_elf::load(engine_path.c_str(), &dummy);
	if (engine == nullptr) {
		snprintf(err, err_len, "engine not mapped");
		return false;
	}
	g_hsl_engine_api.godot_init =
			(int64_t (*)(NativeResourceManager *, void *, int32_t, int64_t, int64_t, const char *))
					hsl_elf::lookup(engine, "godot_init");
	g_hsl_engine_api.godot_touch =
			(void (*)(GodotTouchEvent *, int))hsl_elf::lookup(engine, "godot_touch");
	g_hsl_engine_api.godot_mouse =
			(void (*)(GodotMouseEvent *))hsl_elf::lookup(engine, "godot_mouse");
	g_hsl_engine_api.godot_key =
			(void (*)(GodotKeyEvent *))hsl_elf::lookup(engine, "godot_key");
	g_hsl_engine_api.godot_resize =
			(void (*)(uint32_t, uint32_t))hsl_elf::lookup(engine, "godot_resize");
	g_hsl_engine_api.godot_window_event =
			(void (*)(int32_t))hsl_elf::lookup(engine, "godot_window_event");

	if (g_hsl_engine_api.godot_init == nullptr || g_hsl_engine_api.godot_resize == nullptr) {
		snprintf(err, err_len, "pack %s does not export the godot_* entry points", id.c_str());
		return false;
	}
	g_ready = true;
	return true;
}

// ---- hooks used by the patched engine ---------------------------------

static void *g_handles[128];
static int g_handle_count = 0;

extern "C" void *hsl_elf_open_dynamic_library(const char *path, char *err, size_t err_len)
{
	fprintf(stderr, "[hsl] open_dynamic_library %s\n", path);
	fflush(stderr);
	std::string lerr;
	hsl_elf::LoadedObject *o = hsl_elf::load(path, &lerr);
	if (o == nullptr) {
		if (err != nullptr) {
			snprintf(err, err_len, "%s", lerr.c_str());
		}
		return nullptr;
	}
	if (g_handle_count < (int)(sizeof(g_handles) / sizeof(g_handles[0]))) {
		g_handles[g_handle_count++] = (void *)o;
	}
	return (void *)o;
}

extern "C" int hsl_elf_handle_ok(void *handle)
{
	for (int i = 0; i < g_handle_count; i++) {
		if (g_handles[i] == handle) {
			return 1;
		}
	}
	return 0;
}

extern "C" void *hsl_elf_get_dynamic_library_symbol_handle(void *handle, const char *name)
{
	return hsl_elf::lookup((hsl_elf::LoadedObject *)handle, name);
}

// The ArkTS file APIs hide files >= 1 GiB in the public Download directory, so
// the launcher asks this helper for the size of the game pack instead.
extern "C" long long hsl_path_size(const char *path)
{
	struct stat st {};
	if (path == nullptr || stat(path, &st) != 0) {
		return -1;
	}
	return (long long)st.st_size;
}
