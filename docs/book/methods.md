# Methods and receivers

The free-seat calculation belongs to the room. A method lets you write `studio.free()` and gives the calculation a name in the context of that type.

```nylon
import std.io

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
    let groups = [3, 2, 1]
    var i = 0usize
    while i < groups.len() {
        let group = groups[i]
        if studio.reserve(group) {
            let left = studio.free()
            io.print(f"Admitted {group}, {left} left\n")
        } else {
            io.print(f"Waiting: {group}\n")
        }
        i += 1
    }
    0
}
```

The value to the left of the dot is the *receiver*. Inside `reserve`, `self` refers to the same room that the caller named `studio`. The method calls `self.free()` before updating the count.

## Choosing a receiver

`free` can read the room through an ordinary receiver. `mut fn reserve` needs exclusive access. Change `var studio` to `let studio` and the call to `reserve` loses that permission. You can still call `free` on a room bound with `let`.

The [point example](../../tests/conformance/language/defaults-and-methods.ny) also shows a function with a default argument. A default supplies a missing argument. The receiver comes from the expression before the dot.

## What stays true after a call?

The room begins with eight bookings out of twelve. Trace the field itself, including the failed call.

| Request | Booked before | Result | Booked after |
| ---: | ---: | --- | ---: |
| 3 | 8 | `true` | 11 |
| 2 | 11 | `false` | 11 |
| 1 | 11 | `true` | 12 |

The useful promise is stronger than “the room never exceeds capacity”. A failed call leaves the room unchanged. Moving `self.booked += group` above the check would break that promise. The third group would notice the mistake even though the second group was turned away.

That reasoning assumes the room starts in a valid state. `Room(12, 15)` would already violate the rule. If other modules create rooms, give them a constructor that checks its arguments and keep direct field updates inside the module. [Modules](modules.md) shows how to control which names callers can use.

---

[← Who owns the counter?](ownership.md) · [Contents](README.md) · [Borrowing and mutation →](borrowing.md)
