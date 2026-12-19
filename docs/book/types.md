# Data types

A booking form needs the number of seats requested and a decision about whether the group fits. Give those values names and types in `seats.ny`.

```nylon
import std.io

fn main(): i32 {
    let capacity: i32 = 12
    let booked: i32 = 8
    let group: i32 = 4
    let fits: bool = group > 0 && group <= capacity - booked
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

```nylon,snippet
    let occupancy = (booked as f64) / (capacity as f64)
```

With eight of twelve seats booked, integer division gives zero. Converting that zero later cannot recover the fractional part. Floating-point division gives an approximation of two thirds.

## What happens at a limit?

| Bits | Signed | Unsigned | Largest unsigned value |
| --- | --- | --- | ---: |
| 8 | `i8` | `u8` | 255 |
| 16 | `i16` | `u16` | 65,535 |
| 32 | `i32` | `u32` | 4,294,967,295 |
| 64 | `i64` | `u64` | 18,446,744,073,709,551,615 |

For a signed integer, one bit’s worth of the range goes to negative numbers. An `i8` spans −128 through 127. Storing a network byte in `i8` would give half the possible byte patterns a negative interpretation.

Consider a device that sends a count as one byte. Widen it *before* adding the next reading. This function can return 510.

```nylon,snippet
fn combine(a: u8, b: u8): u16 {
    (a as u16) + (b as u16)
}
```

Writing `(a + b) as u16` performs the addition in the narrower type first. With ordinary overflow checks enabled, the addition can fail before the conversion runs. The debug profile checks ordinary integer overflow by default. The release profile wraps it by default. Neither behavior recovers 510 from an eight-bit result.

## Precision and equality

`f32` and `f64` use 32 and 64 bits respectively. Both can represent one half exactly. One tenth has a repeating binary expansion, so even the wider type stores an approximation. If you need to split 100 cents three ways, integer division gives 33 cents each and `100 % 3` gives the one cent left to allocate.

Single quotes denote a character, as in `'é'`. Double quotes denote text, as in `"é"`. A character represents a Unicode scalar value. The [text chapter](text.md) shows why counting bytes can give you a different answer from counting characters.

---

[← Variables and mutability](variables.md) · [Contents](README.md) · [Expressions, tuples and arrays →](expressions.md)
