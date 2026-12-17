# nylon suggestions

Temporary, non-normative notes from writing the book. Each proposal stays open until reviewed.

## 001 · Explain reassignment to an immutable binding

**Open** · Compiler diagnostics · [Variables and mutability](../docs/book/variables.md)

```nylon
fn main(): i32 {
    let booked = 8
    booked += 3
    booked
}
```

The [frontend test](../compiler/frontend/tests/unit/tests.ny) expects “cannot assign immutable binding more than once” for a similar update. A reader needs to know which declaration made the binding immutable and where to edit it.

Proposed diagnostic

```text
error: cannot reassign immutable binding 'booked'
  |
2 |     let booked = 8
  |         ------ declared immutable here
3 |     booked += 3
  |     ^^^^^^^^^^^ reassigned here
  |
help: if the count should change, declare it with 'var booked = 8'
```

Suggest `var` only when changing the declaration would make the update legal. If a branch leaves the binding uninitialized, point to that branch instead. Changing `let` to `var` cannot supply a missing value.

## 002 · Check standalone Markdown examples

**Open** · Tooling · [Running the examples](../docs/book/README.md#running-the-examples)

`nylon test --doc` runs examples from source comments. A complete program in a book chapter can drift away from the language without triggering that check.

Consider an explicit Markdown input mode. Check complete programs by default, report errors against the original Markdown lines and distinguish snippets from complete files. An example marked `compile_fail` should fail for the intended reason. For instance, the [moved counter](../docs/book/ownership.md) should fail on the read of `first.value`, even if an unrelated typo would also make compilation fail.

Keep execution opt-in. Examples that touch files or sockets need an isolated working directory and explicit permission to run. The [package example](../docs/book/packages.md) also needs a way to group several files into one project.
