if(BUILD_TESTING)
  set(CMAKE_ARCHIVE_OUTPUT_DIRECTORY "${PROJECT_BINARY_DIR}")
  set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${PROJECT_BINARY_DIR}")
  cmake_host_system_information(RESULT METTLE_HOST_TEST_JOBS QUERY NUMBER_OF_LOGICAL_CORES)
  math(EXPR METTLE_DEFAULT_TEST_SHARDS "2 * ${METTLE_HOST_TEST_JOBS}")
  set(METTLE_TEST_SHARDS ${METTLE_DEFAULT_TEST_SHARDS} CACHE STRING
      "Independent CTest units per fixture suite")
  if(NOT "${METTLE_TEST_SHARDS}" MATCHES "^[1-9][0-9]*$")
    message(FATAL_ERROR "METTLE_TEST_SHARDS must be a positive integer")
  endif()
  function(mettle_add_sharded_test name runner)
    math(EXPR last_shard "${METTLE_TEST_SHARDS} - 1")
    foreach(shard RANGE ${last_shard})
      add_test(NAME "${name}.${shard}"
               COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/${runner}" ${ARGN}
                       --shard-index ${shard} --shard-count ${METTLE_TEST_SHARDS} -j 1)
      set_tests_properties("${name}.${shard}" PROPERTIES PROCESSORS 1)
    endforeach()
  endfunction()
  add_executable(mettle-library-declaration-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/semantics/library_test.cpp")
  target_link_libraries(mettle-library-declaration-tests PRIVATE mettle_pipeline mettle_metadata)
  target_compile_options(mettle-library-declaration-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.library-declarations COMMAND mettle-library-declaration-tests)
  add_executable(mettle-ir-codec-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/ir/codec_test.cpp")
  target_link_libraries(mettle-ir-codec-tests PRIVATE mettle_ir mettle_metadata)
  target_compile_options(mettle-ir-codec-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME ir.codec COMMAND mettle-ir-codec-tests)
  add_executable(mettle-library-archive-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/packages/library_archive.cpp"
    "${PROJECT_SOURCE_DIR}/bootstrap/driver/library_archive.cpp"
    "${PROJECT_SOURCE_DIR}/bootstrap/driver/library_cache.cpp")
  target_link_libraries(mettle-library-archive-tests PRIVATE mettle_ir mettle_semantics mettle_metadata mettle_packages mettle_diagnostics)
  target_compile_options(mettle-library-archive-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.library-archive COMMAND mettle-library-archive-tests)
  add_executable(mettle-type-graph-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/types/type_graph.cpp")
  target_link_libraries(mettle-type-graph-tests PRIVATE mettle_metadata)
  target_compile_options(mettle-type-graph-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.type-graph COMMAND mettle-type-graph-tests)
  if(UNIX)
    add_executable(mettle-runtime-tests
      "${CMAKE_CURRENT_SOURCE_DIR}/runtime/panic.cpp")
    target_link_libraries(mettle-runtime-tests PRIVATE mettle_runtime)
    target_compile_options(mettle-runtime-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
    add_test(NAME runtime.panic COMMAND mettle-runtime-tests)
    add_executable(mettle-thread-tests
      "${CMAKE_CURRENT_SOURCE_DIR}/runtime/thread.cpp")
    find_package(Threads REQUIRED)
    target_link_libraries(mettle-thread-tests PRIVATE mettle_runtime Threads::Threads)
    target_compile_options(mettle-thread-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
    if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
      add_test(NAME runtime.reactor COMMAND mettle-thread-tests --reactor-timers)
      target_link_options(mettle-thread-tests PRIVATE
        "LINKER:--wrap=nanosleep"
        "LINKER:--wrap=clock_gettime"
        "LINKER:--wrap=accept4"
        "LINKER:--wrap=socket"
        "LINKER:--wrap=pipe"
        "LINKER:--wrap=pipe2"
        "LINKER:--wrap=poll"
        "LINKER:--wrap=pthread_mutex_init"
        "LINKER:--wrap=pthread_mutex_destroy"
        "LINKER:--wrap=pthread_condattr_init"
        "LINKER:--wrap=pthread_condattr_setclock"
        "LINKER:--wrap=pthread_condattr_destroy"
        "LINKER:--wrap=pthread_cond_init"
        "LINKER:--wrap=pthread_cond_destroy"
        "LINKER:--wrap=pthread_cond_timedwait")
    endif()
    add_test(NAME runtime.thread COMMAND mettle-thread-tests)
    add_executable(mettle-cleanup-frame-tests
      "${CMAKE_CURRENT_SOURCE_DIR}/backend/cleanup_frame.cpp")
    target_link_libraries(mettle-cleanup-frame-tests PRIVATE mettle_backend_llvm)
    target_compile_options(mettle-cleanup-frame-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
    add_dependencies(mettle-cleanup-frame-tests mettle_runtime)
    set(METTLE_CLEANUP_TEST_FLAGS "--target=${METTLE_RUNTIME_TARGET}" ${METTLE_LINKER_FLAGS})
    if(METTLE_ENABLE_SANITIZERS)
      list(APPEND METTLE_CLEANUP_TEST_FLAGS -fsanitize=address,undefined
                  -fno-sanitize-recover=all -fno-omit-frame-pointer)
    endif()
    add_test(NAME backend.cleanup-frame
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/backend/cleanup_frame.py"
                     "$<TARGET_FILE:mettle-cleanup-frame-tests>" "${CMAKE_CXX_COMPILER}"
                     "${PROJECT_SOURCE_DIR}/tests/backend/cleanup_frame_callbacks.cpp"
                     "$<TARGET_FILE:mettle_runtime>"
                     "${PROJECT_BINARY_DIR}/backend-cleanup-evidence"
                     ${METTLE_CLEANUP_TEST_FLAGS})
    add_executable(mettle-cleanup-program-tests
      "${CMAKE_CURRENT_SOURCE_DIR}/backend/cleanup_program.cpp")
    target_link_libraries(mettle-cleanup-program-tests PRIVATE mettle_backend_llvm mettle_pipeline)
    target_compile_options(mettle-cleanup-program-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
    add_dependencies(mettle-cleanup-program-tests mettle_runtime)
    add_test(NAME backend.cleanup-program
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/backend/cleanup_frame.py"
                     --state-file
                     "$<TARGET_FILE:mettle-cleanup-program-tests>" "${CMAKE_CXX_COMPILER}"
                     "${PROJECT_SOURCE_DIR}/tests/backend/cleanup_program_callbacks.cpp"
                     "$<TARGET_FILE:mettle_runtime>"
                     "${PROJECT_BINARY_DIR}/backend-cleanup-program-evidence"
                     ${METTLE_CLEANUP_TEST_FLAGS})
    add_executable(mettle-cleanup-source-tests
      "${CMAKE_CURRENT_SOURCE_DIR}/backend/cleanup_source.cpp")
    target_link_libraries(mettle-cleanup-source-tests PRIVATE mettle_backend_llvm mettle_pipeline)
    target_compile_options(mettle-cleanup-source-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
    add_dependencies(mettle-cleanup-source-tests mettle_runtime)
    add_test(NAME backend.cleanup-source
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/backend/cleanup_frame.py"
                     --source-trace
                     "$<TARGET_FILE:mettle-cleanup-source-tests>" "${CMAKE_CXX_COMPILER}"
                     "${PROJECT_SOURCE_DIR}/tests/backend/cleanup_source_callbacks.cpp"
                     "$<TARGET_FILE:mettle_runtime>"
                     "${PROJECT_BINARY_DIR}/backend-cleanup-source-evidence"
                     ${METTLE_CLEANUP_TEST_FLAGS})
    if(METTLE_ENABLE_SANITIZERS)
      set_tests_properties(backend.cleanup-frame backend.cleanup-program backend.cleanup-source
        PROPERTIES ENVIRONMENT
        "ASAN_OPTIONS=halt_on_error=1:abort_on_error=0:exitcode=99;UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1:exitcode=99")
    endif()
    add_library(mettle_machine_callbacks STATIC
                "${CMAKE_CURRENT_SOURCE_DIR}/backend/machine_callbacks.c"
                "${CMAKE_CURRENT_SOURCE_DIR}/backend/machine_unwind.cpp")
    set_target_properties(mettle_machine_callbacks PROPERTIES C_STANDARD 11
                          C_STANDARD_REQUIRED YES C_EXTENSIONS NO)
    target_compile_options(mettle_machine_callbacks PRIVATE -Wall -Wextra -Wpedantic -Werror)
    set(METTLE_MACHINE_TEST_FLAGS "")
    if(APPLE)
      list(APPEND METTLE_MACHINE_TEST_FLAGS "--sysroot=${CMAKE_OSX_SYSROOT}")
    elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
      list(APPEND METTLE_MACHINE_TEST_FLAGS "--link-arg=-fuse-ld=lld")
    endif()
    if(METTLE_ENABLE_SANITIZERS)
      list(APPEND METTLE_MACHINE_TEST_FLAGS --sanitizers)
    endif()
    mettle_add_sharded_test(backend.machine-interop tests/backend/machine.py
                     "$<TARGET_FILE:mettle>" "${CMAKE_CXX_COMPILER}"
                     "$<TARGET_FILE:mettle_runtime>" "$<TARGET_FILE:mettle_machine_callbacks>"
                     "${PROJECT_BINARY_DIR}/machine-evidence" ${METTLE_MACHINE_TEST_FLAGS})
    add_test(NAME backend.machine-memory-model
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/backend/memory.py"
                     "$<TARGET_FILE:mettle>" "${CMAKE_CXX_COMPILER}"
                     "${PROJECT_BINARY_DIR}/memory-model-evidence"
                     ${METTLE_MACHINE_TEST_FLAGS})
    if(METTLE_ENABLE_SANITIZERS)
      set_tests_properties(backend.machine-memory-model PROPERTIES ENVIRONMENT
        "ASAN_OPTIONS=halt_on_error=1:abort_on_error=0:exitcode=99;UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1:exitcode=99")
    endif()
  endif()
  add_executable(mettle-object-smoke
    "${CMAKE_CURRENT_SOURCE_DIR}/backend/object_smoke.cpp")
  target_link_libraries(mettle-object-smoke PRIVATE mettle_backend_llvm)
  target_compile_options(mettle-object-smoke PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME foundation.cli
           COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/foundation.py"
                   cli "$<TARGET_FILE:mettle>")
  add_test(NAME foundation.object-link-run
           COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/foundation.py"
                   object "$<TARGET_FILE:mettle-object-smoke>" "${CMAKE_C_COMPILER}"
                   ${METTLE_LINKER_FLAGS})
  add_test(NAME foundation.backend-errors
           COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/foundation.py"
                   errors "$<TARGET_FILE:mettle-object-smoke>")
  add_executable(mettle-ir-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/ir/verify.cpp")
  target_link_libraries(mettle-ir-tests PRIVATE mettle_ir mettle_analysis mettle_pipeline)
  target_compile_options(mettle-ir-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.boundaries COMMAND mettle-ir-tests)
  add_executable(mettle-consteval-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/consteval/target_width.cpp")
  target_link_libraries(mettle-consteval-tests PRIVATE mettle_pipeline)
  target_compile_options(mettle-consteval-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.consteval-target COMMAND mettle-consteval-tests)
  add_executable(mettle-macro-library-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/expansion/macro_library.cpp")
  target_link_libraries(mettle-macro-library-tests PRIVATE mettle_expansion)
  target_compile_options(mettle-macro-library-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.macro-library COMMAND mettle-macro-library-tests)
  add_executable(mettle-module-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/modules.cpp")
  target_link_libraries(mettle-module-tests PRIVATE mettle_pipeline mettle_resolution)
  target_compile_options(mettle-module-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.modules-memory COMMAND mettle-module-tests)
  add_test(NAME compiler.modules-source
           COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/modules.py"
                   "$<TARGET_FILE:mettle>" "${PROJECT_BINARY_DIR}/module-evidence")
  mettle_add_sharded_test(packages.resolution tests/packages.py
                   "$<TARGET_FILE:mettle>" "${PROJECT_BINARY_DIR}/packages-evidence"
                   "${PROJECT_SOURCE_DIR}/tests/packages")
  if(METTLE_ENABLE_SANITIZERS)
    get_property(METTLE_PACKAGE_TESTS DIRECTORY PROPERTY TESTS)
    list(FILTER METTLE_PACKAGE_TESTS INCLUDE REGEX "^packages\\.resolution\\.")
    set_property(TEST ${METTLE_PACKAGE_TESTS} APPEND PROPERTY ENVIRONMENT
                 "METTLE_CONSUMER_LINK_FLAGS=-fsanitize=address,undefined")
  endif()
  mettle_add_sharded_test(library.alloc tests/alloc.py
                   "$<TARGET_FILE:mettle>" "${PROJECT_BINARY_DIR}/alloc-evidence"
                   "${PROJECT_SOURCE_DIR}/tests/alloc")
  mettle_add_sharded_test(library.std tests/std.py
                   "$<TARGET_FILE:mettle>" "${PROJECT_BINARY_DIR}/std-evidence"
                   "${PROJECT_SOURCE_DIR}/tests/std")
  mettle_add_sharded_test(library.core tests/modules.py
                   "$<TARGET_FILE:mettle>" "${PROJECT_BINARY_DIR}/library-evidence" library)
  foreach(kind run fail)
    mettle_add_sharded_test(source.${kind} tests/source.py
                     ${kind} "$<TARGET_FILE:mettle>" "${PROJECT_BINARY_DIR}/source-evidence")
  endforeach()
  foreach(mode syntax fast-math broken-pipe sanitizers)
    add_test(NAME probe.${mode}
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/probes.py"
                     "${mode}" "$<TARGET_FILE:mettle>" "${PROJECT_BINARY_DIR}/probe-evidence")
  endforeach()
  add_test(NAME tooling.contracts
           COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tools/test_tooling.py"
                   "$<TARGET_FILE:mettle>" "${PROJECT_BINARY_DIR}/tooling-evidence")
  if(METTLE_ENABLE_SANITIZERS)
    add_test(NAME foundation.sanitizers
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/foundation.py"
                     sanitizers "$<TARGET_FILE:mettle>" "${CMAKE_CXX_COMPILER}"
                     ${METTLE_LINKER_FLAGS})
  endif()
  # Checked-library interfaces and library objects are keyed by every compiler
  # flag the suites pass, and parallel cold workers each rebuild them (~26 s
  # for core alone). One build per key before the shards start leaves them warm.
  function(mettle_add_cache_prime fixture config library)
    add_test(NAME cache.prime.${config}.${library}
             COMMAND mettle build "${PROJECT_SOURCE_DIR}/tests/cache_prime/${library}.mt"
                     -o "${PROJECT_BINARY_DIR}/cache-prime-${config}-${library}"
                     --standalone ${ARGN})
    set_tests_properties(cache.prime.${config}.${library} PROPERTIES
                         FIXTURES_SETUP ${fixture} PROCESSORS 1)
  endfunction()
  foreach(profile debug release)
    foreach(library core alloc std)
      mettle_add_cache_prime(mettle-cache-${library} ${profile} ${library} --profile ${profile})
    endforeach()
  endforeach()
  # Flag sets of the source cases that differ from the plain profiles; release
  # already defaults to overflow checks off and debug to on.
  mettle_add_cache_prime(mettle-cache-variants debug-overflow-off core
                         --profile debug --overflow-checks off)
  mettle_add_cache_prime(mettle-cache-variants release-overflow-on core
                         --profile release --overflow-checks on)
  mettle_add_cache_prime(mettle-cache-variants debug-address core
                         --profile debug --sanitize address)
  mettle_add_cache_prime(mettle-cache-variants release-address core
                         --profile release --sanitize address)
  # Test builds never use the user's build cache.
  get_property(METTLE_TESTS DIRECTORY PROPERTY TESTS)
  foreach(library core alloc std)
    set(primed ${METTLE_TESTS})
    list(FILTER primed INCLUDE REGEX "^library\\.${library}\\.")
    set_property(TEST ${primed} APPEND PROPERTY FIXTURES_REQUIRED mettle-cache-${library})
  endforeach()
  set(primed ${METTLE_TESTS})
  list(FILTER primed INCLUDE REGEX "^(source\\.|probe\\.|compiler\\.modules-source$)")
  set_property(TEST ${primed} APPEND PROPERTY FIXTURES_REQUIRED
               mettle-cache-core mettle-cache-alloc mettle-cache-std)
  set(primed ${METTLE_TESTS})
  list(FILTER primed INCLUDE REGEX "^source\\.run\\.")
  set_property(TEST ${primed} APPEND PROPERTY FIXTURES_REQUIRED mettle-cache-variants)
  set_property(TEST ${METTLE_TESTS} APPEND PROPERTY ENVIRONMENT
               "METTLE_CACHE_DIR=${PROJECT_BINARY_DIR}/test-cache")
  set_property(TEST ${METTLE_TESTS} PROPERTY WORKING_DIRECTORY "${PROJECT_BINARY_DIR}")
endif()
