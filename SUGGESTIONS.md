# nylon suggestions

Temporary, non-normative notes from writing the book. The notes below preserve the examples that motivated each change.

## 001 · Explain reassignment to an immutable binding

**Implemented** · Both drivers point to the declaration and give conditional advice for integer updates. · Compiler diagnostics · [Variables and mutability](docs/book/variables.md)

```nylon
fn main(): i32 {
    let booked = 8
    booked += 3
    booked
}
```

The [frontend test](compiler/frontend/tests/unit/tests.ny) expects “cannot assign immutable binding more than once” for a similar update. A reader needs to know which declaration made the binding immutable and where to edit it.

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

**Implemented** · [The Markdown checker](tools/check_markdown.py) checks chapter examples, including grouped projects and expected diagnostics. · Tooling · [Running the examples](docs/book/README.md#running-the-examples)

`nylon test --doc` runs examples from source comments. A complete program in a book chapter can drift away from the language without triggering that check.

Consider an explicit Markdown input mode. Check complete programs by default, report errors against the original Markdown lines and distinguish snippets from complete files. An example marked `compile_fail` should fail for the intended reason. For instance, the [moved counter](docs/book/ownership.md) should fail on the read of `first.value`, even if an unrelated typo would also make compilation fail.

Keep execution opt-in. Examples that touch files or sockets need an isolated working directory and explicit permission to run. The [package example](docs/book/packages.md) also needs a way to group several files into one project.

## 003 · Show help for individual commands

**Implemented** · Both drivers support command help before package resolution. · CLI · [Checking and building a project](docs/book/tools.md)

A reader who knows how to run a file may still need to find the separator for program arguments or learn whether a command accepts a package directory.

Support `nylon run --help` and `nylon build --help` in both drivers. Show accepted inputs, command-specific options and a short example. Help should work outside a package without resolving dependencies or starting a build.

## 004 · Give async operations a deadline

**Implemented** · [`std.task.timeout`](library/std/task.ny) returns `Timed.Completed` or `Timed.Expired`. The operation wins ties. · Standard library · [TCP project](docs/book/echo.md)

A server waiting for a missing client needs a way to stop waiting. The book joins short timers and checks each task handle. This adds latency even when all four clients succeed immediately.

Consider a `std.task.timeout` helper that races a future against a timer and returns as soon as either finishes. Distinguish expiry from the operation’s own error. Specify when the losing future is dropped, how pending socket registrations are removed and what happens if both futures are ready on the same poll.

## 005 · Keep package entry defaults in one specification

**Resolved** · The [manifest](docs/reference/packages.md#manifest) defines the executable and library defaults. The grammar uses the selected entry file.

## 006 · Let a Unit-returning main exit successfully

**Implemented** · Both compilers accept inferred and explicit `Unit` and preserve integer exit codes. · Program entry · [Your first program](docs/book/first-program.md)

```nylon
import std.io

fn main() {
    io.print("Hello, world!\n")
}
```

When `main` returns `Unit`, normal completion should give the process exit status zero. Apply the same rule to inferred and explicit `Unit`. Preserve the exit status of an `i32` result, including when the compiler infers it.

Check both `nylon run` and the built executable with this example and with `fn main() { 7 }`. The second program should exit with status 7.
