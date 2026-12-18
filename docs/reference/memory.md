# Allocation, layout and pointer provenance

An allocation has an identity, extent, alignment, lifetime and permitted accesses. Allocating new storage at an old address creates a new identity. Pointer equality by address cannot establish that the pointers authorize the same access.

## Typed access

A typed read requires a live allocation covering the accessed range, required alignment, initialized bytes representing a valid value and permission to read. Writing requires appropriate write authority. Constructing a safe view also promises validity for the view’s region.

| Case | Consequence |
| --- | --- |
| Uninitialized padding | Cannot be observed as initialized scalar data |
| Invalid Boolean or enum tag | Cannot be read as a valid value of that type |
| Zero-sized value | Ordinary typed access still requires alignment |
| Explicit unaligned operation | Relaxes alignment only |
| Copy of raw bytes | Does not by itself create a second owner of the represented resource |

## Representation

```nylon
@layout(C)
type Header {
    kind: u8
    length: u32
}
```

C layout uses the selected target’s field alignment and padding rules. The offset of `length` need not be one. Native layout has no automatic C ABI guarantee. A network protocol must separately specify byte order, width and padding.

`@align(N)` and `@packed(N)` require a power of two within the target’s limits and the language range 1 through 2²⁹. They cannot both apply to one type. A packed type cannot contain an explicitly over-aligned type by value, even through nested fields. A packed field may be insufficiently aligned for a normal reference.

### Example layout

For a C ABI with one-byte alignment for `u8`, four-byte size and alignment for `u32`, and ordinary C struct padding, the `Header` above occupies eight bytes.

```text
offset    0      1  2  3      4  5  6  7
field    kind    padding        length
```

The padding allows `length` to start at a multiple of four. A five-byte packet containing a tag immediately followed by four length bytes has a different representation. An unaligned load alone cannot correct the offset or the byte order. [Decode protocol fields explicitly](../examples/header.md).

## Pointer provenance

In-bounds arithmetic stays within the originating live allocation and may form a pointer one past its end. That pointer cannot be dereferenced. Wrapping arithmetic can produce a numerical address without permission to access it. Extracting an integer address alone does not preserve a dereferenceable reference.

A pointer obtained before a list reallocates cannot access the new allocation through the old provenance. Recover access from the current owner. [Unsafe operations](ffi.md) remain subject to these rules.

Calling an inherent instance method through a raw pointer to a nominal type requires an unsafe context. A shared method accepts `ptr<read T>` or `ptr<mut T>`; a mutable method requires `ptr<mut T>`. The call does not change pointer provenance or make an invalid pointer safe to dereference.

## Related material

[`library/core/ptr.ny`](../../library/core/ptr.ny)

## In the book

- [Unsafe code and raw pointers](../book/unsafe.md)

[Language reference](README.md)
