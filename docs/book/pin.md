# Pinning values

A packet decoder reads part of a message, pauses for more bytes and then resumes. What should it remember about its position?

Picture a decoder partway through a packet. It has stored a pointer to the third byte of its own inline buffer. The addresses below are illustrative.

```text
before move    buffer at 1000    cursor holds 1002
after move     buffer at 2000    cursor holds 1002
```

Copying the fields to the new location preserved the bits of the pointer. The next read could access dead storage. The decoder must establish address stability before creating that pointer and maintain it through cleanup.

If you control the decoder, store the offset `2` instead. On every read, check the offset against the current length and index the current buffer. The offset survives a move and the decoder has one fewer safety condition to maintain.

## When ordinary mutation is safe

A decoder that stores only an offset can move without invalidating that offset. Here’s a helper that lets a caller update a pinned offset when its type permits ordinary mutable access.

```nylon
import std.io

fn access<T: Unpin>(mut value: pinned mut T): mut T from value {
    value.get_mut()
}

fn main(): i32 {
    var offset = 2usize
    {
        var handle = core.pin.Pin.new(mut offset)
        let view = access(handle)
        *view += 3usize
    }
    io.print(f"Resume at byte {offset}\n")
    0
}
```

The decoder has consumed three more bytes. `Pin.new` borrows the offset in place. `get_mut` returns a view of that same integer. After the inner block, the program prints `Resume at byte 5`.

Pinning the offset alone would give no guarantee about a separate buffer. If a decoder stores a pointer into itself, the promise must cover the decoder and the field containing the bytes for as long as that pointer can be used.

## Why require Unpin?

An ordinary mutable view gives its holder enough access to replace a value. For a type that relies on a stable address, unrestricted access could violate the promise made by pinning.

The `T: Unpin` bound tells the compiler that `access` can safely recover ordinary mutable access with `get_mut`. Remove the bound and the body would have to work for address-sensitive types too. The integer at this particular call site cannot justify that general claim.

When writing a future, keep the pinned receiver intact unless the operation you need has a sound way to expose the relevant field. The [pin library](../../library/core/pin.ny) distinguishes checked access from operations whose safety depends on the caller.

---

[← Unsafe code and raw pointers](unsafe.md) · [Contents](README.md) · [Calling foreign functions →](ffi.md)
