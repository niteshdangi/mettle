# Enums and pattern matching

A Boolean tells the front desk whether a booking succeeded. To suggest a smaller group, the desk also needs the number of seats left. An enum can carry different information for each answer.

```nylon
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
        Decision.Accepted(_) => 1,
        Decision.TooLarge(available) => if available == 4 { 0 } else { 2 },
        Decision.Invalid => 3
    }
}
```

Only one variant exists at a time. The integer inside `Accepted` counts tickets issued. The integer inside `TooLarge` counts available seats. `Invalid` needs no integer.

`match take` consumes the answer. In the matching arm, the pattern binds the payload to `available`. The underscore in `Accepted(_)` ignores its payload.

Remove the `Invalid` arm. A caller could pass zero, so a complete match must account for that result too. Listing the variants explicitly also gives the compiler a chance to point out callers that need attention when you add a new decision.

Reference · [Enums, patterns and matching](../reference/patterns.md)

---

[← Methods and receivers](methods.md) · [Contents](README.md) · [Optional values →](optionals.md)
