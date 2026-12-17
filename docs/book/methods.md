# Methods and receivers

The free-seat calculation belongs to the room. A method lets you write `studio.free()` and gives the calculation a name in the context of that type.

```nylon
type Room {
    capacity: i32
    booked: i32

    fn free(): i32 {
        self.capacity - self.booked
    }

    mut fn reserve(group: i32): bool {
        if group <= 0 || group > self.free() { return false }
        self.booked += group
        true
    }
}

fn main(): i32 {
    var studio = Room(12, 8)
    let ok = studio.reserve(4)
    if ok && studio.free() == 0 { 0 } else { 1 }
}
```

The value to the left of the dot is the *receiver*. Inside `reserve`, `self` refers to the same room that the caller named `studio`. The method calls `self.free()` before updating the count.

## Choosing a receiver

`free` can read the room through an ordinary receiver. `mut fn reserve` needs exclusive access. Change `var studio` to `let studio` and the call to `reserve` loses that permission. You can still call `free` on a room bound with `let`.

The [point example](../../tests/conformance/language/defaults-and-methods.ny) also shows a function with a default argument. A default supplies a missing argument. The receiver comes from the expression before the dot.

Reference · [Types, fields, methods and receivers](../reference/records.md)

---

[← Lifetimes and regions](regions.md) · [Contents](README.md) · [Enums and pattern matching →](matching.md)
