# Which compiler built this binary?

Record the compiler path, version, source revision, target and build options for each invocation. Two binaries called `nylon` can produce different results if they were built from different sources or with different toolchains.

## Compare successive builds

Start with the [compiler build](../contributing/build.md#building-the-compiler). Keep the same checkout, runtime, library sources, linker, target and profile throughout. Each stage uses the preceding executable to compile the same driver package.

| Stage | Compiler invoked | Output |
| --- | --- | --- |
| 1 | Installed nylon | `build/compiler/nylon` |
| 2 | `build/compiler/nylon` | `build/compiler/second` |
| 3 | `build/compiler/second` | `build/compiler/third` |

Repeat the build command for each row, changing the executable and the path after `-o`. Verify that each invocation can find the matching runtime. Stop on the first failure. A diagnostic during the second build comes from the first executable.

```sh
cmp build/compiler/second build/compiler/third
```

A zero exit status means the last two binaries are byte-identical. If they differ, compare embedded paths, tool versions and input hashes before investigating code generation. Identical artifacts can still share a bug, so run the relevant behavior tests independently.

## Narrow a disagreement

Start with the first failing stage. If an input is rejected, compare the phase, location and diagnostic with the preceding compiler on the same file. If both compilers accept the file, compare the smallest observable result that differs. An incorrect return value makes a better regression case than the entire compiler failing to rebuild itself.

For example, a compiler that silently reorders arguments could build successfully and still miscompile a call that reads and then changes an integer. The [snapshot case](../../tests/source/run/ownership/borrow-copy-snapshot.ny) isolates that behavior in one function call. See [regression cases](../contributing/regressions.md) for running a single case.

[Stage commands](../contributing/build.md#building-the-compiler) · [Native compilation](../contributing/native-compiler.md#native-compilation) · [Compiler internals](README.md)
