# Threads, sharing and atomics

`Transferable` permits ownership to cross threads. `Shareable` permits read views to be shared across threads under their lifetime contracts. These are separate properties. Atomic ownership of an allocation does not automatically make its payload safe to share.

## Ownership across a thread boundary

A worker that can outlive its caller cannot retain a view into the caller’s expired stack frame. An owned closure must satisfy the transfer requirements of every captured value. A transferred exclusive view still needs valid backing storage and exclusive authority. A shared read requires shareable backing.

```nylon
let worker = std.thread.spawn(take fn(): i32 { 7 })
let result = capture worker.join()
```

Joining consumes the handle. A successful join supplies the worker’s result. A worker panic follows the join failure path. Holding a lock needed by the worker while joining can deadlock.

## Ordering

Happens-before is the transitive closure of evaluation order within threads and synchronization edges between threads. Unordered conflicting accesses to the same storage constitute a data race when at least one writes and the accesses are not both atomic.

| Ordering | Load | Store | Read-modify-write |
| --- | --- | --- | --- |
| `Relaxed` | Atomic | Atomic | Atomic |
| `Acquire` | Acquire | Invalid | Acquire read |
| `Release` | Invalid | Release | Release write |
| `AcqRel` | Invalid | Invalid | Acquire read and release write |
| `SeqCst` | Acquire | Release | Both, with sequential consistency |

Each atomic location has a total modification order. Sequentially consistent operations additionally participate in a global order. A relaxed counter alone cannot publish writes to a separate data field.

An acquire read that observes a release store or its release sequence synchronizes with the release. Contiguous read-modify-write operations extend the sequence. An intervening ordinary store ends it.

### Publishing a value

Consider two atomic locations, `data` initially zero and `ready` initially false. One writer publishes once. No other thread writes either location.

```text
writer                              reader
store 42 to data (Relaxed)
store true to ready (Release) ----> load ready (Acquire) observes true
                                    load data (Relaxed)
```

The arrow requires the reader to observe the published value. The write of 42 precedes the release. The acquire precedes the final read. Together these edges require the reader to see 42. If the flag load returns false, there is no such guarantee. If both flag operations are relaxed, seeing true alone cannot establish that guarantee either.

Reusing the flag for several messages raises a separate question. A reader must know which publication it observed and when the writer may overwrite the data. A [mutex](../book/threads.md) can protect both the value and its sequence number in a single critical section.

## Compare and exchange

Success performs a read-modify-write. Failure performs only a load and cannot use `Release` or `AcqRel`. A weak operation may fail despite matching bits. A strong operation cannot fail solely for that reason. An invalid runtime ordering panics before access.

Atomicity of individual operations does not combine a separate check and update into a transaction. Use one critical section or a conditional update that retries against the observed state.

An `AtomicPtr<T>` static can initialize its storage to null or to a required
`usize` address (including `core.ptr.without_provenance_mut<T>`), or to the
address of a named scalar static of the matching type through `core.ptr.from_ref`
or `core.ptr.from_mut`. An address does not grant access to its pointee.
Pointer `store`, `swap` and `fetch_and`/`fetch_or`/`fetch_xor` use the same
ordering rules as other atomics; masks operate on pointer bits without granting
provenance to the resulting address.

## Related material

[`library/core/sync.ny`](../../library/core/sync.ny)

## In the book

- [Threads and shared state](../book/threads.md)

[Language reference](README.md)
