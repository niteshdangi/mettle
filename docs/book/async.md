# Async functions and futures

A network operation can spend most of its time waiting for a peer. An async function can suspend while it waits. Start with a function that deliberately gives up its turn once.

```nylon
import std.task
import std.io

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
    io.print(f"Tickets: {tickets}\n")
    0
}
```

The call to `total()` creates a future. At this point `pending` describes unfinished work. `block_on` takes the future and drives it to completion, giving the synchronous caller an integer.

Inside `total`, `await count()` lets the outer calculation suspend when the inner one yields. Once `count` produces seven, addition can proceed. The program prints `Tickets: 12`.

## Two awaits in a row

If you write `let a = await count()` followed by `let b = await count()`, the second call starts after the first has completed. Suspending a function doesn’t by itself arrange for two operations to run concurrently.

The [async echo example](../../tests/library/std/async_net_echo.ny) awaits a socket read and then uses its result to decide how many bytes to send. That ordering is necessary. Independent requests can instead be scheduled as separate tasks.

## What happens during a suspension?

Follow `total` through a call to `block_on`.

1. The executor polls the outer future. It reaches `await count()` and polls the inner future.
2. `yield_now` arranges another poll and returns pending. The suspended computation remembers where to continue. The addition hasn’t run yet.
3. On the next poll the yield completes. The inner future returns seven and `total` can finish in the same poll.

A socket read might wait much longer. The executor can poll other ready tasks while it waits for a wakeup. A wakeup means “try again”. Another poll may still find no bytes available. A loop that spends seconds calculating without yielding can delay every other task on that executor thread.

## What survives an await?

Suppose the desk has read half a request from a socket. It knows how many bytes it has and where to put the next ones. When the read suspends, that information still has to exist somewhere.

| Point in the operation | State needed on resumption |
| --- | --- |
| Waiting for the first byte | Connection and empty buffer |
| Waiting for the rest of a line | Connection, buffer and used length |
| Waiting to send the decision | Connection and encoded reply |

A future can retain the values it will need after suspension. A borrow used on both sides of an `await` therefore matters for the entire wait. If you hold a mutex guard while awaiting a reply, a slow peer could prevent every other desk from reserving a seat.

Use a short block to decide the booking under the lock. Copy the decision into a result that owns its data, leave the block and then await the write. This releases the lock promptly. It also creates a new question. What if the write fails after the booking has already been recorded?

## Where can a retry go wrong?

A client asks for three of four seats. The desk accepts, then the connection closes before the client reads a reply. The client retries the same request. Work out the answer if the server keeps only the free count.

The first attempt leaves one seat. The retry sees one seat and refuses the group. The customer now has a reservation and a refusal for the same request.

A useful test is to interrupt the operation at three different points.

| Interruption | What the next attempt must find |
| --- | --- |
| Before the reservation | Four seats and no decision |
| After committing the reservation | One seat and the recorded acceptance |
| After sending the response | The same recorded acceptance |

Give the request an identity and record the decision together with the seat update. A retry with the same identity and input can then return that decision. The next chapter explores what survives cancellation. A process restart would also require durable storage.

---

[← Threads and shared state](threads.md) · [Contents](README.md) · [Task scopes and cancellation →](tasks.md)
