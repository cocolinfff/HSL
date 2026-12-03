# the minimum version of CMake.
cmake_minimum_required(VERSION 3.5.0)
project(template)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

# Never bake the build machine's absolute paths into libentry.so's RUNPATH
# (hvigor otherwise emits D:/py/HSL/... entries the device can't use).
set(CMAKE_SKIP_RPATH TRUE)
set(CMAKE_SKIP_BUILD_RPATH TRUE)
set(CMAKE_BUILD_WITH_INSTALL_RPATH FALSE)
set(CMAKE_INSTALL_RPATH "")

if(DEFINED PACKAGE_FIND_FILE)
    include(${PACKAGE_FIND_FILE})
endif()

include_directories(${NATIVERENDER_ROOT_PATH}
                    ${NATIVERENDER_ROOT_PATH}/include)

option(HSL_PACKED_ENGINE "Do not link libgodot.so; start the engine from a runtime pack" OFF)

if(HSL_PACKED_ENGINE)
    add_library(entry SHARED napi_init.cpp crash_guard.cpp engine_loader.cpp
        ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../loader/elf/hsl_elf.cpp)
    target_include_directories(entry PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../loader/elf)
    target_compile_definitions(entry PRIVATE HSL_PACKED_ENGINE=1)
else()
    add_library(entry SHARED napi_init.cpp crash_guard.cpp)
endif()

target_link_libraries(entry PUBLIC libhilog_ndk.z.so ability_runtime libace_ndk.z.so libnative_window.so libace_napi.z.so librawfile.z.so libnative_vsync.so libohaudio.so libohinputmethod.so libnative_display_manager.so libnative_window_manager.so libnative_drawing.so libudmf.so libpasteboard.so)
if(NOT HSL_PACKED_ENGINE)
    target_link_libraries(entry PUBLIC ${NATIVERENDER_ROOT_PATH}/../../../libs/${OHOS_ARCH}/libgodot.so)
endif()
