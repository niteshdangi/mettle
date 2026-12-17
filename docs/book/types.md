# Data types

A booking form needs the number of seats requested and a decision about whether the group fits. Give those values names and types in `seats.ny`.

```nylon
import std.io

fn main(): i32 {
    let capacity: i32 = 12
    let booked: i32 = 8
    let group: i32 = 4
    let fits: bool = group <= capacity - booked
    let remaining = if fits { capacity - booked - group } else { capacity - booked }
    io.print(f"Seats left: {remaining}\n")
    0
}
```

The compiler can infer that `remaining` is an `i32` because both branches produce one. Change the second branch to `false` and check the file. The result would sometimes be a count and sometimes a decision. Keeping `fits` separate gives both values a single meaning.

## Choosing a number type

An `i32` is a signed 32-bit integer. It can represent a shortfall of −1. A `u32` has the same width and starts at zero. If you use unsigned counts, check that a group fits before subtracting it. Otherwise the mathematical result may fall outside the type’s range.

A suffix fixes the type of a literal. For example, `255u8` is the largest unsigned byte. Collection lengths use `usize`, an unsigned integer whose width depends on the target. You’ll see `0usize` as the first index.

For a fraction, write a floating-point literal such as `0.5f64`. To compute occupancy as a fraction, convert before dividing.

```nylon
    let occupancy = (booked as f64) / (capacity as f64)
```

With eight of twelve seats booked, integer division gives zero. Converting that zero later cannot recover the fractional part. Floating-point division gives an approximation of two thirds.

Reference · [Types, conversions and inference](../reference/types.md)

---

[← Variables and mutability](variables.md) · [Contents](README.md) · [Functions and return values →](functions.md)
