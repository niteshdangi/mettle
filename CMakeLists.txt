cmake_minimum_required(VERSION 3.31.6)
project(nylon VERSION 0.0.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
option(NYLON_ENABLE_SANITIZERS "Instrument project C++ with ASan and UBSan" OFF)

file(READ "${PROJECT_SOURCE_DIR}/infra/toolchain/pins.json" NYLON_PINS)
string(JSON NYLON_LLVM_TAG GET "${NYLON_PINS}" sources 0 tag)
string(REPLACE "llvmorg-" "" NYLON_LLVM_VERSION "${NYLON_LLVM_TAG}")
string(JSON NYLON_CMAKE_TAG GET "${NYLON_PINS}" sources 1 tag)
string(SUBSTRING "${NYLON_CMAKE_TAG}" 1 -1 NYLON_CMAKE_VERSION)
string(JSON NYLON_NINJA_TAG GET "${NYLON_PINS}" sources 2 tag)
string(SUBSTRING "${NYLON_NINJA_TAG}" 1 -1 NYLON_NINJA_VERSION)

if(NOT CMAKE_VERSION VERSION_EQUAL NYLON_CMAKE_VERSION)
  message(FATAL_ERROR "Use pinned CMake ${NYLON_CMAKE_VERSION}; see tools/bootstrap.py")
endif()
if(NOT CMAKE_CXX_COMPILER_ID STREQUAL "Clang"
   OR NOT CMAKE_CXX_COMPILER_VERSION VERSION_EQUAL NYLON_LLVM_VERSION
   OR NOT CMAKE_C_COMPILER_ID STREQUAL "Clang"
   OR NOT CMAKE_C_COMPILER_VERSION VERSION_EQUAL NYLON_LLVM_VERSION)
  message(FATAL_ERROR "Use pinned Clang ${NYLON_LLVM_VERSION}; see tools/build.py")
endif()
if(NOT CMAKE_GENERATOR STREQUAL "Ninja")
  message(FATAL_ERROR "The foundation build requires the Ninja generator")
endif()
execute_process(COMMAND "${CMAKE_MAKE_PROGRAM}" --version
                OUTPUT_VARIABLE NYLON_ACTUAL_NINJA OUTPUT_STRIP_TRAILING_WHITESPACE
                COMMAND_ERROR_IS_FATAL ANY)
if(NOT NYLON_ACTUAL_NINJA STREQUAL NYLON_NINJA_VERSION)
  message(FATAL_ERROR "Use pinned Ninja ${NYLON_NINJA_VERSION}")
endif()

find_package(LLVM ${NYLON_LLVM_VERSION} EXACT REQUIRED CONFIG)
llvm_map_components_to_libnames(NYLON_LLVM_LIBRARIES
                               Core BitReader BitWriter CodeGen MC Object Passes Instrumentation X86 AArch64
                               WebAssembly ARM)

if(NYLON_ENABLE_SANITIZERS)
  add_compile_options(-fsanitize=address,undefined -fno-sanitize-recover=all
                      -fno-omit-frame-pointer)
  add_link_options(-fsanitize=address,undefined -fno-sanitize-recover=all)
endif()

if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  set(NYLON_LINKER_FLAGS -fuse-ld=lld)
  add_link_options(${NYLON_LINKER_FLAGS}
                   "LINKER:--thinlto-cache-dir=${PROJECT_BINARY_DIR}/../llvm-thinlto-cache")
elseif(APPLE)
  set(NYLON_LINKER_FLAGS "--sysroot=${CMAKE_OSX_SYSROOT}")
endif()

# Documented macOS baseline (docs/reference/platforms.md) for the runtime and
# for the objects the compiler emits, so linking never sees the host kernel
# version. The compiler itself is built for the host and is not affected.
set(NYLON_MACOS_DEPLOYMENT_TARGET "15.0" CACHE STRING
    "Minimum macOS version of the Darwin ARM64 runtime and emitted objects")
set(NYLON_RUNTIME_SOURCES runtime/panic.cpp runtime/panic.h
  runtime/alloc.cpp runtime/alloc.h runtime/sys.cpp runtime/sys.h
  runtime/thread.cpp runtime/thread.h)
add_library(nylon_runtime STATIC ${NYLON_RUNTIME_SOURCES})
set_target_properties(nylon_runtime PROPERTIES POSITION_INDEPENDENT_CODE ON)
if(WIN32)
  target_link_libraries(nylon_runtime PUBLIC bcrypt)
endif()
if(APPLE)
  target_compile_options(nylon_runtime PRIVATE
    "-mmacosx-version-min=${NYLON_MACOS_DEPLOYMENT_TARGET}")
endif()
target_compile_options(nylon_runtime PRIVATE -Wall -Wextra -Wpedantic -Werror)
function(add_nylon_runtime_variant target sanitizer)
  add_library(${target} STATIC ${NYLON_RUNTIME_SOURCES})
  set_target_properties(${target} PROPERTIES POSITION_INDEPENDENT_CODE ON)
  if(WIN32)
    target_link_libraries(${target} PUBLIC bcrypt)
  endif()
  if(APPLE)
    target_compile_options(${target} PRIVATE
      "-mmacosx-version-min=${NYLON_MACOS_DEPLOYMENT_TARGET}")
  endif()
  # Override the compiler's own ASan/UBSan mode so these archives contain only
  # the instrumentation selected by their name.
  target_compile_options(${target} PRIVATE -Wall -Wextra -Wpedantic -Werror
    -fno-sanitize=address,undefined -fsanitize=${sanitizer}
    -fno-sanitize-recover=all -fno-omit-frame-pointer)
endfunction()
add_nylon_runtime_variant(nylon_runtime_asan address)
add_nylon_runtime_variant(nylon_runtime_tsan thread)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  foreach(target IN ITEMS nylon_runtime nylon_runtime_asan nylon_runtime_tsan)
    target_compile_options(${target} PRIVATE -ffunction-sections -fdata-sections)
  endforeach()
endif()
set(NYLON_RUNTIME_TARGET_FLAGS "")
if(CMAKE_CXX_COMPILER_TARGET)
  list(APPEND NYLON_RUNTIME_TARGET_FLAGS "--target=${CMAKE_CXX_COMPILER_TARGET}")
endif()
execute_process(COMMAND "${CMAKE_CXX_COMPILER}" ${NYLON_RUNTIME_TARGET_FLAGS} -dumpmachine
                OUTPUT_VARIABLE NYLON_RUNTIME_TARGET OUTPUT_STRIP_TRAILING_WHITESPACE
                COMMAND_ERROR_IS_FATAL ANY)
if(APPLE)
  # -dumpmachine reports the host kernel version, not the deployment target.
  string(REGEX REPLACE "-apple-.*$" "-apple-macosx${NYLON_MACOS_DEPLOYMENT_TARGET}"
         NYLON_RUNTIME_TARGET "${NYLON_RUNTIME_TARGET}")
endif()

find_package(Python3 3.9 REQUIRED COMPONENTS Interpreter)
function(nylon_component name kind directory)
  file(GLOB_RECURSE files CONFIGURE_DEPENDS
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.c"
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.cc"
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.cpp"
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.cxx"
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.h"
       "${PROJECT_SOURCE_DIR}/bootstrap/${directory}/*.hpp")
  if(kind STREQUAL "EXECUTABLE")
    add_executable(nylon ${files})
    set(target nylon)
  else()
    add_library(nylon_${name} ${kind} ${files})
    set(target nylon_${name})
  endif()
  if(kind STREQUAL "INTERFACE")
    target_include_directories(${target} INTERFACE "${PROJECT_SOURCE_DIR}/bootstrap")
  else()
    target_include_directories(${target} PUBLIC "${PROJECT_SOURCE_DIR}/bootstrap")
    target_compile_options(${target} PRIVATE -Wall -Wextra -Wpedantic -Werror)
  endif()
endfunction()

nylon_component(support INTERFACE support)
nylon_component(source STATIC source)
nylon_component(diagnostics INTERFACE diagnostics)
nylon_component(syntax STATIC syntax)
nylon_component(expansion STATIC expansion)
nylon_component(documentation STATIC documentation)
nylon_component(resolution STATIC resolution)
nylon_component(types STATIC types)
nylon_component(metadata STATIC metadata)
nylon_component(places STATIC places)
nylon_component(consteval STATIC consteval)
nylon_component(semantics STATIC semantics)
nylon_component(ir STATIC ir)
nylon_component(lowering STATIC lowering)
nylon_component(analysis STATIC analysis)
nylon_component(instances STATIC instances)
nylon_component(pipeline STATIC pipeline)
nylon_component(lint STATIC lint)
nylon_component(lsp STATIC lsp)
nylon_component(cleanup STATIC cleanup)
nylon_component(backend_llvm STATIC backend/llvm)
nylon_component(packages STATIC packages)
nylon_component(driver EXECUTABLE driver)

target_link_libraries(nylon_diagnostics INTERFACE nylon_source nylon_support)
target_link_libraries(nylon_syntax PUBLIC nylon_source nylon_diagnostics nylon_support)
target_link_libraries(nylon_expansion PUBLIC nylon_syntax nylon_source nylon_diagnostics nylon_support)
target_link_libraries(nylon_documentation PUBLIC nylon_syntax nylon_source nylon_diagnostics nylon_support)
target_link_libraries(nylon_resolution PUBLIC nylon_syntax nylon_expansion nylon_source nylon_diagnostics nylon_support)
target_link_libraries(nylon_types PUBLIC nylon_support)
target_link_libraries(nylon_metadata PUBLIC nylon_types nylon_source nylon_support)
target_link_libraries(nylon_places PUBLIC nylon_types)
target_link_libraries(nylon_consteval PUBLIC nylon_syntax nylon_types nylon_diagnostics nylon_source nylon_support)
target_link_libraries(nylon_semantics PUBLIC nylon_syntax nylon_resolution nylon_types nylon_metadata nylon_places nylon_consteval nylon_diagnostics nylon_support)
target_link_libraries(nylon_ir PUBLIC nylon_source nylon_types nylon_metadata nylon_places nylon_diagnostics nylon_support)
target_link_libraries(nylon_lowering PUBLIC nylon_semantics nylon_ir nylon_types nylon_diagnostics nylon_support)
target_link_libraries(nylon_analysis PUBLIC nylon_ir nylon_places nylon_support nylon_diagnostics)
target_link_libraries(nylon_instances PUBLIC nylon_ir nylon_types nylon_diagnostics nylon_support)
target_link_libraries(nylon_pipeline PUBLIC nylon_syntax nylon_resolution nylon_semantics nylon_ir nylon_types nylon_lowering nylon_analysis nylon_instances nylon_cleanup nylon_diagnostics)
target_link_libraries(nylon_lint PUBLIC nylon_semantics nylon_syntax nylon_types nylon_source nylon_support)
target_link_libraries(nylon_lsp PUBLIC nylon_syntax nylon_expansion nylon_resolution nylon_pipeline nylon_types nylon_source nylon_diagnostics nylon_support)
target_link_libraries(nylon_cleanup PUBLIC nylon_ir nylon_types nylon_places nylon_support)
target_link_libraries(nylon_backend_llvm PUBLIC nylon_ir nylon_cleanup nylon_types nylon_source nylon_support)
target_link_libraries(nylon_packages PUBLIC nylon_source nylon_diagnostics nylon_support)
target_compile_definitions(nylon_packages PRIVATE NYLON_VERSION="${PROJECT_VERSION}")
target_link_libraries(nylon PUBLIC nylon_source nylon_diagnostics nylon_syntax nylon_expansion nylon_documentation nylon_resolution nylon_packages nylon_ir nylon_types nylon_semantics nylon_lint nylon_pipeline nylon_lsp nylon_backend_llvm nylon_support)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux" AND NOT NYLON_ENABLE_SANITIZERS)
  string(JSON NYLON_MIMALLOC_TAG GET "${NYLON_PINS}" sources 3 tag)
  string(JSON NYLON_MIMALLOC_SHA256 GET "${NYLON_PINS}" sources 3 archive_sha256)
  include(FetchContent)
  FetchContent_Declare(mimalloc
    URL "https://github.com/microsoft/mimalloc/archive/refs/tags/${NYLON_MIMALLOC_TAG}.tar.gz"
    URL_HASH SHA256=${NYLON_MIMALLOC_SHA256}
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
  target_link_libraries(nylon PRIVATE mimalloc-obj)
endif()
if(NOT CMAKE_CROSSCOMPILING)
  add_executable(nylon-builtin-method-index tools/generators/builtin_method_index.cpp)
  target_link_libraries(nylon-builtin-method-index PRIVATE nylon_resolution nylon_packages)
  target_compile_options(nylon-builtin-method-index PRIVATE -Wall -Wextra -Wpedantic -Werror)
  set(method_index "${CMAKE_CURRENT_BINARY_DIR}/nylon_builtin_method_index.inc")
  add_custom_command(OUTPUT "${method_index}"
    COMMAND nylon-builtin-method-index "${PROJECT_SOURCE_DIR}/library" "${method_index}"
    DEPENDS nylon-builtin-method-index library/core/option.ny library/core/outcome.ny
            library/core/slice.ny library/core/iter.ny
    VERBATIM)
  target_sources(nylon PRIVATE "${method_index}")
  target_include_directories(nylon PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
  target_compile_definitions(nylon PRIVATE NYLON_PREPARED_BUILTIN_METHOD_INDEX)
endif()
target_include_directories(nylon_backend_llvm SYSTEM PUBLIC ${LLVM_INCLUDE_DIRS})
target_link_libraries(nylon_backend_llvm PUBLIC ${NYLON_LLVM_LIBRARIES})
# The pinned Linux LLVM release is built without RTTI; its integration
# boundary (driver and LLVM adapter) must match it to link LLVM vtables.
if(NOT LLVM_ENABLE_RTTI)
  target_compile_options(nylon_backend_llvm PRIVATE -fno-rtti)
  target_compile_options(nylon PRIVATE -fno-rtti)
endif()
if(APPLE)
  target_compile_definitions(nylon_backend_llvm PRIVATE
    NYLON_DARWIN_DEPLOYMENT_TARGET="${NYLON_MACOS_DEPLOYMENT_TARGET}")
endif()
target_compile_definitions(nylon PRIVATE NYLON_VERSION="${PROJECT_VERSION}"
  NYLON_CXX_PATH="${CMAKE_CXX_COMPILER}" NYLON_SYSROOT_PATH="${CMAKE_OSX_SYSROOT}"
  NYLON_LIBRARY_PATH="${PROJECT_SOURCE_DIR}/library"
  NYLON_RUNTIME_PATH="$<TARGET_FILE:nylon_runtime>"
  NYLON_RUNTIME_ASAN_PATH="$<TARGET_FILE:nylon_runtime_asan>"
  NYLON_RUNTIME_TSAN_PATH="$<TARGET_FILE:nylon_runtime_tsan>"
  NYLON_RUNTIME_TARGET="${NYLON_RUNTIME_TARGET}"
  NYLON_RUNTIME_SANITIZED=$<BOOL:${NYLON_ENABLE_SANITIZERS}>)
add_dependencies(nylon nylon_runtime nylon_runtime_asan nylon_runtime_tsan)
target_compile_options(nylon PRIVATE -Wall -Wextra -Wpedantic -Werror)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  target_link_options(nylon PRIVATE "LINKER:--build-id=sha1")
  if(NOT CMAKE_CROSSCOMPILING AND NOT NYLON_ENABLE_SANITIZERS)
    find_package(Clang ${NYLON_LLVM_VERSION} EXACT CONFIG QUIET
                 PATHS "${LLVM_DIR}/../clang" NO_DEFAULT_PATH)
    if(TARGET clangDriver)
      target_link_libraries(nylon PRIVATE clangDriver)
      target_compile_definitions(nylon PRIVATE NYLON_CLANG_LINK_PLANNER)
      find_package(LLD CONFIG QUIET
                   PATHS "${LLVM_DIR}/../lld" NO_DEFAULT_PATH)
      if(TARGET lldELF)
        target_link_libraries(nylon PRIVATE lldELF lldCommon)
        target_compile_definitions(nylon PRIVATE NYLON_LLD_LINKER)
      endif()
    endif()
  endif()
  if(NOT NYLON_ENABLE_SANITIZERS)
    target_link_options(nylon PRIVATE -no-pie -static-libstdc++ -static-libgcc)
  endif()
endif()

if(NOT CMAKE_CROSSCOMPILING)
  set(shipped_store_commands)
  foreach(profile debug release)
    foreach(library core alloc std)
      list(APPEND shipped_store_commands
           COMMAND nylon build "${PROJECT_SOURCE_DIR}/tests/harness/cache_prime/${library}.ny"
                   -o "${PROJECT_BINARY_DIR}/shipped-store-${profile}-${library}"
                   --profile ${profile} --prepare-shipped-library --standalone
                   --cache-dir "$<TARGET_FILE_DIR:nylon>/../lib/nylon/store")
    endforeach()
  endforeach()
  add_custom_target(nylon-shipped-store ${shipped_store_commands}
                    DEPENDS nylon VERBATIM
                    COMMENT "Building the toolchain's prebuilt library store")
endif()

# Like Rust's test harness, tests are never killed for running long;
# only CI job limits bound a run.
set(DART_TESTING_TIMEOUT 0)
include(CTest)
add_subdirectory(tests)
