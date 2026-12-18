# Borrows, regions and aliasing

A loan records a borrowed place, an access mode and the program points at which that access must remain valid. Its region includes uses through derived views and any destructor that can still access the referent.

## Conflicting access

| Existing loan | Allowed access through another path to the same storage |
| --- | --- |
| Read | Other reads |
| Active exclusive | No independent read, write or move |
| Reserved mutable receiver | Compatible reads that end before activation |

Disjoint fields may be borrowed independently when their separation is established. Different runtime index expressions alone do not prove disjointness. A checked split can establish separate ranges. A reborrow derives its authority from the parent and cannot outlive it.

## Receiver activation

A mutable method call can reserve the receiver, evaluate arguments and then activate exclusive access. A read that produces an independent integer can finish before activation. A view of the receiver passed to that same method remains live through the call and conflicts.

```nylon,compile_fail
type Count {
    n: i32
    fn view(): read i32 from self { read self.n }
    mut fn add(read amount: i32): Unit { self.n += amount }
}

fn main(): i32 {
    var c = Count(2)
    c.add(c.view())
    0
}
```

Copying `c.n` to a separate local before calling `add` removes the overlap. Explicit `mut place` borrowing activates immediately. Failure while evaluating a reserved receiver’s arguments cancels the reservation.

## Result sources

```nylon
fn choose(read x: i32, read y: i32, left: bool): read i32 from (x, y) {
    if left { read x } else { read y }
}
```

A use of the result requires both sources to support it. Their original regions can differ. A constant argument for `left` does not narrow the published result contract. `from` neither retains an owner nor extends its storage.

## Named regions and variance

In `type Window<region r> { data: read [u8] from r }`, `r` constrains the validity of the stored view. An obligation `r1: r2` requires the first region to support every required use in the second. Independent names imply no outlives relation.

A read view permits shortening its region and is covariant in covariant payload positions. An exclusive view can be reborrowed for a shorter region but is invariant in its payload type. Otherwise a writer could store a shorter-lived value where a longer-lived one is required.

## Related material

[semantic rules](../../spec/semantic-rules.md) · [memory and concurrency](../../spec/memory-and-concurrency.md) · [`library/core/borrow.ny`](../../library/core/borrow.ny)

## In the book

- [Borrowing and mutation](../book/borrowing.md)
- [Lifetimes and regions](../book/regions.md)

[Language reference](README.md)
