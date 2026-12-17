# Writing nylon documentation

## Public items

Use `//!` for the enclosing module and `///` for the item that follows. The generator includes the signature, so use the first sentence to explain what the caller gets back.

```nylon
/// Returns the final request count and consumes the counter.
pub fn finish(take counter: Counter): i32 {
    counter.value
}
```

For functions that can fail, describe the input that triggers each failure and what happens to the caller’s data.

## Checking examples

Run these commands from the package directory to generate the API pages and test the examples in source comments.

```sh
nylon doc . -o build/nylon/doc
nylon test . --doc
```

The doctest command skips standalone Markdown files. Check book examples separately. For a program that should fail, verify that the compiler rejects the intended line. Then apply the suggested fix and check the result.

For example, in [Who owns the counter?](../book/ownership.md), the ownership check should fail at `first.value`. Replacing it with `second.value` should give an exit status of 42.

[Contributing](README.md)
