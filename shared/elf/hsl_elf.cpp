#include "hsl_elf.h"

#include <dlfcn.h>
#include <elf.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace hsl_elf {
namespace {

struct Object {
    LoadedObject pub;
    std::vector<uint8_t> file;
    const Elf64_Sym *symtab = nullptr;
    const char *strtab = nullptr;
    const Elf64_Rela *rela = nullptr;
    size_t rela_count = 0;
    const Elf64_Rela *jmprel = nullptr;
    size_t jmprel_count = 0;
    const uint64_t *init_array = nullptr;
    size_t init_count = 0;
    // GNU hash
    const uint32_t *gnu_buckets = nullptr;
    const uint32_t *gnu_chain = nullptr;
    uint32_t gnu_nbuckets = 0;
    uint32_t gnu_symoffset = 0;
    uint32_t gnu_bloom_size = 0;
};

std::vector<Object *> g_objects;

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

void report_unresolved(Object *o, const char *tag, const char *name) {
    o->pub.unresolved++;
    if (o->pub.unresolved <= 24) {
        fprintf(stderr, "[hsl_elf] %s unresolved %s\n", tag, name ? name : "?");
    }
}

} // namespace

size_t count() { return g_objects.size(); }

LoadedObject *load(const char *path, std::string *err) {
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

    auto *eh = (const Elf64_Ehdr *)o->file.data();
    if (memcmp(eh->e_ident, ELFMAG, SELFMAG) != 0 || eh->e_ident[EI_CLASS] != ELFCLASS64 ||
        eh->e_machine != EM_AARCH64 || eh->e_type != ET_DYN) {
        delete o;
        if (err) *err = "not arm64 ET_DYN";
        return nullptr;
    }
    auto *ph = (const Elf64_Phdr *)(o->file.data() + eh->e_phoff);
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
    void *map = mmap(nullptr, span, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (map == MAP_FAILED) {
        delete o;
        if (err) *err = std::string("mmap: ") + strerror(errno);
        return nullptr;
    }
    o->pub.bias = (uintptr_t)map - map_base;
    o->pub.span = span;
    o->pub.path = path;
    memset(map, 0, span);

    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type != PT_LOAD || ph[i].p_filesz == 0) continue;
        void *dst = (void *)(o->pub.bias + (uintptr_t)ph[i].p_vaddr);
        memcpy(dst, o->file.data() + ph[i].p_offset, (size_t)ph[i].p_filesz);
    }

    const Elf64_Dyn *dyn = nullptr;
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type == PT_DYNAMIC) {
            dyn = (const Elf64_Dyn *)(o->file.data() + ph[i].p_offset);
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
            case DT_SONAME: o->pub.soname = o->strtab ? (o->strtab + d->d_un.d_val) : ""; break;
            case DT_GNU_HASH: gnu_off = a; break;
            default: break;
        }
    }
    if (gnu_off != 0) {
        const uint32_t *g = (const uint32_t *)gnu_off;
        o->gnu_nbuckets = g[0];
        o->gnu_symoffset = g[1];
        o->gnu_bloom_size = g[2];
        o->gnu_buckets = g + 4;
        o->gnu_chain = o->gnu_buckets + o->gnu_nbuckets + o->gnu_bloom_size * 2;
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
                case R_AARCH64_ABS64:
                case R_AARCH64_GLOB_DAT:
                case R_AARCH64_JUMP_SLOT: {
                    const char *name = sym_name(o, symidx);
                    void *v = nullptr;
                    if (o->symtab != nullptr && o->symtab[symidx].st_shndx != SHN_UNDEF) {
                        v = (void *)sym_value(o, o->symtab[symidx]);
                    } else {
                        v = lookup_in(o, name);
                        if (v == nullptr) v = dlsym(RTLD_DEFAULT, name);
                        if (v == nullptr) report_unresolved(o, tag, name);
                    }
                    *where = (uintptr_t)v;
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

    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type != PT_LOAD) continue;
        void *seg = (void *)(o->pub.bias + (uintptr_t)ph[i].p_vaddr);
        size_t seglen = page_up((uintptr_t)ph[i].p_memsz);
        if (mprotect(seg, seglen, prot_of(ph[i].p_flags)) != 0) {
            fprintf(stderr, "[hsl_elf] mprotect %p: %s\n", seg, strerror(errno));
        }
    }
    __builtin___clear_cache((char *)map, (char *)map + span);

    o->pub.handle = (void *)o;
    g_objects.push_back(o);

    for (size_t i = 0; i < o->init_count; i++) {
        auto fn = (void (*)())o->init_array[i];
        if (fn != nullptr) fn();
    }
    return &o->pub;
}

void *lookup(LoadedObject *obj, const char *name) {
    if (obj == nullptr) return nullptr;
    auto *o = (Object *)obj->handle;
    void *p = lookup_in(o, name);
    if (p != nullptr) return p;
    return dlsym(RTLD_DEFAULT, name);
}

} // namespace hsl_elf
