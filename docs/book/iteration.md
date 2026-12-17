# Iterators and ranges

A loop that prints seat numbers needs both a starting number and a stopping rule. Compare the two ranges below.

```nylon
fn main(): i32 {
    var count = 0
    for seat in 1..5 {
        count += 1
    }
    var total = 0
    for seat in 1..=5 {
        total += seat
    }
    if count == 4 && total == 15 { 0 } else { 1 }
}
```

`1..5` stops before 5. `1..=5` includes it. For array positions, `0usize..values.len()` excludes the first position outside the array. A range such as `4..2` is empty. It won’t count backwards.

## Pulling one item at a time

The price example called `next` explicitly. Each call advances the iterator and returns an optional. A `for` loop handles that repeated request and stops at `none`.

In this fragment from the [iterator tests](../../tests/library/core/iter.ny), the counter records how many inputs the transformation has seen.

```nylon
let pulls = core.cell.Cell.new(0)
var lazy = iter.range(0, 100).map(fn(take x: i32): i32 {
    pulls.set(pulls.get() + 1)
    x * 3
}).take_n(5usize)
```

Creating `lazy` leaves the counter at zero. Calling `next` once raises it to one. Counting the rest returns four and leaves the counter at five. The other 95 inputs never reach the closure.

[An inclusive range ending at the largest i32](../../tests/source/run/collections/inclusive-range-end-does-not-overflow.ny)

Reference · [Iteration and ranges](../reference/iterators.md)

---

[← Closures and captures](closures.md) · [Contents](README.md) · [Modules and visibility →](modules.md)
