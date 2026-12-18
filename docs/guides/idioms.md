# Design a function from the caller’s point of view

Start with [Move a reservation between rooms](../examples/transfer.md). Save the program as `transfer.ny` and run `nylon run transfer.ny`. The first transfer should fail and leave both counts untouched. That failure tells us as much about the interface as the successful transfer does.

## Make the call tell the story

```nylon
let accepted = transfer(mut hall, mut studio, 2)
```

The name describes an action. The two `mut` arguments show which objects can change. The function borrows both rooms because the desk needs both after the transfer. A version that consumes the rooms would have to return them on every outcome.

The two arguments have the same type. Swapping them is a legal call with the opposite meaning. Use `source` and `target` in the declaration and test with different initial counts. A test that checks only the combined total misses a reversed transfer.

## Decide how much failure information to return

Ask what the caller does next.

| Caller’s next action | Suitable result | Example |
| --- | --- | --- |
| Continue only on success | `bool` | Transfer at a desk that already displays both counts |
| Display a value if one exists | `T?` | Look up an optional setting |
| Respond differently to different failures | `T throws E` | Distinguish a bad request from insufficient capacity |
| Save the decision for later inspection | `Outcome<T, E>` | Capture the result before sending a reply |

For an interactive booking form, returning `false` forces the caller to repeat the checks to explain the refusal. The [typed booking error](../book/outcomes.md) carries the remaining capacity with the failure. That also preserves the count observed at decision time if another desk accepts a booking before the message is shown.

## Write the guarantee a caller can rely on

Put this comment immediately before `transfer`.

```nylon
/// Moves seats from source to target and returns true on success.
/// Both rooms must start with a booked count between zero and capacity.
/// Returns false without changing either room if the count is nonpositive,
/// exceeds the source booking or exceeds the target's free space.
```

The last sentence lets callers retry without first undoing a partial transfer. Keep both checks ahead of the first write. If the operation later needs to persist changes to a file, consider what happens if that write fails after the counts change.

## Test the promise

In `main`, add this fragment just after the first print.

```nylon
    if hall.booked != 5 || studio.booked != 2 { return 1 }
    if transfer(mut hall, mut studio, 0) { return 1 }
    if transfer(mut studio, mut hall, 3) { return 1 }
    if hall.booked != 5 || studio.booked != 2 { return 1 }
```

Run `nylon run transfer.ny` again. The output should be unchanged and the exit status zero. The reversed request has enough space in the destination but too few bookings in the source. That exercises a different check from the original refusal.

When exposing a function across packages, keep the rules callers depend on in its [public documentation](documentation.md). Keep details such as the order of the two checks private unless the order determines which error a caller receives.

[Guides](README.md) · [Parameter modes](../reference/ownership.md#parameter-modes)
