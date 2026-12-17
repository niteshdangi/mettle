if(BUILD_TESTING)
  set(CMAKE_ARCHIVE_OUTPUT_DIRECTORY "${PROJECT_BINARY_DIR}")
  set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${PROJECT_BINARY_DIR}")
  cmake_host_system_information(RESULT NYLON_HOST_TEST_JOBS QUERY NUMBER_OF_LOGICAL_CORES)
  math(EXPR NYLON_DEFAULT_TEST_SHARDS "2 * ${NYLON_HOST_TEST_JOBS}")
  set(NYLON_TEST_SHARDS ${NYLON_DEFAULT_TEST_SHARDS} CACHE STRING
      "Independent CTest units per fixture suite")
  if(NOT "${NYLON_TEST_SHARDS}" MATCHES "^[1-9][0-9]*$")
    message(FATAL_ERROR "NYLON_TEST_SHARDS must be a positive integer")
  endif()
  function(nylon_add_sharded_test name runner)
    math(EXPR last_shard "${NYLON_TEST_SHARDS} - 1")
    foreach(shard RANGE ${last_shard})
      add_test(NAME "${name}.${shard}"
               COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/${runner}" ${ARGN}
                       --shard-index ${shard} --shard-count ${NYLON_TEST_SHARDS} -j 1)
      set_tests_properties("${name}.${shard}" PROPERTIES PROCESSORS 1)
    endforeach()
  endfunction()
  add_executable(nylon-library-declaration-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/compiler/semantics/library_test.cpp")
  target_link_libraries(nylon-library-declaration-tests PRIVATE nylon_pipeline nylon_metadata)
  target_compile_options(nylon-library-declaration-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.library-declarations COMMAND nylon-library-declaration-tests)
  add_executable(nylon-ir-codec-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/compiler/ir/codec_test.cpp")
  target_link_libraries(nylon-ir-codec-tests PRIVATE nylon_ir nylon_metadata)
  target_compile_options(nylon-ir-codec-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME ir.codec COMMAND nylon-ir-codec-tests)
  add_executable(nylon-library-archive-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/packages/library_archive.cpp"
    "${PROJECT_SOURCE_DIR}/bootstrap/driver/library_archive.cpp"
    "${PROJECT_SOURCE_DIR}/bootstrap/driver/library_cache.cpp")
  target_link_libraries(nylon-library-archive-tests PRIVATE nylon_ir nylon_semantics nylon_metadata nylon_packages nylon_diagnostics)
  target_compile_options(nylon-library-archive-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.library-archive COMMAND nylon-library-archive-tests)
  add_executable(nylon-type-graph-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/compiler/types/type_graph.cpp")
  target_link_libraries(nylon-type-graph-tests PRIVATE nylon_metadata)
  target_compile_options(nylon-type-graph-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.type-graph COMMAND nylon-type-graph-tests)
  if(UNIX)
    add_executable(nylon-runtime-tests
      "${CMAKE_CURRENT_SOURCE_DIR}/runtime/panic.cpp")
    target_link_libraries(nylon-runtime-tests PRIVATE nylon_runtime)
    target_compile_options(nylon-runtime-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
    add_test(NAME runtime.panic COMMAND nylon-runtime-tests)
    add_executable(nylon-thread-tests
      "${CMAKE_CURRENT_SOURCE_DIR}/runtime/thread.cpp")
    find_package(Threads REQUIRED)
    target_link_libraries(nylon-thread-tests PRIVATE nylon_runtime Threads::Threads)
    target_compile_options(nylon-thread-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
    if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
      add_test(NAME runtime.reactor COMMAND nylon-thread-tests --reactor-timers)
      target_link_options(nylon-thread-tests PRIVATE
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
    add_test(NAME runtime.thread COMMAND nylon-thread-tests)
    add_executable(nylon-cleanup-frame-tests
      "${CMAKE_CURRENT_SOURCE_DIR}/compiler/backend/cleanup_frame.cpp")
    target_link_libraries(nylon-cleanup-frame-tests PRIVATE nylon_backend_llvm)
    target_compile_options(nylon-cleanup-frame-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
    add_dependencies(nylon-cleanup-frame-tests nylon_runtime)
    set(NYLON_CLEANUP_TEST_FLAGS "--target=${NYLON_RUNTIME_TARGET}" ${NYLON_LINKER_FLAGS})
    if(NYLON_ENABLE_SANITIZERS)
      list(APPEND NYLON_CLEANUP_TEST_FLAGS -fsanitize=address,undefined
                  -fno-sanitize-recover=all -fno-omit-frame-pointer)
    endif()
    add_test(NAME backend.cleanup-frame
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/compiler/backend/cleanup_frame.py"
                     "$<TARGET_FILE:nylon-cleanup-frame-tests>" "${CMAKE_CXX_COMPILER}"
                     "${PROJECT_SOURCE_DIR}/tests/compiler/backend/cleanup_frame_callbacks.cpp"
                     "$<TARGET_FILE:nylon_runtime>"
                     "${PROJECT_BINARY_DIR}/backend-cleanup-evidence"
                     ${NYLON_CLEANUP_TEST_FLAGS})
    add_executable(nylon-cleanup-program-tests
      "${CMAKE_CURRENT_SOURCE_DIR}/compiler/backend/cleanup_program.cpp")
    target_link_libraries(nylon-cleanup-program-tests PRIVATE nylon_backend_llvm nylon_pipeline)
    target_compile_options(nylon-cleanup-program-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
    add_dependencies(nylon-cleanup-program-tests nylon_runtime)
    add_test(NAME backend.cleanup-program
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/compiler/backend/cleanup_frame.py"
                     --state-file
                     "$<TARGET_FILE:nylon-cleanup-program-tests>" "${CMAKE_CXX_COMPILER}"
                     "${PROJECT_SOURCE_DIR}/tests/compiler/backend/cleanup_program_callbacks.cpp"
                     "$<TARGET_FILE:nylon_runtime>"
                     "${PROJECT_BINARY_DIR}/backend-cleanup-program-evidence"
                     ${NYLON_CLEANUP_TEST_FLAGS})
    add_executable(nylon-cleanup-source-tests
      "${CMAKE_CURRENT_SOURCE_DIR}/compiler/backend/cleanup_source.cpp")
    target_link_libraries(nylon-cleanup-source-tests PRIVATE nylon_backend_llvm nylon_pipeline)
    target_compile_options(nylon-cleanup-source-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
    add_dependencies(nylon-cleanup-source-tests nylon_runtime)
    add_test(NAME backend.cleanup-source
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/compiler/backend/cleanup_frame.py"
                     --source-trace
                     "$<TARGET_FILE:nylon-cleanup-source-tests>" "${CMAKE_CXX_COMPILER}"
                     "${PROJECT_SOURCE_DIR}/tests/compiler/backend/cleanup_source_callbacks.cpp"
                     "$<TARGET_FILE:nylon_runtime>"
                     "${PROJECT_BINARY_DIR}/backend-cleanup-source-evidence"
                     ${NYLON_CLEANUP_TEST_FLAGS})
    if(NYLON_ENABLE_SANITIZERS)
      set_tests_properties(backend.cleanup-frame backend.cleanup-program backend.cleanup-source
        PROPERTIES ENVIRONMENT
        "ASAN_OPTIONS=halt_on_error=1:abort_on_error=0:exitcode=99;UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1:exitcode=99")
    endif()
    add_library(nylon_machine_callbacks STATIC
                "${CMAKE_CURRENT_SOURCE_DIR}/compiler/backend/machine_callbacks.c"
                "${CMAKE_CURRENT_SOURCE_DIR}/compiler/backend/machine_unwind.cpp")
    set_target_properties(nylon_machine_callbacks PROPERTIES C_STANDARD 11
                          C_STANDARD_REQUIRED YES C_EXTENSIONS NO)
    target_compile_options(nylon_machine_callbacks PRIVATE -Wall -Wextra -Wpedantic -Werror)
    set(NYLON_MACHINE_TEST_FLAGS "")
    if(APPLE)
      list(APPEND NYLON_MACHINE_TEST_FLAGS "--sysroot=${CMAKE_OSX_SYSROOT}")
    elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
      list(APPEND NYLON_MACHINE_TEST_FLAGS "--link-arg=-fuse-ld=lld")
    endif()
    if(NYLON_ENABLE_SANITIZERS)
      list(APPEND NYLON_MACHINE_TEST_FLAGS --sanitizers)
    endif()
    nylon_add_sharded_test(backend.machine-interop tests/compiler/backend/machine.py
                     "$<TARGET_FILE:nylon>" "${CMAKE_CXX_COMPILER}"
                     "$<TARGET_FILE:nylon_runtime>" "$<TARGET_FILE:nylon_machine_callbacks>"
                     "${PROJECT_BINARY_DIR}/machine-evidence" ${NYLON_MACHINE_TEST_FLAGS})
    add_test(NAME backend.machine-memory-model
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/compiler/backend/memory.py"
                     "$<TARGET_FILE:nylon>" "${CMAKE_CXX_COMPILER}"
                     "${PROJECT_BINARY_DIR}/memory-model-evidence"
                     ${NYLON_MACHINE_TEST_FLAGS})
    if(NYLON_ENABLE_SANITIZERS)
      set_tests_properties(backend.machine-memory-model PROPERTIES ENVIRONMENT
        "ASAN_OPTIONS=halt_on_error=1:abort_on_error=0:exitcode=99;UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1:exitcode=99")
    endif()
  endif()
  add_executable(nylon-object-smoke
    "${CMAKE_CURRENT_SOURCE_DIR}/compiler/backend/object_smoke.cpp")
  target_link_libraries(nylon-object-smoke PRIVATE nylon_backend_llvm)
  target_compile_options(nylon-object-smoke PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME foundation.cli
           COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/harness/foundation.py"
                   cli "$<TARGET_FILE:nylon>")
  add_test(NAME foundation.object-link-run
           COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/harness/foundation.py"
                   object "$<TARGET_FILE:nylon-object-smoke>" "${CMAKE_C_COMPILER}"
                   ${NYLON_LINKER_FLAGS})
  add_test(NAME foundation.backend-errors
           COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/harness/foundation.py"
                   errors "$<TARGET_FILE:nylon-object-smoke>")
  add_executable(nylon-ir-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/compiler/ir/verify.cpp")
  target_link_libraries(nylon-ir-tests PRIVATE nylon_ir nylon_analysis nylon_pipeline)
  target_compile_options(nylon-ir-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.boundaries COMMAND nylon-ir-tests)
  add_executable(nylon-consteval-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/compiler/consteval/target_width.cpp")
  target_link_libraries(nylon-consteval-tests PRIVATE nylon_pipeline)
  target_compile_options(nylon-consteval-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.consteval-target COMMAND nylon-consteval-tests)
  add_executable(nylon-macro-library-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/compiler/expansion/macro_library.cpp")
  target_link_libraries(nylon-macro-library-tests PRIVATE nylon_expansion)
  target_compile_options(nylon-macro-library-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.macro-library COMMAND nylon-macro-library-tests)
  add_executable(nylon-module-tests
    "${CMAKE_CURRENT_SOURCE_DIR}/compiler/modules.cpp")
  target_link_libraries(nylon-module-tests PRIVATE nylon_pipeline nylon_resolution)
  target_compile_options(nylon-module-tests PRIVATE -Wall -Wextra -Wpedantic -Werror)
  add_test(NAME compiler.modules-memory COMMAND nylon-module-tests)
  add_test(NAME compiler.modules-source
           COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/harness/modules.py"
                   "$<TARGET_FILE:nylon>" "${PROJECT_BINARY_DIR}/module-evidence")
  nylon_add_sharded_test(packages.resolution tests/harness/packages.py
                   "$<TARGET_FILE:nylon>" "${PROJECT_BINARY_DIR}/packages-evidence"
                   "${PROJECT_SOURCE_DIR}/tests/packages")
  if(NYLON_ENABLE_SANITIZERS)
    get_property(NYLON_PACKAGE_TESTS DIRECTORY PROPERTY TESTS)
    list(FILTER NYLON_PACKAGE_TESTS INCLUDE REGEX "^packages\\.resolution\\.")
    set_property(TEST ${NYLON_PACKAGE_TESTS} APPEND PROPERTY ENVIRONMENT
                 "NYLON_CONSUMER_LINK_FLAGS=-fsanitize=address,undefined")
  endif()
  nylon_add_sharded_test(library.alloc tests/harness/alloc.py
                   "$<TARGET_FILE:nylon>" "${PROJECT_BINARY_DIR}/alloc-evidence"
                   "${PROJECT_SOURCE_DIR}/tests/library/alloc")
  nylon_add_sharded_test(library.std tests/harness/std.py
                   "$<TARGET_FILE:nylon>" "${PROJECT_BINARY_DIR}/std-evidence"
                   "${PROJECT_SOURCE_DIR}/tests/library/std")
  nylon_add_sharded_test(library.core tests/harness/modules.py
                   "$<TARGET_FILE:nylon>" "${PROJECT_BINARY_DIR}/library-evidence" library)
  foreach(kind run fail)
    nylon_add_sharded_test(source.${kind} tests/harness/source.py
                     ${kind} "$<TARGET_FILE:nylon>" "${PROJECT_BINARY_DIR}/source-evidence")
  endforeach()
  foreach(mode syntax fast-math broken-pipe sanitizers)
    add_test(NAME probe.${mode}
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/harness/probes.py"
                     "${mode}" "$<TARGET_FILE:nylon>" "${PROJECT_BINARY_DIR}/probe-evidence")
  endforeach()
  add_test(NAME tooling.contracts
           COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tools/test_tooling.py"
                   "$<TARGET_FILE:nylon>" "${PROJECT_BINARY_DIR}/tooling-evidence")
  if(NYLON_ENABLE_SANITIZERS)
    add_test(NAME foundation.sanitizers
             COMMAND Python3::Interpreter "${PROJECT_SOURCE_DIR}/tests/harness/foundation.py"
                     sanitizers "$<TARGET_FILE:nylon>" "${CMAKE_CXX_COMPILER}"
                     ${NYLON_LINKER_FLAGS})
  endif()
  # Checked-library interfaces and library objects are keyed by every compiler
  # flag the suites pass, and parallel cold workers each rebuild them (~26 s
  # for core alone). One build per key before the shards start leaves them warm.
  function(nylon_add_cache_prime fixture config library)
    add_test(NAME cache.prime.${config}.${library}
             COMMAND nylon build "${PROJECT_SOURCE_DIR}/tests/harness/cache_prime/${library}.ny"
                     -o "${PROJECT_BINARY_DIR}/cache-prime-${config}-${library}"
                     --standalone ${ARGN})
    set_tests_properties(cache.prime.${config}.${library} PROPERTIES
                         FIXTURES_SETUP ${fixture} PROCESSORS 1)
  endfunction()
  foreach(profile debug release)
    foreach(library core alloc std)
      nylon_add_cache_prime(nylon-cache-${library} ${profile} ${library} --profile ${profile})
    endforeach()
  endforeach()
  # Flag sets of the source cases that differ from the plain profiles; release
  # already defaults to overflow checks off and debug to on.
  nylon_add_cache_prime(nylon-cache-variants debug-overflow-off core
                         --profile debug --overflow-checks off)
  nylon_add_cache_prime(nylon-cache-variants release-overflow-on core
                         --profile release --overflow-checks on)
  nylon_add_cache_prime(nylon-cache-variants debug-address core
                         --profile debug --sanitize address)
  nylon_add_cache_prime(nylon-cache-variants release-address core
                         --profile release --sanitize address)
  # Test builds never use the user's build cache.
  get_property(NYLON_TESTS DIRECTORY PROPERTY TESTS)
  foreach(library core alloc std)
    set(primed ${NYLON_TESTS})
    list(FILTER primed INCLUDE REGEX "^library\\.${library}\\.")
    set_property(TEST ${primed} APPEND PROPERTY FIXTURES_REQUIRED nylon-cache-${library})
  endforeach()
  set(primed ${NYLON_TESTS})
  list(FILTER primed INCLUDE REGEX "^(source\\.|probe\\.|compiler\\.modules-source$)")
  set_property(TEST ${primed} APPEND PROPERTY FIXTURES_REQUIRED
               nylon-cache-core nylon-cache-alloc nylon-cache-std)
  set(primed ${NYLON_TESTS})
  list(FILTER primed INCLUDE REGEX "^source\\.run\\.")
  set_property(TEST ${primed} APPEND PROPERTY FIXTURES_REQUIRED nylon-cache-variants)
  set_property(TEST ${NYLON_TESTS} APPEND PROPERTY ENVIRONMENT
               "NYLON_CACHE_DIR=${PROJECT_BINARY_DIR}/test-cache")
  set_property(TEST ${NYLON_TESTS} PROPERTY WORKING_DIRECTORY "${PROJECT_BINARY_DIR}")
endif()
