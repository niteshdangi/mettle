# Resource cleanup

Suppose a temporary guard should record when it leaves service. A `drop` block attaches that action to the value. You can see when it runs by printing a line.

```nylon
import std.io

type Guard {
    id: i32
    drop {
        io.print(f"Closed {self.id}\n")
    }
}

fn main(): i32 {
    {
        let guard = Guard(7)
        io.print("Working\n")
        core.mem.drop(guard)
        io.print("Done\n")
    }
    0
}
```

The expected order is `Working`, `Closed 7`, then `Done`. The explicit drop consumes the guard. The closing brace has no remaining guard to destroy.

Remove the call to `core.mem.drop`. Now `Done` appears before `Closed 7`. The inner block determines how long the guard stays in scope. A short block is often enough to release a lock before starting a slow operation.

## Cleanup that can fail

A destructor has no ordinary result for the caller to inspect. If you need to report whether a receipt reached storage, perform the fallible write while the caller can still handle the error. Reserve the destructor for cleanup that can happen automatically.

[Checking the drop count](../../tests/source/run/ownership/mem-drop-drops-value-immediately.ny)

Reference · [Destruction, cleanup and panic](../reference/cleanup.md)

---

[← Writing macros](macros.md) · [Contents](README.md) · [Pinning values →](pin.md)
