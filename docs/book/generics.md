# Generic functions and types

A helper that returns its input looks trivial until you ask who owns the returned value. Compare these three functions. Each accepts a type parameter `T`, but each makes a different promise about its argument.

```nylon
type Counter {
    value: i32
}

fn inspect<T>(value: T): Unit {
}

fn duplicate<T: Copy>(value: T): T {
    value
}

fn identity<T>(take value: T): T {
    value
}

fn main(): i32 {
    let number = 42
    inspect(number)
    let copied = duplicate(number)
    let first = Counter(copied)
    let second = identity(take first)
    if number == 42 && second.value == 42 {
        0
    } else {
        1
    }
}
```

[Source](../../tests/conformance/core/generics.ny)

`inspect` can read its argument. The empty body deliberately does nothing with it. Try changing its result type to `T` and its body to `{ value }`. An ordinary parameter of unconstrained type `T` gives the function no right to move the caller’s value out.

`duplicate` adds the constraint `T: Copy`. The compiler can now check the body knowing that a separate copy is available. The caller keeps `number`.

`identity` works even for the non-copyable counter. The caller gives up `first`, and the function returns the same counter to its new owner, `second`.

## Picking a signature

For a function that measures the length of a slice, the element type doesn’t matter. There’s no reason to require that every element be copyable.

```nylon
fn length<T>(read values: [T]): usize {
    values.len()
}
```

The [slice example](../../tests/source/run/arrays/slice-length-uses-view-metadata.ny) calls this function with `length<i32>(slice)`. Here the caller supplies `T` explicitly. In `duplicate(number)`, the argument already tells the compiler which type to use.

Reference · [Generics, constraints and interfaces](../reference/generics.md)

---

[← Arrays, slices and collections](collections.md) · [Contents](README.md) · [Interfaces and implementations →](interfaces.md)
