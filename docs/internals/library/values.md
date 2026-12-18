# Optional values and outcomes

A query borrows the container. A consuming extraction transfers the selected payload and destroys any discarded payload once. A mutable extraction must leave the container in the state specified by the operation. Test both branches with a payload that records destruction and a callback that counts invocations.

## Optional queries and projections

| Operation | Result |
| --- | --- |
| `is_present(): bool` | True exactly for `present` |
| `is_none(): bool` | True exactly for `none` |
| `as_view()` | `present(read payload from self)` or `none` |
| `as_slice()` | A borrowed slice of length one over the payload, or length zero |
| `iter()` | Borrowed iteration over that zero-or-one payload |

## Optional extraction and mutation

| Operation | Present branch | Absent branch |
| --- | --- | --- |
| `or_panic()` | Transfer T | Panic with an absence diagnostic |
| `or_panic(message: read Text)` | Transfer T | Panic reporting the supplied message |
| `or(fallback: take T)` | Transfer T; destroy unused fallback | Transfer fallback |
| `or_else(make)` | Transfer T | Invoke `make(): T` |
| `or_default()` with `T: Default` | Transfer T | Invoke `T.(Default).default()` |

The following operations require a mutable receiver.

| Operation | State transition and result |
| --- | --- |
| escaped `take()` / `take_value()` | Return the old optional by ownership transfer; leave `none` |
| `replace(value: take T)` | Install `present(value)`; return the old optional without destroying its transferred payload |
| `insert(value: take T)` | Install the new payload, destroy any old payload, return an exclusive view of the new payload |
| `get_or_insert(value: take T)` | Preserve an existing payload and destroy the unused argument; otherwise install it; return an exclusive payload view |
| `get_or_insert_with(make)` | Preserve an existing payload; otherwise invoke `make(): T` once and install its result; return an exclusive payload view |
| `get_or_insert_default()` with `T: Default` | Preserve an existing payload; otherwise construct and install the default; return an exclusive payload view |
| `take_if(test)` | If present, call `test(mut payload): bool`; transfer the possibly mutated payload and leave `none` only when it returns true; otherwise return `none` and retain the possibly mutated payload |

## Optional transformations

| Operation | Present branch | Absent branch |
| --- | --- | --- |
| `map(f)` | `present(f(take payload))` | `none` |
| `map_or(fallback: take U, f)` | `f(take payload)` | Transfer fallback |
| `map_or_else(make, f)` | `f(take payload)` | Invoke `make(): U` |
| `map_or_default(f)` with `U: Default` | `f(take payload)` | Construct U's default |
| `and_then(f)` | Return `f(take payload): U?` | `none` |
| `or_present_with(make)` | Preserve the owned present value | Return `make(): T?` |
| `is_present_and(test)` | Return `test(take payload)` | False |
| `is_none_or(test)` | Return `test(take payload)` | True |
| `or_failure(error: take E)` | `success(payload)` | `failure(error)` |
| `or_failure_with(make_error)` | `success(payload)` | `failure(make_error())` |

## Stored-outcome queries and projections

| Operation | Result |
| --- | --- |
| `is_success(): bool` | True exactly for `success` |
| `is_failure(): bool` | True exactly for `failure` |
| `as_view()` | Preserve the alternative, replacing its payload with a read view from self |
| `iter()` | Borrowed zero-or-one iteration over the success payload; failure yields no element |

## Stored-outcome extraction

| Operation | Success branch | Failure branch |
| --- | --- | --- |
| `ok()` | `present(payload)` | Destroy E; return `none` |
| `err()` | Destroy T; return `none` | `present(error)` |
| `or_panic()` | Transfer T | Panic with an error diagnostic |
| `or_panic(message: read Text)` | Transfer T | Panic reporting message and error |
| `failure_or_panic()` | Panic with a success diagnostic | Transfer E |
| `failure_or_panic(message: read Text)` | Panic reporting message and success payload | Transfer E |
| `or(fallback: take T)` | Transfer T; destroy unused fallback | Destroy E; transfer fallback |
| `or_else(make)` | Transfer T | Return `make(take error): T` |
| `or_default()` with `T: Default` | Transfer T | Destroy E; construct T's default |

## Stored-outcome transformations

| Operation | Success branch | Failure branch |
| --- | --- | --- |
| `map(f)` | `success(f(take payload))` | Preserve owned E |
| `map_failure(f)` | Preserve owned T | `failure(f(take error))` |
| `map_or(fallback: take U, f)` | Return `f(take payload)` | Destroy E; transfer fallback |
| `map_or_else(make, f)` | Return `f(take payload)` | Return `make(take error)` |
| `map_or_default(f)` with `U: Default` | Return `f(take payload)` | Destroy E; construct U's default |
| `and_then(f)` | Return `f(take payload): (U throws E)` | Preserve owned E |
| `or_success_with(f)` | Preserve owned T | Return `f(take error): (T throws F)` |
| `is_success_and(test)` | Return `test(take payload)` | Destroy E; false |
| `is_failure_and(test)` | Destroy T; false | Return `test(take error)` |

## Constant evaluation

| Receiver | Required constant-callable operations |
| --- | --- |
| Optional | `is_present`, `is_none`, `as_view`, `as_mut`, `as_pin_ref`, `as_pin_mut`, `as_slice`, `as_mut_slice`, `or_panic`, `unwrap_unchecked`, `copied`, `flatten`, `replace`, escaped `take`, `take_value`, `transpose` |
| Stored outcome | `is_success`, `is_failure`, `as_view`, `as_mut`, `copied`, `flatten`, `transpose` |

[Library contracts](../library.md)
