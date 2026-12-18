# Pinning and address stability

Pinning promises that a payload will remain at its established address until destruction completes, or that its storage will be leaked without reuse. Moving a handle to that storage can preserve the promise. Moving the payload itself can break it.

```nylon
fn access<T: Unpin>(mut value: pinned mut T): mut T from value {
    value.get_mut()
}
```

## Safe access

`Unpin` permits ordinary mutable access because the type’s correctness does not depend on address stability. Without that bound the function above would grant the caller permission to replace an arbitrary pinned payload. Safe access must prevent extracting or swapping address-sensitive values.

| Operation | Requirement |
| --- | --- |
| Move an owning handle | The payload stays at its established address |
| Recover unrestricted mutable access | The payload supports `Unpin` or equivalent safety has been established explicitly |
| Borrow a pinned field | The parent must preserve the field’s pinning contract |
| Destroy the payload | Keep storage valid and stationary through destruction |

## Field projection

A projection derives a pinned view of a field from a pinned view of the parent. For a structurally pinned field, no safe operation on the parent may move the field out while the promise holds. This includes replacement paths and user destruction. An ordinary mutable field view is only sound where it cannot violate that promise.

## Suspension

A suspended decoder might store a pointer into its own inline byte array. Copying the decoder’s bits would copy the pointer unchanged while moving the bytes. Establish address stability before creating that dependency. An offset recomputed against the current array avoids this particular dependency.

Pinning alone provides neither shared ownership nor synchronization. See [future polling](async.md) and [pointer provenance](memory.md).

## Related material

[advanced contracts](../../spec/advanced-contracts.md) · [memory and concurrency](../../spec/memory-and-concurrency.md) · [`library/core/pin.ny`](../../library/core/pin.ny)

## In the book

- [Pinning values](../book/pin.md)

[Language reference](README.md)
