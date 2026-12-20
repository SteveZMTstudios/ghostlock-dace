cmake_minimum_required(VERSION 3.28.0)
project("ghostlock")

# Only the 32-bit-safe JNI shim is compiled here. The exploit itself ships as a
# prebuilt 64-bit runner (see work/build_runner.sh) that this shim execs.
# Rationale is in jni_bridge.c -- short version: dace's userspace is
# armeabi-v7a but its kernel is arm64, and the PoC needs 64-bit addresses plus
# the 64-bit syscall entry geometry.
add_library(ghostlock SHARED jni_bridge.c dirtyfrag_jni.c)

target_compile_options(ghostlock PRIVATE -O2 -Wall -Wno-unused-parameter)

find_library(log-lib log)
target_link_libraries(ghostlock ${log-lib})

# Reproducible build: the NDK toolchain passes -Wl,--build-id=sha1. The LD
# build-id is derived from the link inputs and the absolute checkout path, so
# two clones of the same commit differ by 20 bytes in the note. Drop it.
target_link_options(ghostlock PRIVATE "-Wl,--build-id=none")

