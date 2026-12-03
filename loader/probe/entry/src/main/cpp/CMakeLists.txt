cmake_minimum_required(VERSION 3.5.0)
project(hslprobe)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT DEFINED OHOS_ARCH)
    set(OHOS_ARCH arm64-v8a)
endif()

add_library(hslprobe SHARED probe.cpp sys_trace.cpp
    ../../../../../../loader/elf/hsl_elf.cpp)

target_include_directories(hslprobe PRIVATE ../../../../../../loader/elf)

target_link_libraries(hslprobe PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    ability_runtime
    librawfile.z.so
    libz.so)
