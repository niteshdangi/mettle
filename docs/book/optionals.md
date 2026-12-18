# Optional values

A room can have zero free seats. Using zero to mean “room unknown” would make a full room indistinguishable from one you couldn’t find.

```nylon
import std.io

fn seats(room: i32): i32? {
    if room == 7 { present(0) } else { none }
}

fn main(): i32 {
    let result = seats(7)
    match take result {
        present(0) => io.print("Room full.\n"),
        present(count) => io.print(f"{count} seats left.\n"),
        none => io.print("Unknown room.\n")
    }
    0
}
```

The question mark adds one possibility to `i32`. A caller receives either `present` with an integer inside it or `none`. Change the room number to 8. The message changes from `Room full.` to `Unknown room.`

## Two kinds of absence

Suppose a directory lists rooms before their capacities are known. Save this example separately. A successful lookup can now return a room with no recorded capacity.

```nylon
import std.io

fn main(): i32 {
    let value: (i32?)? = present(none)
    match take value {
        none => io.print("Unknown room.\n"),
        present(none) => io.print("Capacity pending.\n"),
        present(present(n)) => io.print(f"Capacity: {n}\n")
    }
    0
}
```

The program prints `Capacity pending.` Change `present(none)` in the initializer to `present(present(0))` and it prints `Capacity: 0`. See the [nested optional conformance case](../../tests/conformance/language/nested-optionals.ny).

Read the type from the inside out. The inner `i32?` describes the count. The outer question mark describes the lookup. The middle pattern represents a room that exists but has no recorded count. If you need names for more states, an enum will often be easier to read than another question mark.

## Which information can the caller use?

The [booking desk](desk.md) asks whether a line contains a usable group size. A blank line and a line containing `two` both require the same correction, so the parser can return `none` for either.

A reservation desk needs more information. An unknown room calls for a new room number. A full room calls for a different time. A broken connection might justify a retry. If all three became `none`, the caller would have to guess which remedy to offer. The next chapter keeps failure details in the result.

---

[← Enums and pattern matching](matching.md) · [Contents](README.md) · [Handling errors with outcomes →](outcomes.md)
