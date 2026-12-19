# Lifetimes and regions

A function can return a view into data owned by its caller. If it chooses between two inputs, the caller needs to know which values must remain available.

```nylon
import std.io

fn choose(read first: i32, read second: i32, flag: bool): read i32 from (first, second) {
    if flag { read first } else { read second }
}
fn main() {
    let first = 40
    let second = 42
    let evening = *choose(first, second, false)
    let morning = *choose(first, second, true)
    io.print(f"Morning: {morning}, evening: {evening}\n")
    0
}
```

[Multiple-source example](../../tests/source/run/ownership/returned-view-multiple-sources.ny)

Follow the first call. The flag is false, so the function returns a read view of `second`. The leading `*` reads the integer through that view. The second call selects `first`.

## Reading the result type

`read i32` describes the access the caller gets. `from (first, second)` lists the possible sources. The caller must keep both sources valid for as long as it uses the returned view. The function’s own local variables can disappear when the call ends.

If a caller only wants the number, returning an `i32` by value avoids this restriction. A view earns its keep when the result is part of a larger buffer.

## Naming a region

A region parameter gives a name to the lifetime shared by related views. In this declaration, `r` ties the parser’s input to the text it reads.

```nylon,snippet
import core.text.Text

type Parser<region r> {
    input: read Text from r
}
```

Putting the view in a field doesn’t extend the lifetime of the text. The [parser example](../../tests/source/run/ownership/regional-text-owner.ny) combines a borrowed input with a list the parser owns.

## The shorter input sets a limit

Imagine that `first` belongs to a function and `second` belongs to a nested block.

```text
first       ├────────────────────────────┤
second            ├──────────────┤
both available    ├──────────────┤
```

A view returned by `choose` can be used inside the overlap. Carrying it past the end of the inner block would allow it to refer to a value that no longer exists. Even a call that happens to choose the longer-lived input has the same declared result type.

If you only need the selected integer afterwards, dereference the view while both values are still available. With `choose` defined above, replace `main` with this version.

```nylon,snippet
fn main(): i32 {
    let first = 40
    let selected = {
        let second = 42
        *choose(first, second, false)
    }
    io.print(f"Selected capacity: {selected}\n")
    0
}
```

Removing the star would make the block try to return the view itself. Moving a dereference by one line can therefore change whether the program is safe.

## When the result borrows only one input

A desk has a long-lived room label and a short-lived estimate of the queue length. It wants to return the label only while people are waiting.

```nylon,snippet
import core.text.Text

fn sign(read room_name: Text, waiting: i32): (read Text from room_name)? {
    if waiting > 0 { present(read room_name) } else { none }
}
```

The count influences *which* result the function returns. The parameter `room_name` supplies the storage for the text inside `present`. Once the function returns, the caller can forget the count, but it must keep the label available while it uses the returned view.

This distinction also explains why the [booking desk](desk.md) can discard each input line. Its parser returns an integer by value. There’s no reference to a character in the original line, even though the line determines the answer.

## Narrow a promise

In `choose`, replace the body with `read first`. Can the caller now keep the view after `second` goes away?

The caller still sees `from (first, second)`. The implementation could switch back to choosing either argument without changing that declaration. A caller that relied on the body always choosing `first` would then have a dangling view.

If the operation always selects the first reading, expose that fact in its type. Add this declaration beside `choose`.

```nylon,snippet
fn first_reading(read first: i32): read i32 from first {
    read first
}
```

This removes both the unnecessary argument and its lifetime from the contract. If selection really depends on both inputs and the result must outlive one of them, copy the integer while both inputs are valid, as `main` does in the opening example.

---

[← Copying values](copy.md) · [Contents](README.md) · [Enums and pattern matching →](matching.md)
