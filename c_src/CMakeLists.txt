cmake_minimum_required(VERSION 3.16)
project(tdlib_port LANGUAGES CXX)

# Point CMAKE_PREFIX_PATH (or Td_DIR) at a TDLib install prefix, e.g. the one
# produced by scripts/build_tdlib.sh or unpacked from a tdlib-*.tar.gz release asset.
set(OPENSSL_USE_STATIC_LIBS TRUE)
set(ZLIB_USE_STATIC_LIBS ON)
# scripts/build_tdlib.sh installs a static OpenSSL into <prefix>/openssl.
if(NOT OPENSSL_ROOT_DIR)
  foreach(prefix IN LISTS CMAKE_PREFIX_PATH)
    if(EXISTS "${prefix}/openssl/lib/libcrypto.a")
      set(OPENSSL_ROOT_DIR "${prefix}/openssl")
    endif()
  endforeach()
endif()

find_package(Threads REQUIRED)
find_package(OpenSSL REQUIRED)
find_package(ZLIB REQUIRED)
find_package(Td 1.8.71 EXACT REQUIRED)

add_executable(tdlib_port tdlib_port.cpp)
set_target_properties(tdlib_port PROPERTIES CXX_STANDARD 17 CXX_STANDARD_REQUIRED ON)
target_link_libraries(tdlib_port PRIVATE Td::TdJsonStatic)
target_link_options(tdlib_port PRIVATE -static-libstdc++ -static-libgcc)
if(CMAKE_BUILD_TYPE STREQUAL "Release")
  target_link_options(tdlib_port PRIVATE -s)
endif()

install(TARGETS tdlib_port RUNTIME DESTINATION .)
