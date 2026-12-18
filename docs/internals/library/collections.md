# Allocation and collections

Allocators are compatible when each can release storage from the other with the original layout. Keep the allocator with its allocation across moves. On a failed resize the caller still owns the original allocation. On success use the returned pointer even if its address is unchanged.

A failed `try_reserve` leaves the collection intact. A failed `try_push` returns the uninserted value in `PushError<T>`. A panic from a user callback follows [unwind cleanup](../../reference/cleanup.md).

## Shared storage

The last strong owner destroys the payload. Weak handles can keep the allocation alive but cannot recover a destroyed value. Synchronizing the reference count alone gives no permission to mutate the payload across threads.

## Layout and allocator operations

| Member | Contract |
| --- | --- |
| `is_compatible(read other)` | Conservatively report whether the instances can exchange allocation ownership |
| `allocate(layout)` | Return exclusive raw storage satisfying size/alignment or AllocError; initial bytes need not be initialized |
| `deallocate(p,layout)` | Return the live allocation to a compatible allocator with its original layout |
| `grow(p,old,new_size)` | Require new_size >= old.size; on success replace allocation, preserve all old bytes/initialization and original alignment |
| `shrink(p,old,new_size)` | Require new_size <= old.size; preserve the first new_size bytes/initialization |
| zeroed allocation/growth variants, when exposed | Additionally initialize newly allocated byte extent to zero; not proof of typed T validity |

## List and allocation-backed slice operations

| Members | Effect |
| --- | --- |
| `push(take T)` | Append, allocate if needed |
| `push_mut(take T)` | Append and return exclusive view of inserted last element |
| `try_push(take T)` | Append or return owning PushError |
| `pop()` | Transfer last T or none, without allocation |
| `pop_if(test: take fn(mut T): bool)` | On nonempty test last once, remove iff true; mutation survives false/panic; empty does not call |
| `insert(i,take T)` | Require i <= len; shift suffix right, insert; panic otherwise |
| `insert_mut(i,take T)` | Same and return exclusive inserted view |
| `remove(i)` | Require i < len; transfer element, shift suffix left |
| `swap_remove(i)` | Require i < len; replace removed slot with last element, no order guarantee |
| `truncate(n)` | Destroy suffix when n < len; n >= len is no-op |
| `clear()` | Destroy all elements, keep capacity |
| `append(mut other)` | Move other's elements after self; other becomes empty retaining its allocation |
| `split_off(i)` | Require i <= len; return new owner of suffix, leave prefix with original capacity |
| `resize(n,take T)` | Shrink by destruction or append Clone copies of T |
| `resize_with(n,make: mut fn(): T)` | Call only for new slots, once per slot, in order |
| `extend_from_slice(read [T])` | Clone each source element in order |
| `extend_from_within(range)` | Clone selected original in-range elements onto end; invalid range panics |
| `retain(test: mut fn(read T): bool)` | Visit every original element in order, keep true elements in original order |
| `retain_mut(test: mut fn(mut T): bool)` | Same, with element mutation |
| `dedup` | Remove adjacent equal items, retaining the first in each run |
| `dedup_by(same: mut fn(mut T,mut T): bool)` | Test later then earlier retained element; remove later on true |
| `dedup_by_key(key: mut fn(mut T): K)` | Adjacent dedup by PartialEq keys; may recompute keys |

## Map lookup and mutation

| Members | Result |
| --- | --- |
| `get(read Q)` | Optional read V |
| `get_mut(read Q)` | Optional exclusive V |
| `get_key_value(read Q)` | Optional (read stored K,read V), not a view of query Q |
| `contains_key(read Q)` | Whether a matching entry exists |
| `insert(take K,take V)` | New key inserts; existing equal key remains the stored key, new V replaces old and old V is returned |
| `remove(read Q)` | Optional owned V, destroying removed K |
| `remove_entry(read Q)` | Optional owned (K,V) |
| `clear` | Destroy all entries; capacity retention only where exposed |
| `retain(test: mut fn(read K,mut V): bool)` | Retain true entries, allow value mutation, never mutable key access |
| `extract_if(test: mut fn(read K,mut V): bool)` | Lazily remove/yield selected owned pairs; false and unvisited remain |

## String

| Members | Effect and bounds |
| --- | --- |
| `push(char)` / `push_str(read Text)` | Append encoding/bytes, grow if needed |
| `pop()` | Transfer last scalar or none |
| `insert(i,char)` / `insert_str(i,read Text)` | i must be in-range UTF-8 boundary; shift suffix and insert |
| `remove(i)` | i must be a scalar start < len; remove/return that scalar |
| `truncate(n)` | If n < len require boundary and destroy suffix bytes; n >= len is no-op |
| `clear()` | Empty, retain capacity |
| `split_off(i)` | Require in-range boundary; return independently owned suffix, retain prefix |
| `retain(test: mut fn(char): bool)` | Visit original scalars once in order, keep true encodings in place |
| `extend_from_within(range)` | Copy an in-range boundary-delimited original byte interval to end |
| `replace_range(range,read Text)` | Require ordered in-range boundaries; replace that interval and preserve UTF-8 |
| `drain(range)` | Exclusively borrow, iterate removed chars, complete byte removal on drop |

[Library contracts](../library.md)
