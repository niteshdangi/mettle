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

## Follow a guard through an early return

Keep the import and `Guard` declaration. Replace `main` with these functions.

```nylon,snippet
fn process(take guard: Guard, valid: bool): Unit {
    if !valid {
        io.print("Rejected\n")
        return ()
    }
    io.print("Recorded\n")
}

fn main(): i32 {
    let session = Guard(8)
    process(take session, false)
    io.print("Back at the desk\n")
    0
}
```

Expect `Rejected`, `Closed 8` and `Back at the desk`, in that order. The move transfers responsibility for the guard to `process`. Returning early leaves its scope, so the guard closes before control reaches the caller. Change `false` to `true`. Only the first line changes.

Move the ownership boundary by removing `take` from both the parameter and the call. The function now borrows the guard. Look for `Closed 8` after `Back at the desk`. The caller kept the resource through the second print.

## A failure during cleanup

A receipt writer might buffer several lines. Dropping the writer may be the first time a full disk becomes visible. If the program has already printed “Saved”, the user has a false receipt.

Separate the two promises. Write and explicitly flush while errors can still reach the caller. Announce success only after those operations succeed. Let the owner release the resource on all ordinary return paths. If durability across power loss matters, check what the storage API guarantees beyond flushing a user-space buffer.

A destructor also depends on the program reaching a cleanup path. For example, the [standard output implementation](../../library/std/io.ny) exits immediately on a broken pipe in `io.print`. Use a fallible writer when you must handle that condition before leaving the program.

---

[← Writing macros](macros.md) · [Contents](README.md) · [Unsafe code and raw pointers →](unsafe.md)
