# Closures and captures

A price list stores amounts in cents. You want to add the same booking fee to each price. An anonymous function can refer to the fee from the surrounding scope.

```nylon
import std.io
import core.iter
import core.iter.Iterator

fn main(): i32 {
    let fee = 25
    var prices = iter.range(100, 103).map(fn(take price: i32): i32 {
        price + fee
    })
    match take prices.next() {
        present(amount) => io.print(f"First price: {amount} cents\n"),
        none => io.print("No prices available.\n")
    }
    0
}
```

The expression beginning with `fn(` creates a closure. `price` comes from the iterator. `fee` comes from the function that created the closure. This second way of obtaining a value is called *capture*.

The iterator holds the closure until it needs a price. On the first call to `next`, the closure receives 100 and produces 125. Change the fee to 30 and the first price becomes 130 cents.

## Parameters and captures

The `take` on `price` describes how each input enters the closure. It tells you nothing about how long the closure can use an outside value. A closure that borrows a local variable must finish using it before the variable goes away. This distinction becomes important when a [thread](threads.md) might outlive the call that created it.

## When does a closure run?

In this fragment from the [iterator tests](../../tests/library/core/iter.ny), the counter records how many inputs the transformation has seen.

```nylon,snippet
let pulls = core.cell.Cell.new(0)
var lazy = iter.range(0, 100).map(fn(take x: i32): i32 {
    pulls.set(pulls.get() + 1)
    x * 3
}).take_n(5usize)
```

Creating `lazy` leaves the counter at zero. Calling `next` once raises it to one. Counting the rest returns four and leaves the counter at five. The other 95 inputs never reach the closure.

---

[← Iterators and ranges](iteration.md) · [Contents](README.md) · [Project · Manage a task list →](queue.md)
