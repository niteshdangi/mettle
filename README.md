# nylon

An independent systems language implemented in C++20 with LLVM. V1 targets the
selected native language and library capabilities with simpler source structure, runtime parity,
faster compilation and less build-cache storage. These are acceptance goals;
runtime parity and release-platform qualification are not established.

The compiler builds nylon programs with ownership checking, generics,
interfaces, machine/FFI facilities, native `core`/`alloc`/`std` libraries,
packages, macros, async and developer tools.
The gated compiler host and target are Linux x86-64
(native or WSL2); historical macOS evidence does not qualify that host.

`bootstrap/` contains the C++ seed/reference compiler; `compiler/` contains the
nylon implementation in progress. Packages use optional `nylon.pkg`
configuration and a generated `nylon.lock`. Executables start in `src/main.ny`.
Library packages declare `kind: "library"` and expose their API from `src/lib.ny`.
Build outputs default to `build/nylon/bin/`. See the
[package format](spec/tooling-and-packages.md#1-manifest-and-identity).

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

For an incremental Linux build:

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
neither runs as part of the default CMake build. Select a different seed with
`--seed PATH` (the runtime archive must be beside it) and use `--output DIR` before
the subcommand to override `build/linux-x86_64/selfhost`. Lexer and parser
parity use Stage 1. Unicode parity builds its own conformance executable and
takes `--ucd-dir DIR` with Unicode 16.0.0 inputs. These are development checks,
not release qualification.

## Using the compiler

```sh
build/linux-x86_64/Release/nylon check tests/conformance/core/control-flow.ny
build/linux-x86_64/Release/nylon build tests/conformance/core/control-flow.ny -o build/count
./build/count
build/linux-x86_64/Release/nylon build tests/packages/path-dependency/app \
  -o build/app --locked
```

Hosted entry functions return `i32`, explicitly or by body inference.
`--profile debug` checks ordinary integer overflow; `release` wraps it and
optimizes output. Division/remainder failure checks stay enabled in both.
`--overflow-checks on|off` overrides ordinary overflow policy.
`--emit object|llvm|ir` selects non-executable output; executables require the
compiler's runtime target. `--library-dir DIR` selects native library sources.
See [commands and packages](spec/tooling-and-packages.md) for other operations.

## Contributor checks

Read [CONTRIBUTING.md](CONTRIBUTING.md), the
[quality standard](docs/contributing/code-quality.md) and
[compiler architecture](docs/contributing/compiler-architecture.md).
Use focused fixtures for the affected behavior. Source cases use the existing runner:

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

## Selected source syntax

```text
fn double(value: i32): i32 { value * 2 }
fn inferred_double(value: i32) { value * 2 }
fn completed(): Unit { () }
```

Result inference uses the body, not callers. Callable types and bodyless
declarations require explicit results. `Unit` has value `()`; `Never` has no
values. Use `let _ = expression` for intentional discards.

## Documentation

Start with [the nylon Book](docs/book/README.md), browse [standalone examples](docs/examples/README.md)
or follow a [practical guide](docs/guides/README.md). For specific rules and operations, see
the [Language Reference](docs/reference/README.md) and [Library API](docs/api/README.md).

### Specifications and implementation

- [Architecture](docs/contributing/compiler-architecture.md) and [decisions](spec/decisions.md)
- [Semantic rules](spec/semantic-rules.md)
- [Grammar](spec/language-grammar.md)
- [Advanced contracts](spec/advanced-contracts.md), [annex](spec/specification-annex.md)
  and [memory model](spec/memory-and-concurrency.md)
- [Library/ABI](spec/library/library-and-abi.md) and [native surface](spec/library/library-surface.md)
- [Packages/tools](spec/tooling-and-packages.md) and [VS Code support](editors/vscode/README.md)
- [Platforms and profiles](spec/platform-contracts.md)
  and [toolchain pins](infra/toolchain/pins.json)
- [Core example expectations](tests/conformance/core/expectations.json)
  and [extended expectations](tests/conformance/language/expectations.json). Rejection cases
  not yet covered by the executable source suite live in `tests/conformance/`.

V1 uses C++/LLVM; V1.1 is substantively self-hosted with LLVM; V1.2 uses an
independent production backend. Development subsets are not reduced V1 releases.
No project publication license has been selected; dependency licenses remain
separate.
