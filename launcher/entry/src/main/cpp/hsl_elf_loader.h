// hsl_elf_loader — ELF64/AArch64 loader for libraries that live in a plain
// directory under the app sandbox (no HAP `libs/`, no second module).
//
// Why: OHOS runs the kernel's MAP_XPM code-signature check, so dlopen() of a
// .so that was not shipped inside a signed HAP is refused. The workaround is to
// map PT_LOAD segments into anonymous memory ourselves (anonymous RW -> RX is
// permitted once the HAP holds ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY)
// and do the dynamic-linker work in-process.
//
// This is what makes HSL 3.0 a *single* ~6 MB HAP: the engine (97 MiB), CoreCLR,
// FMOD, Spine and 187 managed assemblies arrive as one zip in el2, are unpacked
// once, and every native library is mapped from there. Proven on device
// (build/poc-fullgame-zip/out/bench-zip-run2.json).
//
// This file is a clean-room implementation. The *feature list* (TLSDESC,
// VERDEF/VERSYM, IRELATIVE, dl* interposition, unwind images, layered lookup)
// follows the boundary described publicly by LZZLHY/amcl (GPL-3.0) and by HSL's
// own loader/elf/hsl_elf.cpp (MIT). No code is copied: every structure below is
// derived from the System V / AArch64 ELF ABI and from the relocation inventory
// in build/poc-elf-zip/elf_audit.json.
//
// Supported:
//   * ET_DYN, PT_LOAD (+ PT_TLS, PT_GNU_EH_FRAME, PT_GNU_RELRO)
//   * RELA + JMPREL: RELATIVE, ABS64, GLOB_DAT, JUMP_SLOT, TLSDESC,
//     TLS_DTPMOD64/TLS_DTPREL64, TLS_TPREL64, IRELATIVE, COPY, NONE
//   * GNU hash + SysV hash symbol lookup, VERDEF/VERNEED/VERSYM filtering
//   * per-thread static TLS block shared by all self-loaded objects, lazy
//     PT_TLS image copy, TLSDESC resolver, __tls_get_addr trampoline
//   * dlopen/dlsym/dlvsym/dlclose/dlerror/dladdr/dl_iterate_phdr interposition
//     for self-loaded objects, so a runtime that calls dlopen("libclrjit.so")
//     finds a module that the system linker has never heard of
//   * .eh_frame preservation + dl_iterate_phdr images so libgcc's unwinder and
//     CoreCLR's own stack walker can unwind through anonymous mappings
//
// Deliberately NOT a general linker: no symbol interposition between two
// self-loaded objects in RTLD_LOCAL scope, no lazy binding, no $ORIGIN
// expansion beyond the requesting object's directory and the search path.
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <dlfcn.h>
#include <link.h>
#include <string>

// Critical loader diagnostics (mprotect/mmap failures) are mirrored to HiLog so
// they survive even when the boot log file cannot be opened - a failed RX
// transition with ALLOW_WRITABLE_CODE_MEMORY missing is a hard error, never a
// warning: jumping into a still-W-protected (or still-RW) segment SIGSEGVs with
// SEGV_ACCERR inside an unnamed anonymous mapping.
#include <hilog/log.h>

namespace hslelf {

struct Object {
    std::string path;
    std::string soname;
    uintptr_t bias = 0;      // load bias added to every p_vaddr
    size_t span = 0;         // bytes reserved for this image
    int unresolved = 0;      // strong undefined symbols that stayed 0
    int unsupported = 0;     // relocation types that were skipped
    int tls_size = 0;        // PT_TLS p_memsz
    bool has_eh_frame = false;
    void *handle = nullptr;  // opaque, non-null => self-loaded
};

// Directory searched for DT_NEEDED sonames the platform does not provide and
// for bare filenames passed to hsl_dlopen.
void add_search_dir(const char *dir);

// Map + register everything eagerly (no batch). Never null on success; null
// with *err populated when mapping OR the final mprotect(RX) fails (in which
// case no initialiser is run - see end_batch).
Object *load(const char *path, std::string *err);

// Batch: map/parse all objects, then relocate with every symbol visible, then
// mprotect + run initialisers in dependency order. Needed whenever modules
// reference each other (libhostpolicy -> libcoreclr, engine -> libc++).
//
// end_batch returns false when ANY object could not be made executable (i.e.
// mprotect(PROT_EXEC) failed, typically EACCES/EPERM because the HAP's signing
// profile does not grant ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY).
// In that case NO initialiser is run at all and *err carries the diagnostic:
// entering init code in a non-executable mapping only produces an unexplained
// SIGSEGV deep inside an anonymous region.
void begin_batch();
bool end_batch(std::string *err);

// Diagnostics: every loader decision goes to stderr and to this file.
void set_log_file(FILE *f);
void set_verbose(bool on);

void *lookup(Object *obj, const char *name);   // object scope, then global
void *lookup_global(const char *name);         // layered lookup
size_t count();
const char *last_error();

// True when `addr` falls inside an image this loader mapped.
bool owns_address(const void *addr);

} // namespace hslelf

// ---- interposition surface ------------------------------------------------
// These are what a self-loaded module's dlopen/dlsym/... relocations bind to.
// They also behave correctly when a *system* caller uses them: an unknown
// handle is forwarded to the platform implementation.
extern "C" {

void *hsl_dlopen(const char *filename, int flags);
void *hsl_dlsym(void *handle, const char *name);
void *hsl_dlvsym(void *handle, const char *name, const char *version);
int hsl_dlclose(void *handle);
char *hsl_dlerror(void);
int hsl_dladdr(const void *addr, Dl_info *info);
int hsl_dl_iterate_phdr(int (*cb)(struct dl_phdr_info *, size_t, void *), void *data);

// Exported by libentry and reachable from self-loaded modules through the
// loader's layering (self-loaded -> these -> RTLD_DEFAULT -> stubs).
const char *hsl_host_tag(void);
size_t hsl_host_rand(void);

} // extern "C"
