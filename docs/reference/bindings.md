# Bindings, initialization and scope

A local binding introduces a name in a lexical scope. `let` permits initialization once on each execution path. `var` also permits replacement. Either form may infer its type from an initializer.

```nylon
fn limit(member: bool): i32 {
    let seats: i32
    if member {
        seats = 4
    } else {
        seats = 2
    }
    seats
}
```

## Definite initialization

Every path reaching a read, copy, move or safe borrow must have initialized the place. Removing the `else` above leaves a path on which `seats` has no value. Changing `let` to `var` alone cannot make that read valid.

| State on incoming paths | Read after the join | First assignment to an immutable binding |
| --- | --- | --- |
| All initialized | Allowed | Rejected |
| All uninitialized | Rejected | Allowed |
| Mixed | Rejected | Rejected |

These rules also apply at loop back edges. An iteration that moves a value must restore it before a subsequent iteration can read it. A loop that may execute zero times cannot by itself guarantee initialization.

## Scope and shadowing

A nested block can hide an outer name. Leaving the block restores lookup of the outer binding. Assignment changes a place, while shadowing introduces a separate binding.

```nylon
let n = 3
let twice = {
    let n = 5
    n * 2
}
```

The outer `n` remains 3 and `twice` is 10. The wildcard `let _ = place` does not move a named place. A newly constructed temporary discarded by a wildcard still has a [cleanup point](cleanup.md).

## Places

A place identifies storage, such as a local, a field, an indexed element or a dereference. Moving a field can leave the enclosing record incomplete. Reading the entire record then requires restoring the field. A mutable binding alone cannot override a conflicting [loan](regions.md).

## Related material

[semantic rules](../../spec/semantic-rules.md) · [language grammar](../../spec/language-grammar.md) · [`tests/conformance/core/control-flow.ny`](../../tests/conformance/core/control-flow.ny)

## In the book

- [Variables and mutability](../book/variables.md)

[Language reference](README.md)
