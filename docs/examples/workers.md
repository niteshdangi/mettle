# Combine independent worker results

Save as `workers.ny`. Two workers count the bytes in separate text fragments. Each owns its input until it returns.

```nylon
import alloc.string
import std.io
import std.thread

fn main(): i32 {
    let first = string.from_text("Café")
    let second = string.from_text("North")
    let a = thread.spawn(take fn(): usize {
        first.as_text().len()
    })
    let b = thread.spawn(take fn(): usize {
        second.as_text().len()
    })

    let left = capture a.join()
    let right = capture b.join()
    let x = match take left {
        success(n) => n,
        failure(_) => { io.eprint("First worker failed.\n"); return 1 }
    }
    let y = match take right {
        success(n) => n,
        failure(_) => { io.eprint("Second worker failed.\n"); return 1 }
    }
    let total = x + y
    io.print(f"{total} bytes\n")
    0
}
```

Run `nylon run workers.ny`. The result is `10 bytes`. The two-byte `é` brings the first count to five. No separator is included.

Both workers start before either join. Capturing both joins before inspecting either outcome means that even a failure in the first worker leaves no outstanding join. Only the caller prints, so scheduling cannot reorder the output.

Counting two short strings costs less than starting two threads. This arrangement is useful when each worker has enough independent work to justify the overhead.

[Transfer and sharing](../reference/threads.md) · [Examples](README.md)
