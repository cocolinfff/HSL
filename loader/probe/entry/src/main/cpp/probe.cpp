// HSL Phase-0 probe: does the official .NET 9 linux-musl-arm64 CoreCLR
// initialize and JIT inside an OpenHarmony app sandbox?
//
// Load order (each step logged to files/probe.log + hilog tag HslProbe):
//   1. extract rawfile/dotnet/*.dll to <files>/dotnet (TPA needs real files)
//   2. dlopen libhslshim.so RTLD_GLOBAL  (syscall interposition + musl gaps)
//   3. dlopen libcoreclr.so
//   4. coreclr_initialize with TPA / APP_PATHS / sandbox env
//   5. coreclr_create_delegate -> HslProbe.Entry.Run()
//
// The managed side prints to stdout (redirected to <files>/stdout.log) and runs
// a Harmony PatchAll, i.e. a MonoMod detour, which is the real ACL test:
// without ALLOW_WRITABLE_CODE_MEMORY the detour cannot be allocated.

#include <napi/native_api.h>

#include <hilog/log.h>
#include <rawfile/raw_file.h>
#include <rawfile/raw_file_manager.h>

#include <dlfcn.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>
#include "hsl_elf.h"
#include <signal.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <ucontext.h>

#include <string>
#include <vector>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3201
#define LOG_TAG "HslProbe"

extern "C" int OH_AbilityRuntime_ApplicationContextGetFilesDir(char *buf, int32_t cap, int32_t *written);

namespace {

constexpr int kMaxLog = 700;
char g_log_path[512];
FILE *g_log = nullptr;
int g_line = 0;
std::string g_files_dir;

void plog(const char *fmt, ...) {
    char buf[kMaxLog];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n < 0) {
        return;
    }
    OH_LOG_INFO(LOG_APP, "%{public}s", buf);
    if (g_log != nullptr && g_line < 4000) {
        g_line++;
        fprintf(g_log, "%s\n", buf);
        fflush(g_log);
    }
}

bool read_files_dir(char *out, size_t cap) {
    int32_t written = 0;
    if (OH_AbilityRuntime_ApplicationContextGetFilesDir(out, (int32_t)cap, &written) != 0 || written <= 0) {
        return false;
    }
    return true;
}

bool mkdirs(const std::string &path) {
    std::string cur;
    for (size_t i = 0; i < path.size(); i++) {
        cur.push_back(path[i]);
        if (path[i] == '/' && cur.size() > 1) {
            mkdir(cur.c_str(), 0755);
        }
    }
    mkdir(path.c_str(), 0755);
    struct stat st {};
    return stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

bool file_exists(const std::string &p) {
    struct stat st {};
    return stat(p.c_str(), &st) == 0;
}

long file_size(const std::string &p) {
    struct stat st {};
    if (stat(p.c_str(), &st) != 0) {
        return -1;
    }
    return (long)st.st_size;
}

std::vector<std::string> list_dir(const std::string &dir, const char *suffix) {
    std::vector<std::string> out;
    DIR *d = opendir(dir.c_str());
    if (d == nullptr) {
        return out;
    }
    struct dirent *e = nullptr;
    while ((e = readdir(d)) != nullptr) {
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) {
            continue;
        }
        std::string name(e->d_name);
        if (suffix != nullptr) {
            size_t sl = strlen(suffix);
            if (name.size() < sl || name.compare(name.size() - sl, sl, suffix) != 0) {
                continue;
            }
        }
        out.push_back(name);
    }
    closedir(d);
    return out;
}

// ---- rawfile extraction ------------------------------------------------

// The managed payload is shipped gzipped (HAP entries are stored, not
// compressed) so a 25 MB BCL does not dominate the package size.
bool gunzip_to_file(RawFile64 *rf, FILE *out) {
    uint8_t in[1 << 16];
    uint8_t obuf[1 << 16];
    z_stream zs{};
    if (inflateInit2(&zs, 15 + 32) != Z_OK) {  // gzip or zlib
        return false;
    }
    bool ok = true;
    int got = 0;
    do {
        got = OH_ResourceManager_ReadRawFile64(rf, in, sizeof(in));
        if (got < 0) {
            ok = false;
            break;
        }
        zs.next_in = in;
        zs.avail_in = (uInt)got;
        while (zs.avail_in > 0) {
            zs.next_out = obuf;
            zs.avail_out = sizeof(obuf);
            int rc = inflate(&zs, Z_NO_FLUSH);
            if (rc != Z_OK && rc != Z_STREAM_END) {
                ok = false;
                break;
            }
            size_t have = sizeof(obuf) - zs.avail_out;
            if (have > 0 && fwrite(obuf, 1, have, out) != have) {
                ok = false;
                break;
            }
            if (rc == Z_STREAM_END) {
                break;
            }
        }
        if (!ok) {
            break;
        }
    } while (got > 0);
    inflateEnd(&zs);
    return ok;
}

bool extract_rawdir(NativeResourceManager *rm, const char *raw_dir_name, const std::string &dst_dir) {
    RawDir *dir = OH_ResourceManager_OpenRawDir(rm, raw_dir_name);
    if (dir == nullptr) {
        plog("extract: OpenRawDir(%s) failed", raw_dir_name);
        return false;
    }
    int count = OH_ResourceManager_GetRawFileCount(dir);
    if (!mkdirs(dst_dir)) {
        OH_ResourceManager_CloseRawDir(dir);
        return false;
    }

    // Payload changed: drop the previous extraction so the TPA is exactly the
    // current manifest (a stale 171-DLL directory silently hides mistakes).
    std::vector<std::string> stale = list_dir(dst_dir, nullptr);
    for (size_t i = 0; i < stale.size(); i++) {
        unlink((dst_dir + "/" + stale[i]).c_str());
    }
    plog("extract: rawfile/%s has %d entries -> %s", raw_dir_name, count, dst_dir.c_str());
    int copied = 0;
    int failed = 0;
    for (int i = 0; i < count; i++) {
        const char *name = OH_ResourceManager_GetRawFileName(dir, i);
        if (name == nullptr) {
            continue;
        }
        std::string entry(name);
        bool gz = entry.size() > 3 && entry.compare(entry.size() - 3, 3, ".gz") == 0;
        std::string out_name = gz ? entry.substr(0, entry.size() - 3) : entry;
        std::string dst = dst_dir + "/" + out_name;
        std::string raw_path = std::string(raw_dir_name) + "/" + name;
        RawFile64 *rf = OH_ResourceManager_OpenRawFile64(rm, raw_path.c_str());
        if (rf == nullptr) {
            plog("extract: open raw %s failed", raw_path.c_str());
            failed++;
            continue;
        }
        FILE *out = fopen(dst.c_str(), "wb");
        if (out == nullptr) {
            plog("extract: fopen %s failed errno=%d", dst.c_str(), errno);
            OH_ResourceManager_CloseRawFile64(rf);
            failed++;
            continue;
        }
        bool ok = false;
        if (gz) {
            ok = gunzip_to_file(rf, out);
        } else {
            uint8_t buf[1 << 16];
            int got = 0;
            ok = true;
            while ((got = OH_ResourceManager_ReadRawFile64(rf, buf, sizeof(buf))) > 0) {
                if (fwrite(buf, 1, (size_t)got, out) != (size_t)got) {
                    ok = false;
                    break;
                }
            }
        }
        fclose(out);
        OH_ResourceManager_CloseRawFile64(rf);
        if (!ok) {
            plog("extract: failed %s", out_name.c_str());
            failed++;
        } else {
            copied++;
        }
    }
    OH_ResourceManager_CloseRawDir(dir);
    plog("extract: copied=%d failed=%d", copied, failed);
    return failed == 0;
}

// ---- device capability probes -----------------------------------------

// 1. dlopen() from filesDir. Expected to fail on OHOS: the kernel MAP_XPM
//    check verifies code signatures, so app-data .so files are rejected.
int probe_dlopen_from_files() {
    std::string src = "/data/storage/el1/bundle/libs/arm64/libhslshim.so";
    std::string dst = g_files_dir + "/shlib/testshim.so";
    mkdirs(g_files_dir + "/shlib");
    FILE *in = fopen(src.c_str(), "rb");
    if (in == nullptr) {
        plog("[execmem] dlopen-test: cannot open %s", src.c_str());
        return -1;
    }
    FILE *out = fopen(dst.c_str(), "wb");
    char buf[1 << 16];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), in)) > 0) {
        fwrite(buf, 1, n, out);
    }
    fclose(in);
    fclose(out);
    void *h = dlopen(dst.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (h == nullptr) {
        plog("[execmem] dlopen(filesDir) FAILED: %s", dlerror());
        return 0;
    }
    plog("[execmem] dlopen(filesDir) OK (system loader allows app data)");
    dlclose(h);
    return 1;
}

// 1c. Runtime-pack path: map a library that lives in the app sandbox with the
// in-tree loader, which is what the release architecture depends on.
void probe_runtime_pack() {
    const std::string libs = g_files_dir + "/rp/libs";
    mkdirs(libs);
    const char *names[] = {"libgodot.so", "libfmod.so", "libfmodstudio.so",
                           "libspine_godot.android.template_release.arm64.so",
                           "libGodotFmod.android.template_release.arm64.so",
                           "libtlsprobe.so", "libc++_shared.so"};
    for (const char *name : names) {
        std::string src = std::string("/data/storage/el1/bundle/libs/arm64/") + name;
        std::string dst = libs + "/" + name;
        struct stat st {};
        if (stat(dst.c_str(), &st) == 0) {
            continue;
        }
        FILE *in = fopen(src.c_str(), "rb");
        if (in == nullptr) {
            plog("[rp] missing %s", src.c_str());
            continue;
        }
        FILE *out = fopen(dst.c_str(), "wb");
        if (out == nullptr) {
            fclose(in);
            plog("[rp] cannot write %s", dst.c_str());
            continue;
        }
        char buf[1 << 16];
        size_t n;
        while ((n = fread(buf, 1, sizeof(buf), in)) > 0) {
            fwrite(buf, 1, n, out);
        }
        fclose(in);
        fclose(out);
    }
    hsl_elf::add_search_dir(libs.c_str());
    std::string err;

    // Batch mode: map+register everything, then relocate with the full symbol
    // set, then run initialisers in dependency order.
    hsl_elf::begin_batch();
    std::string cxxerr;
    hsl_elf::LoadedObject *cxx = hsl_elf::load((libs + "/libc++_shared.so").c_str(), &cxxerr);
    hsl_elf::LoadedObject *godot = hsl_elf::load((libs + "/libgodot.so").c_str(), &cxxerr);
    hsl_elf::LoadedObject *spine = hsl_elf::load(
        (libs + "/libspine_godot.android.template_release.arm64.so").c_str(), &cxxerr);
    hsl_elf::LoadedObject *tls = hsl_elf::load((libs + "/libtlsprobe.so").c_str(), &cxxerr);
    std::string batcherr;
    hsl_elf::end_batch(&batcherr);

    plog("[rp] batch done: cxx=%p godot=%p spine=%p tls=%p err=%s",
         cxx, godot, spine, tls, batcherr.empty() ? "-" : batcherr.c_str());
    if (godot != nullptr) {
        plog("[rp] libgodot unresolved=%d unsupported=%d span=%.1f MB",
             godot->unresolved, godot->unsupported_relocs, godot->span / 1e6);
    }
    if (spine != nullptr) {
        plog("[rp] libspine unresolved=%d unsupported=%d", spine->unresolved,
             spine->unsupported_relocs);
    }
    if (tls != nullptr) {
        auto bump = (int (*)(int))hsl_elf::lookup(tls, "hsl_tls_bump");
        plog("[rp] libtlsprobe unresolved=%d bump=%d-%d", tls->unresolved,
             bump ? bump(3) : -1, bump ? bump(2) : -1);
    }
    // The real target; only present when the engine libs are staged.
    err.clear();
    hsl_elf::LoadedObject *o = hsl_elf::load((libs + "/libgodot.so").c_str(), &err);
    if (o == nullptr) {
        plog("[rp] libgodot load FAILED: %s", err.c_str());
        return;
    }
    plog("[rp] libgodot loaded: unresolved=%d unsupported=%d span=%.1f MB",
         o->unresolved, o->unsupported_relocs, o->span / 1e6);
    void *sym = hsl_elf::lookup(o, "godotsharp_printerr");
    plog("[rp] lookup godotsharp_printerr -> %p", sym);
}

// 1b. Load the same DSO with the in-tree loader (runtime-pack path).
int probe_custom_loader() {
    std::string p = g_files_dir + "/shlib/testshim.so";
    std::string err;
    hsl_elf::LoadedObject *o = hsl_elf::load(p.c_str(), &err);
    if (o == nullptr) {
        plog("[elf] custom loader FAILED: %s", err.c_str());
        return -1;
    }
    using fn_t = char *(*)(const char *);
    auto f = (fn_t)hsl_elf::lookup(o, "secure_getenv");
    if (f == nullptr) {
        plog("[elf] custom loader: lookup secure_getenv failed");
        return -2;
    }
    char *v = f("PATH");
    plog("[elf] custom loader OK: unresolved=%d unsupported=%d PATH=%s",
         o->unresolved, o->unsupported_relocs, v ? "set" : "null");
    return 1;
}

// 2. anonymous RW -> RX: the primitive a custom ELF loader needs.
//    Requires ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY.
int probe_execmem() {
    void *p = mmap(nullptr, 4096, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) {
        plog("[execmem] mmap RW failed errno=%d", errno);
        return -1;
    }
    // mov w0, #42 ; ret
    uint32_t code[2] = {0x52800540u, 0xd65f03c0u};
    memcpy(p, code, sizeof(code));
    if (mprotect(p, 4096, PROT_READ | PROT_EXEC) != 0) {
        plog("[execmem] mprotect(RX) FAILED errno=%d", errno);
        munmap(p, 4096);
        return 0;
    }
    using fn_t = int (*)();
    int r = ((fn_t)p)();
    plog("[execmem] mprotect(RX)+call OK -> %d", r);
    munmap(p, 4096);
    return r == 42 ? 1 : 2;
}

// PAL/GC need more than a 4 KiB RWX page: they reserve large PROT_NONE spans,
// sometimes at a fixed hint, and the W^X path wants a memfd double mapping.
// Log each pattern so an init failure can be attributed to a specific syscall.
int probe_memory() {
    const size_t sizes[] = {size_t(512) << 20, size_t(4) << 30};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
        errno = 0;
        void *p = mmap(nullptr, sizes[i], PROT_NONE,
                       MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
        if (p == MAP_FAILED) {
            plog("[mem] reserve %zu MiB FAILED errno=%d", sizes[i] >> 20, errno);
        } else {
            plog("[mem] reserve %zu MiB ok at %p", sizes[i] >> 20, p);
            munmap(p, sizes[i]);
        }
    }

    // Fixed-address hint (PAL passes the requested base and then verifies that
    // mmap honoured it, otherwise ERROR_INVALID_ADDRESS).
    void *hint = (void *)0x2000000000ULL;
    errno = 0;
    void *p = mmap(hint, size_t(256) << 20, PROT_NONE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (p == MAP_FAILED) {
        plog("[mem] hinted reserve FAILED errno=%d", errno);
    } else {
        plog("[mem] hinted reserve -> %p (honoured=%d)", p, p == hint);
        munmap(p, size_t(256) << 20);
    }

    // Direct RWX request: CoreCLR's non-W^X path reserves, commits RW and then
    // mprotects to RWX (which the kernel rejects). If a *fresh* RWX mapping is
    // accepted, a shim can emulate the flip by remapping instead of mprotecting.
    errno = 0;
    void *rwx = mmap(nullptr, 65536, PROT_READ | PROT_WRITE | PROT_EXEC,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    plog("[mem] direct RWX mmap=%s errno=%d", rwx == MAP_FAILED ? "FAILED" : "ok", rwx == MAP_FAILED ? errno : 0);
    if (rwx != MAP_FAILED) {
        munmap(rwx, 65536);
    }
    errno = 0;
    void *rxw = mmap(nullptr, 65536, PROT_READ | PROT_EXEC,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    int to_rw = rxw == MAP_FAILED ? -1 : mprotect(rxw, 65536, PROT_READ | PROT_WRITE);
    plog("[mem] mmap RX then mprotect RW = %d errno=%d", to_rw, to_rw == 0 ? 0 : errno);
    if (rxw != MAP_FAILED) {
        munmap(rxw, 65536);
    }
    errno = 0;
    void *p_none = mmap(nullptr, 65536, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    int to_rwx = p_none == MAP_FAILED ? -1 : mprotect(p_none, 65536, PROT_READ | PROT_WRITE | PROT_EXEC);
    plog("[mem] PROT_NONE then mprotect RWX = %d errno=%d", to_rwx, to_rwx == 0 ? 0 : errno);
    if (p_none != MAP_FAILED) {
        munmap(p_none, 65536);
    }

    // W^X style: anonymous writable mapping flipped to executable.
    errno = 0;
    void *rw = mmap(nullptr, size_t(64) << 20, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (rw != MAP_FAILED) {
        int mpr = mprotect(rw, size_t(64) << 20, PROT_READ | PROT_EXEC);
        plog("[mem] 64 MiB RW->RX mprotect=%d errno=%d", mpr, mpr == 0 ? 0 : errno);
        munmap(rw, size_t(64) << 20);
    } else {
        plog("[mem] 64 MiB RW mmap FAILED errno=%d", errno);
    }

#ifdef __NR_memfd_create
    errno = 0;
    int fd = (int)syscall(__NR_memfd_create, "hslprobe", 0u);
    if (fd >= 0) {
        if (ftruncate(fd, size_t(8) << 20) == 0) {
            void *m = mmap(nullptr, size_t(8) << 20, PROT_READ | PROT_WRITE,
                           MAP_SHARED, fd, 0);
            plog("[mem] memfd mmap=%s errno=%d", m == MAP_FAILED ? "FAILED" : "ok", errno);
            if (m != MAP_FAILED) {
                // The W^X path maps the same memfd page RW and then flips it to
                // RX; OHOS refuses that (EACCES), which is what kills CoreCLR's
                // DoubleMapper here.
                int rx = mprotect(m, size_t(8) << 20, PROT_READ | PROT_EXEC);
                plog("[mem] memfd MAP_SHARED RW->RX mprotect=%d errno=%d", rx, rx == 0 ? 0 : errno);
                munmap(m, size_t(8) << 20);

                // Alternative if mprotect is refused: replace the mapping with
                // a fresh PROT_EXEC view of the same fd at the same address.
                void *rw2 = mmap(nullptr, size_t(4096), PROT_READ | PROT_WRITE,
                                 MAP_SHARED, fd, 0);
                if (rw2 != MAP_FAILED) {
                    memset(rw2, 0x1f, 4096);
                    errno = 0;
                    void *r1 = mmap(rw2, 4096, PROT_READ | PROT_EXEC,
                                    MAP_SHARED | MAP_FIXED, fd, 0);
                    plog("[mem] memfd RX via MAP_FIXED remap=%s errno=%d",
                         r1 == rw2 ? "ok" : "FAILED", r1 == rw2 ? 0 : errno);
                    errno = 0;
                    void *pv = mmap(nullptr, 4096, PROT_READ | PROT_WRITE,
                                    MAP_PRIVATE, fd, 0);
                    int prx = pv == MAP_FAILED ? -1 : mprotect(pv, 4096, PROT_READ | PROT_EXEC);
                    plog("[mem] memfd MAP_PRIVATE RW->RX mprotect=%d errno=%d",
                         prx, prx == 0 ? 0 : errno);
                    if (pv != MAP_FAILED) {
                        munmap(pv, 4096);
                    }
                }
            }
        } else {
            plog("[mem] memfd ftruncate FAILED errno=%d", errno);
        }
        close(fd);
    } else {
        plog("[mem] memfd_create FAILED errno=%d", errno);
    }
#endif
    return 0;
}

// `<files>/probe.cfg`: KEY=VALUE lines applied on top of the built-in env, so
// runtime knobs (GC sizing, CoreCLR logging) can be tuned without rebuilding
// the HAP.
void apply_probe_cfg(const std::string &files) {
    const std::string path = files + "/probe.cfg";
    FILE *f = fopen(path.c_str(), "r");
    if (f == nullptr) {
        plog("cfg: %s absent, using defaults", path.c_str());
        return;
    }
    char line[512];
    while (fgets(line, sizeof(line), f) != nullptr) {
        std::string s(line);
        while (!s.empty() && (s.back() == '\n' || s.back() == '\r' || s.back() == ' ')) {
            s.pop_back();
        }
        if (s.empty() || s[0] == '#') {
            continue;
        }
        size_t eq = s.find('=');
        if (eq == std::string::npos) {
            continue;
        }
        const std::string k = s.substr(0, eq);
        const std::string v = s.substr(eq + 1);
        setenv(k.c_str(), v.c_str(), 1);
        plog("cfg: %s=%s", k.c_str(), v.c_str());
    }
    fclose(f);
}

#include <setjmp.h>

sigjmp_buf g_recover;
volatile sig_atomic_t g_guarded = 0;
volatile sig_atomic_t g_fault_sig = 0;

void crash_handler(int sig, siginfo_t *info, void *uctx) {
    char msg[256];
    unsigned long sysnr = 0;
    if (uctx != nullptr && sig == SIGSYS) {
        sysnr = (unsigned long)((ucontext_t *)uctx)->uc_mcontext.regs[8];
    }
    void *pc = uctx ? (void *)((ucontext_t *)uctx)->uc_mcontext.pc : nullptr;
    Dl_info where{};
    const char *mod = "?";
    unsigned long off = 0;
    if (pc != nullptr && dladdr(pc, &where) != 0 && where.dli_fname != nullptr) {
        mod = where.dli_fname;
        off = (unsigned long)pc - (unsigned long)where.dli_fbase;
    }
    int n = snprintf(msg, sizeof(msg),
                     "[fatal] signal %d si_code=%d addr=%p pc=%p(%s+0x%lx) syscall=%lu",
                     sig, info ? info->si_code : -1,
                     info ? info->si_addr : nullptr, pc, mod, off, sysnr);
    if (n > 0) {
        if (g_log != nullptr) {
            fwrite(msg, 1, (size_t)n, g_log);
            fwrite("\n", 1, 1, g_log);
            fflush(g_log);
        }
        ssize_t w = write(2, msg, (size_t)n);
        (void)w;
        static const char nl = '\n';
        w = write(2, &nl, 1);
        (void)w;
    }
    // OHOS seccomp traps the NUMA/membarrier probes CoreCLR's GC issues.
    // Our syscall() interposer cannot win the symbol lookup (libc is already in
    // the global scope before this DSO), so emulate them here: skip the svc and
    // return the documented no-op result.
    if (sig == SIGSYS && uctx != nullptr) {
        auto *uc = (ucontext_t *)uctx;
        unsigned long nr = (unsigned long)uc->uc_mcontext.regs[8];
        if (nr == 235 || nr == 236 || nr == 237 || nr == 239) {
            // Restart after the trapping `svc`: si_addr is the address of the
            // instruction that faulted (seccomp SECCOMP_RET_TRAP), which is
            // authoritative; uc_mcontext.pc is already past it on arm64 and
            // adding 4 there would skip the instruction after the svc.
            // arm64 advances ELR past `svc #0` before running the syscall body,
            // so the reported pc already points at the instruction following the
            // svc: emulating means only setting x0. Bumping pc by 4 (as an x86
            // seccomp sandbox would) skips the musl wrapper's errno conversion.
            unsigned long fault_pc = (unsigned long)uc->uc_mcontext.pc;
            long ret = (nr == 236) ? -38 : 0;  // get_mempolicy -> -ENOSYS
            if (g_log != nullptr) {
                char line[160];
                int m = snprintf(line, sizeof(line),
                                 "[syssigs] emulate syscall %lu -> %ld pc=%lx\n", nr, ret,
                                 fault_pc);
                fwrite(line, 1, (size_t)m, g_log);
                fflush(g_log);
            }
            uc->uc_mcontext.regs[0] = (unsigned long)ret;
            (void)fault_pc;
            return;
        }
    }

    // A diagnostic run must survive its subject crashing: when the guarded
    // region is active, report the fault through the log and hand control back
    // to the caller instead of taking the whole app down.
    if (g_guarded) {
        g_fault_sig = sig;
        siglongjmp(g_recover, 1);
    }

    signal(sig, SIG_DFL);
    raise(sig);
}

void install_crash_handlers() {
    struct sigaction sa {};
    sa.sa_sigaction = crash_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    static const int sigs[] = {SIGSEGV, SIGBUS, SIGILL, SIGSYS, SIGABRT, SIGFPE};
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        sigaction(sigs[i], &sa, nullptr);
    }
}

// ---- coreclr ----------------------------------------------------------

typedef int (*coreclr_initialize_fn)(const char *exe_path, const char *app_domain,
        int property_count, const char **keys, const char **values,
        void **host_handle, unsigned int *domain_id);
typedef int (*coreclr_create_delegate_fn)(void *host_handle, unsigned int domain_id,
        const char *assembly_name, const char *type_name, const char *method_name,
        void **delegate);
typedef int (*coreclr_shutdown_fn)(void *host_handle, unsigned int domain_id);

std::string dirname_of(const std::string &p) {
    size_t s = p.find_last_of('/');
    return s == std::string::npos ? std::string(".") : p.substr(0, s);
}

void *dlopen_module_local(const char *soname) {
    void *h = dlopen(soname, RTLD_NOW | RTLD_GLOBAL);
    if (h != nullptr) {
        plog("dlopen(%s) ok", soname);
        return h;
    }
    plog("dlopen(%s) FAILED: %s", soname, dlerror());
    return nullptr;
}

// `K=V;K=V` supplied by the ability (aa start --ps probeEnv ...). Applied after
// probe.cfg so knobs can be swept from the host without rebuilding the HAP.
std::string g_env_spec;

void apply_env_spec() {
    size_t start = 0;
    while (start < g_env_spec.size()) {
        size_t sep = g_env_spec.find(';', start);
        std::string kv = g_env_spec.substr(start, sep == std::string::npos ? std::string::npos : sep - start);
        start = (sep == std::string::npos) ? g_env_spec.size() : sep + 1;
        while (!kv.empty() && kv.front() == ' ') {
            kv.erase(kv.begin());
        }
        if (kv.empty() || kv[0] == '#') {
            continue;
        }
        size_t eq = kv.find('=');
        if (eq == std::string::npos) {
            continue;
        }
        const std::string k = kv.substr(0, eq);
        const std::string v = kv.substr(eq + 1);
        setenv(k.c_str(), v.c_str(), 1);
        plog("env: %s=%s", k.c_str(), v.c_str());
    }
}

extern "C" int hsl_traced_run(const char *log, int (*body)(void *), void *arg);

struct TraceCtx {
    std::string dotnet_dir;
    std::string lib_dir;
    std::string files;
};

static int coreclr_phase(const std::string &dotnet_dir, const std::string &lib_dir, const char *files);
static int coreclr_phase_thunk(void *arg);

int run_probe(NativeResourceManager *rm) {
    char files[512] = {0};
    if (!read_files_dir(files, sizeof(files))) {
        strcpy(files, "/data/storage/el2/base/files");
    }
    g_files_dir = files;
    snprintf(g_log_path, sizeof(g_log_path), "%s/probe.log", files);
    g_log = fopen(g_log_path, "a");
    if (g_log != nullptr) {
        fprintf(g_log, "\n===== probe run =====\n");
        fflush(g_log);
    }

    Dl_info self{};
    dladdr((void *)&run_probe, &self);
    std::string lib_dir = self.dli_fname ? dirname_of(self.dli_fname) : std::string(".");
    plog("files=%s", files);
    plog("module=%s", self.dli_fname ? self.dli_fname : "?");
    plog("libdir=%s", lib_dir.c_str());

    const std::string dotnet_dir = std::string(files) + "/dotnet";
    const std::string tmp_dir = std::string(files) + "/tmp";
    mkdirs(tmp_dir);
    setenv("TMPDIR", tmp_dir.c_str(), 1);
    setenv("TMP", tmp_dir.c_str(), 1);
    setenv("TEMP", tmp_dir.c_str(), 1);
    setenv("HOME", files, 1);
    // The OHOS sandbox rejects the GC's huge virtual reservation; the AOT host
    // uses the same pair and it is enough for JIT too.
    setenv("DOTNET_GCHeapHardLimit", "20000000", 1);  // hex 512 MiB
    setenv("DOTNET_GCgen0size", "1000000", 1);        // hex 16 MiB
    setenv("DOTNET_GCConserveMemory", "9", 1);
    setenv("DOTNET_GCNoAffinitize", "1", 1);
    setenv("DOTNET_GCHeapCount", "1", 1);
    // W^X uses a double mapping/memfd path that OHOS may refuse; the ACL
    // already lets us flip pages RW->RX, so turn the extra machinery off.
    setenv("DOTNET_EnableWriteXorExecute", "0", 1);
    setenv("DOTNET_EnableDiagnostics", "0", 1);
    setenv("DOTNET_SYSTEM_GLOBALIZATION_INVARIANT", "1", 1);
    setenv("DOTNET_gcServer", "0", 1);
    setenv("DOTNET_gcConcurrent", "0", 1);
    // CoreCLR's own trace channel: the failing PAL call is printed before the
    // HRESULT is returned. Needs LogEnable *and* a sink (file/console).
    setenv("DOTNET_LogEnable", "1", 1);
    setenv("DOTNET_LogFacility", "0xffffffff", 1);
    setenv("DOTNET_LogLevel", "0xffffffff", 1);
    setenv("DOTNET_LogToFile", "1", 1);
    setenv("DOTNET_LogFile", (std::string(files) + "/clr.log").c_str(), 1);
    setenv("DOTNET_LogFileAppend", "1", 1);
    setenv("DOTNET_LogFlushFile", "1", 1);
    setenv("DOTNET_LogToConsole", "1", 1);
    // Trace every mapping PAL/GC performs; the shim writes them to this file.
    setenv("HSL_TRACE_MMAP", (std::string(files) + "/mm.log").c_str(), 1);
    setenv("HSL_SKIP_ELF_SELFTEST", "1", 1);
    // Syscall tracing stays OFF unless probe.cfg asks for it: the tracer forks and
    // ptrace()s a child, and the sandbox refuses ptrace, so enabling it by default
    // made every run fail with rc=-1 before CoreCLR was even loaded.
    unsetenv("HSL_TRACE_SYSCALL");
    apply_probe_cfg(files);
    apply_env_spec();

    // CoreCLR reports init failures on stderr; in an app that channel is gone.
    // Redirect both streams into the sandbox before touching coreclr.
    {
        int fd = open((std::string(files) + "/stdout.log").c_str(),
                      O_CREAT | O_WRONLY | O_APPEND, 0644);
        if (fd >= 0) { dup2(fd, 1); close(fd); }
        fd = open((std::string(files) + "/stderr.log").c_str(),
                  O_CREAT | O_WRONLY | O_APPEND, 0644);
        if (fd >= 0) { dup2(fd, 2); close(fd); }
        fprintf(stderr, "\n===== probe stderr =====\n");
        fflush(stderr);
    }

    if (!extract_rawdir(rm, "dotnet", dotnet_dir)) {
        plog("FATAL: managed payload extraction failed");
        return -10;
    }

    // 1. compat shim first, RTLD_GLOBAL: syscall() interposition must win over
    //    libcoreclr's own lazy binding, and secure_getenv/pthread_getaffinity_np
    //    are missing from the OHOS libc.
    if (dlopen_module_local("libhslshim.so") == nullptr) {
        plog("WARN: shim not loaded, continuing");
    }

    install_crash_handlers();
    probe_memory();
    probe_dlopen_from_files();
    // The custom ELF loader self-test mutates its own mappings and is only
    // needed for loader work; skip it while chasing CoreCLR init so a crash in
    // the test cannot mask the runtime's own failure.
    if (getenv("HSL_SKIP_ELF_SELFTEST") == nullptr) {
        probe_custom_loader();
    } else {
        plog("[elf] selftest skipped");
    }
    probe_execmem();
    if (getenv("HSL_TEST_RP") != nullptr) {
        probe_runtime_pack();
    }

    // Everything below runs inside CoreCLR; optionally under a syscall tracer.
    const char *trace_log = getenv("HSL_TRACE_SYSCALL");
    if (trace_log != nullptr && trace_log[0] != 0) {
        plog("syscall trace -> %s", trace_log);
        TraceCtx ctx{dotnet_dir, lib_dir, std::string(files)};
        return hsl_traced_run(trace_log, &coreclr_phase_thunk, &ctx);
    }
    return coreclr_phase(dotnet_dir, lib_dir, files);
}

// CoreCLR part, factored out so it can run in a ptraced child.
static int coreclr_phase_thunk(void *arg) {
    TraceCtx *ctx = (TraceCtx *)arg;
    return coreclr_phase(ctx->dotnet_dir, ctx->lib_dir, ctx->files.c_str());
}

static int coreclr_phase(const std::string &dotnet_dir, const std::string &lib_dir, const char *files) {
    const std::string tmp_dir = std::string(files) + "/tmp";
    // 2. coreclr. Absolute path first, then soname (HAP libs are in the
    //    process linker namespace).
    std::string coreclr_path = lib_dir + "/libcoreclr.so";
    void *coreclr = dlopen(coreclr_path.c_str(), RTLD_NOW | RTLD_GLOBAL);
    if (coreclr == nullptr) {
        plog("dlopen(%s) FAILED: %s", coreclr_path.c_str(), dlerror());
        coreclr = dlopen("libcoreclr.so", RTLD_NOW | RTLD_GLOBAL);
    }
    if (coreclr == nullptr) {
        plog("FATAL: libcoreclr.so not loadable: %s", dlerror());
        return -20;
    }
    plog("libcoreclr.so loaded");

    auto coreclr_initialize = (coreclr_initialize_fn)dlsym(coreclr, "coreclr_initialize");
    auto coreclr_create_delegate = (coreclr_create_delegate_fn)dlsym(coreclr, "coreclr_create_delegate");
    auto coreclr_shutdown = (coreclr_shutdown_fn)dlsym(coreclr, "coreclr_shutdown");
    if (coreclr_initialize == nullptr || coreclr_create_delegate == nullptr) {
        plog("FATAL: coreclr exports missing");
        return -21;
    }

    // 3. TPA: every BCL dll extracted above.
    std::vector<std::string> dlls = list_dir(dotnet_dir, ".dll");
    std::string tpa;
    for (size_t i = 0; i < dlls.size(); i++) {
        if (i != 0) {
            tpa.push_back(':');
        }
        tpa += dotnet_dir + "/" + dlls[i];
    }
    plog("TPA: %zu assemblies", dlls.size());
    if (dlls.empty()) {
        return -11;
    }

    std::string native_dirs = lib_dir + ":" + dotnet_dir;
    std::string exe_path = dotnet_dir + "/HslProbe.dll";

    const char *keys[] = {
        "TRUSTED_PLATFORM_ASSEMBLIES",
        "APP_PATHS",
        "APP_NI_PATHS",
        "NATIVE_DLL_SEARCH_DIRECTORIES",
        "PLATFORM_RESOURCE_ROOTS",
        "System.Globalization.Invariant",
        "System.GC.Server",
        "System.GC.Concurrent",
        "TMPDIR",
    };
    std::string app_paths = dotnet_dir;
    const char *values[] = {
        tpa.c_str(),
        app_paths.c_str(),
        app_paths.c_str(),
        native_dirs.c_str(),
        app_paths.c_str(),
        "true",
        "false",
        "false",
        tmp_dir.c_str(),
    };

    // Dump the mapping layout once: a failing mprotect inside an already
    // mapped region can only be explained by knowing what backs that region.
    {
        FILE *maps = fopen("/proc/self/maps", "r");
        if (maps != nullptr) {
            char line[512];
            while (fgets(line, sizeof(line), maps) != nullptr) {
                if (strstr(line, "libcoreclr") != nullptr || strstr(line, "libclrjit") != nullptr ||
                        strstr(line, "libhslprobe") != nullptr || strstr(line, "libhslshim") != nullptr) {
                    plog("[maps] %s", line);
                }
            }
            fclose(maps);
        }
    }

    void *host = nullptr;
    unsigned int domain = 0;
    int rc = coreclr_initialize(exe_path.c_str(), "hsl-probe", (int)(sizeof(keys) / sizeof(keys[0])),
            keys, values, &host, &domain);
    plog("coreclr_initialize rc=0x%x host=%p domain=%u", rc, host, domain);
    if (rc != 0) {
        plog("FATAL: coreclr_initialize failed (0x%x = 0x%08x)", rc, rc);
        return -30;
    }

    void *fn = nullptr;
    rc = coreclr_create_delegate(host, domain, "HslProbe", "HslProbe.Entry", "Run", &fn);
    plog("coreclr_create_delegate rc=0x%x fn=%p", rc, fn);
    if (rc != 0 || fn == nullptr) {
        return -31;
    }

    using run_fn = int (*)();
    int managed = ((run_fn)fn)();
    plog("managed Run() returned %d", managed);

    if (coreclr_shutdown != nullptr) {
        int src = coreclr_shutdown(host, domain);
        plog("coreclr_shutdown rc=0x%x", src);
    }
    return managed;
}

NativeResourceManager *g_rm = nullptr;


napi_value js_set_resource_manager(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc >= 1) {
        g_rm = OH_ResourceManager_InitNativeResourceManager(env, args[0]);
    }
    napi_value ret = nullptr;
    napi_get_undefined(env, &ret);
    return ret;
}

napi_value js_set_env(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    g_env_spec.clear();
    if (argc >= 1) {
        size_t len = 0;
        if (napi_get_value_string_utf8(env, args[0], nullptr, 0, &len) == napi_ok && len > 0) {
            std::vector<char> buf(len + 1, 0);
            napi_get_value_string_utf8(env, args[0], buf.data(), buf.size(), &len);
            g_env_spec.assign(buf.data(), len);
        }
    }
    napi_value ret = nullptr;
    napi_get_undefined(env, &ret);
    return ret;
}

napi_value js_run_probe(napi_env env, napi_callback_info info) {
    (void)info;
    int rc = run_probe(g_rm);
    napi_value ret = nullptr;
    napi_create_int32(env, rc, &ret);
    return ret;
}

// Same run, but the report is self-describing: the resolved files directory, the
// return code, and the tail of both logs. The UI then shows the truth even when
// the native side writes somewhere other than the ability's filesDir.
std::string tail_of(const std::string &path, size_t limit) {
    FILE *f = fopen(path.c_str(), "r");
    if (f == nullptr) {
        return std::string("(missing) ") + path;
    }
    std::string all;
    char buf[4096];
    size_t got = 0;
    while ((got = fread(buf, 1, sizeof(buf), f)) > 0) {
        all.append(buf, got);
    }
    fclose(f);
    if (all.size() > limit) {
        all = all.substr(all.size() - limit);
    }
    return all.empty() ? std::string("(empty)") : all;
}

// Returns the last line of `path` that contains `needle`, or an empty string.
std::string last_line_with(const std::string &path, const char *needle) {
    FILE *f = fopen(path.c_str(), "r");
    if (f == nullptr) {
        return std::string();
    }
    char buf[1024];
    std::string found;
    while (fgets(buf, sizeof(buf), f) != nullptr) {
        if (strstr(buf, needle) != nullptr) {
            found = buf;
            while (!found.empty() && (found.back() == '\n' || found.back() == '\r')) {
                found.pop_back();
            }
        }
    }
    fclose(f);
    return found;
}

napi_value js_run_report(napi_env env, napi_callback_info info) {
    (void)info;
    // Run under a recovery point: CoreCLR calls abort()/faults when it cannot get
    // executable memory, and a diagnostic must report that instead of vanishing.
    g_fault_sig = 0;
    g_guarded = 1;
    int rc = 0;
    if (sigsetjmp(g_recover, 1) == 0) {
        rc = run_probe(g_rm);
    } else {
        rc = -200 - (int)g_fault_sig;
    }
    g_guarded = 0;

    std::string report = "rc=" + std::to_string(rc) + "  files=" + g_files_dir + "\n";
    const std::string fatal = last_line_with(g_files_dir + "/probe.log", "[fatal]");
    if (g_fault_sig != 0) {
        report += "CRASH signal=" + std::to_string((int)g_fault_sig) + "\n";
    }
    if (!fatal.empty()) {
        report += fatal + "\n";
    }
    report += "\n--- probe.log tail ---\n" + tail_of(g_files_dir + "/probe.log", 1200);
    report += "\n--- stderr.log tail ---\n" + tail_of(g_files_dir + "/stderr.log", 700);
    napi_value ret = nullptr;
    napi_create_string_utf8(env, report.c_str(), report.size(), &ret);
    return ret;
}

} // namespace

static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"setResourceManager", nullptr, js_set_resource_manager, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"runProbe", nullptr, js_run_probe, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"runReport", nullptr, js_run_report, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setEnv", nullptr, js_set_env, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

static napi_module g_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "hslprobe",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterModule() {
    napi_module_register(&g_module);
}
