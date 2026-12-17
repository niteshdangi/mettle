# Handling errors with outcomes

A negative booking count is an error. A count of zero can be a valid answer. Here’s a function whose signature names the error a caller must handle.

```nylon
enum ParseError {
    Negative
}

fn accept_nonnegative(value: i32): i32 throws ParseError {
    if value < 0 {
        throw ParseError.Negative
    }
    value
}

fn main(): i32 {
    let result: Outcome<i32, ParseError> = capture accept_nonnegative(-1)
    match take result {
        success(_) => 1,
        failure(ParseError.Negative) => 0
    }
}
```

[Source](../../tests/conformance/language/typed-outcome.ny)

`throws ParseError` adds a failure path. For `-1`, `throw` exits the function before it reaches the final expression. The caller uses `capture` to turn the two possible paths into one value of type `Outcome<i32, ParseError>`.

The program returns zero on failure because it’s checking that a negative input gets rejected. Pass `0` instead and the `success` arm returns 1.

## Passing the decision up

A helper may be able to use the count without knowing what to do with a bad request. Add this function above `main`.

```nylon
fn ticket_pairs(requested: i32): i32 throws ParseError {
    let count = try accept_nonnegative(requested)
    count / 2
}
```

On success, `try` gives `count` an integer. On failure, it propagates the error out of `ticket_pairs` before division. A user interface can `capture` the call and ask for a correction. A file importer might instead record the error and move to the next row.

Reference · [Optionals, outcomes and propagation](../reference/errors.md)

---

[← Optional values](optionals.md) · [Contents](README.md) · [Strings and text →](text.md)
