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

At the [booking desk](desk.md), a group of three arrives, then a pair, then a single visitor. Four seats are free. Predict the number admitted at each step. In particular, does the pair leave a seat for the last visitor?

Replace `main` with this version. Keep the import and `admit` above it.

```nylon,snippet
fn main(): i32 {
    var free = 4
    let first = admit(free, 3)
    free -= first
    let second = admit(free, 2)
    free -= second
    let last = admit(free, 1)
    free -= last
    io.print(f"Admitted: {first}, {second}, {last}\n")
    io.print(f"Free: {free}\n")
    0
}
```

```text
Admitted: 3, 0, 1
Free: 0
```

The important line is `free -= second`. A rejected request returns zero, so the caller can apply the same update after every decision. Subtracting the requested size instead would make the count negative after the second group.

Try removing just `free -= first`. Each individual call still gives the right answer for the numbers it receives. Together they admit six people to a room with four seats. Later, [borrowing](borrowing.md) will let us put the check and the update in one function.

---

[← Expressions, tuples and arrays](expressions.md) · [Contents](README.md) · [Control flow →](control-flow.md)
