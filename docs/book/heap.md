# Owning a heap allocation

A function can return a value directly. Sometimes you want to transfer ownership of a large buffer without copying the buffer’s contents. A heap allocation lets the owner move while the data stays put.

```nylon
import alloc.boxed
import std.io

fn main(): i32 {
    let first = boxed.new(350)
    let second = first
    let price = *second.get()
    io.print(f"{price} cents\n")
    0
}
```

Here the payload is deliberately small. Draw one box for the integer and an arrow to it from `first`. After the move, erase the arrow and draw one from `second`. The integer hasn’t changed. `get` borrows it and `*` reads the copyable integer. When `second` goes out of scope the allocation is released.

## Choosing an owner

For one price, store the integer directly. For a growing sequence, use a [collection](collections.md) that manages storage for many elements. When two workers need to own the same allocation, [threads](threads.md) shows how to retain a second handle with `alloc.arc`. The last owner releases the allocation. Sharing ownership alone gives neither worker permission to change the price.

## A handle can move while a borrow is still a problem

Consider a program that borrows the integer, transfers the owner and then tries to use the old view.

```nylon,compile_fail,error=6:ownership:access or storage conflicts with a live read loan
import alloc.boxed

fn main(): i32 {
    let first = boxed.new(350)
    let price = first.get()
    let second = first
    *price
}
```

The address of the allocation could stay exactly the same. The problem is that the new owner could release it before the read. The view still depends on the old owner, so the move conflicts with that outstanding borrow.

For a receipt, take a snapshot with `let price = *first.get()` before the move and use `price` as an integer. For a live view, move the owner first and borrow with `second.get()` afterwards. Choose the repair based on when the caller needs to observe the price.

---

[← Interfaces and implementations](interfaces.md) · [Contents](README.md) · [Arrays, slices and collections →](collections.md)
