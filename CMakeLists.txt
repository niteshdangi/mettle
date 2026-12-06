cmake_minimum_required(VERSION 3.31.6)
project(Mettle VERSION 0.0.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
option(METTLE_ENABLE_SANITIZERS "Instrument project C++ with ASan and UBSan" OFF)

file(READ "${PROJECT_SOURCE_DIR}/docs/toolchain-pins.json" METTLE_PINS)
string(JSON METTLE_LLVM_TAG GET "${METTLE_PINS}" sources 0 tag)
string(REPLACE "llvmorg-" "" METTLE_LLVM_VERSION "${METTLE_LLVM_TAG}")
string(JSON METTLE_CMAKE_TAG GET "${METTLE_PINS}" sources 1 tag)
string(SUBSTRING "${METTLE_CMAKE_TAG}" 1 -1 METTLE_CMAKE_VERSION)
string(JSON METTLE_NINJA_TAG GET "${METTLE_PINS}" sources 2 tag)
string(SUBSTRING "${METTLE_NINJA_TAG}" 1 -1 METTLE_NINJA_VERSION)

if(NOT CMAKE_VERSION VERSION_EQUAL METTLE_CMAKE_VERSION)
  message(FATAL_ERROR "Use pinned CMake ${METTLE_CMAKE_VERSION}; see tools/bootstrap.py")
endif()
if(NOT CMAKE_CXX_COMPILER_ID STREQUAL "Clang"
   OR NOT CMAKE_CXX_COMPILER_VERSION VERSION_EQUAL METTLE_LLVM_VERSION
   OR NOT CMAKE_C_COMPILER_ID STREQUAL "Clang"
   OR NOT CMAKE_C_COMPILER_VERSION VERSION_EQUAL METTLE_LLVM_VERSION)
  message(FATAL_ERROR "Use pinned Clang ${METTLE_LLVM_VERSION}; see tools/build.py")
endif()
if(NOT CMAKE_GENERATOR STREQUAL "Ninja")
  message(FATAL_ERROR "The foundation build requires the Ninja generator")
endif()
execute_process(COMMAND "${CMAKE_MAKE_PROGRAM}" --version
                OUTPUT_VARIABLE METTLE_ACTUAL_NINJA OUTPUT_STRIP_TRAILING_WHITESPACE
                COMMAND_ERROR_IS_FATAL ANY)
if(NOT METTLE_ACTUAL_NINJA STREQUAL METTLE_NINJA_VERSION)
  message(FATAL_ERROR "Use pinned Ninja ${METTLE_NINJA_VERSION}")
endif()

find_package(LLVM ${METTLE_LLVM_VERSION} EXACT REQUIRED CONFIG)
llvm_map_components_to_libnames(METTLE_LLVM_LIBRARIES
                               Core BitReader BitWriter CodeGen MC Object Passes Instrumentation X86 AArch64
                               WebAssembly ARM)

if(METTLE_ENABLE_SANITIZERS)
  add_compile_options(-fsanitize=address,undefined -fno-sanitize-recover=all
                      -fno-omit-frame-pointer)
  add_link_options(-fsanitize=address,undefined -fno-sanitize-recover=all)
endif()

if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  set(METTLE_LINKER_FLAGS -fuse-ld=lld)
  add_link_options(${METTLE_LINKER_FLAGS}
                   "LINKER:--thinlto-cache-dir=${PROJECT_BINARY_DIR}/../llvm-thinlto-cache")
elseif(APPLE)
  set(METTLE_LINKER_FLAGS "--sysroot=${CMAKE_OSX_SYSROOT}")
endif()

# Documented macOS baseline (docs/spec/platform-contracts.md) for the runtime and
# for the objects the compiler emits, so linking never sees the host kernel
# version. The compiler itself is built for the host and is not affected.
set(METTLE_MACOS_DEPLOYMENT_TARGET "15.0" CACHE STRING
    "Minimum macOS version of the Darwin ARM64 runtime and emitted objects")
set(METTLE_RUNTIME_SOURCES runtime/panic.cpp runtime/panic.h
  runtime/alloc.cpp runtime/alloc.h runtime/sys.cpp runtime/sys.h
  runtime/thread.cpp runtime/thread.h)
add_library(mettle_runtime STATIC ${METTLE_RUNTIME_SOURCES})
set_target_properties(mettle_runtime PROPERTIES POSITION_INDEPENDENT_CODE ON)
if(WIN32)
  target_link_libraries(mettle_runtime PUBLIC bcrypt)
endif()
if(APPLE)
  target_compile_options(mettle_runtime PRIVATE
    "-mmacosx-version-min=${METTLE_MACOS_DEPLOYMENT_TARGET}")
endif()
target_compile_options(mettle_runtime PRIVATE -Wall -Wextra -Wpedantic -Werror)
function(add_mettle_runtime_variant target sanitizer)
  add_library(${target} STATIC ${METTLE_RUNTIME_SOURCES})
  set_target_properties(${target} PROPERTIES POSITION_INDEPENDENT_CODE ON)
  if(WIN32)
    target_link_libraries(${target} PUBLIC bcrypt)
  endif()
  if(APPLE)
    target_compile_options(${target} PRIVATE
      "-mmacosx-version-min=${METTLE_MACOS_DEPLOYMENT_TARGET}")
  endif()
  # Override the compiler's own ASan/UBSan mode so these archives contain only
  # the instrumentation selected by their name.
  target_compile_options(${target} PRIVATE -Wall -Wextra -Wpedantic -Werror
    -fno-sanitize=address,undefined -fsanitize=${sanitizer}
    -fno-sanitize-recover=all -fno-omit-frame-pointer)
endfunction()
add_mettle_runtime_variant(mettle_runtime_asan address)
add_mettle_runtime_variant(mettle_runtime_tsan thread)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  foreach(target IN ITEMS mettle_runtime mettle_runtime_asan mettle_runtime_tsan)
    target_compile_options(${target} PRIVATE -ffunction-sections -fdata-sections)
  endforeach()
endif()
set(METTLE_RUNTIME_TARGET_FLAGS "")
if(CMAKE_CXX_COMPILER_TARGET)
  list(APPEND METTLE_RUNTIME_TARGET_FLAGS "--target=${CMAKE_CXX_COMPILER_TARGET}")
endif()
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" ${METTLE_RUNTIME_TARGET_FLAGS} -dumpmachine
                OUTPUT_VARIABLE METTLE_RUNTIME_TARGET OUTPUT_STRIP_TRAILING_WHITESPACE
                COMMAND_ERROR_IS_FATAL ANY)
if(APPLE)
  # -dumpmachine reports the host kernel version, not the deployment target.
  string(REGEX REPLACE "-apple-.*$" "-apple-macosx${METTLE_MACOS_DEPLOYMENT_TARGET}"
         METTLE_RUNTIME_TARGET "${METTLE_RUNTIME_TARGET}")
endif()

find_package(Python3 3.9 REQUIRED COMPONENTS Interpreter)
function(mettle_component name kind directory)
  file(GLOB_RECURSE files CONFIGURE_DEPENDS
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.c"
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.cc"
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.cpp"
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.cxx"
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.h"
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.hpp")
  if(kind STREQUAL "EXECUTABLE")
    add_executable(mettle ${files})
    set(target mettle)
  else()
    add_library(mettle_${name} ${kind} ${files})
    set(target mettle_${name})
  endif()
  if(kind STREQUAL "INTERFACE")
    target_include_directories(${target} INTERFACE "${PROJECT_SOURCE_DIR}/bootstrap")
  else()
    target_include_directories(${target} PUBLIC "${PROJECT_SOURCE_DIR}/bootstrap")
    target_compile_options(${target} PRIVATE -Wall -Wextra -Wpedantic -Werror)
  endif()
endfunction()

mettle_component(support INTERFACE support)
mettle_component(source STATIC source)
mettle_component(diagnostics INTERFACE diagnostics)
mettle_component(syntax STATIC syntax)
mettle_component(expansion STATIC expansion)
mettle_component(documentation STATIC documentation)
mettle_component(resolution STATIC resolution)
mettle_component(types STATIC types)
mettle_component(metadata STATIC metadata)
mettle_component(places STATIC places)
mettle_component(consteval STATIC consteval)
mettle_component(semantics STATIC semantics)
mettle_component(ir STATIC ir)
mettle_component(lowering STATIC lowering)
mettle_component(analysis STATIC analysis)
mettle_component(instances STATIC instances)
mettle_component(pipeline STATIC pipeline)
mettle_component(lint STATIC lint)
mettle_component(lsp STATIC lsp)
mettle_component(cleanup STATIC cleanup)
mettle_component(backend_llvm STATIC backend/llvm)
mettle_component(packages STATIC packages)
mettle_component(driver EXECUTABLE driver)

target_link_libraries(mettle_diagnostics INTERFACE mettle_source mettle_support)
target_link_libraries(mettle_syntax PUBLIC mettle_source mettle_diagnostics mettle_support)
target_link_libraries(mettle_expansion PUBLIC mettle_syntax mettle_source mettle_diagnostics mettle_support)
target_link_libraries(mettle_documentation PUBLIC mettle_syntax mettle_source mettle_diagnostics mettle_support)
target_link_libraries(mettle_resolution PUBLIC mettle_syntax mettle_expansion mettle_source mettle_diagnostics mettle_support)
target_link_libraries(mettle_types PUBLIC mettle_support)
target_link_libraries(mettle_metadata PUBLIC mettle_types mettle_source mettle_support)
target_link_libraries(mettle_places PUBLIC mettle_types)
target_link_libraries(mettle_consteval PUBLIC mettle_syntax mettle_types mettle_diagnostics mettle_source mettle_support)
target_link_libraries(mettle_semantics PUBLIC mettle_syntax mettle_resolution mettle_types mettle_metadata mettle_places mettle_consteval mettle_diagnostics mettle_support)
target_link_libraries(mettle_ir PUBLIC mettle_source mettle_types mettle_metadata mettle_places mettle_diagnostics mettle_support)
target_link_libraries(mettle_lowering PUBLIC mettle_semantics mettle_ir mettle_types mettle_diagnostics mettle_support)
target_link_libraries(mettle_analysis PUBLIC mettle_ir mettle_places mettle_support mettle_diagnostics)
target_link_libraries(mettle_instances PUBLIC mettle_ir mettle_types mettle_diagnostics mettle_support)
target_link_libraries(mettle_pipeline PUBLIC mettle_syntax mettle_resolution mettle_semantics mettle_ir mettle_types mettle_lowering mettle_analysis mettle_instances mettle_cleanup mettle_diagnostics)
target_link_libraries(mettle_lint PUBLIC mettle_semantics mettle_syntax mettle_types mettle_source mettle_support)
target_link_libraries(mettle_lsp PUBLIC mettle_syntax mettle_expansion mettle_resolution mettle_pipeline mettle_types mettle_source mettle_diagnostics mettle_support)
target_link_libraries(mettle_cleanup PUBLIC mettle_ir mettle_types mettle_places mettle_support)
target_link_libraries(mettle_backend_llvm PUBLIC mettle_ir mettle_cleanup mettle_types mettle_source mettle_support)
target_link_libraries(mettle_packages PUBLIC mettle_source mettle_diagnostics mettle_support)
target_compile_definitions(mettle_packages PRIVATE METTLE_VERSION="${PROJECT_VERSION}")
target_link_libraries(mettle PUBLIC mettle_source mettle_diagnostics mettle_syntax mettle_expansion mettle_documentation mettle_resolution mettle_packages mettle_ir mettle_types mettle_semantics mettle_lint mettle_pipeline mettle_lsp mettle_backend_llvm mettle_support)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux" AND NOT METTLE_ENABLE_SANITIZERS)
  string(JSON METTLE_MIMALLOC_TAG GET "${METTLE_PINS}" sources 3 tag)
  string(JSON METTLE_MIMALLOC_SHA256 GET "${METTLE_PINS}" sources 3 archive_sha256)
  include(FetchContent)
  FetchContent_Declare(mimalloc
    URL "https://github.com/microsoft/mimalloc/archive/refs/tags/${METTLE_MIMALLOC_TAG}.tar.gz"
    URL_HASH SHA256=${METTLE_MIMALLOC_SHA256}
    DOWNLOAD_DIR "${PROJECT_SOURCE_DIR}/.tools/downloads"
    EXCLUDE_FROM_ALL)
  set(MI_BUILD_SHARED OFF CACHE BOOL "" FORCE)
  set(MI_BUILD_STATIC OFF CACHE BOOL "" FORCE)
  set(MI_BUILD_OBJECT ON CACHE BOOL "" FORCE)
  set(MI_BUILD_TESTS OFF CACHE BOOL "" FORCE)
  set(MI_OVERRIDE ON CACHE BOOL "" FORCE)
  set(MI_INSTALL_TOPLEVEL OFF CACHE BOOL "" FORCE)
  FetchContent_MakeAvailable(mimalloc)
  target_compile_definitions(mimalloc-obj PRIVATE MI_ENABLE_LARGE_PAGES=0)
  target_link_libraries(mettle PRIVATE mimalloc-obj)
endif()
if(NOT CMAKE_CROSSCOMPILING)
  add_executable(mettle-builtin-method-index tools/builtin_method_index.cpp)
  target_link_libraries(mettle-builtin-method-index PRIVATE mettle_resolution mettle_packages)
  target_compile_options(mettle-builtin-method-index PRIVATE -Wall -Wextra -Wpedantic -Werror)
  set(method_index "${CMAKE_CURRENT_BINARY_DIR}/mettle_builtin_method_index.inc")
  add_custom_command(OUTPUT "${method_index}"
    COMMAND mettle-builtin-method-index "${PROJECT_SOURCE_DIR}/library" "${method_index}"
    DEPENDS mettle-builtin-method-index library/core/option.mt library/core/outcome.mt
            library/core/slice.mt library/core/iter.mt
    VERBATIM)
  target_sources(mettle PRIVATE "${method_index}")
  target_include_directories(mettle PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
  target_compile_definitions(mettle PRIVATE METTLE_PREPARED_BUILTIN_METHOD_INDEX)
endif()
target_include_directories(mettle_backend_llvm SYSTEM PUBLIC ${LLVM_INCLUDE_DIRS})
target_link_libraries(mettle_backend_llvm PUBLIC ${METTLE_LLVM_LIBRARIES})
# The pinned Linux LLVM release is built without RTTI; its integration
# boundary (driver and LLVM adapter) must match it to link LLVM vtables.
if(NOT LLVM_ENABLE_RTTI)
  target_compile_options(mettle_backend_llvm PRIVATE -fno-rtti)
  target_compile_options(mettle PRIVATE -fno-rtti)
endif()
if(APPLE)
  target_compile_definitions(mettle_backend_llvm PRIVATE
    METTLE_DARWIN_DEPLOYMENT_TARGET="${METTLE_MACOS_DEPLOYMENT_TARGET}")
endif()
target_compile_definitions(mettle PRIVATE METTLE_VERSION="${PROJECT_VERSION}"
  METTLE_CXX_PATH="${CMAKE_CXX_COMPILER}" METTLE_SYSROOT_PATH="${CMAKE_OSX_SYSROOT}"
  METTLE_LIBRARY_PATH="${PROJECT_SOURCE_DIR}/library"
  METTLE_RUNTIME_PATH="$<TARGET_FILE:mettle_runtime>"
  METTLE_RUNTIME_ASAN_PATH="$<TARGET_FILE:mettle_runtime_asan>"
  METTLE_RUNTIME_TSAN_PATH="$<TARGET_FILE:mettle_runtime_tsan>"
  METTLE_RUNTIME_TARGET="${METTLE_RUNTIME_TARGET}"
  METTLE_RUNTIME_SANITIZED=$<BOOL:${METTLE_ENABLE_SANITIZERS}>)
add_dependencies(mettle mettle_runtime mettle_runtime_asan mettle_runtime_tsan)
target_compile_options(mettle PRIVATE -Wall -Wextra -Wpedantic -Werror)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  target_link_options(mettle PRIVATE "LINKER:--build-id=sha1")
  if(NOT CMAKE_CROSSCOMPILING AND NOT METTLE_ENABLE_SANITIZERS)
    find_package(Clang ${METTLE_LLVM_VERSION} EXACT CONFIG QUIET
                 PATHS "${LLVM_DIR}/../clang" NO_DEFAULT_PATH)
    if(TARGET clangDriver)
      target_link_libraries(mettle PRIVATE clangDriver)
      target_compile_definitions(mettle PRIVATE METTLE_CLANG_LINK_PLANNER)
      find_package(LLD CONFIG QUIET
                   PATHS "${LLVM_DIR}/../lld" NO_DEFAULT_PATH)
      if(TARGET lldELF)
        target_link_libraries(mettle PRIVATE lldELF lldCommon)
        target_compile_definitions(mettle PRIVATE METTLE_LLD_LINKER)
      endif()
    endif()
  endif()
  if(NOT METTLE_ENABLE_SANITIZERS)
    target_link_options(mettle PRIVATE -no-pie -static-libstdc++ -static-libgcc)
  endif()
endif()

if(NOT CMAKE_CROSSCOMPILING)
  set(shipped_store_commands)
  foreach(profile debug release)
    foreach(library core alloc std)
      list(APPEND shipped_store_commands
           COMMAND mettle build "${PROJECT_SOURCE_DIR}/tests/cache_prime/${library}.mt"
                   -o "${PROJECT_BINARY_DIR}/shipped-store-${profile}-${library}"
                   --profile ${profile} --prepare-shipped-library --standalone
                   --cache-dir "$<TARGET_FILE_DIR:mettle>/../lib/mettle/store")
    endforeach()
  endforeach()
  add_custom_target(mettle-shipped-store ${shipped_store_commands}
                    DEPENDS mettle VERBATIM
                    COMMENT "Building the toolchain's prebuilt library store")
endif()

# Like Rust's test harness, tests are never killed for running long;
# only CI job limits bound a run.
set(DART_TESTING_TIMEOUT 0)
include(CTest)
add_subdirectory(tests)
