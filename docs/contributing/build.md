# Build and test the compiler

Run these commands from the repository root on Linux x86-64. For Ubuntu setup, see [Installation](../book/installation.md).

## Building the compiler

Requires Python 3.9+, curl and the pinned toolchain. Ubuntu needs
`build-essential`, `zlib1g-dev`, `libzstd-dev` and `libxml2-dev`. The pinned
Linux linker also needs the `libxml2.so.2` runtime, which newer distributions
may ship separately. Under WSL2, keep the checkout in the Linux filesystem
rather than `/mnt/c` or `/mnt/d`.

```sh
python3 tools/bootstrap.py
python3 tools/build.py --configuration Debug
python3 tools/build.py --configuration Release
```

Bootstrap installs checksum-pinned tools in ignored `.tools/`; it refuses to
overwrite unknown installations. `build.py` builds, runs CTest and compares a
second clean build in the same environment. Commands, hashes and results are
recorded in `build/<platform>/<configuration>/foundation-evidence.json`.
Use a fresh build directory when the compiler version changes.

### Incremental Linux builds

After bootstrap, configure a Release build once. Repeat only the last command after editing source files.

```sh
P=$PWD/.tools/linux-x86_64
$P/cmake/bin/cmake -S . -B build/linux-x86_64/Release -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=$P/llvm/bin/clang \
  -DCMAKE_CXX_COMPILER=$P/llvm/bin/clang++ -DCMAKE_MAKE_PROGRAM=$P/ninja/ninja \
  -DLLVM_DIR=$P/llvm/lib/cmake/llvm -DBUILD_TESTING=ON
$P/cmake/bin/cmake --build build/linux-x86_64/Release
```

The pinned Linux LLVM archives use ThinLTO; subsequent links reuse
`build/linux-x86_64/llvm-thinlto-cache/`. macOS builds additionally require
the Command Line Tools SDK and zstd development library.

### Building the nylon compiler with nylon

On Linux x86-64, build the C++ seed first, then select a stage or parity suite:

```sh
python3 tools/selfhost.py stage1
python3 tools/selfhost.py parity lexer
python3 tools/selfhost.py parity parser --filter '^check-scalar-test-attribute$'
python3 tools/selfhost.py stage2
python3 tools/selfhost.py stage3
```

Stage 1 builds `compiler/driver` with the C++ seed. Stage 2 rebuilds it with the
existing Stage 1 binary. Stage 3 rebuilds it with Stage 2 and fails unless the two
binaries are byte-identical. All three use frozen package locks and the pinned LLVM tools;
none runs as part of the default CMake build. Select a different seed with
`--seed PATH` (the runtime archive must be beside it) and use `--output DIR` before
the subcommand to override `build/linux-x86_64/selfhost`. Lexer and parser
parity use Stage 1. Unicode parity builds its own conformance executable and
takes `--ucd-dir DIR` with Unicode 16.0.0 inputs.

## Contributor checks

Run commands from the repository root. Replace `BUILD` with the compiler build directory, `OUTDIR` with a writable results directory and `REGEX` with a case filter.

### Source and library tests

```sh
python3 tests/harness/source.py run BUILD/nylon OUTDIR -j 2 --filter REGEX
python3 tests/harness/source.py fail BUILD/nylon OUTDIR -j 2 --filter REGEX
```

Library runners also accept `-j N` and `--filter REGEX` (source stems):

```sh
python3 tests/harness/alloc.py BUILD/nylon OUTDIR tests/library/alloc -j 4 --filter REGEX
python3 tests/harness/std.py BUILD/nylon OUTDIR tests/library/std debug -j 4 --filter REGEX
python3 tests/harness/modules.py BUILD/nylon OUTDIR library -j 4 --filter REGEX
```

Alloc/std run both profiles unless selected explicitly. Machine/ABI cases and
profiles also run independently (`tests/compiler/backend/machine.py -j N`). Package cases
use separate worker processes, fixture copies and private caches
(`tests/harness/packages.py COMPILER OUTDIR tests/packages [REGEX] -j N`); cold-cache and
eviction checks still run unchanged within each case. Without a filter, core
also runs its supplemental module/panic cases once.

CTest splits these suites into single-worker shards, rather than reserving all
cores for an entire suite. `NYLON_TEST_SHARDS` (default twice the logical CPU
count) controls granularity, not concurrency; it replaces the previous
`NYLON_LIBRARY_TEST_JOBS` and `NYLON_SOURCE_TEST_JOBS` settings. Use `ctest -j N`
for the global CPU/memory budget. `tools/build.py --test-jobs N` passes the same
budget (default at most four); lower it for memory-heavy or sanitized compilers.
`NYLON_TEST_CACHE_LIMIT_KIB` sets the shared suite cache budget (default 8388608,
8 GiB). Package workers do not receive this
override, so cold-cache and eviction tests retain their existing budgets.
Standalone runners retain `-j N` and accept zero-based `--shard-index I
--shard-count N`. Each shard writes separate artifacts and evidence.

Running the suite quickly: checked-library interfaces and library objects are cache
entries keyed by every flag the harnesses pass (profile, overflow checks,
sanitizers, target, library path), and a cold build of `core` alone takes ~26 s,
more for `alloc` and `std`. Concurrent cold shards each rebuild them, so the
`cache.prime.*` fixture tests build `tests/harness/cache_prime/{core,alloc,std}.ny` once per
configuration the source and library shards use before those shards start. CTest adds
them for any selected dependent test (`ctest -j 3 -R '^library\.std\.'` primes only
`std`); `-FA nylon-cache` skips them. A source case whose `flags` change the
checked-library key needs a matching `nylon_add_cache_prime` line in
`tests/CMakeLists.txt`. Package shards assert cold caches and keep private ones. Keep the
build directory between runs: `test-cache`, `durations.json` and CTest's cost data
all make later runs faster. For one case or file, run the standalone runner with
`--filter REGEX` (or `ctest -R '^source\.run\.3$'` for one shard) instead of a suite.

Runners retain `durations.json` beside their evidence and submit previously
long-running work first; source runners can also seed estimates from existing
per-command evidence. Timing history affects order only, never selection or
pass/fail checks. CTest additionally reuses its own recorded test costs. Keep
the evidence directories between runs to retain these estimates.

For cross-target Linux execution from an ARM Mac, the optional runner needs
Lima, QEMU and Lima's x86-64 guest agents:

```sh
python3 tools/bootstrap.py --platform linux-x86_64
export LIMA_HOME="$PWD/.tools/lima"
limactl --tty=false start --name=nylon-linux-x64 --mount-only="$PWD:w" \
  --timeout=10m infra/environments/linux-vm.yaml
python3 tools/test_linux_target.py --source --libraries
limactl --tty=false stop nylon-linux-x64
```

This checks target execution under emulation, not Linux-host qualification or
performance. Stop the VM after dependent work.

[Contributing](README.md)
