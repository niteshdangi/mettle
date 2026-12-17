# Threads and shared state

Two desks can prepare independent totals and let one thread combine them. A worker can return a value through its join handle.

```nylon
import std.thread

fn main(): i32 {
    let worker = thread.spawn(take fn(): i32 { 7 })
    let local = 5
    let result = capture worker.join()
    match take result {
        success(count) => if local + count == 12 { 0 } else { 1 },
        failure(_) => 2
    }
}
```

`spawn` takes the closure and returns a handle. The worker can finish before the caller reaches `join`, or the caller may have to wait. Either way, a successful join yields seven. A worker that panics needs a different path from a worker that counted zero.

## When both desks sell the last seat

Combining totals afterwards is too late if either desk can promise a seat to a customer. Both desks must check availability and update the count under the same lock.

Here’s the smaller version of the [four-worker example](../../tests/library/std/threads_basic.ny). One worker records a sale. The caller waits for it and checks the shared count.

```nylon
import std.thread
import std.sync.mutex
import alloc.arc

fn main(): i32 {
    let counter = arc.new(mutex.new(0))
    let mine = counter.retain()
    let worker = thread.spawn(take fn(): i32 {
        let result = capture mine.get().lock()
        var guard = match take result {
            success(g) => g,
            failure(_) => { return 1 }
        }
        *guard.get_mut() = *guard.get() + 1
        0
    })
    match take capture worker.join() {
        success(code) => { if code != 0 { return code } },
        failure(_) => { return 2 }
    }
    let result = capture counter.get().lock()
    match take result {
        success(g) => if *g.get() == 1 { 0 } else { 3 },
        failure(_) => 4
    }
}
```

The worker releases its guard when the closure returns. If the caller held the same lock while waiting in `join`, the worker could be waiting for that lock at the same time. Neither could proceed.

The retained handle lets a worker keep the allocation alive. The mutex controls access to its contents. After locking, hold the guard through both the availability check and the change. Release it before printing a receipt or waiting on a network connection. Otherwise a slow customer can block every desk.

Reference · [Threads, sharing and atomics](../reference/threads.md)

---

[← Network connections](networking.md) · [Contents](README.md) · [Async functions and futures →](async.md)
