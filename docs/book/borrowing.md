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

```nylon,snippet
    let remaining = studio.free
    if reserve(mut studio, remaining) {
        io.print(f"Reserved: {remaining}\n")
    }
```

The snapshot is an independent integer. Even after `studio.free` reaches zero, `remaining` tells you how many seats the last call took.

## When two arguments overlap

Here’s a small program that the ownership checker should reject. The problem occurs during a single call.

```nylon,compile_fail,error=9:ownership:access or storage conflicts with a live read loan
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

```nylon,snippet
    let previous = count.value
    count.add(previous)
```

The field is now six. The argument to `add` refers to a separate local. In the next chapters you’ll see when that copy is permitted and how the `from self` annotation ties a view to its source.

[Conflicting access example](../../tests/source/fail/ownership/activation-conflicts-with-read.ny)

## Keep the old count

A receipt must show both the old and new counts. Which of these records the old count even after the room changes?

```nylon,snippet
let before = studio.free
```

```nylon,snippet
let before = read studio.free
```

Try the first form in the opening program by replacing the lines from `let first` through the last print with this fragment.

```nylon,snippet
    let before = studio.free
    let accepted = reserve(mut studio, 3)
    if accepted {
        io.print(f"Free seats: {before} -> {studio.free}\n")
    }
```

The receipt reads `Free seats: 4 -> 1`. Now change the initializer to `read studio.free` and read through the view with `let old = *before` after the call. Print `old` in place of `before`.

The second version has to keep the read alive across the reservation. The call needs exclusive access to the room, including the field the receipt will read. Moving `let old = *before` above the call and using only `old` afterwards lets the read end before the reservation.

A view answers “what is in this field?” A receipt answers “what was in this field when the group arrived?” Even if you could delay the read until after the update, it would answer the wrong question.

[Diagnose a live read loan](../errors/README.md#live-read-loan)

---

[← Methods and receivers](methods.md) · [Contents](README.md) · [Copying values →](copy.md)
