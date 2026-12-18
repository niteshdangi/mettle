# Futures, polling and task scopes

Calling an `async fn` evaluates its arguments and defaults and constructs a future. The body starts when the future is polled. A borrowed argument can constrain the future before its first poll.

```nylon
import std.task

async fn answer(): i32 {
    await task.yield_now();
    7
}

fn main(): i32 {
    let pending = answer()
    let result = task.block_on(take pending)
    result - 7
}
```

## Poll protocol

Polling receives exclusive [pinned access](pin.md) and a context containing a waker. A future cannot be polled concurrently.

| Result | State and obligation |
| --- | --- |
| `Poll.Pending` | Retain initialized state and arrange a wake when progress may be possible |
| `Poll.Ready(value)` | Transfer the result and finish the protocol |

A wake permits another poll. It does not promise readiness. Wakeups may be spurious. Polling again after readiness is outside the protocol. Compiler-generated futures panic on such a poll.

## Await and failure

`await` polls the operand and suspends the enclosing computation if it remains pending. Two successive awaits do not themselves create concurrent tasks. Values and loans needed after suspension remain live across it.

A body declared `async fn ... throws E` delivers an `Outcome<T, E>` on completion. `try await operation()` propagates its failure. A throwing argument expression has its own effect during future construction.

For calls through `any Interface`, an `async(heap)` interface method requires a read or mutable receiver and an explicit success type. Its result is a pinned heap-owned erased future carrying the borrowed-input bounds. A plain async method cannot be called through that erased receiver.

## Borrowed scopes and cancellation

A borrowed child’s captured regions must cover its task scope. Child polls run within a poll of the parent scope. Before the parent returns pending, completes or unwinds, active child polls must have stopped. A child can remain suspended between those polls. Losing its handle does not remove the scope’s responsibility for it.

Dropping pending state releases initialized resources. It does not undo a write already performed. Code that retries an operation after cancellation must account for its visible effects.

An owned local that is moved on only one branch is retained across suspension only
when it is still initialized. Both completion and cancellation release it exactly
once; the branch that moved it does not release it again.

## Related material

[`library/core/future.ny`](../../library/core/future.ny)

## In the book

- [Async functions and futures](../book/async.md)
- [Task scopes and cancellation](../book/tasks.md)

[Language reference](README.md)
