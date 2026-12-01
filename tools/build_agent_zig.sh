#!/usr/bin/env bash
# Cross-compiles OrionAgent.exe for Windows x64 from Linux/macOS using Zig's clang + MinGW-w64
# (pip install ziglang). Output: build/zig/OrionAgent.exe
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/zig"
mkdir -p "$OUT/obj"
ZIG=(python3 -m ziglang)
VERSION="${ORION_VERSION:-1.0.0}"
TARGET=(-target x86_64-windows-gnu)
MBED=(-DMBEDTLS_USER_CONFIG_FILE='"orion_mbedtls_config.h"' -I"$ROOT/windows/agent/mbedtls_cfg"
      -I"$ROOT/third_party/mbedtls/include" -I"$ROOT/third_party/mbedtls/library")

if [ ! -f "$OUT/libmbedtls.a" ]; then
  pids=()
  for f in "$ROOT"/third_party/mbedtls/library/*.c; do
    "${ZIG[@]}" cc "${TARGET[@]}" -O2 "${MBED[@]}" -c "$f" -o "$OUT/obj/mbed_$(basename "$f" .c).o" &
    pids+=($!)
    if [ ${#pids[@]} -ge "$(nproc)" ]; then wait "${pids[0]}"; pids=("${pids[@]:1}"); fi
  done
  wait
  "${ZIG[@]}" ar rcs "$OUT/libmbedtls.a" "$OUT"/obj/mbed_*.o
fi

CXXFLAGS=("${TARGET[@]}" -std=c++20 -O2 -DNDEBUG -DORION_VERSION="\"$VERSION\"" -DUNICODE -D_UNICODE -DNOMINMAX
          -DWIN32_LEAN_AND_MEAN "${MBED[@]}" -I"$ROOT/third_party"
          -Wall -Wno-unused-parameter -Wno-missing-field-initializers)
SRCS=("$ROOT"/windows/agent/src/core/*.cpp "$ROOT"/windows/agent/src/win/*.cpp "$ROOT/third_party/qrcodegen/qrcodegen.cpp")
"${ZIG[@]}" c++ "${CXXFLAGS[@]}" "${SRCS[@]}" "$OUT/libmbedtls.a" -o "$OUT/OrionAgent.exe" -municode -Wl,--subsystem,windows -static -s \
  -lws2_32 -lbcrypt -lcrypt32 -lwinhttp -ldnsapi -liphlpapi -lpowrprof -lole32 -lshell32 -luser32 -lgdi32 -ladvapi32 -lshlwapi -lwlanapi -lsetupapi -lnewdev -loleaut32
echo "built $OUT/OrionAgent.exe ($(du -h "$OUT/OrionAgent.exe" | cut -f1))"
