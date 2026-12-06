# HSL 3.0 — single-HAP launcher.
#
# `libs/arm64-v8a/` of the HAP this builds contains libentry.so and NOTHING else:
# no libgodot.so, no CoreCLR, no FMOD, no Spine, no .dll. The engine and the whole
# .NET payload are mapped at runtime out of `hsl-runtime-coreclr.zip` (see
# hsl_runtime.cpp) by hsl_elf_loader.cpp, because OHOS refuses dlopen() of a .so
# that did not arrive inside a signed HAP.
#
# There is exactly one build mode. The old "link libgodot.so into the HAP" and
# "engine from an external runtime pack" modes are gone; `HSL_PACKED_ENGINE` is
# accepted only so the argument in build-profile.json5 stays valid.
cmake_minimum_required(VERSION 3.5.0)
project(hsl_launcher)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

if(DEFINED PACKAGE_FIND_FILE)
    include(${PACKAGE_FIND_FILE})
endif()

if(NOT DEFINED OHOS_ARCH)
    set(OHOS_ARCH arm64-v8a)
endif()

# Never bake the build machine's absolute paths into libentry.so's RUNPATH.
set(CMAKE_SKIP_RPATH TRUE)
set(CMAKE_SKIP_BUILD_RPATH TRUE)
set(CMAKE_BUILD_WITH_INSTALL_RPATH FALSE)
set(CMAKE_INSTALL_RPATH "")

# Deprecated no-op, kept for `-DHSL_PACKED_ENGINE=ON` in build-profile.json5.
option(HSL_PACKED_ENGINE "Deprecated: 3.0 is always a packed (zip) runtime" ON)

include_directories(${NATIVERENDER_ROOT_PATH}
                    ${NATIVERENDER_ROOT_PATH}/include)

add_library(entry SHARED
    napi_init.cpp        # NAPI surface (libentry.so exports), launch.json, env
    crash_guard.cpp      # seccomp/SIGSYS emulation, GC caps, log rotation
    hsl_runtime.cpp      # runtime dir/zip resolution, unpack, map, engine table
    hsl_elf_loader.cpp   # ELF64/AArch64 loader (TLSDESC, VERDEF, dl* interposition)
    audio_cfi_shim.cpp)  # libohaudio CFI-shadow shim for libgodot/libfmod

# Static libc++ on purpose. With the shared STL the toolchain injects
# libc++_shared.so into libs/arm64-v8a, which would (a) break the "libentry.so is
# the only library in this HAP" property and (b) put a SECOND C++ runtime in the
# process next to the libc++_shared.so the runtime zip stages for the engine.
target_link_libraries(entry PUBLIC -static-libstdc++)

# The engine is not linked, so the _Unwind_*/emutls/tlsdesc trampolines in
# hsl_elf_loader.cpp must stay plain indirect calls, and the callbacks the
# platform hands back (vsync, audio write) are called from our own threads.
target_compile_options(entry PRIVATE -fno-sanitize=cfi -fno-sanitize=cfi-icall -fno-lto)

# Exactly the platform libraries libgodot.so / libfmod.so resolve by SONAME.
# Loading them as DT_NEEDED of libentry.so puts their symbols in the process-wide
# dynamic scope, which is what hsl_elf_loader's layered lookup falls back to
# (dlsym(RTLD_DEFAULT, ...)) for every non-staged symbol. libz is the unzip;
# libohaudio is both the audio shim's forwardee and FMOD's DT_NEEDED.
target_link_libraries(entry PUBLIC
    libhilog_ndk.z.so
    ability_runtime
    libace_ndk.z.so
    libnative_window.so
    libace_napi.z.so
    librawfile.z.so
    libnative_vsync.so
    libohaudio.so
    libohinputmethod.so
    libnative_display_manager.so
    libnative_window_manager.so
    libnative_drawing.so
    libudmf.so
    libpasteboard.so
    libz.so)
