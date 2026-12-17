# Copying values

A point is a useful candidate for copying. Moving a marker on a map shouldn’t move the point you saved as its starting position.

```nylon
copy type Point {
    x: i32
    y: i32
}

fn main(): i32 {
    let start = Point(x: 2, y: 5)
    var marker = start
    marker.x += 1
    if start.x == 2 && marker.x == 3 { 0 } else { 1 }
}
```

The declaration `copy type` allows `var marker = start` to leave both bindings initialized. Remove `copy` and check the file again. The assignment now moves the point. The later read of `start.x` is where the difference becomes visible.

## What should a copy mean?

A point describes a position. Two independent points with the same coordinates make sense. Two independent counters for the last available seat could both accept a booking. Keep the room under one owner and copy its seat count when you need a snapshot.

Explicit `take` still requests a move, even for a copyable value. A generic function that needs independent copies can say so with a [Copy constraint](generics.md).

[Another example using named fields](../../tests/conformance/core/values.ny)

Reference · [Moves, copies and parameter modes](../reference/ownership.md)

---

[← Borrowing and mutation](borrowing.md) · [Contents](README.md) · [Lifetimes and regions →](regions.md)
