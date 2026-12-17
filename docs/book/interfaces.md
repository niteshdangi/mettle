# Interfaces and implementations

Imagine a generic function that needs an initial value of type `T`. It has no argument to copy and no way to guess which constructor to call. An interface can require the type to supply that operation.

```nylon
interface Value: Sized {
    static fn value(): Self;
}

extend i32 implements Value {
    static fn value(): i32 { 42 }
}

fn get<T: Value>(): T { T.(Value).value() }

fn main(): i32 { get<i32>() - 42 }
```

[Source](../../tests/source/run/types/qualified-interface-call-validates-actual-self.ny)

Read this program from the call upwards. `get<i32>()` selects `i32` for `T`. The `extend` block supplies the implementation of `Value` for that type. Its `value` function returns 42, so `main` returns zero.

## Why does the declaration say Self?

`Self` stands for the implementing type. The interface requires a result of that same type. An implementation for `i32` must return an `i32`. Writing `static` makes the operation available without first constructing an instance. The `Sized` constraint requires the implementing type to have a known size.

The spelling `T.(Value).value()` identifies the interface that provides the operation. That matters if several interfaces use the same method name.

Try removing `: Value` from `get`. Even though this program calls it only with `i32`, the generic body needs a declaration that guarantees the operation for every permitted `T`.

Reference · [Generics, constraints and interfaces](../reference/generics.md)

---

[← Generic functions and types](generics.md) · [Contents](README.md) · [Closures and captures →](closures.md)
