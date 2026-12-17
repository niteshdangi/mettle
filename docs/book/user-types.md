# User-defined types

Passing two integers to `admit` makes it easy to swap the number booked and the room capacity. Give the room its own type.

```nylon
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
    if before == 4 && free(studio) == 1 { 0 } else { 1 }
}
```

The declaration describes the fields each room has. The constructor creates one particular room. Naming the arguments makes the initial state readable even though both fields have the same type.

`studio.booked` selects the count inside that room. Updating it changes the next result of `free`. The integer stored in `before` still holds the earlier result.

## What the type guarantees

The compiler can reject a Boolean supplied for `booked`. Both `capacity: 8` and `booked: 12` are valid integers, though, so the field types alone cannot prevent overbooking. [Methods](methods.md) put the check and the update together.

Notice that `free(studio)` appears twice. The next chapter explains why passing the room to the first call leaves it available for the second.

Reference · [Types, fields, methods and receivers](../reference/records.md)

---

[← Control flow](control-flow.md) · [Contents](README.md) · [Who owns the counter? →](ownership.md)
