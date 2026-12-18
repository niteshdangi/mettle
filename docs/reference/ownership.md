# Moves, copies and parameter modes

An owner is responsible for the eventual destruction of a value unless ownership transfers again. A borrow supplies access for a bounded region. Moving or borrowing from a [place](bindings.md) requires that place to be initialized.

## Parameter modes

| Parameter declaration | What the callee receives | Caller after the call |
| --- | --- | --- |
| `x: T` with known `Copy` | Independent value | Original remains initialized |
| `x: T` without known `Copy` | Read access | Original remains owned by caller |
| `read x: T` | Read access even for a copyable type | Subject to any surviving borrow |
| `mut x: T` | Exclusive access | Sees updates after exclusive access ends |
| `take x: T` | Ownership | A moved source must be reinitialized before reuse |

The ordinary mode depends on facts available at the declaration, including implied bounds. An unconstrained generic parameter read-borrows even when a caller later chooses `i32`. A result containing a view can keep the borrow live after the call.

## Value formation

```nylon
type Packet { id: i32 }

fn send(take packet: Packet): i32 { packet.id }

fn main(): i32 {
    let original = Packet(7)
    let id = original.id
    let next = original
    send(take next) - id
}
```

Reading `original.id` duplicates the integer. Initializing `next` moves the packet. Reading `original.id` after that move is invalid even though the field itself is copyable. `take` explicitly requests a move, including for a copyable source. Assignment to mutable storage can restore its initialized state.

## Copy eligibility

`copy type` opts a record into implicit duplication. Its fields must support copying under its declared constraints. A user destructor prevents this opt-in. A shared owner requiring a retain operation cannot be duplicated by a bitwise copy. Retaining an additional owner is an explicit operation.

## Partial moves

Where separate fields are tracked independently, moving a noncopyable field leaves other initialized fields available. The whole record cannot be read until it is complete. A type with a user destructor cannot permit a field move that would leave the destructor an incomplete value. [Cleanup](cleanup.md) visits only initialized storage.

## Related material

[semantic rules](../../spec/semantic-rules.md) · [memory and concurrency](../../spec/memory-and-concurrency.md) · [`tests/conformance/core/ownership.ny`](../../tests/conformance/core/ownership.ny)

## In the book

- [Who owns the counter?](../book/ownership.md)
- [Copying values](../book/copy.md)

[Language reference](README.md)
