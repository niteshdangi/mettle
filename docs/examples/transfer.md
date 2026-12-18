# Move a reservation between rooms

Save as `transfer.ny`. A group of three wants to change rooms. If the destination lacks space, the group must keep its original seats.

```nylon
import std.io

type Room {
    capacity: i32
    booked: i32
}

fn transfer(mut source: Room, mut target: Room, seats: i32): bool {
    if seats <= 0 || seats > source.booked { return false }
    if seats > target.capacity - target.booked { return false }
    source.booked -= seats
    target.booked += seats
    true
}

fn main(): i32 {
    var hall = Room(8, 5)
    var studio = Room(4, 2)
    let first = transfer(mut hall, mut studio, 3)
    io.print(f"After three: {hall.booked}, {studio.booked}\n")
    let second = transfer(mut hall, mut studio, 2)
    io.print(f"After two: {hall.booked}, {studio.booked}\n")
    if first || !second { return 1 }
    if hall.booked != 3 || studio.booked != 4 { return 1 }
    0
}
```

```sh
nylon run transfer.ny
```

```text
After three: 5, 2
After two: 3, 4
```

Both rooms start with `0 <= booked <= capacity`. That makes the subtraction in the second check safe. Testing `target.booked + seats` instead could overflow before the comparison. Once both checks pass, the addition cannot exceed capacity.

The first call fails without changing either room. The second succeeds and the total remains seven. This example counts seats only. A booking system also needs to verify that the group owns the reservation.

Try passing `mut hall` for both arguments. The [exclusive loan diagnostic](../errors/README.md#live-exclusive-loan) catches the conflict at the call, before any of the checks inside `transfer` run.

[Examples](README.md) · [Design a function](../guides/idioms.md)
