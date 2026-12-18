# Resolve an ownership error

A label needs a suffix. An audit message also needs information about the original label. The correct fix depends on what the message must preserve.

## Identify the conflicting operations

Save this intentionally rejected program as `label.ny` and run `nylon check label.ny`.

```nylon,compile_fail
import alloc.string
import std.io

fn main(): i32 {
    var label = string.from_text("Bay 3")
    let before = label.as_text()
    label.push_str(" South")
    io.print(f"Original: {before}\n")
    0
}
```

Read the three lines around the edit in this order.

1. `as_text` lends a view into the bytes owned by `label`.
2. The print uses that view, so it must remain valid until then.
3. The intervening `push_str` needs exclusive access and may replace the allocation.

`var` already permits mutation. The outstanding read prevents it at this point. Choose one of the following replacements for the three lines, then run `nylon check label.ny` and `nylon run label.ny`.

## Print before editing

```nylon
    {
        let before = label.as_text()
        io.print(f"Original: {before}\n")
    }
    label.push_str(" South")
```

Use this when the audit can happen first. The original bytes are available until the print finishes. The output is `Original: Bay 3`.

## Keep a measurement

```nylon
    let before = label.as_text().len()
    label.push_str(" South")
    let after = label.as_text().len()
    io.print(f"Bytes: {before} to {after}\n")
```

The old length is an independent integer. Expect `Bytes: 5 to 11`. This also works when the edit must complete before reporting.

## Keep both strings

```nylon
    let saved = string.from_text(label.as_text())
    label.push_str(" South")
    let before = saved.as_text()
    io.print(f"Original: {before}\n")
```

The second allocation owns the original text. The complete [snapshot example](../examples/snapshot.md) prints both values.

## If the diagnostic says the value moved

Look for an assignment to another owner or a `take` argument. An inner block cannot restore ownership after a move. Use the new owner, return the value from the consuming function or change a read-only helper to borrow. The [undo example](../examples/undo.md) shows when reinitializing the old binding is appropriate.

[Loan rules](../reference/regions.md) · [Guides](README.md)
