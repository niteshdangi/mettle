# Closures and captures

A price list stores amounts in cents. You want to add the same booking fee to each price. An anonymous function can refer to the fee from the surrounding scope.

```nylon
import core.iter
import core.iter.Iterator

fn main(): i32 {
    let fee = 25
    var prices = iter.range(100, 103).map(fn(take price: i32): i32 {
        price + fee
    })
    match take prices.next() {
        present(amount) => amount - 125,
        none => 1
    }
}
```

The expression beginning with `fn(` creates a closure. `price` comes from the iterator. `fee` comes from the function that created the closure. This second way of obtaining a value is called *capture*.

The iterator holds the closure until it needs a price. On the first call to `next`, the closure receives 100 and produces 125. Change the fee to 30 and the exit status becomes 5.

## Parameters and captures

The `take` on `price` describes how each input enters the closure. It tells you nothing about how long the closure can use an outside value. A closure that borrows a local variable must finish using it before the variable goes away. This distinction becomes important when a [thread](threads.md) might outlive the call that created it.

The [iterator examples](../../tests/library/core/iter.ny) use a captured counter to measure exactly when a closure runs.

Reference · [Functions, closures and return types](../reference/functions.md)

---

[← Interfaces and implementations](interfaces.md) · [Contents](README.md) · [Iterators and ranges →](iteration.md)
