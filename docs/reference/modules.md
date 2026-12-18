# Paths, imports and visibility

A package entry file defines the root module. A module declaration introduces a child. An import introduces a binding to a declaration. Two paths to one declaration preserve its identity.

## Module sources

```nylon
module rates
module limits {
    pub fn maximum(): i32 { 8 }
}
```

The external declaration requires exactly one of `rates.ny` and `rates/module.ny` relative to the containing module directory. Both present is ambiguous. Neither present is an error. External children of an inline module use its same-named directory. An import can discover source modules without a separate declaration at each intermediate directory.

## Paths and imports

A dotted path can start at `self`, `super`, the package name or a dependency alias. The package name designates its root from within any module. A standalone source uses `main` as its package name. A dependency alias cannot equal the package’s own name. A root module cannot shadow either.

```nylon
import std.io
import std.io.{Reader, Writer}
import std.io.Error as IoError
pub import core.iter.Iterator
```

A group imports the named members. `as` changes the local spelling. `pub import` makes the binding available through the importing module. A private import has no such effect. An ambiguous name must be disambiguated explicitly. Reordering imports cannot select an implementation.

## Visibility

| Modifier | Scope of access |
| --- | --- |
| Omitted | Declaring module and its descendants |
| `pub parent` | Parent module and its descendants |
| `internal` | Declaring package |
| `pub` | All callers with an accessible path |

`pub parent` is invalid at the package root. Visibility applies separately to members. Making a type public does not make all its fields public.

## Lookup

Module items are collected before their bodies are resolved. Local bindings are searched from the innermost enclosing scope outwards. A local can shadow an imported name. Types, values and macros have distinct namespaces. The forms `first()` and `first!()` can therefore refer to different declarations. See [macros](macros.md) and [packages](packages.md).

## Shadowing and member lookup

Resolve the first name in a dotted path once, starting in the nearest scope. In `fn open(read path: path.Path)`, the annotation sees the imported module because the parameter enters scope after its type is checked. In the body, `path.name` looks for a member of the parameter. If that lookup fails, the compiler cannot retry it against the module. Use `import std.path as p` to keep the module accessible as `p`.

A type parameter can use `T.Item` when its bounds identify one associated declaration. Multiple paths to the same declaration with the same substitutions count once. Distinct declarations require `T.(Interface).Item` even when their result types agree. Use the explicit form for projections on concrete types.

## Related material

[`compiler/frontend`](../../compiler/frontend)

## In the book

- [Modules and visibility](../book/modules.md)

[Language reference](README.md)
