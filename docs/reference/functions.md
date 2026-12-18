# Functions, closures and return types

A function declaration names a callable and specifies its parameters. The result follows `:`. A `throws` clause names the separate failure type.

```nylon
fn scale(value: i32, factor: i32 = 2): i32 {
    value * factor
}
```

## Calls and defaults

`scale(3)` returns 6. `scale(3, 4)` returns 12. Supplied arguments are evaluated in source order, followed by omitted defaults in declaration order. Default expressions resolve in the declaration environment. They may read earlier parameters subject to their access restrictions.

An unsafe function can use unsafe operations in its defaults. A safe function may use an explicit `unsafe` block in a default when it establishes the operation’s preconditions. A default may throw or propagate a failure that matches the enclosing function’s `throws` type; callers that omit it handle that failure as part of the call. A caller-tracked call in a default records the default expression’s site.

Parameter modes are part of the callable contract. A caller cannot use a consuming function where the declared callable must leave the input available. See [parameter modes](ownership.md).

## Results

A reachable `return expression` and the body’s tail expression both contribute to the result. A body with no returned value that completes normally yields `Unit`. A definition may omit its result if the body determines it. Inference is performed for the declaration. A later call cannot resolve an otherwise undetermined recursive result.

```nylon
fn double(n: i32) { n * 2 }
fn apply(f: fn(i32): i32, n: i32): i32 { f(n) }
```

The callable type of `f` requires an explicit result, including when that result is `Unit`. An inferred implementation must still satisfy its interface. A result borrowing a parameter must obey the [result source](regions.md) contract.

## Closures

```nylon
let fee = 25
let add_fee = fn(price: i32): i32 { price + fee }
let total = add_fee(100)
```

A closure has no declared name. Its parameters and result can receive type information from context. Captured places are distinct from invocation parameters. Ordinary captures infer the access required by the body. `take fn` selects owned captures. A `take` before a parameter instead governs that input on each call.

A closure that borrows a local cannot outlive the permitted borrow. Moving a captured value out of the closure can limit it to one invocation. Ownership of a captured view does not extend the lifetime of its referent.

## Callable bounds

A bound `F: fn(i32): i32` specifies an invocation capability. A compatible capturing closure can meet it without becoming a bare function pointer. `mut fn` requires exclusive invocation access and `take fn` consumes the callable. These modes constrain the callable itself independently of the modes on its arguments.

See [typed failure](errors.md) and [async calls](async.md).

## Related material

[`tests/conformance/core/return-inference.ny`](../../tests/conformance/core/return-inference.ny)

## In the book

- [Your first program](../book/first-program.md)
- [Functions and return values](../book/functions.md)
- [Closures and captures](../book/closures.md)

[Language reference](README.md)
