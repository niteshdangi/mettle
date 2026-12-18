# Unsafe code and raw pointers

Suppose a device reports temperatures in tenths of a degree. It supplies a pointer to a sample and expects the caller to correct the reading in place. Before accepting a pointer from a device, practice with one whose storage you control.

```nylon
import std.io

fn main(): i32 {
    var sample = 218
    let pointer = core.ptr.from_mut(mut sample)
    unsafe {
        *pointer -= 3
    }
    io.print(f"Corrected reading: {sample} tenths of a degree\n")
    0
}
```

The sensor reads three tenths too high. The output should show 215. The leading `*` accesses the integer at the address held in `pointer`. Subtracting three reads the previous integer and writes the corrected one.

## Justify the access

Read the operations in order. Each one depends on a fact about the storage.

| Operation | What makes it valid here? |
| --- | --- |
| Form the pointer | `from_mut` takes the address of a live, aligned `i32`. |
| Read the sample | The initializer wrote 218. No intervening operation moved the sample or released its storage. |
| Store the correction | The pointer came from exclusive access. No other reader or writer uses the sample during the update. |
| Print the result | The pointer’s last use is over before the ordinary read. |

For this local value, `sample -= 3` accomplishes the same thing safely. The exercise becomes useful at a device boundary because the caller can no longer see the initializer or the owner.

## When can a valid pointer become invalid?

Imagine the samples live in a growable list. You take a pointer to the first entry, append more readings and then correct the first reading. An append can move the list’s contents to a larger allocation. A nonzero address could now refer to freed storage.

Keep the index instead. Finish appending, check that the entry still exists and borrow it from the current list. If entries can also be reordered, keep a sample identifier and look it up again.

For a device buffer, find out who owns it and when the device can write again. If the device can overwrite the sample during the correction, obtain exclusive access through its API before taking the pointer. An `unsafe` block provides no synchronization.

For a worked example with a truncated packet, [review a buffer boundary](../guides/unsafe.md).

[Raw pointer operations](../../library/core/ptr.ny)

---

[← Resource cleanup](cleanup.md) · [Contents](README.md) · [Pinning values →](pin.md)
