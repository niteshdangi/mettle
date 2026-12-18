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

## Type identity

Constant parameters contribute their evaluated values to type identity. Array counts are checked before internal narrowing. Integer and Boolean constants can also occur in [patterns](patterns.md). See [generic constraints](generics.md) and [numeric conversions](types.md).

## Related material

[semantic rules](../../spec/semantic-rules.md) · [specification annex](../../spec/specification-annex.md) · [advanced contracts](../../spec/advanced-contracts.md) · [`tests/compiler/consteval`](../../tests/compiler/consteval)

Required `const` items can hold supported products, including products
constructed from other constants or returned by `const fn`. Named fields and
field projections are checked normally; a scalar projection can itself be used
in another required constant or as an array extent. Imports and forward
references follow the same resolution and cycle checks as scalar constants.

## In the book

- [Constant evaluation](../book/constants.md)

[Language reference](README.md)
