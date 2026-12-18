# Scalar LLVM backend

`emit_ir(verified, checks, paths, sites, sanitize = false)` returns a complete textual LLVM module for a
`VerifiedProgram` with an entry point. Function IDs are local to the artifact;
the only exported symbol is hosted `main`. Calls preserve instruction order,
use `i8`, `i16`, `i32`, `i64`, `i128`, and `i1` for scalar values, and erase `Unit` operands without erasing
the calls that produced them. Non-`Unit` block parameters become phi nodes;
guarded predecessors enter those phis from their final continuation. Ordered
comparisons are signed for `i8`, `i16`, `i32`, `i64`, `i128`, and `isize`, unsigned for `u8`, `u16`, `u32`, `u64`, `u128`, `usize` and
`bool`, and treat `Unit` as equal to itself. Explicit integer casts truncate or
extend according to the source width and signedness; equal-width casts preserve bits.
`caller_spans` identifies the positions the driver must resolve against original
sources for caller tracking. The emitted private location records have static
lifetime and are passed only to tracked functions.
`EmitError` preserves the failing source span when available. `emit_error_location`
returns `Span?`; `emit_error_span` returns `Span.no_source()` for an explicitly
source-less failure, and `emit_error_message` exposes the reason. The backend
reports located failures without publishing partially emitted IR; no-throw
formatting helpers remain internal and rely on validation at the emission boundary.

`target_triple()` and `target_named(name)` select the hosted target. The emitted
module records its LLVM target triple. The type package owns pointer width,
alignment, variadic ABI and exception personality; the backend and driver
consume these facts. Only the hosted Linux x86-64 target is currently accepted;
this plumbing does not establish a second target's conformance.
Fieldless C and integer-representation enums use their scalar tag for foreign
ABI emission; native variant storage is unchanged.

With `OverflowChecks.Off`, add, subtract, multiply and signed negation wrap at the operand width.
With `OverflowChecks.On`, signed and unsigned overflow panics. Division and
remainder panic on zero in either mode, and signed operations also panic on
the operand width's signed minimum divided by `-1` (including remainder).
Hosted Linux x86-64 uses 64-bit `isize` and `usize`.
Checked shifts reject negative or out-of-range counts before conversion to the
operand width; unchecked shifts mask the count. Right shift is arithmetic for
signed integers and logical for unsigned integers.
Hosted object emission compiles verified LLVM IR to an object without invoking
the linker or requiring the runtime archive at emission time.
Artifacts with panic paths require `nylon_rt_panic` and `nylon_rt_main`
from `libnylon_runtime.a` and the target exception runtime.
The Clang driver also links its target compiler support library for any
wide-integer operations LLVM lowers to runtime calls.
Uncaught numeric panics abort (`SIGABRT`).
With `sanitize = true`, integer division/remainder emits Clang UBSan reports before
the existing panic for zero divisors and signed minimum divided by `-1`. Checked
shifts report invalid exponents before the same panic; unchecked shifts stay masked.
`sanitizer_spans(verified, checks)` returns source spans for these operations;
the driver can resolve and append them after caller spans. The emitted module
references compiler-rt handlers but does not change the panic or wrapping policy.

`link_executable(clang, input, output, runtime)` compiles staged textual LLVM IR
and links a hosted Linux x86-64 executable. Pass the pinned Clang path (with
`ld.lld` next to it), staged input and output paths, and `libnylon_runtime.a`.
Linked executables and shared libraries explicitly link the hosted C++ exception
runtime (`-lstdc++`) and libm (`-lm`), including when Clang is invoked as `clang`
rather than `clang++`. Objects and static libraries do not add these link flags.
The linker forwards tool diagnostics. A failed
tool exit or signal returns `LinkError.Failed(ExitStatus)`; path and process
errors (including a missing Clang executable or runtime archive) return
`LinkError.Io(io.Error)`. The caller owns staging and publication.
