# Calling foreign functions

A foreign declaration tells nylon how to call a function supplied by another library. The following example uses the C function `abs` on Linux x86-64.

```nylon
@link("m")
extern "C" { unsafe fn abs(value: i32): i32; }
fn main() { if unsafe { abs(-42) } == 42 { 0 } else { 1 } }
```

[Source](../../tests/source/run/machine/machine-static-explicit-library-linkage.ny)

The `extern "C"` block selects the C calling convention. On this platform a C `int` corresponds to `i32`. The declaration gives the parameter and result types. The `@link("m")` attribute requests the math library at link time. On Linux, `abs` itself is available from libc.

## What the caller promises

The linked symbol must really have the declared signature. A linker can find a name without verifying the types used by the caller. A wrong signature can make a call unsafe even when the program links successfully.

There’s also a restriction on the argument. The absolute value of −42 fits in an `i32`. The absolute value of the smallest signed 32-bit integer is 2,147,483,648, which exceeds the maximum signed result. Passing that minimum to C’s `abs` would have undefined behavior.

## Give callers a safe boundary

Add this function below the foreign declaration. It checks the one exceptional input before making the call.

```nylon
fn magnitude(value: i32): i32? {
    if value == -2147483647 - 1 { return none }
    present(unsafe { abs(value) })
}
```

A caller can now match the optional result using the same pattern as the [room lookup](optionals.md). The caller deals with a missing answer. The small wrapper carries the responsibility for the C signature and its input restriction.

Keep the original `main`, append these tests and run `nylon test magnitude.ny` if you saved the file as `magnitude.ny`.

```nylon
@test
fn ordinary_negative(): Unit {
    let result = magnitude(-42)
    match take result {
        present(n) => { assert(n == 42, "wrong magnitude") },
        none => { panic("expected a magnitude") }
    }
}

@test
fn outside_result_range(): Unit {
    let result = magnitude(-2147483647 - 1)
    match take result {
        present(_) => { panic("magnitude cannot fit") },
        none => {}
    }
}
```

The second test exercises the guard without calling C on an invalid argument. Keep that check inside the wrapper so every caller gets the same protection.

Reference · [Unsafe operations, foreign calls and ABI](../reference/ffi.md)

---

[← Unsafe code and raw pointers](unsafe.md) · [Contents](README.md)
