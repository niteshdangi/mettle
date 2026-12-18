# User-defined types

Passing two integers to `admit` makes it easy to swap the group size and the number of free seats. Give the room its own type.

```nylon
import std.io

type Room {
    capacity: i32
    booked: i32
}

fn free(room: Room): i32 {
    room.capacity - room.booked
}

fn main(): i32 {
    var studio = Room(capacity: 12, booked: 8)
    let before = free(studio)
    studio.booked += 3
    let after = free(studio)
    io.print(f"Free seats fell from {before} to {after}.\n")
    0
}
```

The declaration describes the fields each room has. The constructor creates one particular room. Naming the arguments makes the initial state readable even though both fields have the same type.

`studio.booked` selects the count inside that room. Updating it changes the next result of `free`. The integer stored in `before` still holds the earlier result.

## What the type guarantees

The compiler can reject a Boolean supplied for `booked`. Both `capacity: 8` and `booked: 12` are valid integers, though, so the field types alone cannot prevent overbooking. [Methods](methods.md) put the check and the update together.

Notice that `free(studio)` appears twice. The next chapter explains why passing the room to the first call leaves it available for the second.

## A record or a tuple?

A tuple like `(12, 8)` is easy to construct and easy to misread. At a call site, `room.0 - room.1` asks readers to remember the order. Named fields let the same expression explain itself.

There’s a trade-off even with a named type. `Room(12, 8)` uses declaration order, so it’s still possible to reverse the arguments. At boundaries where the numbers come from different sources, prefer `Room(capacity: limit, booked: sold)`. Use the shorter form when the roles are already clear.

---

[← Control flow](control-flow.md) · [Contents](README.md) · [Who owns the counter? →](ownership.md)
