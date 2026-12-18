# Calling foreign functions

A foreign declaration tells nylon how to call a function supplied by another library. The following example uses the C function `abs` on Linux x86-64.

```nylon
import std.io

@link("m")
extern "C" { unsafe fn abs(value: i32): i32; }
fn main(): i32 {
    let distance = unsafe { abs(-42) }
    io.print(f"Distance from zero: {distance}\n")
    0
}
```

[Linkage example](../../tests/source/run/machine/machine-static-explicit-library-linkage.ny)

The `extern "C"` block selects the C calling convention. On this platform a C `int` corresponds to `i32`. The declaration gives the parameter and result types. The `@link("m")` attribute requests the math library at link time. On Linux, `abs` itself is available from libc.

## What the caller promises

The linked symbol must really have the declared signature. A linker can find a name without verifying the types used by the caller. A wrong signature can make a call unsafe even when the program links successfully.

There’s also a restriction on the argument. The absolute value of −42 fits in an `i32`. The absolute value of the smallest signed 32-bit integer is 2,147,483,648, which exceeds the maximum signed result. Passing that minimum to C’s `abs` would have undefined behavior.

## Give callers a safe boundary

Add this function below the foreign declaration. It checks the one exceptional input before making the call.

```nylon
import std.io

fn magnitude(value: i32): i32? {
    if value == -2147483647 - 1 { return none }
    present(unsafe { abs(value) })
}
```

A caller can now match the optional result using the same pattern as the [room lookup](optionals.md). The caller deals with a missing answer. The small wrapper carries the responsibility for the C signature and its input restriction.

Replace `let distance = unsafe { abs(-42) }` and the print call in `main` with the following match. This puts the only remaining call to C inside the wrapper.

```nylon
    match take magnitude(-42) {
        present(n) => io.print(f"Distance from zero: {n}\n"),
        none => { io.eprint("Magnitude does not fit.\n"); return 1 }
    }
```

Append these tests and run `nylon test magnitude.ny` if you saved the file as `magnitude.ny`.

```nylon
import std.io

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

## Review a buffer call

Suppose the next C function accepts a pointer and a length. Before writing its wrapper, read the C contract. Does the length count elements or bytes? Can the function write through the pointer? Does it keep a copy after returning?

For a synchronous read of bytes, keep the owner alive and borrow the bytes throughout the call. If C stores the pointer for later, the same wrapper would let a caller free the buffer too early. Arrange ownership until C signals completion, including on cancellation. Match every allocation with the deallocator specified by the library.

## A final boundary at the booking desk

Imagine a venue supplies a C routine that prints a ticket. It accepts a pointer to a room name and a length. The manual says the routine copies the bytes before it returns and takes a byte count. A second routine queues a print job and keeps the pointer until a completion callback.

The name `Café B` from the [text chapter](text.md) occupies seven UTF-8 bytes. For the first routine a borrowed view can supply those bytes for the duration of the call, provided the printer expects UTF-8 and accepts an explicit length. If it expects a zero-terminated string instead, the length alone cannot establish that contract.

For the queued job, draw the lifetime of one label.

```text
submit          return to desk        printer finishes
  |-------------------|-----------------------|
  |<----------- label must stay alive ------->|
```

A temporary string destroyed when the wrapper returns would leave the printer holding an invalid pointer. Let an outstanding job own stable storage. Keep it alive until completion is confirmed, and prevent edits that could reallocate the buffer. A request to cancel is enough to release storage only if the library guarantees it has stopped using the pointer.

What if a customer retries request 81 while the first ticket is still printing? The [request record](tasks.md) tells the desk whether a seat was already reserved. The print job tells it whether a ticket is still outstanding. Keep those two facts separate so a printer failure can lead to a reprint without taking another seat.

---

[← Pinning values](pin.md) · [Contents](README.md)
