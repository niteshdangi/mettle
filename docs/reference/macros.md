# Attributes, macro expansion and hygiene

An attribute attaches metadata or a processing instruction to a declaration. A declarative macro matches syntax and emits syntax before ordinary name and type checking of the expansion.

## Attributes

| Form | Effect |
| --- | --- |
| `@cfg(false)` | Exclude the annotated declaration from the selected configuration |
| `@derive(Clone, Default)` | Generate Clone and Default from field implementations |
| `@test` | Register a test function for the test runner |
| `@link("m")` | Request a library for a foreign declaration |
| `///` and `//!` | Attach item and module documentation respectively |

A configuration predicate determines which declarations exist. A runtime `if` selects a path within an already checked body. A reference to an excluded item still needs an available declaration in the selected configuration.

## Clone and Default derives

`@derive(Clone)` calls each field's `Clone` implementation in declaration order;
it preserves the original and does not require `Copy`. For an enum it clones the
selected variant's fields. `@derive(Default)` constructs a product from each
field's `Default` implementation in declaration order; enums require a manual
implementation to choose the default variant. The generated calls select the
field type's interface explicitly, rather than an inherent method of the same
name. A field without the required implementation is rejected. A generic field
of type `T` requires `T` to implement the interface; an associated field such as
`I.(Source).Item` instead requires a witness for that projected field type.

## Declarative expansion

```nylon
macro twice {
    ($value:expr) => { $value + $value };
}
```

`twice!(n)` substitutes the expression twice. `twice!(next())` therefore invokes `next` twice. Bind a side-effecting expression first when a single evaluation is required.

A matcher consumes balanced token trees or parser-recognized fragments. `$value:expr` binds an expression. Literal tokens in the matcher must appear at the corresponding invocation position. A repetition uses `$(...)` with an optional separator and a repetition operator.

| Operator | Accepted count |
| --- | --- |
| `*` | Zero or more |
| `+` | One or more |
| `?` | Zero or one |

Expansion must respect the nesting and counts of the captured repetitions. Ambiguous fragment boundaries and incompatible repetition depths are errors.

## Hygiene and lookup

A name introduced by the definition has definition-site identity. A substituted fragment retains its input context. A caller’s equally spelled local does not silently capture a generated binding. Macro names have a separate namespace and obey [import and visibility rules](modules.md). A function and a macro may share a spelling because `name()` and `name!()` select different namespaces.

## Related material

[`compiler/syntax`](../../compiler/syntax)

## In the book

- [Writing macros](../book/macros.md)

[Language reference](README.md)
