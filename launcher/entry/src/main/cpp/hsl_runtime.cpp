// hsl_runtime.cpp — HSL 3.0 runtime host: engine + CoreCLR from one plain .zip.
//
// The HAP containing libentry.so holds no engine, no .NET, no FMOD, no Spine and
// no managed assembly. The game's whole native + managed payload arrives as one
// zip (see hsl_runtime.h) which is unpacked once into el2 and then mapped by
// hsl_elf_loader, because OHOS refuses dlopen() of a library that did not come
// from a signed HAP.
//
// This file only *fills the engine API table* (hsl_engine_api.h); the napi/ArkTS
// side is the ordinary host glue, so the launch contract (`aa start -a
// GameAbility -b com.sts2ohos.hsl --ps pckPath ...`) is unchanged.
//
// Boot log (durable, `<filesDir>/runtime_boot.log`):
//     [hsl-rt] runtime=... zip=... cached=1|0
//     [hsl-rt] extract_ms=... files=...
//     [hsl-rt] lib libgodot.so mapped in ... ms span=... unresolved=0
//     [hsl-rt] engine ready: godot_init=0x... total_boot_ms=...
//
// Ported from the device-proven build/poc-fullgame-zip/hap/entry/src/main/cpp/
// zip_loader.cpp, with three production changes:
//   * the runtime directory/zip come from launch.json instead of being hardcoded,
//   * extraction lands in `<much>.unpack` and is renamed into place, so an
//     interrupted first boot can never leave a half-old tree behind,
//   * the `.ready` stamp records size+mtime+entry count+engine size, so a cached
//     boot is two stat() calls and one small read.

#include "hsl_engine_api.h"
#include "hsl_elf_loader.h"
#include "hsl_runtime.h"

#include <dlfcn.h>
#include <dirent.h>
#include <fcntl.h>
#include <hilog/log.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

#include <cerrno>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

HslEngineApi g_hsl_engine_api = {};

namespace {

// ------------------------------------------------------------------ logging --
FILE *g_log = nullptr;

void rt_log(const char *fmt, ...) {
	char buf[1024];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	fprintf(stderr, "[hsl-rt] %s\n", buf);
	fflush(stderr);
	if (g_log != nullptr) {
		fprintf(g_log, "[hsl-rt] %s\n", buf);
		fflush(g_log);
	}
}

// Fatal runtime errors are mirrored to HiLog as well as the boot log: when boot
// dies before the engine starts, `hdc hilog` is the only channel a tester has
// (runtime_boot.log lives in the sandbox and needs hdc file recv).
void rt_log_error(const char *fmt, ...) {
	char buf[1024];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	fprintf(stderr, "[hsl-rt] %s\n", buf);
	fflush(stderr);
	if (g_log != nullptr) {
		fprintf(g_log, "[hsl-rt] %s\n", buf);
		fflush(g_log);
	}
	OH_LOG_Print(LOG_APP, LOG_ERROR, 0x3301, "HSLRuntime", "%{public}s", buf);
}

double now_ms() {
	struct timespec ts {};
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

bool file_exists(const std::string &p) {
	struct stat st {};
	return stat(p.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

bool dir_exists(const std::string &p) {
	struct stat st {};
	return stat(p.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

long long file_size(const std::string &p) {
	struct stat st {};
	if (stat(p.c_str(), &st) != 0) return -1;
	return (long long)st.st_size;
}

// Recursive delete without spawning /bin/sh (the OHOS sandbox has no useful
// shell, and `system()` would silently fail and leave a half-old tree behind).
bool rm_rf(const std::string &path) {
	DIR *d = opendir(path.c_str());
	if (d == nullptr) {
		return unlink(path.c_str()) == 0 || errno == ENOENT;
	}
	bool ok = true;
	while (struct dirent *ent = readdir(d)) {
		const std::string name(ent->d_name);
		if (name == "." || name == "..") continue;
		const std::string child = path + "/" + name;
		struct stat st {};
		if (lstat(child.c_str(), &st) != 0) continue;
		if (S_ISDIR(st.st_mode)) {
			ok = rm_rf(child) && ok;
		} else {
			ok = (unlink(child.c_str()) == 0) && ok;
		}
	}
	closedir(d);
	return (rmdir(path.c_str()) == 0) && ok;
}

bool mkdir_p(const std::string &path) {
	if (path.empty()) return false;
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

std::string read_small(const std::string &path, size_t limit = 4096) {
	std::string out;
	FILE *f = fopen(path.c_str(), "rb");
	if (f == nullptr) return out;
	char buf[512];
	size_t n = 0;
	while ((n = fread(buf, 1, sizeof(buf), f)) > 0 && out.size() < limit) out.append(buf, n);
	fclose(f);
	return out;
}

// VmRSS / VmSize from /proc/self/status, Pss from smaps_rollup. Reported right
// after the libraries are mapped, so a memory regression is visible in the log.
std::string proc_kb(const char *key, const char *path = "/proc/self/status") {
	const std::string text = read_small(path, 1 << 16);
	if (text.empty()) return "?";
	const std::string needle(key);
	size_t at = text.find(needle);
	if (at == std::string::npos) return "?";
	at += needle.size();
	while (at < text.size() && (text[at] == ' ' || text[at] == '\t')) at++;
	const size_t end = text.find('\n', at);
	return text.substr(at, end == std::string::npos ? std::string::npos : end - at);
}

// ------------------------------------------------------------- el2 locations --
// context.filesDir for a single-module app. Both spellings exist in the wild.
const char *kFilesCandidates[] = {
	"/data/storage/el2/base/haps/entry/files",
	"/data/storage/el2/base/files",
};

std::string pick_files_dir() {
	for (const char *cand : kFilesCandidates) {
		if (dir_exists(cand)) return cand;
	}
	mkdir_p(kFilesCandidates[0]);
	return kFilesCandidates[0];
}

// Where the runtime zip is looked up when launch.json does not name one, in
// order: the documented Download drop, the alternate Download mount, then el2
// itself (what `hdc file send` into the app sandbox produces).
const char *kZipRoots[] = {
	"/storage/Users/currentUser/Download/HSL",
	"/storage/media/100/local/files/Docs/Download/HSL",
};

// ------------------------------------------------------------- zip unpacking --
struct ZipEntry {
	std::string name;
	uint32_t method = 0;
	uint64_t csize = 0;
	uint64_t usize = 0;
	uint32_t lho = 0;
};

uint32_t rd16(const unsigned char *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8); }
uint32_t rd32(const unsigned char *p) {
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

bool zip_read_central(FILE *f, long long size, std::vector<ZipEntry> *out, std::string *err) {
	// End Of Central Directory: last 22 bytes + up to 64 KiB comment.
	const long long tail = size < (66 * 1024) ? size : (66 * 1024);
	std::vector<unsigned char> buf((size_t)tail);
	if (fseeko(f, size - tail, SEEK_SET) != 0) {
		*err = "seek tail";
		return false;
	}
	if (fread(buf.data(), 1, buf.size(), f) != buf.size()) {
		*err = "read tail";
		return false;
	}
	long long eocd = -1;
	for (long long i = (long long)buf.size() - 22; i >= 0; i--) {
		if (rd32(&buf[(size_t)i]) == 0x06054b50u) {
			eocd = i;
			break;
		}
	}
	if (eocd < 0) {
		*err = "no EOCD (not a zip)";
		return false;
	}
	const unsigned char *e = &buf[(size_t)eocd];
	uint32_t count = rd16(e + 10);
	uint32_t cd_size = rd32(e + 12);
	uint32_t cd_off = rd32(e + 16);
	if (count == 0xffffu || cd_off == 0xffffffffu || cd_size == 0xffffffffu) {
		*err = "zip64 not supported";
		return false;
	}
	std::vector<unsigned char> cd(cd_size);
	if (fseeko(f, (off_t)cd_off, SEEK_SET) != 0) {
		*err = "seek central directory";
		return false;
	}
	if (fread(cd.data(), 1, cd.size(), f) != cd.size()) {
		*err = "read central directory";
		return false;
	}
	size_t at = 0;
	for (uint32_t i = 0; i < count; i++) {
		if (at + 46 > cd.size() || rd32(&cd[at]) != 0x02014b50u) {
			*err = "bad central directory entry";
			return false;
		}
		ZipEntry ent;
		ent.method = rd16(&cd[at + 10]);
		ent.csize = rd32(&cd[at + 20]);
		ent.usize = rd32(&cd[at + 24]);
		const uint32_t nlen = rd16(&cd[at + 28]);
		const uint32_t elen = rd16(&cd[at + 30]);
		const uint32_t clen = rd16(&cd[at + 32]);
		ent.lho = rd32(&cd[at + 42]);
		if (at + 46 + nlen > cd.size()) {
			*err = "truncated entry name";
			return false;
		}
		ent.name.assign((const char *)&cd[at + 46], nlen);
		at += 46 + (size_t)nlen + elen + clen;
		out->push_back(std::move(ent));
	}
	return true;
}

// Rejects absolute paths, `..`, and Windows drive/backslash spellings: the
// archive is untrusted input that is written into the app sandbox.
bool safe_zip_name(const std::string &name) {
	if (name.empty() || name[0] == '/' || name.find('\\') != std::string::npos) return false;
	if (name.size() > 1 && name[1] == ':') return false;
	size_t at = 0;
	while (at <= name.size()) {
		const size_t slash = name.find('/', at);
		const std::string part = name.substr(at, slash == std::string::npos ? std::string::npos : slash - at);
		if (part == "..") return false;
		if (slash == std::string::npos) break;
		at = slash + 1;
	}
	return true;
}

bool zip_extract_entry(FILE *f, const ZipEntry &ent, const std::string &dest, std::string *err) {
	unsigned char lh[30];
	if (fseeko(f, (off_t)ent.lho, SEEK_SET) != 0) {
		*err = "seek local header " + ent.name;
		return false;
	}
	if (fread(lh, 1, sizeof(lh), f) != sizeof(lh) || rd32(lh) != 0x04034b50u) {
		*err = "bad local header " + ent.name;
		return false;
	}
	const uint32_t nlen = rd16(lh + 26);
	const uint32_t elen = rd16(lh + 28);
	const long long data_off = (long long)ent.lho + 30 + nlen + elen;

	const std::string full = dest + "/" + ent.name;
	const size_t slash = full.rfind('/');
	if (slash != std::string::npos && !mkdir_p(full.substr(0, slash))) {
		*err = "mkdir for " + ent.name;
		return false;
	}

	const bool executable = ent.name.size() > 3 && full.compare(full.size() - 3, 3, ".so") == 0;
	FILE *out = fopen(full.c_str(), "wb");
	if (out == nullptr) {
		*err = "open " + full + ": " + strerror(errno);
		return false;
	}
	bool ok = true;
	if (ent.method == 0) {
		if (fseeko(f, (off_t)data_off, SEEK_SET) != 0) {
			ok = false;
		} else {
			std::vector<unsigned char> chunk(256 * 1024);
			uint64_t left = ent.csize;
			while (ok && left > 0) {
				const size_t want = (size_t)(left < chunk.size() ? left : chunk.size());
				if (fread(chunk.data(), 1, want, f) != want) {
					ok = false;
					break;
				}
				if (fwrite(chunk.data(), 1, want, out) != want) {
					ok = false;
					break;
				}
				left -= want;
			}
		}
		if (!ok) *err = "copy " + ent.name;
	} else if (ent.method == 8) {
		z_stream zs {};
		if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) {
			fclose(out);
			*err = "inflateInit2 " + ent.name;
			return false;
		}
		std::vector<unsigned char> in(256 * 1024);
		std::vector<unsigned char> outbuf(256 * 1024);
		uint64_t left = ent.csize;
		if (fseeko(f, (off_t)data_off, SEEK_SET) != 0) ok = false;
		while (ok && left > 0) {
			const size_t want = (size_t)(left < in.size() ? left : in.size());
			if (fread(in.data(), 1, want, f) != want) {
				ok = false;
				break;
			}
			left -= want;
			zs.next_in = in.data();
			zs.avail_in = (uInt)want;
			while (ok && zs.avail_in > 0) {
				zs.next_out = outbuf.data();
				zs.avail_out = (uInt)outbuf.size();
				const int rc = inflate(&zs, Z_NO_FLUSH);
				if (rc != Z_OK && rc != Z_STREAM_END) {
					ok = false;
					break;
				}
				const size_t produced = outbuf.size() - zs.avail_out;
				if (produced != 0 && fwrite(outbuf.data(), 1, produced, out) != produced) {
					ok = false;
					break;
				}
				if (rc == Z_STREAM_END) break;
			}
		}
		inflateEnd(&zs);
		if (!ok) *err = "inflate " + ent.name;
	} else {
		ok = false;
		*err = "unsupported compression method " + std::to_string(ent.method) + " for " + ent.name;
	}
	fclose(out);
	if (ok) chmod(full.c_str(), executable ? 0755 : 0644);
	if (!ok) unlink(full.c_str());
	return ok;
}

// ---------------------------------------------------------------- .ready -----
// Written only after a complete extraction has been renamed into place. One
// small file read decides between "0 ms cached boot" and "unpack 70 MiB".
struct ReadyStamp {
	bool ok = false;
	long long zip_size = -1;
	long long zip_mtime = -1;
	int entries = 0;
	long long engine_size = -1;
};

std::string ready_path(const std::string &dir) { return dir + ".ready"; }

ReadyStamp read_ready(const std::string &dir) {
	ReadyStamp r;
	const std::string text = read_small(ready_path(dir), 512);
	if (text.rfind("hsl-runtime-zip-v1", 0) != 0) return r;
	auto num = [&text](const char *key) -> long long {
		const size_t at = text.find(key);
		if (at == std::string::npos) return -1;
		return strtoll(text.c_str() + at + strlen(key), nullptr, 10);
	};
	r.zip_size = num("size=");
	r.zip_mtime = num("mtime=");
	r.entries = (int)num("entries=");
	r.engine_size = num("engine=");
	r.ok = r.zip_size >= 0 && r.zip_mtime >= 0;
	return r;
}

void write_ready(const std::string &dir, const struct stat &zst, int entries,
		long long engine_size) {
	FILE *f = fopen(ready_path(dir).c_str(), "wb");
	if (f == nullptr) {
		rt_log("warning: cannot write %s: %s", ready_path(dir).c_str(), strerror(errno));
		return;
	}
	fprintf(f, "hsl-runtime-zip-v1\nsize=%lld\nmtime=%lld\nentries=%d\nengine=%lld\n",
			(long long)zst.st_size, (long long)zst.st_mtime, entries, engine_size);
	fclose(f);
}

// Is `<dir>` already the unpacked form of `<zip>`? Three cheap checks: the stamp
// matches the archive, the engine entry library is there, and its size is what
// was unpacked (catches a truncated file that kept the stamp).
//
// `entry_rel` is the runtime's own `entryLib` (default `libs/libgodot.so`), so a
// future runtime that ships `libs/libgodot3.so` or `libs/librenpy.so` is never
// declared stale just because `libgodot.so` is absent.
bool cached_current(const std::string &dir, const std::string &zip, const std::string &entry_rel) {
	const ReadyStamp st = read_ready(dir);
	if (!st.ok) return false;
	struct stat zst {};
	if (stat(zip.c_str(), &zst) != 0) return false;
	if (st.zip_size != (long long)zst.st_size) return false;
	if (st.zip_mtime != (long long)zst.st_mtime) return false;
	const std::string engine = dir + "/" + entry_rel;
	if (!file_exists(engine)) return false;
	if (st.engine_size > 0 && file_size(engine) != st.engine_size) return false;
	return true;
}

struct ExtractResult {
	bool ok = false;
	bool skipped = false;
	double ms = 0;
	int files = 0;
	long long bytes = 0;
	std::string error;
};

// Unpacks `zip` into `dest`. Everything lands in `<dest>.unpack` first and is
// renamed over `dest` only when complete, so killing the app mid-unpack (or a
// full el2 quota) leaves the previous runtime usable instead of half-deleted.
// `entry_rel` only names the library whose size the `.ready` stamp records.
ExtractResult extract_zip(const std::string &zip, const std::string &dest,
		const std::string &entry_rel) {
	ExtractResult res;
	const double t0 = now_ms();
	struct stat zst {};
	if (stat(zip.c_str(), &zst) != 0) {
		res.error = "cannot stat " + zip;
		return res;
	}
	if (cached_current(dest, zip, entry_rel)) {
		res.ok = true;
		res.skipped = true;
		res.ms = now_ms() - t0;
		return res;
	}

	const std::string staging = dest + ".unpack";
	rm_rf(staging);
	if (!mkdir_p(staging)) {
		res.error = "cannot create " + staging;
		return res;
	}

	FILE *f = fopen(zip.c_str(), "rb");
	if (f == nullptr) {
		res.error = std::string("open ") + zip + ": " + strerror(errno);
		return res;
	}
	std::vector<ZipEntry> entries;
	std::string err;
	if (!zip_read_central(f, (long long)zst.st_size, &entries, &err)) {
		fclose(f);
		rm_rf(staging);
		res.error = err;
		return res;
	}
	for (const ZipEntry &ent : entries) {
		if (!ent.name.empty() && ent.name.back() == '/') continue;
		if (!safe_zip_name(ent.name)) {
			rt_log("skip unsafe entry %s", ent.name.c_str());
			continue;
		}
		if (!zip_extract_entry(f, ent, staging, &err)) {
			fclose(f);
			rm_rf(staging);
			res.error = err;
			return res;
		}
		res.files++;
		res.bytes += (long long)ent.usize;
	}
	fclose(f);

	// Swap the finished tree in. `dest` is the old runtime (if any) and is only
	// dropped once the new one is complete.
	rm_rf(dest);
	unlink(ready_path(dest).c_str());
	if (rename(staging.c_str(), dest.c_str()) != 0) {
		res.error = "rename " + staging + " -> " + dest + ": " + strerror(errno);
		return res;
	}
	write_ready(dest, zst, res.files, file_size(dest + "/" + entry_rel));
	res.ms = now_ms() - t0;
	res.ok = true;
	return res;
}

// -------------------------------------------------------- manifest config -----
// `runtime_manifest.json` is the single contract between the launcher and every
// runtime flavour (CoreCLR/STS2 today, plain Godot 4, later Godot 3 / Ren'Py /
// RPG Maker). See docs/runtimes.md. Every field is optional; an absent file
// yields the CoreCLR-era defaults exactly as before.
struct RuntimeManifestConfig {
	std::string entry_rel = "libs/libgodot.so";
	std::string entry_base = "libgodot.so";
	std::string runtime_kind = "godot4";
	bool mono_enabled = false;
	bool mono_explicit = false;
	std::vector<std::string> preload_libs;
	std::vector<std::string> load_order;
	std::vector<std::string> default_cl_args;
	std::vector<std::pair<std::string, std::string>> env;
};

static std::string mf_json_string(const std::string &json, const char *key) {
	const std::string needle = std::string("\"") + key + "\"";
	size_t at = json.find(needle);
	if (at == std::string::npos) return "";
	at = json.find(':', at + needle.size());
	if (at == std::string::npos) return "";
	at = json.find('"', at + 1);
	if (at == std::string::npos) return "";
	at++;
	std::string out;
	while (at < json.size() && json[at] != '"') {
		if (json[at] == '\\' && at + 1 < json.size()) at++;
		out.push_back(json[at++]);
	}
	return out;
}

static std::vector<std::string> mf_json_string_array(const std::string &json, const char *key) {
	std::vector<std::string> out;
	const std::string needle = std::string("\"") + key + "\"";
	size_t at = json.find(needle);
	if (at == std::string::npos) return out;
	at = json.find('[', at + needle.size());
	if (at == std::string::npos) return out;
	at++;
	while (at < json.size() && json[at] != ']') {
		if (json[at] == '"') {
			at++;
			std::string item;
			while (at < json.size() && json[at] != '"') {
				if (json[at] == '\\' && at + 1 < json.size()) at++;
				item.push_back(json[at++]);
			}
			if (!item.empty()) out.push_back(item);
		}
		at++;
	}
	return out;
}

static std::vector<std::pair<std::string, std::string>> mf_json_string_map(
		const std::string &json, const char *key) {
	std::vector<std::pair<std::string, std::string>> out;
	const std::string needle = std::string("\"") + key + "\"";
	size_t at = json.find(needle);
	if (at == std::string::npos) return out;
	at = json.find('{', at + needle.size());
	if (at == std::string::npos) return out;
	at++;
	while (at < json.size() && json[at] != '}') {
		if (json[at] == '"') {
			at++;
			std::string k;
			while (at < json.size() && json[at] != '"') {
				if (json[at] == '\\' && at + 1 < json.size()) at++;
				k.push_back(json[at++]);
			}
			at++;
			const size_t colon = json.find(':', at);
			if (colon == std::string::npos) break;
			size_t q1 = json.find('"', colon + 1);
			if (q1 == std::string::npos) break;
			q1++;
			std::string v;
			while (q1 < json.size() && json[q1] != '"') {
				if (json[q1] == '\\' && q1 + 1 < json.size()) q1++;
				v.push_back(json[q1++]);
			}
			if (!k.empty()) out.push_back({k, v});
			at = q1;
		}
		at++;
	}
	return out;
}

// A JSON boolean for `key`. `*found` tells an absent key (infer it) from an
// explicit false (respect it). Only `true`/`false` literals are recognised: the
// parser here is deliberately tiny and never allocates a document tree.
static bool mf_json_bool(const std::string &json, const char *key, bool *found) {
	if (found != nullptr) *found = false;
	const std::string needle = std::string("\"") + key + "\"";
	size_t at = json.find(needle);
	if (at == std::string::npos) return false;
	at = json.find(':', at + needle.size());
	if (at == std::string::npos) return false;
	at++;
	while (at < json.size() && (json[at] == ' ' || json[at] == '\t' || json[at] == '\n' ||
									  json[at] == '\r')) {
		at++;
	}
	if (found != nullptr) *found = true;
	if (json.compare(at, 4, "true") == 0) return true;
	return false;
}

static RuntimeManifestConfig load_manifest_config(const std::string &root,
		const std::string &channel) {
	RuntimeManifestConfig cfg;
	const std::string manifest_path = root + "/runtime_manifest.json";
	const std::string json = read_small(manifest_path, 256 * 1024);
	if (json.empty()) {
		// A zero-byte manifest is a normal "not written yet" state (first boot,
		// pre-3.0 runtime). A non-empty unreadable one is a real defect.
		if (file_exists(manifest_path) && file_size(manifest_path) > 0) {
			OH_LOG_Print(LOG_APP, LOG_WARN, 0x3301, "HSLRuntime",
					"%{public}s is %{public}lld bytes but could not be read; using built-in defaults",
					manifest_path.c_str(), file_size(manifest_path));
		}
		cfg.mono_enabled = (channel == "coreclr") || dir_exists(root + "/managed");
		return cfg;
	}
	const size_t open_brace = json.find('{');
	const size_t close_brace = json.rfind('}');
	if (open_brace == std::string::npos || close_brace == std::string::npos ||
			close_brace < open_brace) {
		OH_LOG_Print(LOG_APP, LOG_WARN, 0x3301, "HSLRuntime",
				"%{public}s exists (%{public}u bytes) but is not a JSON object "
				"(no matching '{'/'}'); using built-in defaults",
				manifest_path.c_str(), (unsigned)json.size());
		cfg.mono_enabled = (channel == "coreclr") || dir_exists(root + "/managed");
		return cfg;
	}
	const std::string entry = mf_json_string(json, "entryLib");
	if (!entry.empty()) {
		cfg.entry_rel = entry;
		const size_t slash = entry.rfind('/');
		cfg.entry_base = slash == std::string::npos ? entry : entry.substr(slash + 1);
	}
	const std::string kind = mf_json_string(json, "runtimeKind");
	if (!kind.empty()) cfg.runtime_kind = kind;
	cfg.preload_libs = mf_json_string_array(json, "preloadSystemLibs");
	cfg.load_order = mf_json_string_array(json, "loadOrder");
	cfg.default_cl_args = mf_json_string_array(json, "defaultClArgs");
	cfg.env = mf_json_string_map(json, "env");
	bool mono_found = false;
	cfg.mono_enabled = mf_json_bool(json, "monoEnabled", &mono_found);
	cfg.mono_explicit = mono_found;
	if (!mono_found) {
		// Infer: the STS2/CoreCLR channel always has managed assemblies, and so does
		// any runtime that unpacked a managed/ directory.
		cfg.mono_enabled = (channel == "coreclr") || dir_exists(root + "/managed");
	}
	return cfg;
}

// ------------------------------------------------------- platform preloading --
// The official FMOD OpenHarmony build NEEDs libohaudio.so, and several libgodot
// symbols (audio, vsync, drawing, input method) only exist in the /system/lib64
// "ndk" directory, which an app namespace does not inherit. Loading them with
// RTLD_GLOBAL puts them in the process-wide scope hsl_elf_loader falls back to.
//
// ORDER MATTERS since HarmonyOS 6.x: dlopen() of an absolute /system/lib64 path
// is refused by MUSL-LDSO's namespace check (`check ns accessible failed
// namespace=moduleNs_default`) because moduleNs_default is not reachable from the
// app namespace. A bare soname is resolved *through* the app namespace and does
// succeed on 6.x, while older OpenHarmony PC images only answer the absolute
// path. So: short soname first, absolute path as the fallback.
void preload_one_system_lib(const char *soname, const char *fallback_ndk, const char *fallback_sys) {
	void *h = dlopen(soname, RTLD_NOW | RTLD_GLOBAL);
	if (h != nullptr) {
		rt_log("platform preload %s (soname)", soname);
		return;
	}
	const char *first_error = dlerror();
	std::string soname_err = first_error != nullptr ? first_error : "unknown dlopen error";
	if (fallback_ndk != nullptr) {
		h = dlopen(fallback_ndk, RTLD_NOW | RTLD_GLOBAL);
		if (h != nullptr) {
			rt_log("platform preload %s (path; soname failed: %s)", fallback_ndk, soname_err.c_str());
			return;
		}
	}
	if (fallback_sys != nullptr) {
		h = dlopen(fallback_sys, RTLD_NOW | RTLD_GLOBAL);
		if (h != nullptr) {
			rt_log("platform preload %s (sys; soname failed: %s)", fallback_sys, soname_err.c_str());
			return;
		}
	}
	const char *second_error = dlerror();
	rt_log("platform preload %s FAILED: soname: %s | %s", soname, soname_err.c_str(),
			second_error != nullptr ? second_error : "unknown dlopen error");
}

void preload_platform(const RuntimeManifestConfig &cfg) {
	if (!cfg.preload_libs.empty()) {
		rt_log("platform preload from runtime_manifest.json (%zu libs)", cfg.preload_libs.size());
		for (const std::string &name : cfg.preload_libs) {
			if (name.find('/') != std::string::npos) {
				preload_one_system_lib(name.c_str(), nullptr, nullptr);
			} else {
				const std::string ndk = "/system/lib64/ndk/" + name;
				const std::string sys = "/system/lib64/" + name;
				preload_one_system_lib(name.c_str(), ndk.c_str(), sys.c_str());
			}
		}
		return;
	}
	static const char *kPreload[][2] = {
		{ "libohaudio.so", "/system/lib64/ndk/libohaudio.so" },
		{ "libnative_vsync.so", "/system/lib64/ndk/libnative_vsync.so" },
		{ "libnative_window.so", "/system/lib64/ndk/libnative_window.so" },
		{ "libnative_display_manager.so", "/system/lib64/ndk/libnative_display_manager.so" },
		{ "libnative_drawing.so", "/system/lib64/ndk/libnative_drawing.so" },
		{ "libhilog_ndk.z.so", "/system/lib64/ndk/libhilog_ndk.z.so" },
		// libgodot.so, libfmod.so and libfmodstudio.so import OH_ResourceManager_*
		// (rawfile access for pck:// and the image loaders); the symbol lives in
		// librawfile.z.so, which is not in an app namespace. Preloading it keeps
		// those relocations from dangling (unresolved=0 instead of 26).
		{ "librawfile.z.so", "/system/lib64/ndk/librawfile.z.so" },
		{ "libvulkan.so", "/system/lib64/libvulkan.so" },
	};
	for (const auto &entry : kPreload) {
		preload_one_system_lib(entry[0], entry[1], nullptr);
	}
}

// --------------------------------------------------------------- lib order ----
// Exact dependency order the loader needs: relocations are applied at end_batch
// when everything is visible, but the *lookup layering* is "newest first", so
// libgcc_s.so.1 (strong __emutls_get_address, _Unwind_*) must be registered after
// libc++_shared.so, and libgodot.so (the reason this whole exercise exists) is
// mapped last.
const char *kLoadOrder[] = {
	"libc++_shared.so",
	"libgcc_s.so.1",
	"libstdc++.so.6",
	"libcrypto.so.3",
	"libssl.so.3",
	"libSystem.Native.so",
	"libSystem.Globalization.Native.so",
	"libSystem.IO.Compression.Native.so",
	"libSystem.Net.Security.Native.so",
	"libSystem.Security.Cryptography.Native.OpenSsl.so",
	"libmm_exhelper.so",
	"libhostfxr.so",
	"libhostpolicy.so",
	"libcoreclr.so",
	"libclrjit.so",
	"libclrgcexp.so",
	"libclrgc.so",
	"libfmod.so",
	"libfmodstudio.so",
	"libGodotFmod.android.template_release.arm64.so",
	"libspine_godot.android.template_release.arm64.so",
	"libgodot.so",
};

char g_pack_id[512] = {0};
bool g_ready = false;

std::string g_runtime_root;
std::string g_runtime_libs;
std::string g_runtime_managed;
std::string g_files_dir;

// ------------------------------------------------------- managed/ natives ----
// Chunked byte copy with an atomic publish step, used only when the kernel
// refuses to create either kind of link (Phone SELinux).
bool copy_file_atomic(const std::string &src, const std::string &dst) {
	const std::string tmp = dst + ".tmp";
	unlink(tmp.c_str());
	FILE *in = fopen(src.c_str(), "rb");
	if (in == nullptr) return false;
	FILE *out = fopen(tmp.c_str(), "wb");
	if (out == nullptr) {
		fclose(in);
		return false;
	}
	bool ok = true;
	std::vector<char> buf(1 << 20);
	for (;;) {
		const size_t n = fread(buf.data(), 1, buf.size(), in);
		if (n > 0 && fwrite(buf.data(), 1, n, out) != n) {
			ok = false;
			break;
		}
		if (n < buf.size()) {
			if (feof(in) == 0) ok = false;
			break;
		}
	}
	fclose(in);
	if (fclose(out) != 0) ok = false;
	if (ok) chmod(tmp.c_str(), 0644);
	if (ok && rename(tmp.c_str(), dst.c_str()) != 0) ok = false;
	if (!ok) unlink(tmp.c_str());
	return ok;
}

// hostpolicy derives NATIVE_DLL_SEARCH_DIRECTORIES from the *app* directory, which
// in this layout is `<root>/managed`, while the native libraries live in
// `<root>/libs`. A P/Invoke of "libSystem.Native.so" is therefore answered by the
// loader only if the file is reachable from managed/. Hard-linking every native
// into managed/ restores parity at zero disk cost (same filesystem, same inode);
// hsl_elf_loader de-duplicates by basename, so nothing is mapped twice.
//
// HarmonyOS Phone SELinux forbids BOTH link() and symlink() inside el2, so there
// is a third path: copy the bytes (`<dst>.tmp` -> chmod 0644 -> rename, so a
// half-written file is never visible under the real name). The non-libgodot.so
// natives are ~25 MiB together, which is one ~30 ms pass on the first phone boot
// and 0 ms on every later one, because the size check below short-circuits it.
// PC/2in1 keeps the zero-cost 0-byte hardlink.
void link_natives_into_managed(const std::string &entry_base) {
	if (!dir_exists(g_runtime_managed)) return;
	DIR *d = opendir(g_runtime_libs.c_str());
	if (d == nullptr) return;
	int linked = 0;
	int copied = 0;
	int failed = 0;
	int skipped = 0;
	while (struct dirent *ent = readdir(d)) {
		const std::string name(ent->d_name);
		if (name == "." || name == "..") continue;
		if (name.find(".so") == std::string::npos) continue;
		// The engine itself is ~80 MiB and is loaded by hsl_elf_loader, never by
		// hostfxr/hostpolicy/CoreCLR/P-Invoke, so it has no business in managed/.
		if (name == entry_base) {
			skipped++;
			continue;
		}
		const std::string src = g_runtime_libs + "/" + name;
		const std::string dst = g_runtime_managed + "/" + name;
		const long long src_size = file_size(src);
		if (src_size <= 0) {
			failed++;
			continue;
		}
		if (file_exists(dst)) {
			// Same size == already synced (hardlink, symlink or a finished copy),
			// so a warm boot is a stat() per library. A mismatch is debris from an
			// interrupted copy and has to go before retrying.
			if (file_size(dst) == src_size) {
				linked++;
				continue;
			}
			unlink(dst.c_str());
		}
		if (link(src.c_str(), dst.c_str()) == 0 || symlink(src.c_str(), dst.c_str()) == 0) {
			linked++;
		} else if (copy_file_atomic(src, dst)) {
			copied++;
		} else {
			failed++;
		}
	}
	closedir(d);
	rt_log("managed/native links: %d ok (%d copied), %d failed (NATIVE_DLL_SEARCH_DIRECTORIES parity)",
			linked, copied, failed);
	if (skipped > 0) rt_log("managed/native links: %d engine lib(s) left in libs/ (not needed by .NET)", skipped);
}

// ----------------------------------------------- .NET hosting self-check ----
// Optional, off by default (`HSL_RUNTIME_SPINECHECK=1` or a `hsl_spinecheck.on`
// file in the save dir). Runs the EXACT sequence gd_mono.cpp uses, in a fork()ed
// child so the engine's own hostfxr init in the parent cannot collide with it:
//
//   hostfxr_initialize_for_dotnet_command_line(argv = [managed/sts2.dll])
//   hostfxr_get_runtime_delegate(hdt_load_assembly_and_get_function_pointer)
//   delegate(sts2.dll, "GodotPlugins.Game.Main, sts2", "InitializeFromGameProject",
//            UNMANAGEDCALLERSONLY_METHOD, ...)
//
// and logs the real HRESULT, which is the diagnostic the old probe lost.
typedef int (*hostfxr_init_for_cmdline_fn)(int argc, const char *const *argv,
                                          const void *params, void **host_context);
typedef int (*hostfxr_get_delegate_fn)(void *host_context, int32_t type, void **out_delegate);
typedef int (*hostfxr_close_fn)(void *host_context);
typedef int (*load_asm_and_get_fn_fn)(const char *assembly_path, const char *type_name,
                                     const char *method_name, const char *delegate_type_name,
                                     void *reserved, void **delegate);

// UNMANAGEDCALLERSONLY_METHOD: the API compares the POINTER against (const char*)-1,
// it does not read the bytes, so this has to be spelled literally (GDMono does the
// same with HOSTFXR_STR/UNMANAGEDCALLERSONLY_METHOD).
#define HSL_UNMANAGEDCALLERSONLY (const char *)-1

void spine_check_child() {
	void *init_fn = hslelf::lookup_global("hostfxr_initialize_for_dotnet_command_line");
	void *get_fn = hslelf::lookup_global("hostfxr_get_runtime_delegate");
	void *close_fn = hslelf::lookup_global("hostfxr_close");
	if (init_fn == nullptr || get_fn == nullptr) {
		rt_log("spinecheck: hostfxr exports unresolved (init=%p get=%p)", init_fn, get_fn);
		_exit(2);
	}
	const std::string asm_path = g_runtime_managed + "/sts2.dll";
	const char *argv[] = { asm_path.c_str() };
	void *ctx = nullptr;
	int rc = ((hostfxr_init_for_cmdline_fn)init_fn)(1, argv, nullptr, &ctx);
	rt_log("spinecheck: initialize_for_dotnet_command_line(%s) rc=0x%08x ctx=%p",
			asm_path.c_str(), (unsigned)rc, ctx);
	if (rc != 0 || ctx == nullptr) _exit(3);
	void *delegate = nullptr;
	// 5 == hdt_load_assembly_and_get_function_pointer (what GDMono asks for).
	rc = ((hostfxr_get_delegate_fn)get_fn)(ctx, 5, &delegate);
	rt_log("spinecheck: get_runtime_delegate(load_assembly_and_get_function_pointer) rc=0x%08x",
			(unsigned)rc);
	if (ctx != nullptr && close_fn != nullptr) ((hostfxr_close_fn)close_fn)(ctx);
	if (rc != 0 || delegate == nullptr) _exit(4);
	void *fn = nullptr;
	rc = ((load_asm_and_get_fn_fn)delegate)(asm_path.c_str(), "GodotPlugins.Game.Main, sts2",
			"InitializeFromGameProject", HSL_UNMANAGEDCALLERSONLY, nullptr, &fn);
	rt_log("spinecheck: load_assembly_and_get_function_pointer rc=0x%08x fn=%p", (unsigned)rc, fn);
	if (rc != 0 || fn == nullptr) _exit(5);
	rt_log("spinecheck: PASS (GodotPlugins.Game.Main::InitializeFromGameProject resolved)");
	_exit(0);
}

bool spine_check_wanted(const std::string &files) {
	const char *env = getenv("HSL_RUNTIME_SPINECHECK");
	if (env != nullptr && env[0] != 0 && strcmp(env, "0") != 0) return true;
	const char *save = getenv("HSL_USER_DATA_DIR");
	if (save != nullptr && file_exists(std::string(save) + "/hsl_spinecheck.on")) return true;
	return file_exists(files + "/hsl_spinecheck.on");
}

void run_spine_check(const std::string &files) {
	if (!spine_check_wanted(files)) return;
	const double t0 = now_ms();
	const pid_t pid = fork();
	if (pid == 0) {
		spine_check_child();
		_exit(9);
	}
	if (pid < 0) {
		rt_log("spinecheck: fork failed: %s", strerror(errno));
		return;
	}
	int status = 0;
	for (int i = 0; i < 600; i++) {
		const pid_t done = waitpid(pid, &status, WNOHANG);
		if (done == pid) {
			rt_log("spinecheck: exit=%d (0 = PASS) in %.0f ms",
					WIFEXITED(status) ? WEXITSTATUS(status) : -1, now_ms() - t0);
			return;
		}
		usleep(100 * 1000);
	}
	rt_log("spinecheck: timed out after %.0f ms", now_ms() - t0);
}

bool load_runtime_libs(const RuntimeManifestConfig &cfg, char *err, size_t err_len) {
	hslelf::add_search_dir(g_runtime_libs.c_str());
	hslelf::begin_batch();
	int loaded = 0;
	int failed = 0;
	double map_ms = 0;
	double libgodot_ms = -1;
	double coreclr_ms = -1;
	std::string first_error;
	auto is_known_lib = [&cfg](const std::string &name) -> bool {
		for (const char *k : kLoadOrder) {
			if (name == k) return true;
		}
		for (const std::string &k : cfg.load_order) {
			if (name == k) return true;
		}
		return false;
	};
	auto map_one = [&](const char *name) {
		const std::string path = g_runtime_libs + "/" + name;
		if (!file_exists(path)) {
			rt_log("lib %s missing from %s", name, g_runtime_libs.c_str());
			failed++;
			return;
		}
		const double t0 = now_ms();
		std::string lerr;
		hslelf::Object *o = hslelf::load(path.c_str(), &lerr);
		const double dt = now_ms() - t0;
		map_ms += dt;
		if (o == nullptr) {
			failed++;
			rt_log_error("lib %s FAILED to map: %s", name, lerr.c_str());
			if (first_error.empty()) first_error = std::string(name) + ": " + lerr;
			return;
		}
		loaded++;
		rt_log("lib %-46s mapped in %7.1f ms span=%.1f MiB unresolved=%d unsupported=%d", name, dt,
				o->span / 1048576.0, o->unresolved, o->unsupported);
		if (strcmp(name, cfg.entry_base.c_str()) == 0) libgodot_ms = dt;
		if (strcmp(name, "libcoreclr.so") == 0) coreclr_ms = dt;
	};
	if (!cfg.load_order.empty()) {
		// A manifest that names its own order owns it completely: exactly those
		// basenames (inside libs/), in that order, entry library last. FMOD/Spine
		// and the .NET host are not implied for a non-Godot runtime.
		rt_log("load order from runtime_manifest.json (%zu libs, entry %s last)",
				cfg.load_order.size(), cfg.entry_base.c_str());
		for (const std::string &name : cfg.load_order) {
			if (name == cfg.entry_base) continue;
			map_one(name.c_str());
		}
	} else {
		for (const char *name : kLoadOrder) {
			if (name == cfg.entry_base) continue;
			map_one(name);
		}
	}
	// Map any additional .so libraries shipped by a custom/universal runtime
	// before mapping the runtime's entry library last.
	//
	// Only for runtimes without a managed side: on STS2 `libmm_exhelper.so` is the
	// 0Harmony/MonoMod helper that must be dlopen()ed ON DEMAND from
	// MONOMOD_HelperDropPath (it is a MonoMod payload, not a runtime dependency),
	// so mapping it here eagerly makes Harmony patches fail.
	if (!cfg.mono_enabled) {
		if (DIR *d = opendir(g_runtime_libs.c_str())) {
			std::vector<std::string> extras;
			while (struct dirent *ent = readdir(d)) {
				const std::string name(ent->d_name);
				if (name == "." || name == "..") continue;
				if (name.find(".so") == std::string::npos) continue;
				if (is_known_lib(name) || name == cfg.entry_base) continue;
				if (name == "libmm_exhelper.so") continue;
				extras.push_back(name);
			}
			closedir(d);
			for (const std::string &extra : extras) {
				map_one(extra.c_str());
			}
		}
	}
	map_one(cfg.entry_base.c_str());
	const double t_reloc = now_ms();
	std::string berr;
	if (!hslelf::end_batch(&berr)) {
		// Relocation succeeded but the RW->RX transition did not: no initialiser
		// was run, and entering the engine now would SIGSEGV (SEGV_ACCERR) in an
		// unnamed anonymous mapping. Report it instead.
		const std::string why = berr.empty() ? std::string("mprotect(PROT_EXEC) failed") : berr;
		snprintf(err, err_len, "elf loader: %s", why.c_str());
		rt_log_error("%s", err);
		return false;
	}
	const double reloc_ms = now_ms() - t_reloc;

	rt_log("elf_load_total_ms=%.1f map_ms=%.1f libgodot_load_ms=%.1f coreclr_load_ms=%.1f relocate+init_ms=%.1f loaded=%d failed=%d",
			map_ms + reloc_ms, map_ms, libgodot_ms, coreclr_ms, reloc_ms, loaded, failed);
	rt_log("VmSize=%s VmRSS=%s (after mapping) Pss=%s", proc_kb("VmSize:").c_str(),
			proc_kb("VmRSS:").c_str(), proc_kb("Pss:", "/proc/self/smaps_rollup").c_str());

	if (loaded == 0) {
		snprintf(err, err_len, "no library could be mapped (%s)", first_error.c_str());
		return false;
	}
	return true;
}

// Point the engine patch at the unpacked payload. HSL_DOTNET_LIBS is what
// gd_mono.cpp's find_hostfxr() reads on OHOS, HSL_MANAGED_DIR is what
// GodotSharpDirs::get_api_assemblies_dir() returns (i.e. where sts2.dll and its
// .deps.json/.runtimeconfig.json must be), so hostfxr runs in self-contained app
// mode exactly like the 2.x HAP did - just from el2 instead of the bundle.
//
// The managed plumbing (and the MonoMod helper path) only makes sense when the
// manifest says the runtime carries .NET: a plain GDScript Godot 4/3 or a
// Ren'Py runtime must not be pointed at a managed/ directory that does not
// exist.
void apply_runtime_env(const RuntimeManifestConfig &cfg) {
	if (cfg.mono_enabled) {
		setenv("HSL_MANAGED_DIR", g_runtime_managed.c_str(), 1);
		setenv("HSL_DOTNET_LIBS", g_runtime_libs.c_str(), 1);
	}
	setenv("HSL_PACK_LIBS", g_runtime_libs.c_str(), 1);
	setenv("HSL_ELF_LOADER", "1", 1);

	// Same CoreCLR knobs napi_init.cpp applies for channel=coreclr. Repeated here
	// so a launch that forgets `--ps channel coreclr` still starts the runtime
	// instead of dying on a missing ICU or a refused write-xor-execute map. The GC
	// caps are crash_guard.cpp's (hsts_host_boot) and are never overridden here.
	setenv("DOTNET_SYSTEM_GLOBALIZATION_INVARIANT", "1", 1);
	setenv("DOTNET_SYSTEM_GLOBALIZATION_PREDEFINED_CULTURES_ONLY", "0", 1);
	setenv("DOTNET_EnableDiagnostics", "0", 1);
	setenv("DOTNET_EnableWriteXorExecute", "0", 1);
	setenv("DOTNET_gcServer", "0", 1);
	setenv("DOTNET_gcConcurrent", "0", 1);
	setenv("DOTNET_GCNoAffinitize", "1", 1);
	setenv("DOTNET_GCHeapCount", "1", 1);

	// MonoMod/0Harmony would otherwise mkstemp() into a /tmp that does not exist
	// and then dlopen() from the app data dir (refused by OHOS). 0Harmony is
	// patched to return this path as-is; the file ships in libs/.
	if (cfg.mono_enabled) {
		const std::string helper = g_runtime_libs + "/libmm_exhelper.so";
		setenv("MONOMOD_HelperDropPath", helper.c_str(), 1);
	}

	// CoreCLR writes temp files; the sandbox has nothing pointing at a writable
	// TMPDIR until we make one.
	const std::string tmp = g_files_dir + "/tmp";
	mkdir_p(tmp);
	setenv("TMPDIR", tmp.c_str(), 1);
	setenv("TMP", tmp.c_str(), 1);
	setenv("TEMP", tmp.c_str(), 1);

	rt_log("HSL_PACK_LIBS=%s mono=%d kind=%s", g_runtime_libs.c_str(),
			cfg.mono_enabled ? 1 : 0, cfg.runtime_kind.c_str());
	if (cfg.mono_enabled) {
		rt_log("HSL_MANAGED_DIR=%s", g_runtime_managed.c_str());
		rt_log("HSL_DOTNET_LIBS=%s", g_runtime_libs.c_str());
	}
}

// ----------------------------------------------------------------- overrides --
std::vector<std::string> read_lines(const std::string &path) {
	std::vector<std::string> lines;
	const std::string text = read_small(path, 256 * 1024);
	size_t at = 0;
	while (at < text.size()) {
		const size_t nl = text.find('\n', at);
		const size_t end = nl == std::string::npos ? text.size() : nl;
		std::string line = text.substr(at, end - at);
		if (!line.empty() && line.back() == '\r') line.pop_back();
		lines.push_back(line);
		at = nl == std::string::npos ? text.size() : nl + 1;
	}
	if (!lines.empty() && lines.back().empty()) lines.pop_back();
	return lines;
}

bool line_contains(const std::vector<std::string> &lines, const std::string &needle) {
	for (const std::string &line : lines) {
		if (line == needle) return true;
	}
	return false;
}

// The zip's location: what launch.json named, else the documented drop points.
std::string find_runtime_zip(const std::string &channel) {
	if (!g_hsl_launch.runtimeZipPath.empty()) {
		if (file_exists(g_hsl_launch.runtimeZipPath)) {
			return g_hsl_launch.runtimeZipPath;
		}
		rt_log("launch.json named %s but it does not exist, searching the defaults",
				g_hsl_launch.runtimeZipPath.c_str());
		return std::string();
	}
	const std::string name = "hsl-runtime-" + channel + ".zip";
	std::vector<std::string> candidates;
	for (const char *root : kZipRoots) {
		candidates.push_back(std::string(root) + "/" + channel + "/" + name);
		candidates.push_back(std::string(root) + "/" + name);
	}
	// 3.0 PoC-era drop point, kept so an already-pushed archive keeps working.
	candidates.push_back("/storage/Users/currentUser/Download/HSL/poc-zip/hsl-runtime-coreclr.zip");
	candidates.push_back(g_files_dir + "/" + name);
	for (const std::string &cand : candidates) {
		if (file_exists(cand)) return cand;
	}
	return std::string();
}

void apply_manifest_overrides(const RuntimeManifestConfig &cfg) {
	for (const auto &kv : cfg.env) {
		setenv(kv.first.c_str(), kv.second.c_str(), 1);
		rt_log("manifest env %s=%s", kv.first.c_str(), kv.second.c_str());
	}
	if (cfg.default_cl_args.empty()) return;
	const char *cl_path = getenv("HSL_CL_ARGS_FILE");
	if (cl_path == nullptr || cl_path[0] == 0) return;
	// Merge, do not overwrite: launch.json's own argv (or the derived line) wins,
	// and a manifest flag is only added when that flag is not there yet. The
	// previous "skip entirely when clArgs is non-empty" rule meant a runtime's
	// required flags (e.g. `--rendering-method mobile`) silently disappeared as
	// soon as the launcher passed any argument at all.
	std::vector<std::string> lines = read_lines(cl_path);
	const size_t before = lines.size();
	const std::vector<std::string> &wanted = cfg.default_cl_args;
	for (size_t i = 0; i < wanted.size(); i++) {
		const std::string &flag = wanted[i];
		if (flag.empty() || line_contains(lines, flag)) continue;
		lines.push_back(flag);
		// `--key value`: take the value too when the next token is not itself a
		// flag. (`--force-steam=off` style already carries its value.)
		if (flag[0] == '-' && i + 1 < wanted.size() && !wanted[i + 1].empty() &&
				wanted[i + 1][0] != '-') {
			const std::string &value = wanted[i + 1];
			if (!line_contains(lines, value)) lines.push_back(value);
			i++;
		}
	}
	if (lines.size() == before) {
		rt_log("manifest defaultClArgs already present in %s", cl_path);
		return;
	}
	FILE *f = fopen(cl_path, "wb");
	if (f == nullptr) {
		rt_log("warning: cannot rewrite %s: %s", cl_path, strerror(errno));
		return;
	}
	for (const std::string &line : lines) {
		fprintf(f, "%s\n", line.c_str());
	}
	fclose(f);
	rt_log("manifest merged %zu defaultClArgs into %s (%zu -> %zu lines)",
			cfg.default_cl_args.size(), cl_path, before, lines.size());
}

} // namespace

// ============================== public API ==================================

bool hsl_engine_ready() { return g_ready; }

const char *hsl_engine_pack_id() { return g_pack_id; }

bool hsl_engine_load_pack(char *err, size_t err_len) {
	if (g_ready) return true;
	const double t_boot = now_ms();

	g_files_dir = pick_files_dir();
	mkdir_p(g_files_dir);
	if (g_log == nullptr) {
		g_log = fopen((g_files_dir + "/runtime_boot.log").c_str(), "wb");
		if (g_log != nullptr) hslelf::set_log_file(g_log);
	}
	rt_log("=== HSL 3.0 runtime (single HAP, zip runtime) ===");
	rt_log("filesDir=%s libentry.so only", g_files_dir.c_str());

	const std::string channel = g_hsl_launch.channel.empty() ? "coreclr" : g_hsl_launch.channel;

	// 1. Where the runtime lives. launch.json's runtimeDir wins; the default
	//    matches what GameAbility.ets computes when it is launched without one
	//    (<filesDir>/runtimes/<channel>), so both sides always agree.
	g_runtime_root = g_hsl_launch.runtimeDir;
	if (g_runtime_root.empty()) {
		g_runtime_root = g_files_dir + "/runtimes/" + channel;
	}
	g_runtime_libs = g_runtime_root + "/libs";
	g_runtime_managed = g_runtime_root + "/managed";
	rt_log("channel=%s runtimeDir=%s", channel.c_str(), g_runtime_root.c_str());

	// 1b. runtime_manifest.json FIRST: its `entryLib` decides what "the runtime is
	//     present" even means, so it has to be read before any existence check or
	//     .ready stamp comparison. A custom runtime (libs/libgodot3.so,
	//     libs/librenpy.so, ...) would otherwise be declared missing.
	RuntimeManifestConfig manifest_cfg = load_manifest_config(g_runtime_root, channel);
	rt_log("manifest entry=%s kind=%s mono=%d loaded=%d", manifest_cfg.entry_rel.c_str(),
			manifest_cfg.runtime_kind.c_str(), manifest_cfg.mono_enabled ? 1 : 0,
			file_exists(g_runtime_root + "/runtime_manifest.json") ? 1 : 0);

	const bool present = file_exists(g_runtime_root + "/" + manifest_cfg.entry_rel);
	const std::string zip = find_runtime_zip(channel);

	// 2. Unpack only when the directory is missing or its stamp does not match the
	//    archive. A warm boot does two stat() calls and one 100-byte read.
	if (!zip.empty()) {
		if (present && cached_current(g_runtime_root, zip, manifest_cfg.entry_rel)) {
			rt_log("zip=%s cached=1 (size+mtime match, 0 ms extraction) runtimeDir=%s",
					zip.c_str(), g_runtime_root.c_str());
		} else {
			rt_log("zip=%s size=%.1f MiB -> %s", zip.c_str(), file_size(zip) / 1048576.0,
					g_runtime_root.c_str());
			const ExtractResult ex = extract_zip(zip, g_runtime_root, manifest_cfg.entry_rel);
			if (!ex.ok) {
				snprintf(err, err_len, "unpack %s failed: %s", zip.c_str(), ex.error.c_str());
				rt_log_error("%s", err);
				return false;
			}
			rt_log("extract_ms=%.1f files=%d uncompressed=%.1f MiB", ex.ms, ex.files,
					ex.bytes / 1048576.0);
			// The archive carries its own manifest; it is the authority now.
			manifest_cfg = load_manifest_config(g_runtime_root, channel);
		}
	} else if (present) {
		// Pre-provisioned runtime (the launcher copied it, or an older install).
		rt_log("no zip, using the runtime already in %s", g_runtime_root.c_str());
	} else {
		snprintf(err, err_len,
				"no runtime: %s has no %s and no hsl-runtime-%s.zip was found "
				"(looked next to %s and in the HSL Download directories)",
				g_runtime_root.c_str(), manifest_cfg.entry_rel.c_str(), channel.c_str(),
				g_files_dir.c_str());
		rt_log_error("%s", err);
		return false;
	}

	// 3. Layout sanity: require entryLib (default libs/libgodot.so); managed/ is
	//    optional for pure GDScript or custom runtimes.
	const std::string entry_path = g_runtime_root + "/" + manifest_cfg.entry_rel;
	if (!dir_exists(g_runtime_libs) || !file_exists(entry_path)) {
		snprintf(err, err_len, "runtime layout invalid under %s (need %s)",
				g_runtime_root.c_str(), manifest_cfg.entry_rel.c_str());
		rt_log_error("%s", err);
		return false;
	}

	// 4. Platform scope first: preload system libs declared by the runtime manifest (or default).
	preload_platform(manifest_cfg);
	if (manifest_cfg.mono_enabled) {
		link_natives_into_managed(manifest_cfg.entry_base);
	}

	// 5. Map every runtime library from el2.
	const double t_elf = now_ms();
	if (!load_runtime_libs(manifest_cfg, err, err_len)) {
		rt_log_error("%s", err);
		return false;
	}
	const double elf_ms = now_ms() - t_elf;
	apply_runtime_env(manifest_cfg);
	apply_manifest_overrides(manifest_cfg);

	// 6. Optional .NET bring-up self-check (fork, so the engine's own hostfxr
	//    initialization in this process is unaffected).
	if (manifest_cfg.mono_enabled) {
		run_spine_check(g_files_dir);
	}

	// 7. Hand the engine entry points to napi_init.cpp. lookup_global is enough:
	//    the entry library is the only provider of godot_init in the whole process.
	void *init_fn = hslelf::lookup_global("godot_init");
	void *touch_fn = hslelf::lookup_global("godot_touch");
	void *mouse_fn = hslelf::lookup_global("godot_mouse");
	void *key_fn = hslelf::lookup_global("godot_key");
	void *resize_fn = hslelf::lookup_global("godot_resize");
	void *window_fn = hslelf::lookup_global("godot_window_event");
	if (init_fn == nullptr || resize_fn == nullptr) {
		snprintf(err, err_len,
				"runtime kind '%s' from %s does not export the godot_init/godot_resize "
				"NAPI bridge (init=%p resize=%p): this build only drives Godot-family "
				"runtimes; a Ren'Py/RPG Maker runtime needs its own NAPI bridge in "
				"napi_init.cpp",
				manifest_cfg.runtime_kind.c_str(), entry_path.c_str(), init_fn, resize_fn);
		rt_log_error("%s", err);
		return false;
	}
	g_hsl_engine_api.godot_init =
			(int64_t (*)(NativeResourceManager *, void *, int32_t, int64_t, int64_t, const char *))init_fn;
	g_hsl_engine_api.godot_touch = (void (*)(GodotTouchEvent *, int))touch_fn;
	g_hsl_engine_api.godot_mouse = (void (*)(GodotMouseEvent *))mouse_fn;
	g_hsl_engine_api.godot_key = (void (*)(GodotKeyEvent *))key_fn;
	g_hsl_engine_api.godot_resize = (void (*)(uint32_t, uint32_t))resize_fn;
	g_hsl_engine_api.godot_window_event = (void (*)(int32_t))window_fn;

	// Optional engine patches used by the NAPI surface. Absent on a plain upstream
	// build, which then answers -1 instead of failing to link.
	g_hsl_engine_api.hsl_path_size =
			(long long (*)(const char *))hslelf::lookup_global("hsl_path_size");
	if (g_hsl_engine_api.hsl_path_size == nullptr) {
		rt_log("hsl_path_size not exported by this engine (hslPathSize() will return -1)");
	}

	const double total_ms = now_ms() - t_boot;
	snprintf(g_pack_id, sizeof(g_pack_id), "zip:%s", g_runtime_root.c_str());
	rt_log("engine ready: godot_init=%p elf_load_ms=%.1f total_boot_ms=%.1f objects=%zu", init_fn,
			elf_ms, total_ms, hslelf::count());
	rt_log("VmSize=%s VmRSS=%s Pss=%s", proc_kb("VmSize:").c_str(), proc_kb("VmRSS:").c_str(),
			proc_kb("Pss:", "/proc/self/smaps_rollup").c_str());
	g_ready = true;
	return true;
}
