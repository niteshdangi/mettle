# Enums, patterns and matching

An enum value selects one variant and carries exactly that variant’s payload. A pattern tests a value and can introduce bindings. A match evaluates its input once and selects the first arm whose pattern and guard both succeed.

```nylon
enum Event {
    Open
    Data(i32)
    Closed
}

fn bytes(event: Event): i32 {
    match event {
        Event.Data(n) if n > 0 => n,
        Event.Data(_) => 0,
        Event.Open | Event.Closed => 0
    }
}
```

## Coverage and binding

A bare identifier binds a name. Qualify a unit variant as `Event.Open`. The wildcard `_` accepts any value without naming it. A literal matches that value. A range pattern uses an exclusive upper limit with `..` and an inclusive one with `..=`.

Every possible input must be covered. A guarded arm contributes no unconditional coverage. Deleting `Event.Data(_)` above leaves the match incomplete even if all current callers construct only positive lengths. Alternatives separated by `|` must bind the same names with compatible types and modes.

## Access to payloads

| Form | Effect on the selected payload |
| --- | --- |
| `match value` | Read access |
| `match mut value` | Mutable reborrow |
| `match take value` | Transfer ownership after the guard succeeds |

A failed guard leaves the value available to subsequent arms. A guard cannot consume a payload needed by a later arm. Remaining initialized owned fields follow ordinary [cleanup](cleanup.md).

## Destructuring

`let (x, y) = pair` binds both tuple elements. `name @ pattern` names the matched value while testing a subpattern. A slice pattern may contain one rest, as in `[first, middle @ .., last]`. That pattern requires at least two elements.

A declaration or parameter normally requires an irrefutable pattern. A refutable declaration needs an `else` path that cannot fall through with missing bindings. [Optionals and outcomes](errors.md) have dedicated patterns.

## Related material

[language grammar](../../spec/language-grammar.md) · [semantic rules](../../spec/semantic-rules.md) · [`library/core/option.ny`](../../library/core/option.ny)

## In the book

- [Enums and pattern matching](../book/matching.md)

[Language reference](README.md)
