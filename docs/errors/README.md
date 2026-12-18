# Compiler errors

Run `nylon check` on the file or package. Start with the first diagnostic and follow its related locations. The marked operation is often where a previous decision becomes a problem. For example, a read can fail because an earlier call took the value.

| Message contains | Look for |
| --- | --- |
| [moved](#moved) | The last transfer on each path |
| [live read loan](#live-read-loan) | A view used after a write |
| [live exclusive loan](#live-exclusive-loan) | Two arguments reaching the same storage |
| [ambiguous view result](#ambiguous-view-result) | Missing source in the return type |
| [returned view escapes local storage](#returned-view-escapes-local-storage) | An owner destroyed on return |
| [non-exhaustive match](#non-exhaustive-match) | A missing variant or endpoint |
| [integer overflow](#integer-overflow) | The type of an intermediate result |

The links to rejection cases open small compiler tests. Their first comment identifies the diagnostic category, line, column and expected words. Your line numbers depend on your file.

## Moved

A function that accepts `take` receives ownership. Find the call, binding or field extraction that transferred the value. A later read of the whole record can fail even when only one field moved.

If you need a receipt number after handing off a parcel, save the number before the handoff. If the recipient only inspects the parcel, give it read access. If one branch consumes the parcel and returns, put the remaining use on the path that still owns it.

[Worked example](../book/ownership.md) · [Whole record after a field move](../../tests/source/fail/ownership/whole-use-after-field-take.ny)

## Live read loan

Save this as `reading.ny` and run `nylon check reading.ny`.

```nylon,compile_fail
fn main(): i32 {
    var x = 1
    let view = read x
    let saved = view
    x = 2
    *saved
}
```

The assignment conflicts with the last line. Copying a view leaves both views pointing at `x`. To keep the original number, change `let saved = view` to `let saved = *view` and the final expression to `saved`. The repaired program returns 1. To return the new number instead, remove both views and end with `x`.

[Read loan test](../../tests/source/fail/ownership/copied-read-still-live.ny) · [Overlapping method arguments](../book/borrowing.md#when-two-arguments-overlap)

## Live exclusive loan

A function with two `mut` parameters may update either one while relying on the other to stay unchanged. Passing the same variable twice breaks that guarantee. Renaming one argument through a view still reaches the same storage.

For a transfer between accounts, handle a transfer to the same account before borrowing either balance. For a double increment, take a single mutable argument and apply both updates in sequence.

[Exclusive argument test](../../tests/source/fail/ownership/exclusive-argument-alias.ny) · [Parameter modes](../reference/ownership.md#parameter-modes)

## Ambiguous view result

```nylon,compile_fail
fn first(read a: i32, read b: i32): read i32 { read a }
fn main(): i32 { 0 }
```

The caller sees two possible sources. Change the result to `read i32 from a`. If either argument can supply the result, use `from (a, b)` and keep both inputs valid through the last use. Remove `b` if it serves no purpose.

[Signature test](../../tests/source/fail/ownership/ambiguous-returned-view.ny) · [Regions](../book/regions.md)

## Returned view escapes local storage

Trace the result through fields, slices and iterator items to the owner. If a function builds a list and returns a view of its first item, destroying the local list on return invalidates that view. Naming a region cannot keep the list alive.

Move list construction to the caller and borrow its list, or return an owned result. For an independent integer, read it before leaving the function.

[Iterator result test](../../tests/source/fail/ownership/local-iterator-result-cannot-borrow-local-collection.ny) · [Owned snapshot](../examples/snapshot.md)

## Non-exhaustive match

A range ending in `..255` excludes 255. For a `u8`, `0..255` therefore misses one value. Use `0..=255` if the maximum belongs to that arm. If 255 denotes a missing reading, give it a separate arm. For an enum, naming each variant lets a new variant trigger a review of the match.

[Maximum endpoint test](../../tests/source/fail/machine/machine-numeric-wide-match-rejects-missing-maximum.ny) · [Patterns](../reference/patterns.md)

## Integer overflow

```nylon,compile_fail
const fn double(x: i32): i32 { x * 2 }
static LIMIT: i32 = double(2147483647)
fn main(): i32 { 0 }
```

The multiplication produces 4294967294, outside `i32`. Changing only `LIMIT` to `i64` leaves the multiplication in `i32`. If the larger result is intended, use `i64` for the parameter, result and static. If the result must fit in `i32`, the largest positive input here is 1073741823. Required constants check overflow in every build profile.

[Overflow test](../../tests/source/fail/const-eval/const-eval-overflow.ny) · [Constant evaluation](../reference/constants.md)

## When checking succeeds

If the executable fails to link, inspect the first missing symbol and its [foreign declaration](../reference/ffi.md). If the program runs and exits unsuccessfully, [separate the build from execution](../reference/commands.md#isolate-a-failure).

[Documentation](../README.md)
