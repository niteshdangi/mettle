# Types, conversions and inference

A type determines the values an expression can produce and the operations available on them. Context can select a literal’s type. It cannot silently convert an already typed integer to a different width.

## Scalar and special types

| Family | Types | Values |
| --- | --- | --- |
| Signed integer | `i8`, `i16`, `i32`, `i64`, `i128`, `isize` | −2^(n−1) through 2^(n−1) − 1 for width n |
| Unsigned integer | `u8`, `u16`, `u32`, `u64`, `u128`, `usize` | 0 through 2ⁿ − 1 |
| Floating point | `f32`, `f64` | Binary floating values, signed zeros, infinities and NaNs |
| Boolean | `bool` | `true`, `false` |
| Character | `char` | One Unicode scalar value, excluding surrogates |
| Unit | `Unit` | `()` |
| Divergence | `Never` | No values |

`isize` and `usize` depend on the target. `Unit` is a type name. `()` is its value. An expression that diverges cannot deliver a value to its continuation and may occur where a value of another type is expected.

## Text and bytes

A character represents one scalar value. Text is a sequence of UTF-8 bytes. A `read Text` view borrows valid text, while `read [u8]` can refer to arbitrary bytes. The text `"é"` occupies two bytes. An owned `alloc.string.String` can lend a text view with `as_text()`. The view’s validity depends on the owner. See [literal forms](syntax.md#text-and-character-tokens).

## Composite types

| Form | Meaning |
| --- | --- |
| `(i32, bool)` | Ordered product with fields `.0` and `.1` |
| `[u8; 16]` | Array of exactly sixteen bytes |
| `read [u8]` | Read view of a dynamically sized sequence |
| `mut T` | Exclusive view of a `T` |
| `T?` | Optional payload |
| `Outcome<T, E>` | Successful value or typed failure |
| `fn(i32): bool` | Callable with an integer input and Boolean result |

Array length participates in type identity. An array can supply a slice view at a compatible borrowing site. The view carries the length. Borrowing does not allocate a second array. See [regions](regions.md) for result sources.

## Inference and casts

```nylon
let small: u8 = 250
let wide = (small as u16) + 10
let low = wide as u8
let exact = wide.checked_cast<u8>()
```

`wide` is 260. The cast discards high bits, yielding 4. The checked conversion returns `none`. Casting after the addition would perform the addition at the narrower width. Unsuffixed integers fall back to `i32` after contextual inference.

| Conversion | Rule |
| --- | --- |
| Widen integer | Extend according to source signedness |
| Narrow integer | Retain the low destination-width bits |
| Integer to float | Round to nearest, ties to even |
| Float to integer with `as` | Truncate toward zero, clamp out-of-range values and map NaN to zero |
| Float to integer with `checked_cast` | Reject nonfinite inputs and truncated values outside the destination range |
| Float to narrower float | Round to nearest, ties to even, with overflow to signed infinity |

Conversion and arithmetic have separate rules. See [operators](expressions.md) for integer overflow and [constants](constants.md) for required compile-time checks.

## Related material

[language grammar](../../spec/language-grammar.md) · [semantic rules](../../spec/semantic-rules.md) · [specification annex](../../spec/specification-annex.md) · [`compiler/types`](../../compiler/types)

## In the book

- [Data types](../book/types.md)
- [Strings and text](../book/text.md)

[Language reference](README.md)
