# Pinning values

Some values depend on their address. Imagine a suspended operation that stores a pointer into its own buffer. Moving the operation could leave the pointer aimed at the old location. A pinned view restricts what a caller can do with the value.

```nylon
fn access<T: Unpin>(mut value: pinned mut T): mut T from value {
    value.get_mut()
}
fn main() {
    var value = 41
    {
        var handle = core.pin.Pin.new(mut value)
        let view = access(handle)
        *view += 1
    }
    if value == 42 { 0 } else { 1 }
}
```

[Source](../../tests/source/run/machine/machine-generic-unpin-bound-and-safe-pin-construction.ny)

Start with the inner block. `Pin.new(mut value)` creates a handle to an integer. `access` obtains a mutable view, and `*view += 1` updates the original integer. When the block ends, the caller can inspect `value` again.

## Why require Unpin?

An ordinary mutable view gives its holder enough access to replace a value. For a type that relies on a stable address, unrestricted access could violate the promise made by pinning.

The `T: Unpin` bound tells the compiler that `access` can safely recover ordinary mutable access with `get_mut`. Remove the bound and the body would have to work for address-sensitive types too. The integer at this particular call site cannot justify that general claim.

When writing a future, keep the pinned receiver intact unless the operation you need has a sound way to expose the relevant field. The [pin library](../../library/core/pin.ny) distinguishes checked access from operations whose safety depends on the caller.

Reference · [Pinning and address stability](../reference/pin.md)

---

[← Resource cleanup](cleanup.md) · [Contents](README.md) · [Unsafe code and raw pointers →](unsafe.md)
