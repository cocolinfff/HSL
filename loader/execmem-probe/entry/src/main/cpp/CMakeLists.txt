cmake_minimum_required(VERSION 3.5.0)
project(hsl_exec_probe)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
if(NOT DEFINED OHOS_ARCH)
  set(OHOS_ARCH arm64-v8a)
endif()

add_library(hsl_exec_probe SHARED probe.cpp)
target_link_libraries(hsl_exec_probe PUBLIC -static-libstdc++ libace_napi.z.so ability_runtime)

# Deliberately an ordinary shipped library: the probe validates that code which
# arrived inside the signed HAP can be loaded and executed.
add_library(hsl_helper SHARED helper.cpp)
target_link_libraries(hsl_helper PUBLIC -static-libstdc++)
