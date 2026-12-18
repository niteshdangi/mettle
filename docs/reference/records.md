# Types, fields, methods and receivers

A `type` declaration introduces a nominal type. Two declarations with identical fields still define different types. Members are selected with a dot. Each field has its own type and [visibility](modules.md).

```nylon
type Interval {
    start: i32
    end: i32

    fn width(): i32 { self.end - self.start }

    mut fn shift(delta: i32): Unit {
        self.start += delta
        self.end += delta
    }
}
```

## Construction

The generated field constructor accepts fields in declaration order or by name. `Interval(2, 7)` and `Interval(start: 2, end: 7)` initialize the same fields. A named field cannot be supplied twice. Construction must satisfy field visibility and ownership rules.

A custom `init` declared in the type or an inherent `extend` block hides the generated field constructor. Constructor alternatives must be distinguishable by their argument shapes and applicability constraints.

```nylon
type Counter {
    value: i32
    init() { self.value = 0 }
}
```

`Counter()` calls the declared initializer. `Counter(3)` no longer selects a generated constructor. Before all fields are initialized, `self` cannot escape or receive ordinary method calls. A failed initializer destroys only established fields.

## Unions

A `union` declares at least one field. Every field must have a sized type: a by-value slice or an unsized generic parameter cannot be stored as a field. Zero-sized fields are permitted. Fields overlap at offset zero; the union takes the largest field size and alignment and rounds its size to that alignment.

```nylon
union Word { integer: u32, bits: u32 }
```

Construction names exactly one field, for example `Word(integer: 42)`. Reading a union field requires `unsafe`; the value read must be valid for that field's type. A field requiring destruction must use `ManuallyDrop` storage.

## Receiver access

| Declaration | Operation |
| --- | --- |
| `fn width()` | Read the receiver |
| `mut fn shift(delta: i32)` | Obtain exclusive receiver access |
| `take fn finish()` | Consume the receiver |
| `static fn zero()` | Call through the type without a receiver |

The receiver precedes the dot at the call site. `var span = Interval(2, 7)` permits `span.shift(3)`. Afterwards `span.width()` is still 5. An immutable binding permits the read but cannot supply exclusive access to its own fields.

Explicit receivers can name a region and access mode, as in `receiver read self: Self from r`. An inherent extension adds members to the type. An [interface implementation](generics.md) supplies members for a particular contract. A `drop` block follows the [destruction rules](cleanup.md).

## Related material

[`tests/conformance/language/defaults-and-methods.ny`](../../tests/conformance/language/defaults-and-methods.ny)

## In the book

- [User-defined types](../book/user-types.md)
- [Methods and receivers](../book/methods.md)

[Language reference](README.md)
