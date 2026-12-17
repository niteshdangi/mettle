# Constant evaluation

There are eight seats in each row and six rows in the studio. Use the same calculation for a fixed seating plan and for rooms whose dimensions arrive later.

```nylon
const fn capacity(rows: i32, width: i32): i32 {
    rows * width
}

const STUDIO: i32 = capacity(6, 8)

fn remaining(booked: i32): i32 {
    STUDIO - booked
}

fn main(): i32 {
    if remaining(45) == 3 { 0 } else { 1 }
}
```

`STUDIO` must have a value during compilation. Declaring `capacity` as `const fn` makes the calculation available in that context. The function can also be called with ordinary runtime arguments.

Remove `const` from the function while keeping the declaration of `STUDIO`. The multiplication is still meaningful, but the call is no longer eligible for the constant initializer. Restore `const` and try changing the number of rows. The check in `main` now tells you which expectation depended on the original dimensions.

## When let is enough

The desk learns how many people have booked while the program is running. A local `let` can hold that number even if it never changes again. Choose a constant when the value must be available during compilation.

[Constant expressions in module paths](../../tests/source/run/modules/dotted-paths-in-constant-positions.ny)

Reference · [Constants and evaluation](../reference/constants.md)

---

[← Task scopes and cancellation](tasks.md) · [Contents](README.md) · [Writing macros →](macros.md)
