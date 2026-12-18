# Project · A one-entry cache

A desk repeatedly looks up the most recent room’s capacity. Keep one key and one value. A lookup for another room must miss, even if both rooms have the same capacity.

```nylon
import std.io

type Entry<T> {
    room: i32
    value: T
}

fn lookup<T: Copy>(entry: Entry<T>, room: i32): T? {
    if room == entry.room { present(entry.value) } else { none }
}

fn main(): i32 {
    var latest = Entry<i32>(7, 0)
    match take lookup(latest, 7) {
        present(n) => io.print(f"Cached capacity: {n}\n"),
        none => io.print("Unknown room\n")
    }
    latest = Entry<i32>(8, 12)
    match take lookup(latest, 7) {
        present(n) => io.print(f"Cached capacity: {n}\n"),
        none => io.print("Unknown room\n")
    }
    0
}
```

The first lookup prints a cached zero. Replacing the entry evicts room 7, so the second reports an unknown room. A zero sentinel would have hidden this difference.

The entry itself places no restriction on `T`. The lookup needs `Copy` because it returns a value while leaving the cache intact. Try `Entry<bool>(7, true)` to cache wheelchair access instead. Change the output arms to describe the answer in words.

## Start empty

The first version needs a room at startup. Represent an empty cache with `Entry<i32>?`. Match the outer optional before calling `lookup`. Check all three paths by looking up room 7 before inserting anything, after inserting room 7 and after replacing it with room 8.

---

[← Generic functions and types](generics.md) · [Contents](README.md) · [Interfaces and implementations →](interfaces.md)
