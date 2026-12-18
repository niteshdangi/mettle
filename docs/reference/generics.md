# Generics, constraints and interfaces

A generic declaration introduces type, constant or region parameters. Its body is checked against the declared constraints. A particular instantiation cannot add permissions that were absent when the body was checked.

```nylon
fn copy_out<T: Copy>(value: T): T { value }
fn forward<T>(take value: T): T { value }
```

Removing `Copy` from `copy_out` makes the ordinary parameter a read borrow. Returning it as an owned `T` would then require an unavailable copy or move. `forward` accepts a wider set of types by requiring ownership from its caller.

## Parameters and identity

A type argument selects a type. A constant argument contributes its evaluated value to type identity. Equal constant expressions of the required type denote the same argument. A region parameter constrains how long views may remain valid. Type and constant defaults may refer to earlier parameters. Required parameters cannot follow defaulted ones.

An omitted constant default is evaluated with the earlier arguments selected for that call. For example, `fn count<const N: usize, const M: usize = N + 1usize>(): usize { M }` yields `3usize` for `count<2usize>()`. An explicit second argument overrides the default. A constant parameter without a default must be supplied or inferred; an unconstrained call reports that it cannot infer the constant argument.

## Interfaces

```nylon
interface Measured {
    fn length(): i32;
}

type Span { width: i32 }

extend Span implements Measured {
    fn length(): i32 { self.width }
}

fn empty<T: Measured>(item: T): bool { item.length() == 0 }
```

An implementation must supply required members and preserve the declared parameter access, result, region and error contracts. A default body can supply an omitted member. Overlapping implementations cannot make selection depend on import order. `Self` names the implementing type.

## Associated items and dispatch

| Form | Meaning |
| --- | --- |
| `T: Measured` | A named type parameter satisfying the interface |
| `item: Measured` | An independently generic input |
| `any Measured` | An erased interface type with dynamic dispatch |
| `some Measured` | An opaque concrete result satisfying the interface |
| `T.(Measured).length` | Selection qualified by the interface |

Two independently generic inputs may have different concrete types. Two inputs declared with the same `T` must agree. An opaque result fixes the hidden concrete type for the declaration. An erased interface can represent different implementors subject to its dispatch and storage requirements.

`Iterator<Item = T>` binds the associated type `Item`. The expanded spelling is `Iterator<type Item = T>`. When several bounds supply the same name, qualify the projection, for example `I.(Iterator).Item`. See [iteration](iterators.md) and [regions](regions.md).

An associated-type equality in a generic implementation's parameter bound is checked
for the concrete target. If it is not satisfied, that implementation does not
provide its interface or its methods to the target.

## Related material

[`tests/conformance/core/generics.ny`](../../tests/conformance/core/generics.ny)

## In the book

- [Generic functions and types](../book/generics.md)
- [Interfaces and implementations](../book/interfaces.md)

[Language reference](README.md)
