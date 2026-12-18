# Constants and evaluation

A `const` item declares immutable static storage with a required constant initializer. A `const fn` can be evaluated in a required constant context and can also be called at runtime.

```nylon
const fn area(width: i32, height: i32): i32 {
    width * height
}

const CELLS: i32 = area(6, 8)
```

`CELLS` has value 48. Removing `const` from `area` makes the initializer invalid even if an optimizer could compute the same multiplication. A local `let` only restricts assignment. It does not require compile-time evaluation.

## Required evaluation

Constant initializers, array counts and constant generic arguments require evaluable expressions. Cycles between required initializers are errors. Evaluation uses target types and layout. A host address cannot stand in for a target pointer.

```nylon,compile_fail
const OUT_OF_RANGE: u8 = 255u8 + 1u8
```

| Operation | Required constant | Ordinary runtime expression |
| --- | --- | --- |
| Primitive addition overflow | Diagnostic | Depends on overflow checks |
| Division by zero | Diagnostic | Panic |
| Invalid shift count | Diagnostic | Panic or masked count |
| Explicit wrapping operation | Specified wrapping result | Same result |

Folding an ordinary expression must preserve its runtime behavior. Release optimization cannot turn an invalid required constant into a wrapped result.

In a `const fn`, a scalar match can use literal ranges and `name @ pattern`.
`for` can iterate an array, a byte literal, or a concrete integer or character
range. The exclusive upper bound is not visited; an inclusive upper bound is
visited once, including at the maximum integer. Character ranges skip surrogate
code points. A `for` pattern must match every visited value. A refutable
`let ... else` evaluates its fallback only when the pattern misses; the
fallback must diverge. Conditional pattern bindings are available only on the
successful path, including in comma-separated `if` and `while` conditions.
Fixed arrays and byte literals can be matched with array patterns, including
one rest binding. Local array elements and product fields can be assigned
during evaluation; an index is checked against its current extent. Optional
field access and `??` preserve the optional payload and evaluate a fallback
only when the input is absent.

## Type identity

Constant parameters contribute their evaluated values to type identity. Array counts are checked before internal narrowing. Integer and Boolean constants can also occur in [patterns](patterns.md). See [generic constraints](generics.md) and [numeric conversions](types.md).

## Related material

[`tests/compiler/consteval`](../../tests/compiler/consteval)

Required `const` items can hold supported products, including products
constructed from other constants or returned by `const fn`. Named fields and
field projections are checked normally; a scalar projection can itself be used
in another required constant or as an array extent. Imports and forward
references follow the same resolution and cycle checks as scalar constants.

`static mut` permits unsafe access to mutable static storage. A mutable
product static with scalar or nested product fields can be read, assigned
through a field, or replaced as a whole. Its initializer is evaluated once
for global storage; assignments are ordinary non-atomic writes, so callers
must establish synchronization when sharing that storage. An immutable
aggregate static cannot be written through a field.

## In the book

- [Constant evaluation](../book/constants.md)

[Language reference](README.md)
