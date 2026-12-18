# Build and test the compiler

## Building the compiler

Use an [installed nylon toolchain](../book/installation.md) that can build the revision you checked out. Run the commands below from the repository root on Linux x86-64. The [driver package](../../compiler/driver/nylon.pkg) brings in the compiler packages through its dependencies.

Check the compiler version and locate Clang, the LLVM assembler and the LLVM linker before building. The toolchain must include the runtime archive for the target.

```sh
nylon --version
command -v clang
command -v llvm-as
command -v ld.lld
```

Keep the output separate from the installed toolchain. The following command uses the checked-in library sources and the driver’s locked dependencies.

```sh
mkdir -p build/compiler
nylon build compiler/driver --frozen --standalone \
    --target x86_64-unknown-linux-gnu --profile debug \
    --library-dir "$PWD/library" --cc "$(command -v clang)" \
    -o build/compiler/nylon
```

The driver resolves `llvm-as` separately from `--cc`: it must be on `PATH` for
hosted LLVM IR, object, package and library/executable emission. It checks generated
IR with `llvm-as --disable-output` before publishing an artifact or invoking the
selected compiler. `--emit ir` instead publishes native IR and does not require
`llvm-as`, `--cc` or the runtime archive. A missing or failing verifier is a
backend diagnostic; it does not replace an existing output. Cached executable
and object builds pin the verifier's resolved path and SHA-256 contents. Cached
executables also pin the selected runtime archive's path and SHA-256 contents;
object builds do not depend on that archive. Linked artifacts check the archive
is a regular file and report its path on a missing or invalid dependency. The
driver verifies generated LLVM before invoking Clang; that is separate from
numeric runtime behavior.

Hosted x86-64 numeric panics use `SIGABRT`, not a normal exit status. Checked
overflow panics; division and remainder by zero, and signed minimum divided by
`-1` (including remainder), panic in either overflow mode. Native build/run
supports `--sanitize undefined`: emitted LLVM calls Clang's UBSan handlers for
integer division/remainder by zero and signed minimum divided by `-1`, and for
checked shift counts outside the operand width. The diagnostic is emitted before
the existing numeric panic; it does not turn a panic into a success. Wrapping
arithmetic remains wrapping with `--overflow-checks off`; unchecked shifts
remain masked and are not reported. `--emit llvm` shows the instrumentation;
`--emit ir` remains native IR and does not instrument or require the sanitizer
runtime. Linked executables and shared libraries use Clang's UBSan runtime;
object/static/package artifacts retain the sanitizer references for their final
linker. The C++ compiler/runtime sanitizer checks are separate evidence.

Group 1 gap 24's focused Python fixtures are `build-scalar-llvm`,
`build-native-toolchain-pinning` and `build-native-numeric-runtime`. The
fixtures cover verifier bypass/failures, cache pinning across same-size and
same-timestamp edits, runtime dependency diagnostics and numeric runtime
signals. Run them through the self-host parser fixture runner when available:

```sh
python3 tests/selfhost/probes.py selfhost-parser /path/to/seed /path/to/evidence \
    --seed /path/to/native \
    --filter 'build-(scalar-llvm|native-toolchain-pinning|native-numeric-runtime)'
```

Current-host build scripts can request native libraries with
`nylon:link-lib=NAME`. The driver forwards package and explicit libraries to
linked executables and shared libraries as ordered `-lNAME` arguments, after
the input and runtime; object, static, package and IR emission ignore them.
Names are validated and are never interpreted as shell input. The
`build-native-link-libraries` fixture checks forwarding and that object
emission does not receive the flags.

## Contributor checks

Run the new binary by path so the shell cannot select the installed compiler by mistake.

```sh
build/compiler/nylon --version
build/compiler/nylon check tests/source/run/ownership/borrow-copy-snapshot.ny
```

For a behavioral change, [run a regression case](regressions.md). For changes that affect how the compiler builds itself, [compare successive builds](../internals/stages.md).

### Source and library tests

Use Python 3 from the repository root. Replace `REGEX` with a pattern matching the case name. Use a separate output directory for each run.

```sh
python3 tests/harness/source.py run build/compiler/nylon build/cases/run -j 2 --filter REGEX
python3 tests/harness/source.py fail build/compiler/nylon build/cases/fail -j 2 --filter REGEX
```

Library runners also accept `-j N` and `--filter REGEX` (source stems):

```sh
python3 tests/harness/alloc.py build/compiler/nylon build/cases/alloc tests/library/alloc -j 4 --filter REGEX
python3 tests/harness/std.py build/compiler/nylon build/cases/std tests/library/std debug -j 4 --filter REGEX
python3 tests/harness/modules.py build/compiler/nylon build/cases/modules library -j 4 --filter REGEX
```

[Validation by change](code-quality.md#7-required-validation-by-change) · [Contributor resources](README.md)
