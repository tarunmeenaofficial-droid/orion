# Portable test build for the Orion Agent core (Linux/macOS).
#   cmake -S tests -B build/tests -G Ninja -DCMAKE_BUILD_TYPE=Release && cmake --build build/tests && build/tests/agent_tests
cmake_minimum_required(VERSION 3.20)
project(orion_agent_tests C CXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(ROOT ${CMAKE_CURRENT_SOURCE_DIR}/..)

file(GLOB MBEDTLS_SRC ${ROOT}/third_party/mbedtls/library/*.c)
add_library(orion_mbedtls STATIC ${MBEDTLS_SRC})
target_include_directories(orion_mbedtls PUBLIC ${ROOT}/third_party/mbedtls/include ${ROOT}/windows/agent/mbedtls_cfg
                                         PRIVATE ${ROOT}/third_party/mbedtls/library)
target_compile_definitions(orion_mbedtls PUBLIC MBEDTLS_USER_CONFIG_FILE="orion_mbedtls_config.h")

set(CORE ${ROOT}/windows/agent/src/core)
add_library(orion_core STATIC
  ${CORE}/util.cpp ${CORE}/crypto.cpp ${CORE}/mbedtls_threading.cpp ${CORE}/frame.cpp ${CORE}/tls.cpp
  ${CORE}/paths.cpp ${CORE}/transfer.cpp ${CORE}/agent.cpp ${CORE}/usbmux.cpp
  ${ROOT}/windows/agent/src/posix/platform_posix.cpp)
target_include_directories(orion_core PUBLIC ${ROOT}/third_party)
target_link_libraries(orion_core PUBLIC orion_mbedtls pthread)
target_compile_options(orion_core PRIVATE -Wall -Wextra -Wno-unused-parameter)
if(ORION_SANITIZE)
  target_compile_options(orion_core PUBLIC -fsanitize=address,undefined -fno-omit-frame-pointer)
  target_link_options(orion_core PUBLIC -fsanitize=address,undefined)
endif()

add_executable(agent_tests agent_tests.cpp)
target_link_libraries(agent_tests orion_core)

# Development agent for protocol work on Linux (no Windows features).
add_executable(orion_agent_dev ${ROOT}/windows/agent/src/posix/main_posix.cpp)
target_link_libraries(orion_agent_dev orion_core)

# ---- iOS native C layer, compiled off-device: moonlight-common-c (mbedTLS/PSA) + Orion shims.
set(MLC ${ROOT}/third_party/moonlight-common-c)
file(GLOB MLC_SRC ${MLC}/src/*.c)
file(GLOB ENET_SRC ${MLC}/enet/*.c)
list(FILTER ENET_SRC EXCLUDE REGEX "win32\\.c$")
add_library(orion_mbedtls_ios STATIC ${MBEDTLS_SRC})  # iOS config: pthread threading, no user config file
target_include_directories(orion_mbedtls_ios PUBLIC ${ROOT}/third_party/mbedtls/include PRIVATE ${ROOT}/third_party/mbedtls/library)
target_compile_definitions(orion_mbedtls_ios PUBLIC MBEDTLS_THREADING_C MBEDTLS_THREADING_PTHREAD)
add_library(moonlight_core STATIC ${MLC_SRC} ${ENET_SRC} ${MLC}/nanors/rs.c ${MLC}/nanors/deps/obl/oblas_common.c
            ${MLC}/nanors/deps/obl/oblas_lite.c ${ROOT}/ios/Orion/Native/orion_crypto.c ${ROOT}/ios/Orion/Native/orion_stream.c)
target_include_directories(moonlight_core PUBLIC ${MLC}/src ${MLC}/enet/include ${MLC}/nanors ${MLC}/nanors/deps ${MLC}/nanors/deps/obl)
target_compile_definitions(moonlight_core PRIVATE USE_MBEDTLS HAS_SOCKLEN_T HAS_POLL HAS_FCNTL HAS_GETADDRINFO HAS_GETNAMEINFO
                           HAS_INET_PTON HAS_INET_NTOP HAS_MSGHDR_FLAGS NDEBUG)
target_link_libraries(moonlight_core PUBLIC orion_mbedtls_ios pthread)
add_executable(ios_native_tests ios_native_tests.c)
target_link_libraries(ios_native_tests moonlight_core)
