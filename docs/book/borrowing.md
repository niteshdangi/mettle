# Borrowing and mutation

A booking request needs permission to change a room for one call. It doesn’t need to keep the room.

```nylon
import std.io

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
    if first { io.print("First group admitted.\n") }
    if !second { io.print("Second group waiting.\n") }
    io.print(f"Seats left: {studio.free}\n")
    0
}
```

Three words do different jobs here. `var` lets the caller change `studio`. The parameter `mut room` gives the function exclusive access. The argument `mut studio` shows which value the call can change.

The second call sees the seat count left by the first. Its early return leaves that count alone. The caller can read `studio.free` again once the borrow ends.

## Why exclusive access matters

Suppose you want to reserve every remaining seat. Passing `mut studio` and reading `studio.free` in the same call makes the timing of the read matter. Insert these lines before the final `0` in `main`. They save the remaining count before the next mutable borrow.

```nylon
    let remaining = studio.free
    if reserve(mut studio, remaining) {
        io.print(f"Reserved: {remaining}\n")
    }
```

The snapshot is an independent integer. Even after `studio.free` reaches zero, `remaining` tells you how many seats the last call took.

## When two arguments overlap

Here’s a small program that the ownership checker should reject. The problem occurs during a single call.

```nylon,compile_fail
type Count {
    value: i32
    fn view(): read i32 from self { read self.value }
    mut fn add(read n: i32) { self.value += n }
}

fn main(): i32 {
    var count = Count(3)
    count.add(count.view())
    0
}
```

The result of `view` refers to the field inside `count`. The call to `add` would read through that view while changing the same object. Evaluating `view()` first doesn’t solve the problem because its result still points inside the receiver.

Replace `count.add(count.view())` with these two lines. They copy the number before borrowing the counter exclusively.

```nylon
    let previous = count.value
    count.add(previous)
```

The field is now six. The argument to `add` refers to a separate local. In the next chapters you’ll see when that copy is permitted and how the `from self` annotation ties a view to its source.

[Conflicting access example](../../tests/source/fail/ownership/activation-conflicts-with-read.ny)

---

[← Methods and receivers](methods.md) · [Contents](README.md) · [Copying values →](copy.md)
