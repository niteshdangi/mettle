# Unsafe code and raw pointers

A raw pointer can still contain an address after the storage it once identified is gone. To use one safely, you need to know where it came from and what happened since it was created.

```nylon
fn main(): i32 {
    var count = 41
    let pointer = core.ptr.from_mut(mut count)
    unsafe {
        *pointer += 1
    }
    count - 42
}
```

`from_mut` obtains a pointer from a mutable place. The leading `*` accesses the integer at that address. The update both reads and writes, so it requires an initialized integer and permission to modify it.

## What justifies this access?

The pointer comes directly from `count`, so it has the right alignment and points at enough storage for an `i32`. The local is still alive. No intervening call moved it, invalidated the pointer or started a conflicting access. The use of `count` at the end happens after the pointer’s last use.

If the pointer came from a growable list, a push between those lines could change the allocation. Checking that the address is nonzero would tell you nothing about whether the old allocation is still valid.

For this calculation, `count += 1` is simpler. The point of the example is to identify each fact you have to establish when the compiler can no longer check the access for you.

[Raw pointer operations](../../library/core/ptr.ny)

Reference · [Allocation, layout and pointer provenance](../reference/memory.md)

---

[← Pinning values](pin.md) · [Contents](README.md) · [Calling foreign functions →](ffi.md)
