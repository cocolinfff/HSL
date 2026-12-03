// Minimal ELF64/arm64 loader for runtime packs stored in the app sandbox.
//
// OHOS refuses file-backed executable mappings outside the signed HAP/HSP, so an
// externally supplied runtime cannot be dlopen()ed: PT_LOAD segments are copied
// into anonymous memory and only flipped to RX after relocation. Anonymous
// read/exec flips are allowed by the kernel (measured on device), which is what
// makes the runtime-pack architecture possible.
//
// Loading is explicit and layered, because the engine and its GDExtensions
// reference each other's symbols:
//
//   1. map & register  - mmap every object, parse its dynamic tables, allocate a
//                        PT_TLS slice, register exports (earlier objects win,
//                        which mimics RTLD_GLOBAL ordering)
//   2. relocate & protect - with every symbol visible, apply RELA + JMPREL for
//                        all objects, then mprotect(segment) + clear_cache
//   3. init            - run DT_INIT/DT_INIT_ARRAY in dependency order
//                        (libc++_shared -> libfmod -> libgodot -> GDExtension -> sts2)
//
// Supported relocations: RELATIVE, ABS64, GLOB_DAT, JUMP_SLOT, TLSDESC.
// TLS: per-thread block shared by all loaded objects + GCC emutls.
// Absent platform symbols (libgcc `.eh_frame` registration) are stubbed.

#include "hsl_elf.h"

#include <dlfcn.h>
#include <elf.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

namespace hsl_elf {
namespace {

constexpr size_t kTlsBlockSize = 256 * 1024;

struct Object {
    LoadedObject pub;
    std::vector<uint8_t> file;
    const Elf64_Ehdr *eh = nullptr;
    const Elf64_Phdr *ph = nullptr;
    const Elf64_Sym *symtab = nullptr;
    const char *strtab = nullptr;
    const Elf64_Rela *rela = nullptr;
    size_t rela_count = 0;
    const Elf64_Rela *jmprel = nullptr;
    size_t jmprel_count = 0;
    const uint64_t *init_array = nullptr;
    size_t init_count = 0;
    uintptr_t init_func = 0;
    // GNU hash
    const uint32_t *gnu_buckets = nullptr;
    const uint32_t *gnu_chain = nullptr;
    uint32_t gnu_nbuckets = 0;
    uint32_t gnu_symoffset = 0;
    uint32_t gnu_bloom_size = 0;
    // TLS
    size_t tls_off = 0;
    size_t tls_size = 0;
    size_t tls_align = 8;
    const uint8_t *tls_init = nullptr;
    bool tls_initialized = false;
    // State
    bool mapped = false;
    bool relocated = false;
    bool initialized = false;
    std::vector<std::string> needed;
};

std::vector<Object *> g_objects;   // registration order (for symbols)
std::vector<Object *> g_order;     // dependency order (for relocate/init)
std::vector<std::string> g_search_dirs;
std::mutex g_mutex;
bool g_batching = false;
size_t g_tls_used = 0;

bool g_verbose_cached = false;
bool g_verbose_ready = false;

bool verbose() {
    if (!g_verbose_ready) {
        g_verbose_cached = getenv("HSL_ELF_VERBOSE") != nullptr;
        g_verbose_ready = true;
    }
    return g_verbose_cached;
}

void hsl_log(const char *fmt, ...) {
    if (!verbose()) {
        return;
    }
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "[hsl_elf] ");
    vfprintf(stderr, fmt, ap);
    fputc(10, stderr);
    va_end(ap);
}

uintptr_t page_down(uintptr_t v) { return v & ~(uintptr_t)0xfff; }
uintptr_t page_up(uintptr_t v) { return (v + 0xfff) & ~(uintptr_t)0xfff; }

int prot_of(uint32_t flags) {
    int p = PROT_READ;
    if (flags & PF_X) p |= PROT_EXEC;
    if (flags & PF_W) p |= PROT_WRITE;
    return p;
}

uint32_t gnu_hash(const char *name) {
    uint32_t h = 5381;
    for (const unsigned char *p = (const unsigned char *)name; *p; p++) {
        h = h * 33 + *p;
    }
    return h;
}

uintptr_t sym_value(Object *o, const Elf64_Sym &s) {
    return o->pub.bias + (uintptr_t)s.st_value;
}

const char *sym_name(Object *o, uint32_t idx) {
    if (o->symtab == nullptr || o->strtab == nullptr) {
        return "";
    }
    return o->strtab + o->symtab[idx].st_name;
}

void *lookup_in(Object *o, const char *name) {
    if (o->gnu_buckets == nullptr || o->gnu_chain == nullptr || o->gnu_nbuckets == 0) {
        return nullptr;
    }
    uint32_t h = gnu_hash(name);
    uint32_t idx = o->gnu_buckets[h % o->gnu_nbuckets];
    if (idx < o->gnu_symoffset) {
        return nullptr;
    }
    for (;;) {
        uint32_t chain = o->gnu_chain[idx - o->gnu_symoffset];
        if ((chain | 1u) == ((h | 1u))) {
            const Elf64_Sym &s = o->symtab[idx];
            if (s.st_shndx != SHN_UNDEF && strcmp(o->strtab + s.st_name, name) == 0) {
                return (void *)sym_value(o, s);
            }
        }
        if (chain & 1u) {
            break;
        }
        idx++;
    }
    return nullptr;
}

// libgcc's `.eh_frame` registration is absent from OHOS libc and from the engine
// image while every C++ module references it from crtbegin. Registering frames
// only matters for unwinding *through* the module; Godot's GDExtensions do not
// throw across the boundary, so no-ops are safe.
void hsl_noop_register(void *, void *) {}
void hsl_noop_deregister(void *) {}
void hsl_noop_at_fini(void) {}
void hsl_noop_atexit(void) {}

struct StubSymbol {
    const char *name;
    void *fn;
};

const StubSymbol kStubs[] = {
    {"__register_frame_info", (void *)&hsl_noop_register},
    {"__register_frame_info_bases", (void *)&hsl_noop_register},
    {"__deregister_frame_info", (void *)&hsl_noop_deregister},
    {"__deregister_frame_info_bases", (void *)&hsl_noop_deregister},
    {"__at_fini", (void *)&hsl_noop_at_fini},
    {"atexit", (void *)&hsl_noop_atexit},
};

void *lookup_stub(const char *name) {
    for (const StubSymbol &s : kStubs) {
        if (strcmp(s.name, name) == 0) {
            return s.fn;
        }
    }
    return nullptr;
}

// Phase-1 objects first (dependency order), newest registration wins, then the
// process' own dynamic scope, then the compatibility stubs.
void *lookup_global(const char *name) {
    for (size_t i = g_objects.size(); i > 0; i--) {
        void *v = lookup_in(g_objects[i - 1], name);
        if (v != nullptr) {
            return v;
        }
    }
    void *v = dlsym(RTLD_DEFAULT, name);
    if (v != nullptr) {
        return v;
    }
    return lookup_stub(name);
}

Object *find_loaded(const std::string &soname) {
    for (Object *o : g_objects) {
        if ((!o->pub.soname.empty() && o->pub.soname == soname) || o->pub.path == soname) {
            return o;
        }
    }
    return nullptr;
}

void report_unresolved(Object *o, const char *tag, const char *name) {
    o->pub.unresolved++;
    if (o->pub.unresolved <= 32) {
        fprintf(stderr, "[hsl_elf] %s unresolved %s\n", tag, name ? name : "?");
    }
}

// ---- TLS --------------------------------------------------------------

__thread unsigned char g_hsl_tls_block_[kTlsBlockSize];

extern "C" void *hsl_tlsdesc_resolver(uintptr_t *desc) {
    return (void *)(g_hsl_tls_block_ + desc[1]);
}

void init_static_tls(Object *o) {
    if (o->tls_init == nullptr || o->tls_size == 0 || o->tls_initialized) {
        return;
    }
    memcpy(g_hsl_tls_block_ + o->tls_off, o->tls_init, o->tls_size);
    o->tls_initialized = true;
}

// ---- phases -----------------------------------------------------------

Object *map_object(const char *path, std::string *err, int depth);

void load_needed(Object *o, std::string *err, int depth) {
    static const char *kSystemLibs[] = {"libc.so", "libc++_shared.so", "libm.so", "libdl.so",
                                        "liblog.so", "libz.so", "libEGL.so", "libGLESv2.so"};
    for (const std::string &name : o->needed) {
        bool system = false;
        for (const char *s : kSystemLibs) {
            if (name == s) {
                system = true;
                break;
            }
        }
        if (system) {
            hsl_log("dep %s -> system", name.c_str());
            continue;
        }
        if (find_loaded(name) != nullptr) {
            hsl_log("dep %s -> already mapped", name.c_str());
            continue;
        }
        std::string dir_of_obj;
        size_t slash = o->pub.path.rfind('/');
        if (slash != std::string::npos) {
            dir_of_obj = o->pub.path.substr(0, slash);
        }
        std::string found;
        if (!dir_of_obj.empty()) {
            std::string candidate = dir_of_obj + "/" + name;
            if (access(candidate.c_str(), R_OK) == 0) {
                found = candidate;
            }
        }
        for (size_t i = 0; found.empty() && i < g_search_dirs.size(); i++) {
            std::string candidate = g_search_dirs[i] + "/" + name;
            if (access(candidate.c_str(), R_OK) == 0) {
                found = candidate;
            }
        }
        if (found.empty()) {
            fprintf(stderr, "[hsl_elf] %s: dependency %s not found\n", o->pub.path.c_str(),
                    name.c_str());
            if (err != nullptr && err->empty()) {
                *err = "missing dependency " + name;
            }
            continue;
        }
        hsl_log("dep %s -> %s", name.c_str(), found.c_str());
        map_object(found.c_str(), err, depth + 1);
    }
}

Object *map_object(const char *path, std::string *err, int depth) {
    if (depth > 8) {
        if (err) *err = "dependency depth";
        return nullptr;
    }
    if (Object *dup = find_loaded(path)) {
        return dup;
    }
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        if (err) *err = std::string("open: ") + strerror(errno);
        return nullptr;
    }
    struct stat st {};
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(Elf64_Ehdr)) {
        close(fd);
        if (err) *err = "fstat/short";
        return nullptr;
    }
    auto *o = new Object();
    o->file.resize((size_t)st.st_size);
    if (pread(fd, o->file.data(), o->file.size(), 0) != (ssize_t)o->file.size()) {
        close(fd);
        delete o;
        if (err) *err = "pread";
        return nullptr;
    }
    close(fd);

    o->eh = (const Elf64_Ehdr *)o->file.data();
    const Elf64_Ehdr *eh = o->eh;
    if (memcmp(eh->e_ident, ELFMAG, SELFMAG) != 0 || eh->e_ident[EI_CLASS] != ELFCLASS64 ||
        eh->e_machine != EM_AARCH64 || eh->e_type != ET_DYN) {
        delete o;
        if (err) *err = "not arm64 ET_DYN";
        return nullptr;
    }
    o->ph = (const Elf64_Phdr *)(o->file.data() + eh->e_phoff);
    const Elf64_Phdr *ph = o->ph;

    uintptr_t min_v = ~(uintptr_t)0;
    uintptr_t max_v = 0;
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type != PT_LOAD) continue;
        min_v = std::min(min_v, (uintptr_t)ph[i].p_vaddr);
        max_v = std::max(max_v, (uintptr_t)(ph[i].p_vaddr + ph[i].p_memsz));
    }
    if (min_v == ~(uintptr_t)0) {
        delete o;
        if (err) *err = "no PT_LOAD";
        return nullptr;
    }
    uintptr_t map_base = page_down(min_v);
    size_t span = page_up(max_v) - map_base;
    void *map = mmap(nullptr, span, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (map == MAP_FAILED) {
        delete o;
        if (err) *err = std::string("mmap: ") + strerror(errno);
        return nullptr;
    }
    o->pub.bias = (uintptr_t)map - map_base;
    o->pub.span = span;
    o->pub.path = path;
    memset(map, 0, span);
    hsl_log("map %s base=%p span=%zu", path, map, span);

    // PT_LOAD vaddrs only need to be congruent with p_offset modulo the page
    // size, so copy from the containing page and keep the intra-page delta.
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type != PT_LOAD || ph[i].p_filesz == 0) continue;
        uintptr_t seg_vaddr = (uintptr_t)ph[i].p_vaddr;
        uintptr_t seg_page = page_down(seg_vaddr);
        size_t delta = (size_t)(seg_vaddr - seg_page);
        void *dst = (void *)(o->pub.bias + seg_page);
        memcpy(dst, o->file.data() + ph[i].p_offset - delta, delta + (size_t)ph[i].p_filesz);
    }

    const Elf64_Dyn *dyn = nullptr;
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type == PT_DYNAMIC) {
            dyn = (const Elf64_Dyn *)(o->file.data() + ph[i].p_offset);
        } else if (ph[i].p_type == PT_TLS) {
            o->tls_size = (size_t)ph[i].p_memsz;
            o->tls_align = ph[i].p_align != 0 ? (size_t)ph[i].p_align : 8;
            if (ph[i].p_filesz != 0) {
                o->tls_init = o->file.data() + ph[i].p_offset;
            }
        }
    }
    if (dyn == nullptr) {
        munmap(map, span);
        delete o;
        if (err) *err = "no PT_DYNAMIC";
        return nullptr;
    }

    uintptr_t gnu_off = 0;
    for (const Elf64_Dyn *d = dyn; d->d_tag != DT_NULL; d++) {
        uintptr_t a = o->pub.bias + (uintptr_t)d->d_un.d_ptr;
        switch (d->d_tag) {
            case DT_SYMTAB: o->symtab = (const Elf64_Sym *)a; break;
            case DT_STRTAB: o->strtab = (const char *)a; break;
            case DT_RELA: o->rela = (const Elf64_Rela *)a; break;
            case DT_RELASZ: o->rela_count = d->d_un.d_val / sizeof(Elf64_Rela); break;
            case DT_JMPREL: o->jmprel = (const Elf64_Rela *)a; break;
            case DT_PLTRELSZ: o->jmprel_count = d->d_un.d_val / sizeof(Elf64_Rela); break;
            case DT_INIT_ARRAY: o->init_array = (const uint64_t *)a; break;
            case DT_INIT_ARRAYSZ: o->init_count = d->d_un.d_val / sizeof(uint64_t); break;
            case DT_INIT: o->init_func = a; break;
            case DT_SONAME: o->pub.soname = o->strtab ? (o->strtab + d->d_un.d_val) : ""; break;
            case DT_GNU_HASH: gnu_off = a; break;
            default: break;
        }
    }
    for (const Elf64_Dyn *d = dyn; d->d_tag != DT_NULL; d++) {
        if (d->d_tag == DT_NEEDED && o->strtab != nullptr) {
            o->needed.emplace_back(o->strtab + d->d_un.d_val);
        }
    }
    if (gnu_off != 0) {
        // nbuckets, symoffset, bloom_size, bloom_shift,
        // bloom[bloom_size] (2 x uint32), buckets[nbuckets], chain[]
        const uint32_t *g = (const uint32_t *)gnu_off;
        o->gnu_nbuckets = g[0];
        o->gnu_symoffset = g[1];
        o->gnu_bloom_size = g[2];
        const uint32_t *bloom = g + 4;
        o->gnu_buckets = bloom + o->gnu_bloom_size * 2;
        o->gnu_chain = o->gnu_buckets + o->gnu_nbuckets;
    }
    if (o->tls_size != 0) {
        size_t off = (g_tls_used + o->tls_align - 1) & ~(o->tls_align - 1);
        if (off + o->tls_size <= kTlsBlockSize) {
            o->tls_off = off;
            g_tls_used = off + o->tls_size;
        } else {
            fprintf(stderr, "[hsl_elf] %s: TLS block exhausted\n", path);
        }
    }

    o->mapped = true;
    o->pub.handle = (void *)o;
    g_objects.push_back(o);   // visible to symbol lookup immediately

    load_needed(o, err, depth);
    g_order.push_back(o);     // dependencies first
    return o;
}

void relocate_object(Object *o) {
    if (!o->mapped || o->relocated) {
        return;
    }
    auto apply = [&](const Elf64_Rela *r, size_t n, const char *tag) {
        for (size_t i = 0; i < n; i++) {
            uint32_t type = (uint32_t)(r[i].r_info & 0xffffffffu);
            uint32_t symidx = (uint32_t)(r[i].r_info >> 32);
            uintptr_t *where = (uintptr_t *)(o->pub.bias + (uintptr_t)r[i].r_offset);
            switch (type) {
                case R_AARCH64_NONE:
                    break;
                case R_AARCH64_RELATIVE:
                    *where = o->pub.bias + (uintptr_t)r[i].r_addend;
                    break;
                case R_AARCH64_GLOB_DAT:
                case R_AARCH64_JUMP_SLOT: {
                    const char *name = sym_name(o, symidx);
                    void *v = nullptr;
                    if (o->symtab != nullptr && o->symtab[symidx].st_shndx != SHN_UNDEF) {
                        v = (void *)sym_value(o, o->symtab[symidx]);
                    } else {
                        v = lookup_in(o, name);
                        if (v == nullptr) v = lookup_global(name);
                        if (v == nullptr) {
                            // Weak undefined symbols resolve to null in the
                            // platform linker too (libgodot has ~115 of them,
                            // all TLS wrapper thunks); only strong ones matter.
                            const int bind = ELF64_ST_BIND(o->symtab[symidx].st_info);
                            if (bind != STB_WEAK) {
                                report_unresolved(o, tag, name);
                            } else {
                                hsl_log("weak-null %s in %s", name, o->pub.path.c_str());
                            }
                        }
                    }
                    *where = (uintptr_t)v;
                    break;
                }
                case R_AARCH64_ABS64: {
                    // S + A: section-relative symbols rely on the addend, so
                    // dropping it produces pointers into unrelated data (this
                    // showed up as addresses that looked like ASCII strings).
                    const char *name = sym_name(o, symidx);
                    void *v = nullptr;
                    if (o->symtab != nullptr && o->symtab[symidx].st_shndx == SHN_ABS) {
                        v = (void *)o->symtab[symidx].st_value;
                    } else if (o->symtab != nullptr && o->symtab[symidx].st_shndx != SHN_UNDEF) {
                        v = (void *)sym_value(o, o->symtab[symidx]);
                    } else {
                        v = lookup_in(o, name);
                        if (v == nullptr) v = lookup_global(name);
                        if (v == nullptr) report_unresolved(o, tag, name);
                    }
                    *where = (uintptr_t)v + (uintptr_t)r[i].r_addend;
                    break;
                }
                case R_AARCH64_TLSDESC: {
                    const Elf64_Sym &s = o->symtab[symidx];
                    init_static_tls(o);
                    where[0] = (uintptr_t)&hsl_tlsdesc_resolver;
                    where[1] = o->tls_off + (uintptr_t)s.st_value + (uintptr_t)r[i].r_addend;
                    break;
                }
                default:
                    o->pub.unsupported_relocs++;
                    if (o->pub.unsupported_relocs <= 24) {
                        fprintf(stderr, "[hsl_elf] %s unsupported reloc %u\n", tag, type);
                    }
                    break;
            }
        }
    };
    apply(o->rela, o->rela_count, "dyn");
    apply(o->jmprel, o->jmprel_count, "plt");
    o->relocated = true;
}

void protect_object(Object *o) {
    for (int i = 0; i < o->eh->e_phnum; i++) {
        const Elf64_Phdr &p = o->ph[i];
        if (p.p_type != PT_LOAD) continue;
        uintptr_t seg_vaddr = (uintptr_t)p.p_vaddr;
        uintptr_t seg_page = page_down(seg_vaddr);
        size_t delta = (size_t)(seg_vaddr - seg_page);
        void *seg = (void *)(o->pub.bias + seg_page);
        size_t seglen = page_up(delta + (size_t)p.p_memsz);
        if (mprotect(seg, seglen, prot_of(p.p_flags)) != 0) {
            fprintf(stderr, "[hsl_elf] mprotect %p (%zu): %s\n", seg, seglen, strerror(errno));
        }
    }
    __builtin___clear_cache((char *)(o->pub.bias), (char *)(o->pub.bias + o->pub.span));
}

void init_object(Object *o) {
    if (o->initialized) {
        return;
    }
    o->initialized = true;
    if (o->init_func != 0) {
        auto fn = (void (*)())o->init_func;
        fn();
    }
    for (size_t i = 0; i < o->init_count; i++) {
        auto fn = (void (*)())o->init_array[i];
        if (fn != nullptr) {
            fn();
        }
    }
}

} // namespace

// ---- public API -------------------------------------------------------

void add_search_dir(const char *dir) {
    if (dir == nullptr || dir[0] == 0) {
        return;
    }
    std::lock_guard<std::mutex> lock(g_mutex);
    for (const std::string &d : g_search_dirs) {
        if (d == dir) {
            return;
        }
    }
    g_search_dirs.emplace_back(dir);
}

void begin_batch() {
    std::lock_guard<std::mutex> lock(g_mutex);
    g_batching = true;
}

void end_batch(std::string *err) {
    (void)err;
    std::lock_guard<std::mutex> lock(g_mutex);
    g_batching = false;
    // Phase 2: every symbol is visible now, so mutual references resolve.
    for (Object *o : g_order) {
        relocate_object(o);
    }
    for (Object *o : g_order) {
        protect_object(o);
    }
    // Phase 3: constructors, dependencies first.
    for (Object *o : g_order) {
        init_object(o);
    }
}

LoadedObject *load(const char *path, std::string *err) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (Object *existing = find_loaded(path)) {
        return &existing->pub;
    }
    Object *o = map_object(path, err, 0);
    if (o == nullptr) {
        return nullptr;
    }
    if (!g_batching) {
        // Standalone load: finish everything mapped so far, in dependency order.
        for (Object *it : g_order) {
            relocate_object(it);
        }
        for (Object *it : g_order) {
            protect_object(it);
        }
        for (Object *it : g_order) {
            init_object(it);
        }
    }
    return &o->pub;
}

void *lookup(LoadedObject *obj, const char *name) {
    if (obj == nullptr) return nullptr;
    auto *o = (Object *)obj->handle;
    void *p = lookup_in(o, name);
    if (p != nullptr) return p;
    return lookup_global(name);
}

size_t count() { return g_objects.size(); }

} // namespace hsl_elf

// ---- per-thread TLS storage + GCC emutls ------------------------------

struct HslEmutlsSlot {
    void *obj;
    void *addr;
};

constexpr int kHslEmutlsSlots = 128;

extern "C" {
__thread HslEmutlsSlot g_hsl_emutls_[kHslEmutlsSlots];
__thread int g_hsl_emutls_used_;
__thread size_t g_hsl_tls_high_;
}

struct HslEmutlsObject {
    size_t size;
    size_t align;
    union {
        void *ptr;
        size_t off;
    } where;
    void *templ;
};

extern "C" void *__emutls_get_address(HslEmutlsObject *obj) {
    if (obj == nullptr) {
        return nullptr;
    }
    for (int i = 0; i < g_hsl_emutls_used_; i++) {
        if (g_hsl_emutls_[i].obj == (void *)obj) {
            return g_hsl_emutls_[i].addr;
        }
    }
    if (g_hsl_emutls_used_ >= kHslEmutlsSlots) {
        return obj->templ;
    }
    size_t align = obj->align != 0 ? obj->align : 8;
    size_t off = (g_hsl_tls_high_ + align - 1) & ~(align - 1);
    if (off + obj->size > hsl_elf::kTlsBlockSize) {
        return obj->templ;
    }
    void *addr = hsl_elf::g_hsl_tls_block_ + off;
    if (obj->templ != nullptr && obj->size != 0) {
        memcpy(addr, obj->templ, obj->size);
    }
    g_hsl_tls_high_ = off + obj->size;
    g_hsl_emutls_[g_hsl_emutls_used_].obj = (void *)obj;
    g_hsl_emutls_[g_hsl_emutls_used_].addr = addr;
    g_hsl_emutls_used_++;
    return addr;
}
