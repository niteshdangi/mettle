# Undo the last edit

Save as `undo.ny`. Each edit transfers the old title to a stack. Undo takes the most recent title back out.

```nylon
import alloc.string
import alloc.string.String
import alloc.vec.List
import std.io

fn main(): i32 {
    var history = List<String>()
    var title = string.from_text("Draft")
    history.push(take title)
    title = string.from_text("Proof")
    history.push(take title)
    title = string.from_text("Final")

    let current = title.as_text()
    io.print(f"Saved: {current}\n")
    loop {
        match take history.pop() {
            present(previous) => {
                title = previous
                let restored = title.as_text()
                io.print(f"Restored: {restored}\n")
            },
            none => { break }
        }
    }
    0
}
```

Run `nylon run undo.ny`.

```text
Saved: Final
Restored: Proof
Restored: Draft
```

After each `push`, the binding `title` is uninitialized until the next assignment. During undo, `title` already holds a value. Replacing it releases that value. A redo feature would first move the outgoing title to a second stack.

[Replacement and failure](../reference/cleanup.md#replacement-and-failure) · [Examples](README.md)
