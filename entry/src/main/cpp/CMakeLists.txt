cmake_minimum_required(VERSION 3.5.0)
project(tvbox_vm)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

add_library(entry SHARED
    napi_init.cpp
    lx_vm.cpp
    guard_vm.cpp
    quickjs/quickjs.c
    quickjs/dtoa.c
    quickjs/libregexp.c
    quickjs/libunicode.c
)

target_include_directories(entry PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/quickjs)

target_compile_options(entry PRIVATE -Wno-unused-parameter -Wno-sign-compare)

target_link_libraries(entry PUBLIC libace_napi.z.so libhilog_ndk.z.so)
