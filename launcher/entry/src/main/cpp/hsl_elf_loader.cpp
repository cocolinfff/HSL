// hsl_elf_loader.cpp — implementation. See hsl_elf_loader.h for the contract and the
// provenance note (clean-room, ABI-derived; feature list informed by the
// publicly documented amcl/HSL boundaries, no code copied).

#include "hsl_elf_loader.h"

#include "audio_cfi_shim.h"

#include <dlfcn.h>
#include <elf.h>
#include <fcntl.h>
#include <hilog/log.h>
#include <link.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

// The NDK's elf.h predates a few relocation numbers the AArch64 ABI defines.
#ifndef R_AARCH64_IRELATIVE
#define R_AARCH64_IRELATIVE 1032
#endif
#ifndef R_AARCH64_TLS_DTPMOD64
#define R_AARCH64_TLS_DTPMOD64 1028
#endif
#ifndef R_AARCH64_TLS_DTPREL64
#define R_AARCH64_TLS_DTPREL64 1029
#endif
#ifndef R_AARCH64_TLS_TPREL64
#define R_AARCH64_TLS_TPREL64 1030
#endif

namespace hslelf {
namespace {

// 8 modules x 16 KiB is far more than the .NET natives need (libcoreclr's
// PT_TLS is 448 bytes); a single shared block keeps TLSDESC resolution to one
// pointer add per access. Sized tightly on purpose: libentry.so's PT_TLS is
// allocated for EVERY thread the engine creates, so 128 KiB here would cost
// ~5 MB of RSS across the engine's thread pool for nothing.
constexpr size_t kTlsBlockSize = 32 * 1024;
constexpr int kMaxTlsModules = 64;

// ---------------------------------------------------------------- logging --
FILE *g_log = nullptr;
int g_log_lines = 0;
bool g_verbose = true;

void set_log_stream(FILE *f) { g_log = f; }

void logf(const char *fmt, ...) {
    if (!g_verbose) return;
    if (g_log != nullptr && g_log_lines > 20000) return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "[hsl_elf_loader] %s\n", buf);
    if (g_log != nullptr) {
        g_log_lines++;
        fprintf(g_log, "[hsl_elf_loader] %s\n", buf);
        fflush(g_log);
    }
}

// Fatal diagnostics bypass both the verbose switch and the line cap, and are
// ALWAYS mirrored to HiLog: when the RX transition fails the process is about to
// be unusable, and `hdc hilog` / DevEco is often the only output a tester has.
void logf_error(const char *fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "[hsl_elf_loader] %s\n", buf);
    fflush(stderr);
    if (g_log != nullptr) {
        g_log_lines++;
        fprintf(g_log, "[hsl_elf_loader] %s\n", buf);
        fflush(g_log);
    }
    OH_LOG_Print(LOG_APP, LOG_ERROR, 0x3301, "HSLElfLoader", "%{public}s", buf);
}

uintptr_t page_down(uintptr_t v) { return v & ~(uintptr_t)0xfff; }
uintptr_t page_up(uintptr_t v) { return (v + 0xfff) & ~(uintptr_t)0xfff; }

// -------------------------------------------------------------- versions ---
struct VersionName {
    uint16_t index = 0;
    std::string name;
};

struct VersionRef {
    const char *name = nullptr;   // nullptr => unversioned reference
};

// --------------------------------------------------------------- objects ---
struct Impl {
    Object pub;
    // The ELF is mapped read-only, NOT copied into the heap: libgodot.so is 97 MB
    // and a std::vector copy of it doubles both the peak RSS and the loader's
    // time. The mapping stays alive for the object's lifetime because dlsym()
    // keeps walking symtab/strtab/hash long after relocation.
    const uint8_t *file = nullptr;
    size_t file_size = 0;
    bool file_mapped = false;   // mmap'd -> munmap on teardown (never needed here)
    const Elf64_Ehdr *eh = nullptr;
    const Elf64_Phdr *ph = nullptr;
    // Owned copies of the header/phdrs/TLS template. The read-only mapping of the
    // ELF *file* is dropped at the end of map_object(), so libgodot.so (97 MB) is
    // resident once (the anonymous image) instead of twice.
    Elf64_Ehdr eh_storage{};
    std::vector<Elf64_Phdr> ph_storage;
    std::vector<uint8_t> tls_init_storage;

    const Elf64_Sym *symtab = nullptr;
    size_t symcount = 0;
    const char *strtab = nullptr;
    size_t strsz = 0;

    // GNU hash
    const uint32_t *gnu_bloom = nullptr;
    const uint32_t *gnu_buckets = nullptr;
    const uint32_t *gnu_chain = nullptr;
    uint32_t gnu_nbuckets = 0;
    uint32_t gnu_symoffset = 0;
    uint32_t gnu_bloom_size = 0;
    // SysV hash
    const uint32_t *sysv_hash = nullptr;

    const Elf64_Rela *rela = nullptr;
    size_t rela_count = 0;
    const Elf64_Rela *jmprel = nullptr;
    size_t jmprel_count = 0;
    const uint64_t *init_array = nullptr;
    size_t init_count = 0;
    uintptr_t init_func = 0;
    const uint64_t *fini_array = nullptr;
    size_t fini_count = 0;
    uintptr_t fini_func = 0;

    const Elf64_Half *versym = nullptr;
    size_t versym_count = 0;
    std::vector<VersionName> verdefs;      // index -> provided version name
    std::vector<VersionName> verneeds;     // index -> required version name

    // TLS
    size_t tls_off = 0;
    size_t tls_size = 0;
    size_t tls_align = 8;
    const uint8_t *tls_init = nullptr;
    size_t tls_init_size = 0;              // p_filesz: bytes that exist in the image
    int module_id = 0;                     // 1-based, 0 = no TLS

    // .eh_frame / unwind
    uintptr_t eh_frame_hdr = 0;
    size_t eh_frame_hdr_size = 0;
    uintptr_t eh_frame = 0;
    size_t eh_frame_size = 0;

    std::vector<std::string> needed;
    std::string runpath;

    std::vector<Elf64_Phdr> report_phdrs;

    bool mapped = false;
    bool relocated = false;
    bool initialized = false;
    int open_refs = 0;
    bool batch_global = false;   // visible to every later relocation

    uintptr_t min_vaddr = 0;
    uintptr_t max_vaddr = 0;

    // RELRO range for the final mprotect
    uintptr_t relro_start = 0;
    size_t relro_size = 0;

    const char *name() const { return pub.path.c_str(); }
};

std::vector<Impl *> g_objects;      // registration order
std::vector<Impl *> g_order;        // dependency order
std::vector<std::string> g_search_dirs;
std::recursive_mutex g_mutex;
bool g_batching = false;
size_t g_tls_used = 0;
int g_module_seq = 0;
std::string g_last_error;

// Layered lookup helpers -----------------------------------------------------
struct InternSymbol {
    const char *name;
    void *fn;
};

void *g_real_dlopen = nullptr;
void *g_real_dlsym = nullptr;
void *g_real_dlvsym = nullptr;
void *g_real_dlclose = nullptr;
void *g_real_dlerror = nullptr;
void *g_real_dladdr = nullptr;
void *g_real_dl_iterate = nullptr;

void *real(void *&slot, const char *name) {
    if (slot == nullptr) {
        slot = dlsym(RTLD_DEFAULT, name);
    }
    return slot;
}

// ---------------------------------------------------------------- TLS ------
// The block is native thread-local storage of libentry.so. Every thread that
// runs code from a self-loaded object gets its own copy automatically; the
// PT_TLS image of a module is copied in on that thread's first resolution.
thread_local unsigned char g_tls_block[kTlsBlockSize];
thread_local uint64_t g_tls_inited[2];    // bitset over module ids

// Module table for the resolver. Written once during map_object(), before any
// thread can run code from the image, and read without a lock: the resolver runs
// on arbitrary threads (CoreCLR's GC/JIT threads) and must never block.
//
// `size` is PT_TLS p_memsz (the whole sheet, .tdata + .tbss) but only the first
// `init_size` bytes (p_filesz) exist in the image: everything after that is .tbss
// and MUST be zero. Copying `size` bytes from `init` over-reads the staged image
// (libcoreclr's PT_TLS is p_filesz=4 / p_memsz=448) and sprays neighbouring heap
// bytes into the thread's TLS sheet - which is how a .NET thread-static pointer
// turned into 0x1df000001de.
struct TlsModuleSlot {
    size_t off = 0;
    size_t size = 0;
    const uint8_t *init = nullptr;
    size_t init_size = 0;
};
TlsModuleSlot g_tls_modules[kMaxTlsModules + 1];

void tls_ensure_initialized(int module_id) {
    if (module_id <= 0 || module_id > kMaxTlsModules) return;
    const int word = (module_id - 1) >> 6;
    const uint64_t bit = 1ull << ((module_id - 1) & 63);
    if (g_tls_inited[word] & bit) return;
    g_tls_inited[word] |= bit;
    const TlsModuleSlot &slot = g_tls_modules[module_id];
    if (slot.size == 0) return;
    // The whole sheet starts zeroed (.tbss), then only p_filesz bytes are copied.
    memset(g_tls_block + slot.off, 0, slot.size);
    const size_t n = slot.init_size < slot.size ? slot.init_size : slot.size;
    if (slot.init != nullptr && n != 0) {
        memcpy(g_tls_block + slot.off, slot.init, n);
    }
}

} // namespace
} // namespace hslelf

// The TLSDESC resolver has to be C-linked: the descriptor's first word is its
// address and the aarch64 sequence calls it with x0 = &descriptor.
// AArch64 TLSDESC calling convention (verified against the NDK clang output:
// `blr <resolver> ; mrs x8, tpidr_el0 ; ldr w0, [x8, x0]`): the resolver returns
// the value to be ADDED TO THE THREAD POINTER, not an address. Our block is not
// placed relative to the platform's TP, so the return value is
// (block + offset) - TP, which makes the caller's `TP + ret` land exactly on the
// per-thread slot.
// The value computation, in plain C. Call it only through the thunk below.
extern "C" __attribute__((used, noinline)) void *hsl_tlsdesc_resolver_c(uintptr_t *desc) {
    using namespace hslelf;
    const uintptr_t raw = desc[1];
    const uint32_t module_id = (uint32_t)(raw >> 32);
    const uint32_t offset = (uint32_t)(raw & 0xffffffffu);
    tls_ensure_initialized((int)module_id);
    const uintptr_t target = (uintptr_t)g_tls_block + offset;
    const uintptr_t tp = (uintptr_t)__builtin_thread_pointer();
    return (void *)(target - tp);
}

// Register transparency is the whole game here. The AArch64 TLSDESC sequence is
//
//     mrs  xN, tpidr_el0        // N is ANY caller-saved register
//     adrp x0, :tlsdesc:sym
//     ldr  x1, [x0, #:tlsdesc_lo12:sym]
//     add  x0, x0, #:tlsdesc_lo12:sym
//     blr  x1
//     add  x0, xN, x0           // xN read back AFTER the call
//
// so the resolver has to be transparent for every register the caller might have
// parked the thread pointer in. glibc's `__tlsdesc_static`/`__tlsdesc_dynamic` are
// hand-written assembly for exactly that reason; a plain C function is not
// allowed. Two observed cases, both fatal:
//   * libcoreclr.so+0x1ffc80 parks TP in x8 (`mrs x24, TPIDR_EL0` at +4,
//     `ldr x10, [x24, x0]` after the call),
//   * libstdc++.so.6+0xc2d94 (`__cxa_get_globals`) parks it in **x1** and does
//     `add x0, x1, x0` after the call.
// Preserving only x8 made every std::exception throw resolve to `TP' + ret` with
// a clobbered x1 (SIGSEGV at 0xffffffffff1a14b8 on `.NET TP Worker`).
//
// So: save x1..x17 (x0 is the argument and the return value, x18 is reserved on
// OHOS) plus x29/x30 around the C body.
extern "C" __attribute__((naked, used)) void *hsl_tlsdesc_resolver(uintptr_t *) {
    __asm__ volatile("sub sp, sp, #160\n\t"
                     "stp x1, x2, [sp, #0]\n\t"
                     "stp x3, x4, [sp, #16]\n\t"
                     "stp x5, x6, [sp, #32]\n\t"
                     "stp x7, x8, [sp, #48]\n\t"
                     "stp x9, x10, [sp, #64]\n\t"
                     "stp x11, x12, [sp, #80]\n\t"
                     "stp x13, x14, [sp, #96]\n\t"
                     "stp x15, x16, [sp, #112]\n\t"
                     "stp x17, x30, [sp, #128]\n\t"
                     "str x29, [sp, #144]\n\t"
                     "bl hsl_tlsdesc_resolver_c\n\t"
                     "ldr x29, [sp, #144]\n\t"
                     "ldp x17, x30, [sp, #128]\n\t"
                     "ldp x15, x16, [sp, #112]\n\t"
                     "ldp x13, x14, [sp, #96]\n\t"
                     "ldp x11, x12, [sp, #80]\n\t"
                     "ldp x9, x10, [sp, #64]\n\t"
                     "ldp x7, x8, [sp, #48]\n\t"
                     "ldp x5, x6, [sp, #32]\n\t"
                     "ldp x3, x4, [sp, #16]\n\t"
                     "ldp x1, x2, [sp, #0]\n\t"
                     "add sp, sp, #160\n\t"
                     "ret\n\t");
}

// Generic dynamic TLS (`__tls_get_addr`): our blocks are not TP-relative, so a
// self-loaded module must never reach the platform implementation.
extern "C" void *hsl_tls_get_addr(unsigned long *ti) {
    using namespace hslelf;
    const int module_id = (int)ti[0];
    const size_t offset = (size_t)ti[1];
    tls_ensure_initialized(module_id);
    size_t base = 0;
    if (module_id > 0 && module_id <= kMaxTlsModules) base = g_tls_modules[module_id].off;
    return g_tls_block + base + offset;
}

namespace hslelf {
namespace {

// -------------------------------------------------------------- hashing ----
uint32_t gnu_hash(const char *name) {
    uint32_t h = 5381;
    for (const unsigned char *p = (const unsigned char *)name; *p; p++) h = h * 33 + *p;
    return h;
}

uint32_t sysv_hash(const char *name) {
    uint32_t h = 0;
    for (const unsigned char *p = (const unsigned char *)name; *p; p++) {
        h = (h << 4) + *p;
        const uint32_t g = h & 0xf0000000u;
        if (g != 0) h ^= g >> 24;
        h &= ~g;
    }
    return h;
}

const char *sym_name(Impl *o, uint32_t idx) {
    if (o->symtab == nullptr || o->strtab == nullptr || idx >= o->symcount) return "";
    const uint32_t off = o->symtab[idx].st_name;
    if (off >= o->strsz) return "";
    return o->strtab + off;
}

void *sym_addr(Impl *o, const Elf64_Sym &s) { return (void *)(o->pub.bias + (uintptr_t)s.st_value); }

// --------------------------------------------------- symbol version rules --
// Returns true when a definition `symidx` of `def` may satisfy a reference that
// requires `req` (nullptr = unversioned reference).
bool version_accepts(Impl *def, uint32_t symidx, const VersionRef &req) {
    if (def->versym == nullptr || symidx >= def->versym_count) return req.name == nullptr;
    const uint16_t raw = def->versym[symidx];
    const uint16_t index = raw & 0x7fffu;
    const bool hidden = (raw & 0x8000u) != 0;
    if (index <= 1) {                       // VER_NDX_LOCAL / VER_NDX_GLOBAL
        // A versioned reference cannot bind to an unversioned definition.
        return req.name == nullptr;
    }
    if (req.name == nullptr) {
        // Unversioned references bind only to the default (non-hidden) version.
        return !hidden;
    }
    for (const VersionName &v : def->verdefs) {
        if (v.index == index) return v.name == req.name;
    }
    return false;
}

bool version_lookup(Impl *def, uint32_t symidx, const char *version) {
    if (def->versym == nullptr || symidx >= def->versym_count) return false;
    const uint16_t raw = def->versym[symidx];
    const uint16_t index = raw & 0x7fffu;
    if (index <= 1) return false;
    for (const VersionName &v : def->verdefs) {
        if (v.index == index) return v.name == version;
    }
    return false;
}

const char *required_version(Impl *o, uint32_t symidx) {
    if (o->versym == nullptr || symidx >= o->versym_count) return nullptr;
    const uint16_t index = o->versym[symidx] & 0x7fffu;
    if (index <= 1) return nullptr;
    for (const VersionName &v : o->verneeds) {
        if (v.index == index) return v.name.c_str();
    }
    return nullptr;
}

// ------------------------------------------------------------ lookup -------
void *lookup_in(Impl *o, const char *name, const VersionRef &req, uint32_t *hit_sym);

void *lookup_hash_table(Impl *o, const char *name, uint32_t h) {
    if (o->gnu_buckets != nullptr && o->gnu_nbuckets != 0) {
        uint32_t idx = o->gnu_buckets[h % o->gnu_nbuckets];
        if (idx >= o->gnu_symoffset && idx < o->symcount) {
            for (;;) {
                const uint32_t chain = o->gnu_chain[idx - o->gnu_symoffset];
                if ((chain | 1u) == (h | 1u)) {
                    const Elf64_Sym &s = o->symtab[idx];
                    if (s.st_shndx != SHN_UNDEF && strcmp(sym_name(o, idx), name) == 0) return (void *)&s;
                }
                if (chain & 1u) break;
                idx++;
                if (idx >= o->symcount) break;
            }
        }
        return nullptr;
    }
    if (o->sysv_hash != nullptr) {
        const uint32_t nbucket = o->sysv_hash[0];
        const uint32_t nchain = o->sysv_hash[1];
        if (nbucket == 0 || nchain > o->symcount) return nullptr;
        const uint32_t *bucket = o->sysv_hash + 2;
        const uint32_t *chain = bucket + nbucket;
        uint32_t idx = bucket[h % nbucket];
        uint32_t guard = 0;
        while (idx != 0 && idx < nchain && guard++ < nchain) {
            const Elf64_Sym &s = o->symtab[idx];
            if (s.st_shndx != SHN_UNDEF && strcmp(sym_name(o, idx), name) == 0) return (void *)&s;
            idx = chain[idx];
        }
        return nullptr;
    }
    return nullptr;
}

// Linear fallback: correct without any hash table (also how a symbol with a
// non-default version is reached).
void *lookup_linear(Impl *o, const char *name, const VersionRef &req, uint32_t *hit_sym) {
    for (size_t i = 1; i < o->symcount; i++) {
        const Elf64_Sym &s = o->symtab[i];
        if (s.st_shndx == SHN_UNDEF) continue;
        if (strcmp(sym_name(o, (uint32_t)i), name) != 0) continue;
        if (!version_accepts(o, (uint32_t)i, req)) continue;
        if (hit_sym != nullptr) *hit_sym = (uint32_t)i;
        return sym_addr(o, s);
    }
    return nullptr;
}

void *lookup_in(Impl *o, const char *name, const VersionRef &req, uint32_t *hit_sym) {
    if (o->symtab == nullptr) return nullptr;
    const bool has_hash = o->gnu_buckets != nullptr || o->sysv_hash != nullptr;
    if (!has_hash) {
        // Only reachable for a module with neither hash table (never stripped by
        // the NDK in practice) - a bounded linear scan keeps it correct.
        return lookup_linear(o, name, req, hit_sym);
    }
    const uint32_t h = o->gnu_buckets != nullptr ? gnu_hash(name) : sysv_hash(name);
    if (void *hit = lookup_hash_table(o, name, h)) {
        const auto *s = (const Elf64_Sym *)hit;
        const uint32_t idx = (uint32_t)(s - o->symtab);
        if (version_accepts(o, idx, req)) {
            if (hit_sym != nullptr) *hit_sym = idx;
            return sym_addr(o, *s);
        }
        // The hash chain reached a definition whose version does not match (the
        // default/old version pair). Only now is a scan worth its cost.
        return lookup_linear(o, name, req, hit_sym);
    }
    return nullptr;
}

struct StubEntry {
    const char *name;
    void *fn;
};

void stub_register_frame(void *, void *) {}
void stub_deregister_frame(void *) {}

const StubEntry kStubs[] = {
    // musl/the OHOS libc has no libgcc-style frame registry. Only used when no
    // self-loaded libgcc_s.so.1 provides the real one.
    {"__register_frame_info", (void *)&stub_register_frame},
    {"__register_frame_info_bases", (void *)&stub_register_frame},
    {"__deregister_frame_info", (void *)&stub_deregister_frame},
    {"__deregister_frame_info_bases", (void *)&stub_deregister_frame},
};

void *lookup_stub(const char *name) {
    for (const StubEntry &s : kStubs) {
        if (strcmp(s.name, name) == 0) return s.fn;
    }
    return nullptr;
}

// Layer 2: symbols this DSO exports on purpose (libentry's host surface).
struct HostExport {
    const char *name;
    void *fn;
};

const HostExport kHostExports[] = {
    // dl* interposition: a self-loaded module must reach *our* loader, because
    // the platform has never heard of the objects it asks about.
    {"dlopen", (void *)&hsl_dlopen},
    {"dlsym", (void *)&hsl_dlsym},
    {"dlvsym", (void *)&hsl_dlvsym},
    {"dlclose", (void *)&hsl_dlclose},
    {"dlerror", (void *)&hsl_dlerror},
    {"dladdr", (void *)&hsl_dladdr},
    {"dl_iterate_phdr", (void *)&hsl_dl_iterate_phdr},
    {"__tls_get_addr", (void *)&hsl_tls_get_addr},
    {"hsl_host_tag", (void *)&hsl_host_tag},
    {"hsl_host_rand", (void *)&hsl_host_rand},

    // Audio callbacks must never point into an anonymous mapping: libohaudio is
    // CFI-hardened, and ld-musl's CFI shadow has no entry for a range it did not
    // load, so the check itself faults before our code runs. Registered under the
    // platform names, answered by libentry.so (a linker-loaded DSO), which then
    // forwards to the engine's real callback. See audio_cfi_shim.cpp.
    {"OH_AudioStreamBuilder_SetRendererWriteDataCallback",
     (void *)&hsl_audio_set_renderer_write_data_callback},
    {"OH_AudioStreamBuilder_SetRendererCallback", (void *)&hsl_audio_set_renderer_callbacks},
    {"OH_AudioStreamBuilder_SetCapturerCallback", (void *)&hsl_audio_set_capturer_callbacks},
};

void *lookup_host_export(const char *name) {
    for (const HostExport &e : kHostExports) {
        if (strcmp(e.name, name) == 0) return e.fn;
    }
    return nullptr;
}

void report_unresolved(Impl *o, const char *tag, const char *name) {
    o->pub.unresolved++;
    if (o->pub.unresolved <= 24) logf("%s unresolved %s (%s)", tag, name ? name : "?", o->name());
}

// ------------------------------------------------------------ loading ------
Impl *map_object(const char *path, std::string *err, int depth);
void load_needed(Impl *o, std::string *err, int depth);

std::string base_name(const std::string &path) {
    const size_t slash = path.rfind('/');
    return slash == std::string::npos ? path : path.substr(slash + 1);
}

Impl *find_loaded(const std::string &key) {
    if (key.empty()) return nullptr;
    const std::string key_base = base_name(key);
    for (Impl *o : g_objects) {
        if (o->pub.path == key) return o;
        if (!o->pub.soname.empty() && o->pub.soname == key) return o;
        // Absolute path from another layou/another directory, same image: this is
        // what makes hostpolicy's dlopen("<framework>/libcoreclr.so") land on the
        // object this loader already mapped.
        if (base_name(o->pub.path) == key_base) return o;
    }
    return nullptr;
}

bool host_provides(const std::string &soname) {
    // NOTE: libc++_shared.so is deliberately NOT in this list. It is the one C++
    // runtime shared by libgodot.so, libfmod*.so and libspine_godot*.so, and on
    // OHOS the system copy is not in an app's search path, so the staged one must
    // be mapped (it used to be skipped here, which left every libc++ symbol to
    // dlsym(RTLD_DEFAULT) and made GDExtension loading fail).
    static const char *kSystem[] = {"libc.so", "libm.so", "libdl.so", "libz.so", "liblog.so",
                                    "libEGL.so", "libGLESv2.so",
                                    "libhilog_ndk.z.so", "libace_napi.z.so", "librawfile.z.so",
                                    "libohaudio.so", "libnative_vsync.so", "libunwind.so",
                                    "libohos.so", "libnapi.so"};
    for (const char *s : kSystem) {
        if (soname == s) return true;
    }
    return false;
}

std::string resolve_relative(Impl *o, const std::string &name) {
    // Empty -> "the requesting object's directory", then the search path.
    if (!name.empty() && name[0] == '/') return name;
    if (o != nullptr) {
        const size_t slash = o->pub.path.rfind('/');
        const std::string dir =
                slash == std::string::npos ? std::string(".") : o->pub.path.substr(0, slash);
        std::string candidate = dir + "/" + name;
        if (access(candidate.c_str(), R_OK) == 0) return candidate;
    }
    for (const std::string &d : g_search_dirs) {
        std::string candidate = d + "/" + name;
        if (access(candidate.c_str(), R_OK) == 0) return candidate;
    }
    return std::string();
}

void load_needed(Impl *o, std::string *err, int depth) {
    for (const std::string &soname : o->needed) {
        if (find_loaded(soname) != nullptr) {
            logf("dep %s -> already mapped", soname.c_str());
            continue;
        }
        if (host_provides(soname)) {
            logf("dep %s -> platform-provided (dynamic scope)", soname.c_str());
            continue;
        }
        const std::string found = resolve_relative(o, soname);
        if (found.empty()) {
            logf("dep %s -> platform (not staged)", soname.c_str());
            continue;
        }
        logf("dep %s -> %s", soname.c_str(), found.c_str());
        map_object(found.c_str(), err, depth + 1);
    }
}

uint32_t gnu_symbol_count(const uint32_t *bloom, uint32_t bloom_size, const uint32_t *buckets,
                          uint32_t nbuckets, const uint32_t *chain, uint32_t symoffset,
                          uint32_t limit) {
    (void)bloom;
    (void)bloom_size;
    uint32_t last = 0;
    for (uint32_t i = 0; i < nbuckets; i++) {
        if (buckets[i] > last) last = buckets[i];
    }
    if (last < symoffset) return symoffset;
    uint32_t idx = last;
    uint32_t guard = 0;
    while (!(chain[idx - symoffset] & 1u) && guard++ < limit) idx++;
    return idx + 1;
}

void parse_versions(Impl *o, const Elf64_Dyn *dyn) {
    uintptr_t verdef = 0, verneed = 0;
    size_t verdefnum = 0, verneednum = 0;
    for (const Elf64_Dyn *d = dyn; d->d_tag != DT_NULL; d++) {
        const uintptr_t a = o->pub.bias + (uintptr_t)d->d_un.d_ptr;
        switch (d->d_tag) {
            case DT_VERDEF: verdef = a; break;
            case DT_VERDEFNUM: verdefnum = d->d_un.d_val; break;
            case DT_VERNEED: verneed = a; break;
            case DT_VERNEEDNUM: verneednum = d->d_un.d_val; break;
            case DT_VERSYM: o->versym = (const Elf64_Half *)a; break;
            default: break;
        }
    }
    o->versym_count = o->symcount;
    uintptr_t at = verdef;
    for (size_t i = 0; i < verdefnum && at != 0; i++) {
        const auto *vd = (const Elf64_Verdef *)at;
        if (vd->vd_version != VER_DEF_CURRENT || vd->vd_cnt == 0) break;
        const auto *aux = (const Elf64_Verdaux *)(at + vd->vd_aux);
        VersionName v;
        v.index = vd->vd_ndx;
        v.name = o->strtab + aux->vda_name;
        o->verdefs.push_back(v);
        if (vd->vd_next == 0) break;
        at += vd->vd_next;
    }
    at = verneed;
    for (size_t i = 0; i < verneednum && at != 0; i++) {
        const auto *vn = (const Elf64_Verneed *)at;
        if (vn->vn_version != VER_NEED_CURRENT || vn->vn_cnt == 0) break;
        uintptr_t auxat = at + vn->vn_aux;
        for (unsigned a = 0; a < vn->vn_cnt; a++) {
            const auto *aux = (const Elf64_Vernaux *)auxat;
            VersionName v;
            v.index = aux->vna_other;
            v.name = o->strtab + aux->vna_name;
            o->verneeds.push_back(v);
            if (aux->vna_next == 0) break;
            auxat += aux->vna_next;
        }
        if (vn->vn_next == 0) break;
        at += vn->vn_next;
    }
}

// Sections are not needed for loading, but SHT_DYNSYM is the only authoritative
// symbol count when neither DT_HASH nor DT_GNU_HASH is present.
size_t dynsym_count_from_sections(const Elf64_Ehdr *eh, const uint8_t *base) {
    if (eh->e_shoff == 0 || eh->e_shnum == 0 || eh->e_shentsize != sizeof(Elf64_Shdr)) return 0;
    const auto *sh = (const Elf64_Shdr *)(base + eh->e_shoff);
    for (int i = 0; i < eh->e_shnum; i++) {
        if (sh[i].sh_type != SHT_DYNSYM || sh[i].sh_entsize == 0) continue;
        return (size_t)(sh[i].sh_size / sh[i].sh_entsize);
    }
    return 0;
}

Impl *map_object(const char *path, std::string *err, int depth) {
    if (depth > 12) {
        if (err != nullptr) *err = "dependency depth exceeded";
        return nullptr;
    }
    if (Impl *dup = find_loaded(path)) return dup;

    const int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        if (err != nullptr) *err = std::string("open ") + path + ": " + strerror(errno);
        return nullptr;
    }
    struct stat st {};
    if (fstat(fd, &st) != 0 || (size_t)st.st_size < sizeof(Elf64_Ehdr)) {
        close(fd);
        if (err != nullptr) *err = std::string("short file ") + path;
        return nullptr;
    }
    auto *o = new Impl();
    const size_t fsize = (size_t)st.st_size;
    void *fmap = mmap(nullptr, fsize, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (fmap == MAP_FAILED) {
        delete o;
        if (err != nullptr) *err = std::string("mmap ") + path + ": " + strerror(errno);
        return nullptr;
    }
    o->file = (const uint8_t *)fmap;
    o->file_size = fsize;
    o->file_mapped = true;

    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)o->file;
    auto release = [&]() {
        if (o->file_mapped) munmap((void *)o->file, o->file_size);
        delete o;
    };
    if (memcmp(eh->e_ident, ELFMAG, SELFMAG) != 0 || eh->e_ident[EI_CLASS] != ELFCLASS64 ||
        eh->e_ident[EI_DATA] != ELFDATA2LSB || eh->e_machine != EM_AARCH64 || eh->e_type != ET_DYN) {
        release();
        if (err != nullptr) *err = std::string("not arm64 ET_DYN: ") + path;
        return nullptr;
    }
    o->eh = eh;
    o->ph = (const Elf64_Phdr *)(o->file + eh->e_phoff);
    o->eh_storage = *eh;
    o->eh = &o->eh_storage;
    o->ph_storage.assign(o->ph, o->ph + eh->e_phnum);
    o->ph = o->ph_storage.data();
    o->pub.path = path;

    uintptr_t min_v = ~(uintptr_t)0;
    uintptr_t max_v = 0;
    for (int i = 0; i < eh->e_phnum; i++) {
        if (o->ph[i].p_type != PT_LOAD) continue;
        min_v = std::min(min_v, (uintptr_t)o->ph[i].p_vaddr);
        max_v = std::max(max_v, (uintptr_t)(o->ph[i].p_vaddr + o->ph[i].p_memsz));
    }
    if (min_v == ~(uintptr_t)0) {
        release();
        if (err != nullptr) *err = std::string("no PT_LOAD: ") + path;
        return nullptr;
    }
    const uintptr_t map_base = page_down(min_v);
    const size_t span = page_up(max_v) - map_base;
    void *map = mmap(nullptr, span, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (map == MAP_FAILED) {
        release();
        if (err != nullptr) *err = std::string("mmap ") + strerror(errno);
        return nullptr;
    }
    memset(map, 0, span);
    o->pub.bias = (uintptr_t)map - map_base;
    o->pub.span = span;
    o->min_vaddr = map_base;
    o->max_vaddr = page_up(max_v);

    for (int i = 0; i < eh->e_phnum; i++) {
        const Elf64_Phdr &p = o->ph[i];
        if (p.p_type != PT_LOAD || p.p_filesz == 0) continue;
        const uintptr_t seg_vaddr = (uintptr_t)p.p_vaddr;
        if (p.p_offset + p.p_filesz > o->file_size || p.p_offset < page_down(seg_vaddr) - page_down(seg_vaddr)) {
            logf("%s: PT_LOAD %d runs past EOF, segment skipped", path, i);
            continue;
        }
        const uintptr_t seg_page = page_down(seg_vaddr);
        const size_t delta = (size_t)(seg_vaddr - seg_page);
        void *dst = (void *)(o->pub.bias + seg_page);
        memcpy(dst, o->file + (p.p_offset - delta), delta + (size_t)p.p_filesz);
    }
    logf("map %s span=%.1f MiB bias=%p", path, span / 1048576.0, (void *)o->pub.bias);

    const Elf64_Dyn *dyn = nullptr;
    for (int i = 0; i < eh->e_phnum; i++) {
        const Elf64_Phdr &p = o->ph[i];
        if (p.p_type == PT_DYNAMIC) dyn = (const Elf64_Dyn *)(o->file + p.p_offset);
        if (p.p_type == PT_TLS) {
            o->tls_size = (size_t)p.p_memsz;
            o->tls_align = p.p_align != 0 ? (size_t)p.p_align : 8;
            if (p.p_filesz != 0) {
                o->tls_init_storage.assign(o->file + p.p_offset, o->file + p.p_offset + p.p_filesz);
                o->tls_init = o->tls_init_storage.data();
                o->tls_init_size = o->tls_init_storage.size();
            }
        }
        if (p.p_type == PT_GNU_EH_FRAME) {
            o->eh_frame_hdr = o->pub.bias + (uintptr_t)p.p_vaddr;
            o->eh_frame_hdr_size = (size_t)p.p_memsz;
            // keep a phdr for dl_iterate_phdr consumers
        }
        if (p.p_type == PT_GNU_RELRO) {
            o->relro_start = page_down(o->pub.bias + (uintptr_t)p.p_vaddr);
            o->relro_size = p.p_memsz;
        }
    }
    if (dyn == nullptr) {
        munmap(map, span);
        release();
        if (err != nullptr) *err = std::string("no PT_DYNAMIC: ") + path;
        return nullptr;
    }

    uintptr_t gnu_off = 0;
    uintptr_t sysv_off = 0;
    size_t strsz = 0;
    for (const Elf64_Dyn *d = dyn; d->d_tag != DT_NULL; d++) {
        const uintptr_t a = o->pub.bias + (uintptr_t)d->d_un.d_ptr;
        switch (d->d_tag) {
            case DT_SYMTAB: o->symtab = (const Elf64_Sym *)a; break;
            case DT_STRTAB: o->strtab = (const char *)a; break;
            case DT_STRSZ: strsz = (size_t)d->d_un.d_val; break;
            case DT_SYMENT: break;
            case DT_RELA: o->rela = (const Elf64_Rela *)a; break;
            case DT_RELASZ: o->rela_count = (size_t)d->d_un.d_val / sizeof(Elf64_Rela); break;
            case DT_JMPREL: o->jmprel = (const Elf64_Rela *)a; break;
            case DT_PLTRELSZ: o->jmprel_count = (size_t)d->d_un.d_val / sizeof(Elf64_Rela); break;
            case DT_INIT_ARRAY: o->init_array = (const uint64_t *)a; break;
            case DT_INIT_ARRAYSZ: o->init_count = (size_t)d->d_un.d_val / sizeof(uint64_t); break;
            case DT_FINI_ARRAY: o->fini_array = (const uint64_t *)a; break;
            case DT_FINI_ARRAYSZ: o->fini_count = (size_t)d->d_un.d_val / sizeof(uint64_t); break;
            case DT_INIT: o->init_func = a; break;
            case DT_FINI: o->fini_func = a; break;
            case DT_SONAME: o->pub.soname = o->strtab != nullptr ? o->strtab + d->d_un.d_val : ""; break;
            case DT_RUNPATH:
            case DT_RPATH: o->runpath = o->strtab != nullptr ? o->strtab + d->d_un.d_val : ""; break;
            case DT_GNU_HASH: gnu_off = a; break;
            case DT_HASH: sysv_off = a; break;
            default: break;
        }
    }
    o->strsz = strsz != 0 ? strsz : (1u << 20);
    if (o->pub.soname.empty()) {
        const size_t slash = o->pub.path.rfind('/');
        o->pub.soname = slash == std::string::npos ? o->pub.path : o->pub.path.substr(slash + 1);
    }
    for (const Elf64_Dyn *d = dyn; d->d_tag != DT_NULL; d++) {
        if (d->d_tag == DT_NEEDED && o->strtab != nullptr) {
            o->needed.emplace_back(o->strtab + d->d_un.d_val);
        }
    }

    // Symbol count first: both hash tables and the version arrays index it.
    if (sysv_off != 0) {
        o->sysv_hash = (const uint32_t *)sysv_off;
        o->symcount = o->sysv_hash[1];
    }
    if (gnu_off != 0) {
        const uint32_t *g = (const uint32_t *)gnu_off;
        o->gnu_nbuckets = g[0];
        o->gnu_symoffset = g[1];
        o->gnu_bloom_size = g[2];
        o->gnu_bloom = g + 4;
        o->gnu_buckets = o->gnu_bloom + o->gnu_bloom_size * 2;
        o->gnu_chain = o->gnu_buckets + o->gnu_nbuckets;
        if (o->symcount == 0) {
            o->symcount = gnu_symbol_count(o->gnu_bloom, o->gnu_bloom_size, o->gnu_buckets,
                                           o->gnu_nbuckets, o->gnu_chain, o->gnu_symoffset, 1u << 22);
        }
    }
    if (o->symcount == 0) {
        o->symcount = dynsym_count_from_sections(eh, o->file);
    }
    parse_versions(o, dyn);

    if (o->tls_size != 0) {
        const size_t align = std::max<size_t>(o->tls_align, 16);
        const size_t off = (g_tls_used + align - 1) & ~(align - 1);
        if (off + o->tls_size <= kTlsBlockSize && g_module_seq < kMaxTlsModules) {
            o->tls_off = off;
            g_tls_used = off + o->tls_size;
            o->module_id = ++g_module_seq;
            o->pub.tls_size = (int)o->tls_size;
            g_tls_modules[o->module_id] = TlsModuleSlot{o->tls_off, o->tls_size, o->tls_init,
                                                        o->tls_init_size};
            logf("tls %s size=%zu off=%zu module=%d", o->name(), o->tls_size, o->tls_off, o->module_id);
        } else {
            logf("tls %s: block exhausted (%zu needed)", o->name(), off + o->tls_size);
        }
    }

    // Build the phdr image a dl_iterate_phdr consumer (unwinder, CoreCLR's own
    // module walk) needs: the load range plus PT_GNU_EH_FRAME.
    {
        // dl_phdr_info semantics: dlpi_addr is the load bias and p_vaddr stays
        // image-relative (consumers compute dlpi_addr + p_vaddr). Getting this
        // wrong hands the unwinder an address that is biased twice.
        Elf64_Phdr load{};
        load.p_type = PT_LOAD;
        load.p_flags = PF_R | PF_X;
        load.p_vaddr = map_base;
        load.p_memsz = span;
        load.p_align = 0x1000;
        o->report_phdrs.push_back(load);
        for (int i = 0; i < eh->e_phnum; i++) {
            if (o->ph[i].p_type != PT_GNU_EH_FRAME) continue;
            o->report_phdrs.push_back(o->ph[i]);   // unmodified, image-relative
            o->pub.has_eh_frame = true;
        }
    }

    o->mapped = true;
    o->pub.handle = o;
    g_objects.push_back(o);            // visible to lookups from here on

    // Everything the loader still needs (symtab/strtab/hash tables, RELA tables,
    // init arrays, TLS template) is either inside the anonymous image or one of
    // the owned copies above, so the ELF file itself goes away now.
    if (o->file_mapped) {
        munmap((void *)o->file, o->file_size);
        o->file_mapped = false;
        o->file = nullptr;
    }

    load_needed(o, err, depth);
    g_order.push_back(o);              // dependencies first
    return o;
}

// ---------------------------------------------------------- relocations ----
void *resolve_undefined(Impl *o, uint32_t symidx, const char *name, const VersionRef &req) {
    // Layering: self-loaded GLOBAL objects (newest first) -> libentry exports ->
    // the platform's own dynamic scope -> compatibility stubs. This is what lets
    // libcoreclr's `dlopen` land on hsl_dlopen and its `mmap` on the staged
    // libc shim while everything else still comes from OHOS libc.
    for (size_t i = g_objects.size(); i > 0; i--) {
        Impl *cand = g_objects[i - 1];
        if (cand == o || !cand->mapped) continue;
        if (void *hit = lookup_in(cand, name, req, nullptr)) return hit;
    }
    if (void *hit = lookup_host_export(name)) return hit;
    if (void *hit = dlsym(RTLD_DEFAULT, name)) return hit;
    if (void *hit = lookup_stub(name)) return hit;
    (void)symidx;
    return nullptr;
}

void relocate_object(Impl *o) {
    if (!o->mapped || o->relocated) return;
    int applied = 0;
    auto apply = [&](const Elf64_Rela *table, size_t n, const char *tag) {
        if (table == nullptr) return;
        for (size_t i = 0; i < n; i++) {
            const Elf64_Rela &r = table[i];
            const uint32_t type = (uint32_t)(r.r_info & 0xffffffffu);
            const uint32_t symidx = (uint32_t)(r.r_info >> 32);
            uintptr_t *where = (uintptr_t *)(o->pub.bias + (uintptr_t)r.r_offset);
            const char *name = symidx != 0 ? sym_name(o, symidx) : "";
            const VersionRef req{required_version(o, symidx)};
            switch (type) {
                case R_AARCH64_NONE:
                    break;
                case R_AARCH64_RELATIVE:
                    *where = o->pub.bias + (uintptr_t)r.r_addend;
                    break;
                case R_AARCH64_ABS64: {
                    void *v = nullptr;
                    if (symidx != 0) {
                        const Elf64_Sym &s = o->symtab[symidx];
                        if (s.st_shndx == SHN_ABS) {
                            v = (void *)s.st_value;
                        } else if (s.st_shndx != SHN_UNDEF) {
                            v = sym_addr(o, s);
                        } else {
                            v = resolve_undefined(o, symidx, name, req);
                        }
                    }
                    if (v == nullptr && symidx != 0 && o->symtab[symidx].st_shndx == SHN_UNDEF) {
                        const int bind = ELF64_ST_BIND(o->symtab[symidx].st_info);
                        if (bind != STB_WEAK) report_unresolved(o, tag, name);
                    }
                    *where = (uintptr_t)v + (uintptr_t)r.r_addend;
                    break;
                }
                case R_AARCH64_GLOB_DAT:
                case R_AARCH64_JUMP_SLOT: {
                    void *v = nullptr;
                    if (symidx != 0) {
                        const Elf64_Sym &s = o->symtab[symidx];
                        if (s.st_shndx != SHN_UNDEF) {
                            v = sym_addr(o, s);
                        } else {
                            v = resolve_undefined(o, symidx, name, req);
                            if (v == nullptr) {
                                const int bind = ELF64_ST_BIND(s.st_info);
                                if (bind != STB_WEAK) report_unresolved(o, tag, name);
                            }
                        }
                    }
                    *where = (uintptr_t)v;
                    break;
                }
                case R_AARCH64_IRELATIVE: {
                    // The addend is the resolver's image-relative offset; the
                    // slot itself holds nothing yet.
                    auto resolver = (void *(*)(void))(o->pub.bias + (uintptr_t)r.r_addend);
                    *where = (uintptr_t)resolver();
                    break;
                }
                case R_AARCH64_TLSDESC: {
                    if (symidx == 0) {
                        // Local TLS: the linker leaves the symbol index at 0 and
                        // puts the module-relative TLS offset in the addend
                        // (verified: libcoreclr.so has 33 such relocs, addends
                        // 0x0..0x1b8, all < its 448-byte PT_TLS). Leaving the
                        // 16-byte descriptor zeroed makes the caller's
                        // `ldr x1,[desc] ; blr x1` jump to 0 -> SIGSEGV pc=0.
                        const size_t off = o->tls_off + (size_t)r.r_addend;
                        where[0] = (uintptr_t)&hsl_tlsdesc_resolver;
                        where[1] = ((uintptr_t)o->module_id << 32) |
                                   (uintptr_t)(off & 0xffffffffu);
                        break;
                    }
                    const Elf64_Sym &s = o->symtab[symidx];
                    int module_id = o->module_id;
                    size_t base = o->tls_off;
                    if (s.st_shndx == SHN_UNDEF) {
                        // TLS variable defined in another self-loaded module.
                        module_id = 0;
                        for (size_t k = g_objects.size(); k > 0 && module_id == 0; k--) {
                            Impl *cand = g_objects[k - 1];
                            if (cand == o || cand->module_id == 0) continue;
                            if (lookup_in(cand, name, req, nullptr) != nullptr) {
                                module_id = cand->module_id;
                                base = cand->tls_off;
                            }
                        }
                        if (module_id == 0) {
                            report_unresolved(o, "tlsdesc", name);
                            break;
                        }
                    }
                    const size_t off = base + (size_t)s.st_value + (size_t)r.r_addend;
                    where[0] = (uintptr_t)&hsl_tlsdesc_resolver;
                    where[1] = ((uintptr_t)module_id << 32) | (uintptr_t)(off & 0xffffffffu);
                    break;
                }
                case R_AARCH64_TLS_DTPMOD64:
                    *where = (uintptr_t)(symidx != 0 && o->symtab[symidx].st_shndx == SHN_UNDEF
                                             ? 0 : o->module_id);
                    break;
                case R_AARCH64_TLS_DTPREL64: {
                    const Elf64_Sym &s = o->symtab[symidx];
                    *where = (uintptr_t)s.st_value + (uintptr_t)r.r_addend;
                    break;
                }
                case R_AARCH64_TLS_TPREL64: {
                    // Static TP-relative TLS cannot be expressed when the block
                    // is not the thread pointer; store the block offset so the
                    // access at least lands inside the module's own slice.
                    const Elf64_Sym &s = o->symtab[symidx];
                    *where = (uintptr_t)(o->tls_off + s.st_value) + (uintptr_t)r.r_addend;
                    o->pub.unsupported++;
                    if (o->pub.unsupported <= 8) {
                        logf("%s TLS_TPREL64 on %s (offset stored, not TP-relative)", tag, name);
                    }
                    break;
                }
                case R_AARCH64_COPY: {
                    const Elf64_Sym &s = o->symtab[symidx];
                    for (Impl *cand : g_objects) {
                        if (cand == o) continue;
                        void *src = lookup_in(cand, name, req, nullptr);
                        if (src != nullptr) {
                            memcpy(where, src, s.st_size);
                            break;
                        }
                    }
                    break;
                }
                case R_AARCH64_ABS32:
                    *(uint32_t *)where = (uint32_t)((uintptr_t)resolve_undefined(o, symidx, name, req) +
                                                    (uintptr_t)r.r_addend);
                    break;
                default:
                    o->pub.unsupported++;
                    if (o->pub.unsupported <= 16) {
                        logf("%s unsupported reloc %u in %s", tag, type, o->name());
                    }
                    break;
            }
            applied++;
        }
    };
    apply(o->rela, o->rela_count, "dyn");
    apply(o->jmprel, o->jmprel_count, "plt");
    o->relocated = true;
    logf("relocated %s: %d relocs, unresolved=%d unsupported=%d", o->name(), applied,
         o->pub.unresolved, o->pub.unsupported);
}

int prot_of(uint32_t flags) {
    int p = PROT_READ;
    if (flags & PF_X) p |= PROT_EXEC;
    if (flags & PF_W) p |= PROT_WRITE;
    return p;
}

// Make every PT_LOAD segment of `o` match its final protection, then drop
// PT_GNU_RELRO to read-only. Returns false when an EXECUTABLE segment could not
// be made executable.
//
// Measured on HarmonyOS 7.0 phones (see docs/ohos-quirks.md §2): the kernel
// refuses `RW -> RX` on anonymous memory with EINVAL even when the access token
// reports ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY as granted. A
// release-signed package is refused on phones, while a debug-signed package of
// the same code is allowed on some of them. Do not attribute this to a missing
// ACL: a HAP without the declaration behaves identically.
//
// The caller MUST NOT run initialisers in that case; jumping into a writable
// mapping faults with SEGV_ACCERR inside an unnamed anonymous region, which is
// indistinguishable from a real engine crash.
bool protect_object(Impl *o, std::string *err) {
    bool ok = true;
    for (int i = 0; i < o->eh->e_phnum; i++) {
        const Elf64_Phdr &p = o->ph[i];
        if (p.p_type != PT_LOAD) continue;
        const uintptr_t seg_vaddr = (uintptr_t)p.p_vaddr;
        const uintptr_t seg_page = page_down(seg_vaddr);
        const size_t delta = (size_t)(seg_vaddr - seg_page);
        void *seg = (void *)(o->pub.bias + seg_page);
        const size_t len = page_up(delta + (size_t)p.p_memsz);
        if (mprotect(seg, len, prot_of(p.p_flags)) == 0) continue;
        const int saved_errno = errno;
        if ((p.p_flags & PF_X) == 0) {
            // A non-exec segment that stays writable is harmless (only RELRO
            // loses its hardening), so this stays a warning.
            logf("mprotect %p (%zu) failed for %s: %s", seg, len, o->pub.soname.c_str(),
                 strerror(saved_errno));
            continue;
        }
        const std::string what = "mprotect RX failed for " + o->pub.soname + ": " +
                                 strerror(saved_errno) +
                                 " (errno=" + std::to_string(saved_errno) +
                                 "; the platform refused an executable anonymous mapping; "
                                 "the ACL may still report granted -- see docs/ohos-quirks.md)";
        logf_error("%s [seg=%p len=%zu flags=0x%x]", what.c_str(), seg, len,
                   (unsigned)p.p_flags);
        if (ok && err != nullptr && err->empty()) *err = what;
        ok = false;
    }
    if (o->relro_size != 0) {
        // PT_GNU_RELRO: writable during relocation, read-only afterwards, so a
        // relocated GOT cannot be patched at runtime. The end is rounded DOWN
        // (glibc does the same): the trailing partial page usually also carries
        // writable .data.
        const uintptr_t start = page_down(o->relro_start);
        const uintptr_t end = page_down(o->relro_start + o->relro_size);
        if (end > start && mprotect((void *)start, end - start, PROT_READ) != 0) {
            logf("mprotect RELRO %p (%lu) failed for %s: %s", (void *)start,
                 (unsigned long)(end - start), o->pub.soname.c_str(), strerror(errno));
        }
    }
    if (!ok) return false;
    __builtin___clear_cache((char *)o->pub.bias, (char *)(o->pub.bias + o->pub.span));
    return true;
}

void init_object(Impl *o) {
    if (o->initialized) return;
    o->initialized = true;
    if (o->init_func != 0) ((void (*)())(o->init_func))();
    for (size_t i = 0; i < o->init_count; i++) {
        auto fn = (void (*)())(o->init_array[i]);
        if (fn != nullptr) fn();
    }
    logf("init %s done", o->name());
}

} // namespace

// ============================ public API ===================================

void set_verbose(bool on) { g_verbose = on; }

void set_log_file(FILE *f) { set_log_stream(f); }

void add_search_dir(const char *dir) {
    if (dir == nullptr || dir[0] == 0) return;
    std::lock_guard<std::recursive_mutex> lock(g_mutex);
    for (const std::string &d : g_search_dirs) {
        if (d == dir) return;
    }
    g_search_dirs.emplace_back(dir);
    logf("search dir %s", dir);
}

void begin_batch() {
    std::lock_guard<std::recursive_mutex> lock(g_mutex);
    g_batching = true;
}

bool end_batch(std::string *err) {
    std::lock_guard<std::recursive_mutex> lock(g_mutex);
    g_batching = false;
    for (Impl *o : g_order) relocate_object(o);

    // Every object must be executable BEFORE any initialiser runs: an init that
    // calls into its own (still writable) .text faults with SEGV_ACCERR inside an
    // anonymous mapping, which no stack trace can attribute to the loader.
    bool all_exec = true;
    std::string first_err;
    for (Impl *o : g_order) {
        std::string perr;
        if (!protect_object(o, &perr)) {
            all_exec = false;
            if (first_err.empty()) first_err = perr;
        }
    }
    if (!all_exec) {
        if (err != nullptr) {
            *err = first_err.empty() ? std::string("mprotect(PROT_EXEC) failed") : first_err;
        }
        logf_error("batch aborted: %s (%zu object(s) mapped, no initialiser run)",
                   first_err.empty() ? "mprotect(PROT_EXEC) failed" : first_err.c_str(),
                   g_order.size());
        return false;
    }
    for (Impl *o : g_order) init_object(o);
    return true;
}

Object *load(const char *path, std::string *err) {
    std::lock_guard<std::recursive_mutex> lock(g_mutex);
    Impl *o = find_loaded(path);
    if (o == nullptr) o = map_object(path, err, 0);
    if (o == nullptr) return nullptr;
    if (!g_batching) {
        for (Impl *it : g_order) relocate_object(it);
        bool all_exec = true;
        std::string first_err;
        for (Impl *it : g_order) {
            std::string perr;
            if (!protect_object(it, &perr)) {
                all_exec = false;
                if (first_err.empty()) first_err = perr;
            }
        }
        if (!all_exec) {
            const std::string msg = first_err.empty() ? std::string("mprotect(PROT_EXEC) failed")
                                                      : first_err;
            logf_error("load(%s) aborted: %s", path, msg.c_str());
            if (err != nullptr) *err = msg;
            g_last_error = msg;
            return nullptr;
        }
        for (Impl *it : g_order) init_object(it);
    } else {
        o->open_refs++;
    }
    return &o->pub;
}

void *lookup(Object *obj, const char *name) {
    if (name == nullptr) return nullptr;
    std::lock_guard<std::recursive_mutex> lock(g_mutex);
    if (obj != nullptr) {
        auto *o = (Impl *)obj->handle;
        if (void *hit = lookup_in(o, name, VersionRef{}, nullptr)) return hit;
    }
    return lookup_global(name);
}

void *lookup_global(const char *name) {
    if (name == nullptr) return nullptr;
    std::lock_guard<std::recursive_mutex> lock(g_mutex);
    for (size_t i = g_objects.size(); i > 0; i--) {
        if (void *hit = lookup_in(g_objects[i - 1], name, VersionRef{}, nullptr)) return hit;
    }
    if (void *hit = lookup_host_export(name)) return hit;
    if (void *hit = dlsym(RTLD_DEFAULT, name)) return hit;
    return lookup_stub(name);
}

size_t count() {
    std::lock_guard<std::recursive_mutex> lock(g_mutex);
    return g_objects.size();
}

const char *last_error() { return g_last_error.c_str(); }

bool owns_address(const void *addr) {
    const uintptr_t a = (uintptr_t)addr;
    std::lock_guard<std::recursive_mutex> lock(g_mutex);
    for (Impl *o : g_objects) {
        if (a >= o->pub.bias + o->min_vaddr && a < o->pub.bias + o->max_vaddr) return true;
    }
    return false;
}

// Nearest exported symbol of an object, for dladdr-style reporting.
namespace {
Impl *object_of_address(const void *addr, uintptr_t *offset_out) {
    const uintptr_t a = (uintptr_t)addr;
    for (Impl *o : g_objects) {
        if (a >= o->pub.bias + o->min_vaddr && a < o->pub.bias + o->max_vaddr) {
            if (offset_out != nullptr) *offset_out = a - o->pub.bias;
            return o;
        }
    }
    return nullptr;
}

const Elf64_Sym *nearest_symbol(Impl *o, uintptr_t image_offset, uintptr_t *addr_out) {
    const Elf64_Sym *best = nullptr;
    uintptr_t best_v = 0;
    for (size_t i = 1; i < o->symcount; i++) {
        const Elf64_Sym &s = o->symtab[i];
        if (s.st_shndx == SHN_UNDEF || s.st_value == 0) continue;
        if ((ELF64_ST_TYPE(s.st_info) != STT_FUNC) && (ELF64_ST_TYPE(s.st_info) != STT_OBJECT)) continue;
        if (s.st_value > image_offset) continue;
        if (best == nullptr || s.st_value > best_v) {
            best = &s;
            best_v = s.st_value;
        }
    }
    if (best != nullptr && addr_out != nullptr) *addr_out = best->st_value;
    return best;
}
} // namespace

} // namespace hslelf

// ======================= dl* interposition =================================

extern "C" {

const char *hsl_host_tag(void) { return "hsl/launcher/libentry"; }

size_t hsl_host_rand(void) {
    static size_t state = 0;
    if (state == 0) state = (size_t)getpid() ^ (size_t)(uintptr_t)&state;
    state = state * 6364136223846793005ULL + 1442695040888963407ULL;
    return state >> 17;
}

void *hsl_dlopen(const char *filename, int flags) {
    using namespace hslelf;
    if (filename == nullptr) {
        // Handle for the main program: hand out the platform's.
        auto fn = (void *(*)(const char *, int))real(g_real_dlopen, "dlopen");
        return fn != nullptr ? fn(nullptr, flags) : nullptr;
    }
    const std::string name(filename);
    {
        std::lock_guard<std::recursive_mutex> lock(g_mutex);
        if (Impl *o = find_loaded(name)) {
            o->open_refs++;
            logf("dlopen(%s) -> self-loaded %s", filename, o->pub.path.c_str());
            return (void *)o;
        }
        // A bare soname among the staged modules: the system linker would fail,
        // so search the objects that are already mapped.
        if (name.find('/') == std::string::npos) {
            for (size_t i = g_objects.size(); i > 0; i--) {
                Impl *o = g_objects[i - 1];
                if (o->pub.soname == name) {
                    o->open_refs++;
                    logf("dlopen(%s) -> self-loaded soname match", filename);
                    return (void *)o;
                }
            }
        }
    }
    auto fn = (void *(*)(const char *, int))real(g_real_dlopen, "dlopen");
    // 3) A path the platform can never load (app data / Download) but that is a
    //    real file: map it ourselves. This is what makes an absolute
    //    dlopen("<runtime>/libs/libhostfxr.so") from inside libgodot.so, a
    //    GDExtension path handed out by the engine, and MONOMOD_HelperDropPath
    //    work even when the caller was not preloaded by the zip loader.
    //    Anything under a platform namespace goes to the real loader: it must not
    //    be shadowed by a sandbox copy.
    if (name.find('/') != std::string::npos) {
        static const char *kPlatform[] = {"/system/", "/vendor/", "/odm/", "/proc/",
                                          "/dev/", "/data/storage/el1/bundle/"};
        bool platform = false;
        for (const char *prefix : kPlatform) {
            if (name.rfind(prefix, 0) == 0) {
                platform = true;
                break;
            }
        }
        if (!platform && access(name.c_str(), R_OK) == 0) {
            std::string lerr;
            Object *loaded = load(name.c_str(), &lerr);
            if (loaded != nullptr) {
                ((Impl *)loaded->handle)->open_refs++;
                logf("dlopen(%s) -> mapped on demand", filename);
                return (void *)loaded->handle;
            }
            logf("dlopen(%s) -> map failed: %s", filename, lerr.c_str());
        }
    } else {
        // 4) A bare soname that is not mapped yet but staged: resolve it through
        //    the search path before handing it to a linker that would not find it.
        std::string lerr;
        const std::string found = resolve_relative(nullptr, name);
        if (!found.empty()) {
            Object *loaded = load(found.c_str(), &lerr);
            if (loaded != nullptr) {
                ((Impl *)loaded->handle)->open_refs++;
                logf("dlopen(%s) -> mapped %s on demand", filename, found.c_str());
                return (void *)loaded->handle;
            }
        }
    }
    if (fn == nullptr) return nullptr;
    return fn(filename, flags);
}

void *hsl_dlsym(void *handle, const char *name) {
    using namespace hslelf;
    if (name == nullptr) return nullptr;
    if (handle == RTLD_DEFAULT || handle == nullptr) return hslelf::lookup_global(name);
    if (handle == RTLD_NEXT) {
        // The caller wants "the next definition in link order". For a
        // self-loaded module that means: any self-loaded object, newest first,
        // then the platform scope. Resolving the *caller* is not possible
        // without a walk of the return address, and no staged module needs it.
        for (size_t i = g_objects.size(); i > 0; i--) {
            if (void *hit = lookup_in(g_objects[i - 1], name, VersionRef{}, nullptr)) return hit;
        }
        auto fn = (void *(*)(void *, const char *))real(g_real_dlsym, "dlsym");
        return fn != nullptr ? fn(RTLD_DEFAULT, name) : nullptr;
    }
    {
        std::lock_guard<std::recursive_mutex> lock(g_mutex);
        for (Impl *o : g_objects) {
            if ((void *)o == handle) {
                if (void *hit = lookup_in(o, name, VersionRef{}, nullptr)) return hit;
                // RTLD_NEXT semantics inside self-loaded code: continue with the
                // objects registered after this one, then the platform.
                bool after = false;
                for (size_t i = g_objects.size(); i > 0; i--) {
                    if (g_objects[i - 1] == o) { after = true; continue; }
                    if (!after) continue;
                    if (void *hit = lookup_in(g_objects[i - 1], name, VersionRef{}, nullptr)) return hit;
                }
                return hslelf::lookup_global(name);
            }
        }
    }
    auto fn = (void *(*)(void *, const char *))real(g_real_dlsym, "dlsym");
    return fn != nullptr ? fn(handle, name) : nullptr;
}

void *hsl_dlvsym(void *handle, const char *name, const char *version) {
    using namespace hslelf;
    if (name == nullptr) return nullptr;
    if (version != nullptr && handle != nullptr) {
        std::lock_guard<std::recursive_mutex> lock(g_mutex);
        for (Impl *o : g_objects) {
            if ((void *)o != handle) continue;
            for (size_t i = 1; i < o->symcount; i++) {
                const Elf64_Sym &s = o->symtab[i];
                if (s.st_shndx == SHN_UNDEF) continue;
                if (strcmp(sym_name(o, (uint32_t)i), name) != 0) continue;
                if (!version_lookup(o, (uint32_t)i, version)) continue;
                return sym_addr(o, s);
            }
            // Version not present: report failure rather than silently binding a
            // different ABI (dlvsym's contract).
            return nullptr;
        }
    }
    if (handle == nullptr || version == nullptr) return hsl_dlsym(handle, name);
    auto fn = (void *(*)(void *, const char *, const char *))real(g_real_dlvsym, "dlvsym");
    return fn != nullptr ? fn(handle, name, version) : nullptr;
}

int hsl_dlclose(void *handle) {
    using namespace hslelf;
    {
        std::lock_guard<std::recursive_mutex> lock(g_mutex);
        for (Impl *o : g_objects) {
            if ((void *)o != handle) continue;
            if (o->open_refs > 0) o->open_refs--;
            // The PoC keeps images mapped: unmapping code that a live thread may
            // still be executing is how a loader turns into a crash.
            return 0;
        }
    }
    auto fn = (int (*)(void *))real(g_real_dlclose, "dlclose");
    return fn != nullptr ? fn(handle) : -1;
}

char *hsl_dlerror(void) {
    using namespace hslelf;
    auto fn = (char *(*)(void))real(g_real_dlerror, "dlerror");
    if (fn != nullptr) return fn();
    return nullptr;
}

int hsl_dladdr(const void *addr, Dl_info *info) {
    using namespace hslelf;
    if (info == nullptr) return 0;
    {
        std::lock_guard<std::recursive_mutex> lock(g_mutex);
        uintptr_t off = 0;
        if (Impl *o = object_of_address(addr, &off)) {
            info->dli_fname = o->pub.path.c_str();
            info->dli_fbase = (void *)(o->pub.bias + o->min_vaddr);
            uintptr_t symaddr = 0;
            const Elf64_Sym *s = nearest_symbol(o, off, &symaddr);
            if (s != nullptr) {
                info->dli_sname = o->strtab + s->st_name;
                info->dli_saddr = (void *)(o->pub.bias + symaddr);
            } else {
                info->dli_sname = nullptr;
                info->dli_saddr = nullptr;
            }
            return 1;
        }
    }
    auto fn = (int (*)(const void *, Dl_info *))real(g_real_dladdr, "dladdr");
    return fn != nullptr ? fn(addr, info) : 0;
}

int hsl_dl_iterate_phdr(int (*cb)(struct dl_phdr_info *, size_t, void *), void *data) {
    using namespace hslelf;
    if (cb == nullptr) return 0;
    int stop = 0;
    // Snapshot first: the callback routinely calls back into the loader
    // (dladdr/dlsym), which must not re-enter the object list mid-iteration.
    std::vector<std::pair<std::string, std::vector<Elf64_Phdr>>> images;
    std::vector<uintptr_t> biases;
    {
        std::lock_guard<std::recursive_mutex> lock(g_mutex);
        for (Impl *o : g_objects) {
            images.emplace_back(o->pub.path, o->report_phdrs);
            biases.push_back(o->pub.bias);
        }
    }
    for (size_t i = 0; i < images.size(); i++) {
        struct dl_phdr_info info{};
        info.dlpi_addr = biases[i];
        info.dlpi_name = images[i].first.c_str();
        info.dlpi_phdr = images[i].second.data();
        info.dlpi_phnum = (ElfW(Half))images[i].second.size();
        stop = cb(&info, sizeof(info), data);
        if (stop != 0) return stop;
    }
    auto fn = (int (*)(int (*)(struct dl_phdr_info *, size_t, void *), void *))real(
        g_real_dl_iterate, "dl_iterate_phdr");
    if (fn != nullptr) return fn(cb, data);
    return 0;
}

} // extern "C"
