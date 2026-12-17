# Borrowing and mutation

A booking request needs permission to change a room for one call. It doesn’t need to keep the room.

```nylon
type Room { free: i32 }

fn reserve(mut room: Room, group: i32): bool {
    if group <= 0 || group > room.free { return false }
    room.free -= group
    true
}

fn main(): i32 {
    var studio = Room(4)
    let first = reserve(mut studio, 3)
    let second = reserve(mut studio, 2)
    if first && !second && studio.free == 1 { 0 } else { 1 }
}
```

Three words do different jobs here. `var` lets the caller change `studio`. The parameter `mut room` gives the function exclusive access. The argument `mut studio` shows which value the call can change.

The second call sees the seat count left by the first. Its early return leaves that count alone. The caller can read `studio.free` again once the borrow ends.

## Why exclusive access matters

Suppose you want to reserve every remaining seat. Passing `mut studio` and reading `studio.free` in the same call makes the timing of the read matter. Take a snapshot first.

```nylon
    let remaining = studio.free
    let filled = reserve(mut studio, remaining)
```

The snapshot is an independent integer. Even after `studio.free` reaches zero, `remaining` tells you how many seats the last call took.

Reference · [Borrows, regions and aliasing](../reference/regions.md)

---

[← Who owns the counter?](ownership.md) · [Contents](README.md) · [Copying values →](copy.md)
