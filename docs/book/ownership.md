# Who owns the counter?

A server counts requests in batches. While a batch is open, you can read the count and keep adding requests. Closing the batch gives you the final count. A second attempt to close the same batch should be a compile error.

```nylon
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
    let _ = counter
    increment(mut counter)
    let observed = inspect(counter)
    let result = finish(take counter)
    if observed == 42 && result == 42 {
        0
    } else {
        1
    }
}
```

## Reading and closing a batch

`inspect` and `finish` have identical bodies. Both return a copy of the integer in `counter.value`. Their parameters determine what the caller can do next.

`Counter` is declared with `type`, so it doesn’t support implicit copying. In `inspect(counter)`, the function borrows the counter for reading. You can call `inspect` again, or you can change the count.

`finish(take counter)` transfers ownership to `finish`. Calling `finish(take counter)` again would require a counter you no longer own. You can still compare `observed` and `result` because each holds its own integer.

## When does the count change?

`var` lets the caller change the counter. Passing `mut counter` gives `increment` exclusive access for the duration of the call. The function adds one to the caller’s count, bringing it to 42. Both reads happen after the increment, so the program exits with status 0.

Move `let observed = inspect(counter)` just above `increment(mut counter)`. Now `observed` holds 41 and `result` holds 42. The program exits with status 1. Change the first comparison to `observed == 41` and it exits with status 0 again.

## Moving a value into a binding

In `main`, the wildcard in `let _ = counter` discards the expression without moving the counter. Replacing the wildcard with a name changes the ownership of the value.

```nylon,compile_fail
type Counter {
    value: i32
}

fn main(): i32 {
    let first = Counter(42)
    let second = first
    first.value
}
```

The ownership check fails at `first.value`. The previous line moved the counter from `first` into `second`. Read `second.value` instead to return 42.

If you need to keep using `first`, copy just the count with `let second = first.value`. The new binding holds an `i32`, and `first` still owns the counter.

[Complete batch program](../../tests/conformance/core/ownership.ny) · [Rejected program](../../tests/conformance/core/reject-use-after-move.ny)

Reference · [Moves, copies and parameter modes](../reference/ownership.md)

---

[← User-defined types](user-types.md) · [Contents](README.md) · [Borrowing and mutation →](borrowing.md)
