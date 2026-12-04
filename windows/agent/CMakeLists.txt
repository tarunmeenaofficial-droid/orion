# Orion Agent for Windows.
#   Visual Studio 2022 / MSVC:  cmake -S windows/agent -B build/agent -A x64 && cmake --build build/agent --config Release
#   or MinGW/Zig toolchains (see tools/build_agent_zig.sh).
cmake_minimum_required(VERSION 3.20)
project(OrionAgent C CXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(ROOT ${CMAKE_CURRENT_SOURCE_DIR}/../..)
set(ORION_VERSION "2.0.0" CACHE STRING "Agent version")

file(GLOB MBEDTLS_SRC ${ROOT}/third_party/mbedtls/library/*.c)
add_library(orion_mbedtls STATIC ${MBEDTLS_SRC})
target_include_directories(orion_mbedtls PUBLIC ${ROOT}/third_party/mbedtls/include ${CMAKE_CURRENT_SOURCE_DIR}/mbedtls_cfg
                                         PRIVATE ${ROOT}/third_party/mbedtls/library)
target_compile_definitions(orion_mbedtls PUBLIC MBEDTLS_USER_CONFIG_FILE="orion_mbedtls_config.h")

add_executable(OrionAgent WIN32
  src/core/util.cpp src/core/crypto.cpp src/core/mbedtls_threading.cpp src/core/frame.cpp src/core/tls.cpp
  src/core/paths.cpp src/core/transfer.cpp src/core/agent.cpp src/core/usbmux.cpp
  src/win/win_common.cpp src/win/display_win.cpp src/win/sunshine_win.cpp src/win/platform_win.cpp src/win/hotspot_win.cpp src/win/netopt_win.cpp src/win/privacy_overlay_win.cpp src/win/main_win.cpp
  ${ROOT}/third_party/qrcodegen/qrcodegen.cpp
  res/agent.rc)
target_include_directories(OrionAgent PRIVATE ${ROOT}/third_party)
target_compile_definitions(OrionAgent PRIVATE ORION_VERSION="${ORION_VERSION}" UNICODE _UNICODE NOMINMAX WIN32_LEAN_AND_MEAN
                                              _WIN32_WINNT=0x0A00)
target_link_libraries(OrionAgent PRIVATE orion_mbedtls ws2_32 bcrypt crypt32 winhttp dnsapi iphlpapi powrprof ole32 shell32
                                         user32 gdi32 advapi32 shlwapi wlanapi setupapi newdev oleaut32)
if(MSVC)
  target_compile_options(OrionAgent PRIVATE /W4 /permissive- /utf-8)
  # Static CRT (no VC++ redistributable needed). mbedtls must use the same runtime or linking fails.
  set_property(TARGET OrionAgent orion_mbedtls PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded")
endif()
