# Test and document a public function

Use the `clock` library from [Build a command and a library](packages.md). Run the commands from its parent directory, `duration/`.

## Specify the result where callers will see it

Replace `clock/src/lib.ny` with the following source. The outer listing is the complete file. The inner fence belongs to the documentation comment.

````nylon
//! Elapsed time in whole minutes and seconds.

/// Returns whole minutes followed by the leftover seconds.
///
/// The second field is between 0 and 59 inclusive.
///
/// ```nylon
/// let (whole, rest) = minutes(125u32)
/// assert(whole == 2u32, "whole minutes")
/// assert(rest == 5u32, "leftover seconds")
/// ```
pub fn minutes(seconds: u32): (u32, u32) {
    (seconds / 60u32, seconds % 60u32)
}

@test
fn exact_minute(): Unit {
    let (whole, rest) = minutes(60u32)
    assert(whole == 1u32, "count the complete minute")
    assert(rest == 0u32, "no seconds remain")
}
````

The public example explains tuple order using unequal, nonzero fields. The unit test covers a boundary where the remainder becomes zero.

## Run each kind of check

```sh
nylon test clock --doc
nylon test clock
nylon doc clock -o clock-docs
```

The first command selects source documentation examples. The second also runs `exact_minute`. The third creates pages you can inspect by opening `clock-docs/index.html`. Find `minutes` and check that the signature, the range of the second field and the example appear together.

Change only the expected remainder in the comment from 5 to 6. The doctest should fail even though the unit test still describes the correct result for 60. Restore 5 afterwards.

## Choose which examples execute

| When the example… | Use this fence information |
| --- | --- |
| Can safely run with no external setup | `nylon` |
| Requires an external service or a particular filesystem | `nylon,no_run` |
| Demonstrates an ownership violation | `nylon,compile_fail(ownership)` |
| Shows terminal output | `text` |

A compile-only example still needs its imports and types. A rejected example should name the phase so that an unrelated syntax error cannot make it pass. These settings apply to examples inside source comments. The driver does not collect standalone Markdown pages.

[Writing documentation](../contributing/writing.md) · [Testing reference](../reference/testing.md) · [Guides](README.md)
