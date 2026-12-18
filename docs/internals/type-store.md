# Type identity and layout

The [type store](../../compiler/types/src/store) associates a `TypeId` with a type in a program. Use `store/identity.ny` to compare types and `store/layout.ny` to compute their representation. Equal layouts alone do not establish type identity.

## Generic substitution

Preserve the full pointee when substituting a generic argument. For example, `ptr<mut any I>` carries the interface shape as well as the data pointer. Replacing the pointee with `u8` loses the information needed to find the dispatch table.

When a closed type enum cannot represent a type, carry its ID in `DataType.Store(TypeId)`. The checker, verifier, ownership analysis and backend must resolve that ID against the same program's store.

## Owned interface values

A `Heap<any I>` stores a data pointer and a dispatch table. The interface shape distinguishes `Heap<any A>` from `Heap<any B>` even when their layouts match.

| Operation | Data used |
| --- | --- |
| `read *self.p` | The erased view itself |
| `self.p.cast<u8>()` | The data pointer |
| `size_of_val` and `align_of_val` | Pointer-sized entries in the table |
| `drop_in_place(self.p)` | The drop entry called with the data pointer and `i32 0` |

The table places drop, size and alignment after methods and parent entries. Copy and non-owning types use a no-op drop entry.

To coerce `Heap<T>` to `Heap<any I>`, verify that both owners have the same generic origin and that their fields agree except for the first pointer field. Pair the source pointer with the table for `T` implementing `I`, transfer the remaining fields and mark the source as moved. Dropping both owners would free the same allocation twice.

[Compiler internals](README.md)
