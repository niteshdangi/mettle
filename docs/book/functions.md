# Functions and return values

A booking page and a waiting list both need to know how many people can join. Put the all-or-nothing rule in one function so the two callers agree about the last seat.

```nylon
import std.io

fn admit(free: i32, group: i32): i32 {
    if group < 1 { return 0 }
    if group <= free { group } else { 0 }
}

fn main(): i32 {
    let exact = admit(4, 4)
    let too_large = admit(4, 5)
    io.print(f"Request for four: {exact}\n")
    io.print(f"Request for five: {too_large}\n")
    0
}
```

Run this as `nylon run admit.ny`. The two lines should end in 4 and 0. Change `<=` to `<` and the first line also ends in zero. Restore `<=` before continuing.

## What crosses the function boundary?

The parameters `free` and `group` are local names. On the second call they stand for 4 and 5. The `: i32` after the closing parenthesis describes the result. The final `if` expression supplies it.

A booking needs at least one person. The first `return` ends the call immediately for a zero or negative size. Try `admit(4, 0)` and `admit(4, 5)`. Both return zero, meaning nobody was admitted. [Handling errors](outcomes.md) shows how to tell the customer why.

## Try three calls in a row

Replace the body of `main` with the following lines. The requests arrive in the same order as in the [booking desk](desk.md).

```nylon
    var free = 4
    let first = admit(free, 3)
    free -= first
    let second = admit(free, 2)
    free -= second
    let third = admit(free, 1)
    free -= third
    io.print(f"Seats left: {free}\n")
    0
```

The arguments passed to the first call are 4 and 3. The second call sees 1 and 2, so it returns zero. The third sees 1 and 1. The caller owns the changing seat count. The function only answers a question about two numbers.

What if you removed `free -= first`? The function would still return three, but nobody would subtract it. In [Methods](methods.md) we’ll put the check and the update in one operation.

---

[← Expressions, tuples and arrays](expressions.md) · [Contents](README.md) · [Control flow →](control-flow.md)
