// Minimal ELF64/arm64 loader for runtime packs stored in the app sandbox.
//
// OHOS rejects dlopen() of .so files outside the signed HAP/HSP (kernel
// MAP_XPM), so an externally supplied runtime has to be mapped by hand:
// anonymous mmap + pread + mprotect(RX), then resolve relocations against the
// already-loaded system libraries. This is the same boundary amcl's
// jvm/elf_loader.cpp documents for JDK; this implementation is written for the
// small set of libraries HSL ships and is deliberately not a general linker.
//
// Current scope:
//   * ET_DYN, PT_LOAD, RELA (RELATIVE/ABS64/GLOB_DAT/JUMP_SLOT)
//   * symbol resolution: own defined symbols (GNU hash) -> dlsym(RTLD_DEFAULT)
//   * DT_INIT_ARRAY
//   * no TLS/TLSDESC/IFUNC/symbol versions yet (required for libgodot)
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace hsl_elf {

struct LoadedObject {
    std::string path;
    std::string soname;
    uintptr_t bias = 0;
    size_t span = 0;
    int unresolved = 0;
    int unsupported_relocs = 0;
    void *handle = nullptr;
};

// Directories searched (after the requesting object's own directory) for
// DT_NEEDED sonames that the platform does not provide.
void add_search_dir(const char *dir);

LoadedObject *load(const char *path, std::string *err);

// Batch loading: map and parse every object first, then relocate. Needed when
// libraries reference each other's symbols (the engine and its GDExtensions do),
// because eager relocation would see them as undefined.
void begin_batch();
void end_batch(std::string *err);
void *lookup(LoadedObject *obj, const char *name);
size_t count();

} // namespace hsl_elf
