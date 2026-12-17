# Lifetimes and regions

A function can return a view into data owned by its caller. If it chooses between two inputs, the caller needs to know which values must remain available.

```nylon
fn choose(read first: i32, read second: i32, flag: bool): read i32 from (first, second) {
    if flag { read first } else { read second }
}
fn main() {
    let first = 40
    let second = 42
    if *choose(first, second, false) == 42 && *choose(first, second, true) == 40 { 0 } else { 1 }
}
```

[Source](../../tests/source/run/ownership/returned-view-multiple-sources.ny)

Follow the first call. The flag is false, so the function returns a read view of `second`. The leading `*` reads the integer through that view. The second call selects `first`.

## Reading the result type

`read i32` describes the access the caller gets. `from (first, second)` lists the possible sources. The caller must keep both sources valid for as long as it uses the returned view. The function’s own local variables can disappear when the call ends.

If a caller only wants the number, returning an `i32` by value avoids this restriction. A view earns its keep when the result is part of a larger buffer.

## Naming a region

A region parameter gives a name to the lifetime shared by related views. In this declaration, `r` ties the parser’s input to the text it reads.

```nylon
import core.text.Text

type Parser<region r> {
    input: read Text from r
}
```

Putting the view in a field doesn’t extend the lifetime of the text. The [parser example](../../tests/source/run/ownership/regional-text-owner.ny) combines a borrowed input with a list the parser owns.

Reference · [Borrows, regions and aliasing](../reference/regions.md)

---

[← Copying values](copy.md) · [Contents](README.md) · [Methods and receivers →](methods.md)
