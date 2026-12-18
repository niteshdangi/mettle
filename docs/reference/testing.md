# Tests, benchmarks and doctests

`nylon test` selects tests by fully qualified name. An `@test` function has no parameters and returns `Unit` or `Outcome<Unit, E>`. A returned failure fails the test. Test execution order is unspecified.

```nylon
@test
fn inclusive_endpoint(): Unit {
    var count = 0
    for n in 3..=3 { count += 1 }
    assert(count == 1, "equal inclusive endpoints yield one item")
}
```

## Selection and expectations

`@ignore` or `@ignore("reason")` skips a test by default. `--ignored` selects only ignored tests and `--include-ignored` includes them alongside ordinary tests. `--exact` requests exact name matching. `--jobs` controls concurrency.

`@should_panic` requires a panic termination. An unrelated signal is insufficient. With `@should_panic("text")`, the captured output must also include that text.

`tests/unit/tests.ny` becomes a private `tests` child of the selected entry. `tests/unit/<module path>/tests.ny` attaches to an existing module. A test there can use `super` to access private items.

## Source documentation

`nylon doc` renders public declarations and source comments as static HTML. `--private` includes private items. `nylon test --doc` selects only fenced examples in source documentation. Ordinary `nylon test` also runs them after unit tests. Standalone Markdown pages are outside this collection.

| Fence information | Treatment |
| --- | --- |
| Empty or `nylon` | Compile and run |
| `no_run` | Compile only |
| `ignore` | List without compiling |
| `should_panic` | Expect a panic |
| `compile_fail(PHASE)` | Require rejection in the specified phase |
| `compile_fail` | Require rejection beyond lexical, parse or unsupported-feature errors |
| `text`, `sh` | Display only |

Examples retain the original file’s module context. A source line prefixed with a tilde and a space participates in compilation but is hidden in the rendered example.

## Benchmarks

`@bench` marks a parameterless benchmark. `nylon bench` measures repeated calls in separate benchmark processes. The harness consumes returned values through `core.hint.black_box`. Apply the same operation to inputs when the measurement must prevent constant folding. Check correctness separately with a test.

## Related material

[tooling and packages](../../spec/tooling-and-packages.md) · [`tests/harness/driver_cases.py`](../../tests/harness/driver_cases.py)

## In the book

- [Writing tests](../book/tests.md)

[Language reference](README.md)
