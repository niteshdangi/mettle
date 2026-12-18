# Constant evaluation

There are eight seats in each row and six rows in the studio. Use the same calculation for a fixed seating plan and for rooms whose dimensions arrive later.

```nylon
import std.io

const fn capacity(rows: i32, width: i32): i32 {
    rows * width
}

const STUDIO: i32 = capacity(6, 8)

fn remaining(booked: i32): i32 {
    STUDIO - booked
}

fn main(): i32 {
    let left = remaining(45)
    io.print(f"Studio capacity: {STUDIO}, remaining: {left}\n")
    0
}
```

`STUDIO` must have a value during compilation. Declaring `capacity` as `const fn` makes the calculation available in that context. The function can also be called with ordinary runtime arguments.

Remove `const` from the function while keeping the declaration of `STUDIO`. The multiplication is still meaningful, but the call is no longer eligible for the constant initializer. Restore `const` and try changing the number of rows. With seven rows the capacity rises to 56 and the remaining count to 11.

## When let is enough

The desk learns how many people have booked while the program is running. A local `let` can hold that number even if it never changes again. Choose a constant when the value must be available during compilation.

[Constant expressions in module paths](../../tests/source/run/modules/dotted-paths-in-constant-positions.ny)

## Which room should be fixed at compile time?

The [booking desk](desk.md) calls `report(4, requests.as_slice())`. Move `capacity` and `STUDIO` above `report` in the desk program and pass `STUDIO` in place of `4`. The original three groups now all fit. They take six seats and leave 42.

Now imagine a second venue with a different floor plan. Editing the constant and rebuilding every time the venue changes would tie a booking file to a particular executable. Keep `capacity` as a reusable calculation and accept the dimensions at runtime instead. Validate them before multiplying. Two positive dimensions can still have a product too large for `i32`.

A fixed studio plan and a venue supplied at runtime can use the same function. The difference is when the inputs become available.

---

[← Project · Serve four TCP clients](echo.md) · [Contents](README.md) · [Writing macros →](macros.md)
