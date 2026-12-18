# Unsafe operations, foreign calls and ABI

An `unsafe` block identifies operations whose preconditions the caller must establish. It does not turn off type checking, definite initialization or the [memory rules](memory.md). An unsafe function exposes obligations to its callers. A safe wrapper must discharge them for every input its own contract allows.

## Foreign declarations

```nylon
extern "C" {
    unsafe fn abs(value: i32): i32;
}

fn magnitude(value: i32): i32? {
    if value == -2147483647 - 1 { return none }
    present(unsafe { abs(value) })
}
```

This declaration assumes a target where C `int` corresponds to `i32` and a linked C library provides `abs`. The minimum signed value has no positive counterpart in `i32`. The wrapper excludes it before the foreign call.

An `extern "C"` block declares external functions or statics. An `extern "C" fn` definition supplies a foreign-callable function. Calling convention, symbol identity, representation and call safety are separate properties. A matching symbol name cannot establish the correctness of a signature.

## Crossing the boundary

| Contract | Required agreement |
| --- | --- |
| Scalars and records | Width, signedness, layout, alignment and argument classification |
| Buffers | Byte or element count, readable extent, write permissions and lifetime |
| Ownership | Who may retain, release or reallocate the storage and with which allocator |
| Callbacks | Calling convention, thread of execution and final possible invocation |
| Failure | Error representation and compatible unwind policy |

A foreign function retaining a pointer after return needs storage valid beyond that return. A temporary borrow for the call alone is insufficient. Do not allow unwinding across a boundary whose ABI cannot carry it.

## Variadic calls

A foreign variadic signature requires a compatible C ABI and at least one named fixed parameter. It ends in `...`. Extra arguments follow the target’s C default promotions. The callee must interpret the promoted types in the supplied order. A native aggregate or managed owner needs an explicitly compatible representation before it can cross that boundary. See [target profiles](platforms.md).

## Related material

[language grammar](../../spec/language-grammar.md) · [memory and concurrency](../../spec/memory-and-concurrency.md) · [platform contracts](../../spec/platform-contracts.md) · [`library/core/ffi.ny`](../../library/core/ffi.ny)

## In the book

- [Calling foreign functions](../book/ffi.md)

[Language reference](README.md)
