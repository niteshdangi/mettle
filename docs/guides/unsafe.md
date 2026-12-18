# Review a buffer boundary

A foreign function fills a buffer and reports how many bytes it wrote. The first two bytes encode a payload length. Before reading the payload, establish two independent facts. How much storage did the caller provide? How much did the foreign function actually initialize?

## Start with a safe decoder

Save [Decode a two-byte length](../examples/header.md) as `length.ny` and run `nylon run length.ny`. The output should report 258 bytes. Keep byte-order conversion in this function so you can test it without calling foreign code.

## Check the producer’s contract

Read the foreign declaration and its documentation together. Record the following facts beside the call.

| Question | Why it matters |
| --- | --- |
| Does the size count bytes or elements? | Passing a byte count as a count of larger elements can permit an overrun. |
| Is a negative return an error? | Converting it to an unsigned length first can produce a huge positive number. |
| Does success initialize a contiguous prefix? | A count alone cannot describe holes in the buffer. |
| Can the producer retain the pointer? | A callback after return can outlive a local buffer. |
| Who frees the allocation? | Two owners can release the same storage. |

A producer must honor the supplied capacity while writing. A check after the call cannot repair an overrun that already occurred.

## Validate the reported lengths

Assume success initializes a prefix of `written` bytes and the two-byte header excludes itself from the advertised payload length.

1. Handle failure before converting the result to an unsigned size.
2. Require `written <= capacity` in the same units.
3. Require `written >= 2` before reading the header.
4. Decode the two bytes. Compare the result and `written - 2` in a type that can represent both.
5. Expose only the validated payload. Decide separately whether trailing bytes start another frame.

| Capacity | Written | Header bytes | Decision |
| --- | --- | --- | --- |
| 512 | 1 | First byte only | Wait for the rest of the header or report truncation at EOF |
| 512 | 2 | 0, 0 | Empty payload |
| 512 | 259 | 1, 2 | One byte short |
| 512 | 260 | 1, 2 | Exactly one complete frame |
| 512 | 261 | 1, 2 | One trailing byte |
| 512 | 513 | Irrelevant | Producer contract violation |

## Bound the lifetime

A borrowed payload must stop being used before its backing storage is overwritten or released. If another task will process it after the next read, give that task an owned copy or transfer the buffer and read into a different one. See [Keep a snapshot](../examples/snapshot.md).

For an asynchronous foreign operation, cancellation can return before the producer stops writing. Find the event that guarantees the last possible write. Keep the allocation alive and inaccessible to competing readers until that event.

[Guides](README.md) · [Foreign calls](../reference/ffi.md) · [Memory access](../reference/memory.md)
