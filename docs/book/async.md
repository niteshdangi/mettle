# Async functions and futures

A network operation can spend most of its time waiting for a peer. An async function can suspend while it waits. Start with a function that deliberately gives up its turn once.

```nylon
import std.task

async fn count(): i32 {
    await task.yield_now();
    7
}

async fn total(): i32 {
    let remote = await count()
    remote + 5
}

fn main(): i32 {
    let pending = total()
    let tickets = task.block_on(take pending)
    tickets - 12
}
```

The call to `total()` creates a future. At this point `pending` describes unfinished work. `block_on` takes the future and drives it to completion, giving the synchronous caller an integer.

Inside `total`, `await count()` lets the outer calculation suspend when the inner one yields. Once `count` produces seven, addition can proceed. The program exits with zero.

## Two awaits in a row

If you write `let a = await count()` followed by `let b = await count()`, the second call starts after the first has completed. Suspending a function doesn’t by itself arrange for two operations to run concurrently.

The [async echo example](../../tests/library/std/async_net_echo.ny) awaits a socket read and then uses its result to decide how many bytes to send. That ordering is necessary. Independent requests can instead be scheduled as separate tasks.

Reference · [Futures, polling and task scopes](../reference/async.md)

---

[← Threads and shared state](threads.md) · [Contents](README.md) · [Task scopes and cancellation →](tasks.md)
