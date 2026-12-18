# Optionals, outcomes and propagation

`T?` represents absence or a value of type `T`. `Outcome<T, E>` represents success with a `T` or failure with an `E`. A function declared `throws E` exposes a failure path at the call site. `capture` turns that path into a stored outcome.

## Optional states

| Expression of type `(i32?)?` | Outer state | Inner state |
| --- | --- | --- |
| `none` | Absent | No payload |
| `present(none)` | Present | Absent |
| `present(present(0))` | Present | Present zero |

`present` adds one level. Context may inject a value only when the required level is unambiguous. Neither assignment nor pattern matching flattens the states. `none` requires an optional context.

`value ?? fallback` evaluates the fallback only on absence. `value?.member` accesses the member only on presence and preserves access restrictions. Borrowing an optional cannot turn its noncopyable payload into a new owned value.

## Typed failure

```nylon
enum SizeError { Empty }

fn size(n: i32): i32 throws SizeError {
    if n <= 0 { throw SizeError.Empty }
    n
}

fn price(n: i32): i32 throws SizeError {
    let count = try size(n)
    count * 25
}
```

| Form | Success | Failure |
| --- | --- | --- |
| `try size(n)` | Continue with the integer | Leave the current function with the error |
| `capture size(n)` | Produce `success(count)` | Produce `failure(error)` |
| `throw SizeError.Empty` | No normal result | Transfer the declared error |

A throwing call requires handling or propagation, even if its ordinary result is discarded. Propagation runs cleanup for the scopes it leaves. A different error type requires explicit mapping. `success` and `failure` remain distinct when both payload types are identical.

```nylon
let charge: Outcome<i32, SizeError> = capture price(0)
let cents = match take charge {
    success(amount) => amount,
    failure(SizeError.Empty) => 0
}
```

`capture` does not catch a [panic](cleanup.md). An [async](async.md) call delivers its typed result on completion.

## Related material

[language grammar](../../spec/language-grammar.md) · [semantic rules](../../spec/semantic-rules.md) · [`tests/conformance/language/typed-outcome.ny`](../../tests/conformance/language/typed-outcome.ny)

## In the book

- [Optional values](../book/optionals.md)
- [Handling errors with outcomes](../book/outcomes.md)
- [Reading and writing files](../book/files.md)
- [Network connections](../book/networking.md)

[Language reference](README.md)
