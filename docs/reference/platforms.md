# Targets, assembly and linking

The target determines data layout, pointer width, calling conventions, object format and available instructions. The host runs the compiler, [build scripts](build.md) and host tools. A host computation cannot substitute its own pointer size for the target’s `usize`.

## Target identities

The platform contract defines these reference profiles. A target triple identifies an ABI. Building for it also requires compatible runtime libraries, linker and system dependencies.

| Triple | Calling environment | Object format |
| --- | --- | --- |
| `x86_64-unknown-linux-gnu` | System V x86-64 | ELF |
| `aarch64-unknown-linux-gnu` | AAPCS64 | ELF |
| `x86_64-pc-windows-msvc` | Windows x64 | PE/COFF |
| `aarch64-apple-darwin` | Apple ARM64 | Mach-O |
| `aarch64-linux-android` | Android ARM64 | ELF |
| `wasm32-wasip1` | WASI Preview 1 | WebAssembly |

A reference profile does not imply an installed toolchain or working backend. See [installation](../book/installation.md) for the documented host setup.

## Inline assembly

An `asm!` invocation specifies templates, operands, clobbers and options. Register classes, explicit register names and template modifiers depend on the target.

| Operand | Contract |
| --- | --- |
| `in` | Supply an input |
| `out` | Produce an output that may overwrite a register early |
| `lateout` | Write after inputs have been consumed |
| `inout`, `inlateout` | Combine an input and an output |
| `const`, `sym` | Substitute a constant or symbol |

Input values are read before execution. Output destinations are evaluated once and become initialized on normal completion. `_` discards an output. Register conflicts, reserved registers and class/type mismatches are errors. Options such as `nomem` and `preserves_flags` are promises about the actual instructions.

## Linking

`@link("m")` requests a native library. `extern "C"` specifies the ABI. A successful link can still pair incompatible declarations. Resolve a missing symbol by checking its exported spelling, target architecture and linked libraries. Check [representation](memory.md) and [foreign signatures](ffi.md) separately.

## Related material

[platform contracts](../../spec/platform-contracts.md) · [specification annex](../../spec/specification-annex.md) · [advanced contracts](../../spec/advanced-contracts.md) · [`compiler/backend-llvm`](../../compiler/backend-llvm)

[Language reference](README.md)
