# Iteration and ranges

`for pattern in expression { body }` obtains a sequence of items and executes the body for each matching iteration. The source expression is evaluated once. A `for` loop has result `Unit`.

## Integer ranges

```nylon
var total = 0
for n in 1..4 { total += n }
for n in 4..=4 { total += n }
```

The first loop visits 1, 2 and 3. The second visits 4 once. The final total is 10. `a..b` excludes `b`. `a..=b` includes it. A start above the end produces no items. Inclusive iteration terminates after the endpoint without computing its successor, including at the maximum integer of the endpoint type.

## Protocol selection

Arrays and ranges have direct iteration rules. Other sources select a protocol according to access.

| Source | Selection |
| --- | --- |
| `for x in collection` | `Iterable.iter` |
| `for x in mut collection` | `MutableIterable.iter_mut` or a mutable iterator view |
| `for x in take collection` or a temporary | Use `Iterator` directly when available, otherwise `OwnedIterable.into_iter` |

An iterator supplies `type Item` and `mut fn next(): Self.Item?`. Each `present(item)` supplies the next binding. The loop exits at the first `none`. A manual caller should not assume every possible iterator will keep returning `none` afterwards.

## Lifetime of a loop

A borrowing iterator ties its yielded views to the source region. Changing the collection’s storage while the iterator still borrows it is invalid. A mutable iteration can change an element through the yielded view without granting separate access to the collection.

`continue` ends the current iteration’s bindings before requesting another item. `break` exits without requesting one. Unconsumed owned state is cleaned up according to the iterator’s ownership. See [destruction](cleanup.md).

## Related material

[language grammar](../../spec/language-grammar.md) · [semantic rules](../../spec/semantic-rules.md) · [specification annex](../../spec/specification-annex.md) · [`library/core/iter.ny`](../../library/core/iter.ny)

## In the book

- [Arrays, slices and collections](../book/collections.md)
- [Iterators and ranges](../book/iteration.md)

[Language reference](README.md)
