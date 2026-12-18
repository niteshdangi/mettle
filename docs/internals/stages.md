# Which compiler built this binary?

The seed compiler is built from [C++ sources](../../bootstrap). It breaks the circular dependency that would otherwise require an existing nylon compiler to build the first nylon compiler. The [native driver](../../compiler/driver) and its dependencies are nylon packages. The implementation compiling a package and the implementation inside the resulting binary can differ.

## Follow one revision through the stages

The [self-hosting runner](../../tools/selfhost.py) uses these paths below `build/linux-x86_64/selfhost/` by default.

| Step | Compiler that runs | Input package | Output |
| --- | --- | --- | --- |
| Stage 1 | C++ seed | `compiler/driver` | `stage1/nylon` |
| Stage 2 | Stage 1 | `compiler/driver` | `stage2/nylon` |
| Stage 3 | Stage 2 | `compiler/driver` | `stage3/nylon` |

All three outputs contain the native implementation. If a diagnostic appears **while building Stage 2**, the process that emitted it was Stage 1. If a diagnostic appears **when running Stage 2**, inspect the Stage 2 executable and its inputs. Those are different reproductions.

The runner expects the seed runtime archive beside the seed executable. It selects pinned LLVM tools and passes the checkout’s library path, frozen package resolution, a debug profile and the Linux x86-64 target to each stage build. An existing executable under a stage directory may come from an older revision. Keep the revision and build command with any comparison.

## What a comparison establishes

| Observation | Evidence | Still unknown |
| --- | --- | --- |
| Stage 1 builds | The seed could compile the driver and its dependencies | Whether the result can compile the same sources |
| A parser parity case agrees | Both implementations agree on that input under the comparison | Whether lowering or execution agrees |
| Stage 2 builds | The first native executable can produce another compiler | Whether repeated builds stabilize |
| Stage 2 and Stage 3 match byte for byte | One further compilation preserves this artifact under these inputs | Whether the compiler implements every language rule correctly |

A byte mismatch can come from nondeterministic output as well as a translation bug. Compare source revision, locks, target, runtime, compiler paths and toolchain before interpreting the first differing byte. Preserve both binaries if a difference needs investigation.

## Narrow a disagreement

Start with the first failing stage. If an input is rejected, compare the phase, location and diagnostic with the seed on the same file. If both compilers accept the file, compare the smallest observable result that differs. An incorrect return value makes a better regression case than the entire compiler failing to rebuild itself.

For example, a compiler that silently reorders arguments could build successfully and still miscompile a call that reads and then changes an integer. The [snapshot case](../../tests/source/run/ownership/borrow-copy-snapshot.ny) isolates that behavior in one function call. See [regression cases](../contributing/regressions.md) for running a single case.

[Stage commands](../contributing/build.md#building-the-nylon-compiler-with-nylon) · [Native compilation](../contributing/native-compiler.md#native-compilation) · [Compiler internals](README.md)
