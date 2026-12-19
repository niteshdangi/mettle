# Generic functions and types

A desk issues numbered receipts for different kinds of requests. A ticket sale needs a seat count. A delivery needs a destination. Both need a receipt number.

```nylon
import std.io

type Receipt<T> {
    number: i32
    detail: T
}

type Delivery {
    room: i32
}

fn issue<T>(number: i32, take detail: T): Receipt<T> {
    Receipt<T>(number, take detail)
}

fn serial<T>(receipt: Receipt<T>): i32 {
    receipt.number
}

fn detail_copy<T: Copy>(receipt: Receipt<T>): T {
    receipt.detail
}

fn main(): i32 {
    let tickets = issue(101, 3)
    let destination = Delivery(7)
    let parcel = issue(102, take destination)
    let first = serial(tickets)
    let second = serial(parcel)
    let seats = detail_copy(tickets)
    let room = parcel.detail.room
    io.print(f"Receipt {first}: {seats} seats\n")
    io.print(f"Receipt {second}: deliver to room {room}\n")
    0
}
```

The first call to `issue` infers `T` as `i32`. The second infers `Delivery`. The result types are `Receipt<i32>` and `Receipt<Delivery>`. The caller can read the room through the parcel. The original `destination` has moved.

## What may a generic function do?

`serial` reads a field whose type is always `i32`. The compiler can check this function without knowing anything about the details. Both calls leave the original receipt available.

`detail_copy` promises a separate value of type `T` while borrowing the receipt. Remove `: Copy`. The compiler now has to consider a receipt containing a value that cannot be copied. Restoring the bound makes the promise valid for every permitted call.

Try `detail_copy(parcel)`. The delivery type doesn’t implement `Copy`. If all you need is the room number, the existing field access already gives you that integer without duplicating the delivery. The [cache](cache.md) uses the same distinction between owning a value and copying it out.

## Unpack a delivery

A courier needs the whole `Delivery` and has no further use for the receipt. Should unpacking require `T: Copy`?

Start with the last expression. To return `receipt.detail` by value for any `T`, the function must be allowed to move the field. Give it the receipt. Add this function above `main`.

```nylon,snippet
fn unpack<T>(take receipt: Receipt<T>): T {
    receipt.detail
}
```

Replace `let room = parcel.detail.room` with these lines.

```nylon,snippet
    let delivery = unpack(take parcel)
    let room = delivery.room
```

The printed receipt number still comes from `second`, which was saved before the move. Try moving `let second = serial(parcel)` below the call to `unpack`. The compiler rejects the read even though `unpack` returns only the detail. The caller surrendered the whole receipt.

| What the caller needs | Operation | What remains |
| --- | --- | --- |
| Receipt number | `serial(parcel)` | Receipt and contents |
| Independent copy of a copyable detail | `detail_copy(tickets)` | Receipt and contents |
| Original detail of any type | `unpack(take parcel)` | The returned detail |

---

[← Project · A command-line calculator](calculator.md) · [Contents](README.md) · [Project · A one-entry cache →](cache.md)
