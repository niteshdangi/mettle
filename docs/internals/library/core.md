# Scalars, slices and iterators

Use the target integer width for arithmetic and round floating constants directly to the destination format. A view into a slice retains the source loan. A mutable view requires exclusive access to its range.

Constructing a lazy adapter does not by itself traverse the input. Check the number and order of source polls, especially on empty inputs. A short-circuit consumer has consumed the item that decided the result. For example, after a successful search the next poll starts after the match.

## Integers

| Members | Result and exceptional inputs |
| --- | --- |
| `checked_add/sub/mul/neg/abs/pow`, mixed signed/unsigned add/sub | Optional mathematical result, absent exactly when outside destination R |
| `strict_add/sub/mul/neg/abs/pow`, mixed add/sub | Mathematical result; panic on overflow in every runtime profile |
| `wrapping_add/sub/mul/neg/abs/pow`, mixed add/sub | Mathematical result modulo 2^N, interpreted in destination signedness |
| `overflowing_add/sub/mul/neg/abs/pow`, mixed add/sub | Wrapping result and bool indicating mathematical overflow |
| `saturating_add/sub/mul/neg/abs/pow`, mixed add/sub | Clamp mathematical result to destination R |
| `checked_div/rem`, `_euclid` | None for zero divisor or signed MIN / -1, including its remainder |
| `strict_div/rem`, `_euclid` | Panic for either invalid condition |
| `wrapping_div/rem`, `_euclid` | Panic for zero divisor; signed MIN / -1 yields MIN quotient or zero remainder |
| `overflowing_div/rem`, `_euclid` | Same result as wrapping forms; overflow flag only for signed MIN / -1; zero still panics |
| `saturating_div` | Zero panics; signed MIN / -1 gives MAX; otherwise ordinary quotient |
| `checked_shl/shr` | None for count >= N; otherwise bit shift, not a mathematical multiplication overflow check |
| `strict_shl/shr` | Panic for count >= N, otherwise that bit shift |
| `wrapping_shl/shr` | Use count modulo N |
| `overflowing_shl/shr` | Wrapping shift plus flag for count >= N |
| `unbounded_shl/shr` | Shift all bits out for count >= N: zero, except signed right shift yields -1 for a negative input |
| `unchecked_add/sub/mul/neg` | Unsafe: exact mathematical result must fit R |
| `unchecked_shl/shr` | Unsafe: count must be < N |

## Floating helpers

| Constants | Exact mathematical value |
| --- | --- |
| `PI`, `TAU`, `E` | pi, 2*pi, exp(1) |
| `FRAC_PI_2/3/4/6/8` | pi divided by the named denominator |
| `FRAC_1_PI`, `FRAC_2_PI`, `FRAC_2_SQRT_PI` | 1/pi, 2/pi, 2/sqrt(pi) |
| `SQRT_2`, `FRAC_1_SQRT_2` | sqrt(2), 1/sqrt(2) |
| `LN_2`, `LN_10` | Natural logarithm of 2 or 10 |
| `LOG2_10`, `LOG2_E`, `LOG10_2`, `LOG10_E` | Logarithm in the named base of the named argument |
| `GOLDEN_RATIO` | (1+sqrt(5))/2 |
| `EULER_GAMMA` | Limit of (sum of 1/k for k=1..n) - ln(n) |

## Slices and arrays

| Members | Contract |
| --- | --- |
| `get/get_mut(i or range)` | Optional element/subslice view; no bounds panic |
| index/IndexRange | Same projection, panic if invalid |
| `get_unchecked[_mut]` | Unsafe: selected index/range must be valid even if the result is never used |
| `first/last`, `_mut` | Optional first/last element; none on empty |
| `split_first/split_last`, `_mut` | Optional endpoint plus remainder, disjoint for exclusive views |
| `split_at[_mut]` | Prefix/suffix at i <= len, panic otherwise |
| `split_at[_mut]_checked` | Optional pair, none rather than panic |
| unchecked split | Unsafe: i <= len |
| `first_chunk/last_chunk<N>`, `_mut` | Optional fixed array view; none if len < N |
| `split_first_chunk/split_last_chunk<N>`, `_mut` | Chunk plus remainder; none if too short |
| `as_array<N>/as_mut_array<N>` | Optional array view exactly when len == N |
| `as_chunks<N>` | Complete `[T; N]` prefix plus residual suffix |
| `as_rchunks<N>` | Residual prefix plus complete `[T; N]` suffix |
| `as_chunks_unchecked<N>`, `_mut` | Unsafe: N != 0 and length divisible by N |
| `as_flattened`, `_mut` on `[[T; N]]` | Contiguous T view of product length; panic if product overflows usize for zero-sized T |

## Iterator protocols and constructors

| Constructors | Sequence and callback |
| --- | --- |
| `empty<T>()` | Empty, exact-size, fused, bidirectional |
| `once(take T)` | One owned item; same properties |
| `once_with(make: take fn(): T)` | Call only on first demand, at most once |
| `repeat<T: Clone>(take T)` | Infinite sequence of explicit clones |
| `repeat_n<T: Clone>(take T, n)` | Exactly n items; may move the retained T for the last item; zero drops it without yielding |
| `repeat_with(make: mut fn(): T)` | Call once for each demanded item |
| `from_fn(next: mut fn(): T?)` | Delegate every demand; none need not be permanent |
| `successors(first: take T?, next: mut fn(read T): T?)` | Yield current and compute its successor; absence ends permanently |

## Lazy adapters

| Method | Contract |
| --- | --- |
| `map<U>(f: mut fn(take Item): U)` | One callback per pulled item, yielding its result |
| `filter(test: mut fn(read Item): bool)` | Yield original items whose borrowed test is true; destroy rejected owned items |
| `filter_map<U>(f: mut fn(take Item): U?)` | Consume successive inputs until present result or source none |
| `inspect(f: mut fn(read Item): Unit)` | Observe each yielded item without changing ownership |
| `enumerate()` | Yield (usize index starting at zero, item); overflow follows integer profile policy |
| `zip(other: take U)` | Pair corresponding items; a step pulls left first then right only if left produced an item |
| `chain(other: take U)` | Drain left until its first none, then permanently use right |
| `rev()` | Exchange next and next_back on a bidirectional source |
| `take(n)` / native `limit(n)` | Yield at most n items; never demand another item after n have been produced |
| `skip(n)` | Discard the first n demanded source items, then delegate |
| `step_by(k)` | Panic on zero; yield positions 0,k,2k,...; discarded pulls may be performed eagerly or delayed between these outputs |
| `take_while(test: mut fn(read Item): bool)` | Stop permanently at first false, consuming/destroying that tested item |
| `skip_while(test: mut fn(read Item): bool)` | Discard initial true items; yield the first false item and then never test again |
| `map_while(f: mut fn(take Item): U?)` | Map until a callback returns none; behavior on subsequent demands is not fused unless wrapped in fuse |
| `scan(take state: S, f: mut fn(mut S, take Item): U?)` | Persist callback state; each demand processes an input; none need not be permanent |
| `flat_map(f: mut fn(take Item): U)` | U: OwnedIterable; drain each produced inner iterator before advancing outer |
| `flatten()` | As flat_map with identity on iterable items; optional/outcome items contribute zero or one success item |
| `cloned()` | For read-view items with T: Clone, yield explicit T clones |
| `copied()` | For read-view items with T: Copy, yield copied T values |
| `cycle()` | Requires Clone source; preserve a cloneable restart state and restart after exhaustion |
| `fuse()` | After first none, always none without pulling source again |
| `peekable()` | Cache one next result on first peek; repeated peek does not advance again |

## Iterator consumers

| Members | Result, evaluation and empty input |
| --- | --- |
| `count` | Number of yielded items; destroy items; usize overflow follows profile policy |
| `last` | Last owned Item, or none; destroy previous candidates |
| `nth(n)` | Discard n items then return next, or none |
| `fold<B>(take seed, f: mut fn(take B, take Item): B)` | Left fold; seed on empty |
| `reduce(f: mut fn(take Item, take Item): Item)` | First item as seed; none on empty |
| `for_each(f: mut fn(take Item): Unit)` | Consume each item in traversal order |
| `try_fold/try_for_each` | Same traversal, return first residual immediately, preserving its type |
| `any/all(test: mut fn(take Item): bool)` | Stop on true/false respectively; empty is false/true |
| `find(test: mut fn(read Item): bool)` | First original item passing test, or none |
| `find_map(f: mut fn(take Item): U?)` | First present mapped value, or none |
| `position/rposition(test: mut fn(take Item): bool)` | Position in the remaining input; reverse requires exact-size bidirectional input |
| `min/max`, `_by`, `_by_key` | Best owned item or none; first minimum, last maximum on equality |
| `cmp/partial_cmp/eq/ne/lt/le/gt/ge` | Lexicographic comparison to another owned iterable, stopping at first difference/incomparability or length difference |
| `is_sorted`, `_by`, `_by_key` | Adjacent ascending check, stop at first false, empty/singleton true |
| `unzip<A: Default + ExtendItems<X>, B: Default + ExtendItems<Y>>` | Consume pairs into independent destinations |
| `partition<B: Default + ExtendItems<Item>>(test: mut fn(read Item): bool)` | Visit inputs in order and extend the corresponding destination |
| `collect<C: FromItems<Item>>()` | Transfer all items to the selected C implementation |
| `sum<S: Sum<Item>>`, `product<P: Product<Item>>` | Delegate the selected protocol; numeric empty identities are zero and one |

## Raw pointers and storage

| Unsafe operation | Required storage and effect |
| --- | --- |
| `read` | Aligned readable valid T; bitwise transfer creates an owned T, so caller must not later double-use/drop a non-Copy source |
| `read_unaligned` | Same, but no alignment requirement |
| `write` | Aligned writable size_of(T) storage; initialize with transferred T without dropping old bytes |
| `write_unaligned` | Same except alignment |
| `replace` | Read-valid and write-valid T slot; transfer old T out and new T in without a destructor |
| `copy` | Readable/writable n*T bytes, aligned pointers, extent/size valid; overlap allowed; preserves byte initialization including padding |
| `copy_nonoverlapping` | Same with disjoint byte ranges |
| `swap` | Both valid writable T slots; overlap allowed under raw swap's byte semantics; no user drop |
| `swap_nonoverlapping` | Disjoint n-element valid regions, exchange their bytes |
| `write_bytes` | Writable n*T bytes, alignment and extent valid; repeat byte value, not automatic T validity |
| `drop_in_place` | Valid initialized T and exclusive destruction authority; run destruction once without freeing allocation |
| `read_volatile/write_volatile` | Read/write validity and alignment, or designated target MMIO region under its device rules; emit observable volatile access, not synchronization |

[Library contracts](../library.md)
