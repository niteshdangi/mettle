# Keep a snapshot while editing a string

Save as `snapshot.ny`. The program keeps the original label for an audit message while updating the label that will go on a parcel.

```nylon
import alloc.string
import std.io

fn main(): i32 {
    var address = string.from_text("Bay 3")
    let saved = string.from_text(address.as_text())
    address.push_str(" South")

    let before = saved.as_text()
    let after = address.as_text()
    io.print(f"Original: {before}\n")
    io.print(f"Current: {after}\n")
    0
}
```

Run `nylon run snapshot.ny`.

```text
Original: Bay 3
Current: Bay 3 South
```

`address.as_text()` borrows the existing bytes. `string.from_text` copies them into another owner. The borrow used to make that copy ends before `push_str` can change the allocation.

If the audit message needs only the old length, replace the declaration of `saved` with `let before = address.as_text().len()` and remove the later declaration of `before`. The integer survives the edit without a second string allocation.

[Resolve an ownership error](../guides/ownership.md) · [Examples](README.md)
