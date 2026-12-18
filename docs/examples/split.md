# Split a bill exactly

Save as `split.ny`. The program divides 1,000 cents among three people and assigns any leftover cents in order.

```nylon
import std.io

fn split(cents: u32, people: u32): Unit {
    if people == 0u32 {
        io.eprint("At least one person is required.\n")
        return ()
    }
    let base = cents / people
    let extra = cents % people
    var i = 0u32
    while i < people {
        let amount = if i < extra { base + 1u32 } else { base }
        i += 1u32
        io.print(f"Person {i}: {amount} cents\n")
    }
}

fn main(): i32 {
    split(1000u32, 3u32)
    0
}
```

Run `nylon run split.ny`.

```text
Person 1: 334 cents
Person 2: 333 cents
Person 3: 333 cents
```

Every person gets the quotient. Exactly as many people as the remainder get one extra cent. The shares therefore add up to the original amount, and no two shares differ by more than a cent.

Try `split(2u32, 3u32)`. The last share is zero. To omit zero shares, stop the loop when the amount first reaches zero.

[Integer arithmetic](../reference/expressions.md#primitive-integer-arithmetic) · [Examples](README.md)
