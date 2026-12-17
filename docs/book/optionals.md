# Optional values

A room can have zero free seats. Using zero to mean “room unknown” would make a full room indistinguishable from one you couldn’t find.

```nylon
fn seats(room: i32): i32? {
    if room == 7 { present(0) } else { none }
}

fn main(): i32 {
    let result = seats(7)
    match take result {
        present(count) => if count == 0 { 0 } else { 1 },
        none => 2
    }
}
```

The question mark adds one possibility to `i32`. A caller receives either `present` with an integer inside it or `none`. Change the room number to 8. The exit status changes from zero to two.

## Two kinds of absence

Suppose a directory lists rooms before their capacities are known. Now even a successful lookup might have no count.

```nylon
fn main(): i32 {
    let value: (i32?)? = present(none)
    match take value {
        none => 1,
        present(none) => 0,
        present(present(_)) => 2
    }
}
```

[Source](../../tests/conformance/language/nested-optionals.ny)

Read the type from the inside out. The inner `i32?` describes the count. The outer question mark describes the lookup. The middle pattern represents a room that exists but has no recorded count. If you need names for more states, an enum will often be easier to read than another question mark.

Reference · [Optionals, outcomes and propagation](../reference/errors.md)

---

[← Enums and pattern matching](matching.md) · [Contents](README.md) · [Handling errors with outcomes →](outcomes.md)
