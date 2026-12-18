# Threads and shared state

After closing, two desks can prepare independent totals and let one thread combine them. A worker can return a value through its join handle.

```nylon
import std.io
import std.thread

fn main(): i32 {
    let worker = thread.spawn(take fn(): i32 { 7 })
    let desk_total = 5
    let result = capture worker.join()
    match take result {
        success(count) => {
            let total = desk_total + count
            io.print(f"Combined sales: {total}\n")
        },
        failure(_) => { io.eprint("Could not collect the other total.\n"); return 1 }
    }
    0
}
```

`spawn` takes the closure and returns a handle. The worker can finish before the caller reaches `join`, or the caller may have to wait. Either way, a successful join yields seven. The other desk counted five, so the program prints `Combined sales: 12`. A worker that panics needs a different path from a worker that counted zero.

## When both desks sell the last seat

Combining totals afterwards is too late if either desk can promise a seat to a customer. Both desks must check availability and update the count under the same lock.

Start two workers before joining either of them. Each has one customer, and there’s one seat left.

```nylon
import std.io
import std.thread
import std.sync.mutex
import alloc.arc

fn main(): i32 {
    let seats = arc.new(mutex.new(1))
    var handles = alloc.vec.new<thread.JoinHandle<i32>>()
    for desk in 0..2 {
        let mine = seats.retain()
        handles.push(thread.spawn(take fn(): i32 {
            let result = capture mine.get().lock()
            var guard = match take result {
                success(g) => g,
                failure(_) => { return -1 }
            }
            if *guard.get() == 0 { return 0 }
            *guard.get_mut() = *guard.get() - 1
            1
        }))
    }
    var sold = 0
    var failed = false
    loop {
        match take handles.pop() {
            present(handle) => {
                match take capture handle.join() {
                    success(n) => {
                        if n < 0 { failed = true } else { sold += n }
                    },
                    failure(_) => { failed = true }
                }
            },
            none => { break }
        }
    }
    if failed { return 1 }
    io.print(f"Sold: {sold}\n")
    0
}
```

The desk that locks first sees one seat and changes the count to zero. Returning releases its guard. The other desk then sees zero and returns without a sale. You can predict `Sold: 1` without knowing which desk wins. Start with two seats and both desks should succeed.

Suppose each worker released its guard after checking, then locked again to record a sale. Both could see the last seat before either recorded a sale. Protecting each access separately would still let two customers buy that seat.

A retained handle keeps the allocation alive. The lock controls access to the count. The caller waits for both workers without holding the lock, even if one fails. Holding it through `join` could leave the caller waiting for a worker that was waiting for the caller.

[Atomic publication](../reference/threads.md#publishing-a-value) explains when seeing a ready flag also guarantees visibility of a separate value.

## Which customer gets the last seat?

A mutex lets one desk at a time update the count. It doesn’t promise that the customer who arrived first will acquire the lock first. That distinction matters when groups have different sizes.

Suppose the desk has four seats and receives requests for three, two and one. If the group of three goes first, it can sit alongside the group of one. If the group of two wins the lock first, the group of three can no longer fit. Both outcomes obey the capacity rule.

The [file-based desk](desk.md) also promises arrival order. To preserve that promise, let one owner number requests as they enter the system. Workers can validate and prepare them independently, but the owner must apply completed decisions in sequence.

| Worker finishes | Ready for processing | Next action |
| --- | --- | --- |
| Request 2 | 2 | Wait for 1 |
| Request 1 | 1, 2 | Apply 1, then 2 |
| Request 3 | 3 | Apply 3 |

A rejected request still needs a result. Silently dropping request 1 would leave the owner waiting for a number that will never arrive. A timeout policy must decide whether to reject that request or stop the whole batch.

---

[← Network connections](networking.md) · [Contents](README.md) · [Async functions and futures →](async.md)
