# Functions and return values

A booking page and a waiting list both need to know how many people can join. Put the all-or-nothing rule in one function so the two callers agree about the last seat.

```nylon
fn admit(free: i32, group: i32): i32 {
    if group <= free { group } else { 0 }
}

fn main(): i32 {
    let exact = admit(4, 4)
    let too_large = admit(4, 5)
    if exact == 4 && too_large == 0 { 0 } else { 1 }
}
```

Run this as `nylon run admit.ny`. There’s no printed output. The exit status is zero when both checks pass. Change `<=` to `<` to see the exact-fit check fail.

## What crosses the function boundary?

The parameters `free` and `group` are local names. On the second call they stand for 4 and 5. The `: i32` after the closing parenthesis describes the result. The final `if` expression supplies it.

The caller supplies nonnegative counts. Passing `-2` as the group would currently admit −2 people. To reject such requests, put this line at the start of `admit`.

```nylon
    if group < 0 { return 0 }
```

`return` ends the current call immediately. The final expression still handles all other requests. Returning zero now covers two different reasons for rejection. [Handling errors](outcomes.md) shows how to keep those reasons distinct.

Reference · [Functions, closures and return types](../reference/functions.md)

---

[← Data types](types.md) · [Contents](README.md) · [Control flow →](control-flow.md)
