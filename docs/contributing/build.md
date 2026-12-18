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
backend diagnostic; it does not replace an existing output.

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
