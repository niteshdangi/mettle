# Who owns the counter?

A server counts requests in batches. While a batch is open, you can read the count and keep adding requests. Closing the batch gives you the final count. A second attempt to close the same batch should be a compile error.

```nylon
import std.io

type Counter {
    value: i32
}

fn inspect(counter: Counter): i32 {
    counter.value
}

fn increment(mut counter: Counter) {
    counter.value += 1
}

fn finish(take counter: Counter): i32 {
    counter.value
}

fn main(): i32 {
    var counter = Counter(41)
    increment(mut counter)
    let observed = inspect(counter)
    let result = finish(take counter)
    io.print(f"Latest count: {observed}\n")
    io.print(f"Closed batch: {result} requests\n")
    0
}
```

## Reading and closing a batch

`inspect` and `finish` have identical bodies. Both return a copy of the integer in `counter.value`. Their parameters determine what the caller can do next.

`Counter` is declared with `type`, so it doesn’t support implicit copying. In `inspect(counter)`, the function borrows the counter for reading. You can call `inspect` again, or you can change the count.

`finish(take counter)` transfers ownership to `finish`. Calling `finish(take counter)` again would require a counter you no longer own. You can still compare `observed` and `result` because each holds its own integer.

## When does the count change?

`var` lets the caller change the counter. Passing `mut counter` gives `increment` exclusive access for the duration of the call. The function adds one to the caller’s count, bringing it to 42. Both lines report 42 requests.

Move `let observed = inspect(counter)` above `increment(mut counter)`. The first line now reports 41. The final count is still 42. Try moving the inspection below `finish` instead. Why can the program print `result` there but no longer call `inspect(counter)`?

## Moving a value into a binding

You can transfer ownership without calling a function. Save this short example separately and run `nylon check` on it. The call to `io.print` deliberately reads from the old owner.

```nylon,compile_fail,error=10:ownership:binding 'first.value' may have been moved
import std.io

type Counter {
    value: i32
}

fn main(): i32 {
    let first = Counter(42)
    let second = first
    io.print(f"Count: {first.value}\n")
    0
}
```

The ownership check fails at `first.value`. The previous line moved the counter from `first` into `second`. Print `second.value` instead. The corrected program prints `Count: 42`.

If you need to keep using `first`, copy just the count with `let second = first.value`. The new binding holds an `i32`, and `first` still owns the counter.

[Rejected program](../../tests/conformance/core/reject-use-after-move.ny)

## Who owns each value in the original program?

```text
main owns Counter(41)
  │
  ├── increment borrows it exclusively, then returns
  │   main owns Counter(42)
  ├── inspect borrows it for reading, then returns 42
  │   main owns Counter(42) and the separate integer 42
  └── finish takes Counter(42) and returns 42
      main has two integers and no counter
```

The two integers have identical bits. Neither grants permission to increment the original counter. Ownership describes responsibility for a value, even when a particular implementation could keep the entire value in one register.

Imagine replacing the integer field with an open file. If two callers both thought they owned the file, both might try to close it. A move transfers the responsibility for cleanup. The old binding no longer has anything to clean up. The [cleanup chapter](cleanup.md) makes that moment visible.

## What if only one branch closes the batch?

Suppose a clerk can either close the batch or leave it open. Keep the import, `Counter` and its functions from the first listing. Replace `main` with these two functions.

```nylon,snippet
fn report(take batch: Counter, close: bool): i32 {
    if close {
        let _ = finish(take batch)
    }
    inspect(batch)
}

fn main(): i32 {
    let count = report(Counter(42), false)
    io.print(f"Count: {count}\n")
    0
}
```

Why reject this when `main` passes `false`? The function promises to accept either Boolean. Trace the two ways to reach its last line.

```text
                   batch owned
                   /         \
            close = true   close = false
             finish takes    still owned
                   \         /
                  inspect(batch)
```

The final read needs a live counter on **every** path that reaches it. A single path that gives it away is enough to invalidate the read.

If the report needs the final number, `finish` already returns it. Replace `report` with this version.

```nylon,snippet
fn report(take batch: Counter, close: bool): i32 {
    if close { return finish(take batch) }
    inspect(batch)
}
```

Only the open path reaches `inspect`. Run the program with `false`, then with `true`. Both runs print `Count: 42`. There is still a design problem if the clerk wants to keep counting. Even with `close` set to `false`, `report` took ownership from its caller. For that use case, keep `inspect` and `finish` separate and let the caller choose between them.

---

[← User-defined types](user-types.md) · [Contents](README.md) · [Methods and receivers →](methods.md)
