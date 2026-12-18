# Task scopes and cancellation

A task that borrows a local value needs to finish using it before the owner goes away. A scope lets you drive the child while that owner is still alive.

```nylon
import std.io

import std.task

async fn borrowed(read value: i32): i32 {
    await task.yield_now();
    value
}

fn main(): i32 {
    let value = 42
    var scope = task.async_scope(read value)
    var child = scope.spawn(borrowed(read value))
    task.block_on(take scope)
    match take child.take_result() {
        present(result) => io.print(f"Capacity after resuming: {result}\n"),
        none => { io.eprint("The task returned no value.\n"); return 1 }
    }
    0
}
```

[Scoped borrowing example](../../tests/library/std/async_scope_borrowed.ny)

`value` belongs to `main`. The scope uses it as a lifetime anchor. The child borrows the same integer, yields, then reads it after resuming. That last read is why the borrowing rule must cover suspended work.

`task.block_on(take scope)` drives the scope. The program then asks the child handle for its result. The first successful `take_result` removes the value. A second call cannot return the same integer again.

## What cancellation leaves behind

A task may be suspended between two operations when it is cancelled. If the first operation wrote a receipt and the second would have sent it, releasing the task’s resources does not erase the receipt. A retry needs to recognize the existing booking.

The [scope abandonment example](../../tests/library/std/async-scope-abandon.ny) makes cleanup observable. A child counts polls and drops. The scope is polled once, the child remains pending, and the scope goes out of use. The example checks for one poll and one drop. The child’s normal completion path never had to run.

For independently spawned work, [the task library](../../library/std/task.ny) also exposes `abort` on `JoinHandle`. Keep that handle distinct from the scoped result handle above.

## A customer retries after a timeout

A customer sends request 81 for two seats. The desk records the booking and starts sending its answer. The connection closes before the customer sees it. Should the next attempt reserve two more seats?

Give each request a stable identifier that the customer can reuse on a retry. Keep the submitted group size and the original decision alongside that identifier. Here is a trace starting with four free seats.

| Arrival | Reply | Free afterwards |
| --- | --- | ---: |
| Request 81 for two | Accepted | 2 |
| Request 82 for one | Accepted | 1 |
| Request 81 for two again | Repeat the original acceptance | 1 |
| Request 81 for three | Reject the conflicting reuse | 1 |

Looking only at current availability would turn the retry into a rejection. The earlier decision is the answer the customer missed.

In a single process, update the request record and seat count under the same lock. To survive a crash, both changes must also reach durable storage together. A record held only in memory disappears on restart. The line numbers in the [door report](desk.md) work within one fixed file. They’re unsuitable as permanent identifiers because inserting a line renumbers later requests.

---

[← Async functions and futures](async.md) · [Contents](README.md) · [Project · Serve four TCP clients →](echo.md)
