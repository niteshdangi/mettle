# Iterators and ranges

A loop that prints seat numbers needs both a starting number and a stopping rule. Compare the two ranges below.

```nylon
import std.io

fn main(): i32 {
    var count = 0
    for seat in 1..5 {
        count += 1
    }
    var total = 0
    for seat in 1..=5 {
        total += seat
    }
    io.print(f"Count: {count}, sum: {total}\n")
    0
}
```

The program prints `Count: 4, sum: 15`. `1..5` stops before 5. `1..=5` includes it. For array positions, `0usize..values.len()` excludes the first position outside the array. A range such as `4..2` is empty. It won’t count backwards.

## Pulling one item at a time

The loop asks for an item and stops at `none`. Here’s how to make those requests yourself.

```nylon
import std.io
import core.iter
import core.iter.Iterator

fn main(): i32 {
    var seats = iter.range(7, 9)
    loop {
        match take seats.next() {
            present(n) => io.print(f"Seat {n}\n"),
            none => { break }
        }
    }
    0
}
```

The first two calls return 7 and 8 wrapped in `present`. The third returns `none`. The binding is mutable because each call changes the position. Change the end to 7 and the loop exits on its first request.

## Stop as soon as the answer is known

A room has a hundred numbered seats. Your customer wants the first seat in the second row, starting at seat 11. Replace the loop in the second program with this one and change the range to `iter.range(1, 101)`.

```nylon,snippet
    loop {
        match take seats.next() {
            present(n) => {
                if n >= 11 {
                    io.print(f"Offer seat {n}\n")
                    break
                }
            },
            none => { break }
        }
    }
```

The call returning 11 advances the iterator before the loop breaks. Ask for another item afterwards and the answer is 12. The remaining seats haven’t been visited. The [closure chapter](closures.md) uses this property to charge a fee only for the prices a caller actually requests.

---

[← Arrays, slices and collections](collections.md) · [Contents](README.md) · [Closures and captures →](closures.md)
