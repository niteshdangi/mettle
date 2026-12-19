# Enums and pattern matching

A Boolean tells the front desk whether a booking succeeded. To suggest a smaller group, the desk also needs the number of seats left. An enum can carry different information for each answer.

```nylon
import std.io

enum Decision {
    Accepted(i32)
    TooLarge(i32)
    Invalid
}

fn decide(free: i32, group: i32): Decision {
    if group <= 0 { return Decision.Invalid }
    if group > free { return Decision.TooLarge(free) }
    Decision.Accepted(group)
}

fn main(): i32 {
    let answer = decide(4, 5)
    match take answer {
        Decision.Accepted(n) => io.print(f"Reserved {n} seats.\n"),
        Decision.TooLarge(available) => io.print(f"Only {available} seats remain.\n"),
        Decision.Invalid => io.print("Enter a positive size.\n")
    }
    0
}
```

Only one variant exists at a time. The integer inside `Accepted` counts tickets issued. The integer inside `TooLarge` counts available seats. `Invalid` needs no integer.

`match take` consumes the answer. In the matching arm, the pattern binds the payload to `available`. If the first arm only printed “Reserved”, you could write `Decision.Accepted(_)` to ignore the count.

Remove the `Invalid` arm. A caller could pass zero, so a complete match must account for that result too. Listing the variants explicitly also gives the compiler a chance to point out callers that need attention when you add a new decision.

## Should a full room have its own variant?

Call `decide(0, 1)`. The answer is `TooLarge(0)`. If the only change is the wording on a sign, split that arm into two patterns.

```nylon,snippet
        Decision.TooLarge(0) => io.print("Sold out.\n"),
        Decision.TooLarge(n) => io.print(f"Only {n} seats remain.\n"),
```

The first pattern matches one payload. The second binds every remaining count. Place the more specific pattern first so it gets a chance to match.

Now imagine sold-out events have a waiting list with a position number. A count of zero can’t tell a customer their position. That’s a reason to introduce a variant with its own data. The compiler can then point out each exhaustive match that needs to handle the new answer.

---

[← Lifetimes and regions](regions.md) · [Contents](README.md) · [Optional values →](optionals.md)
