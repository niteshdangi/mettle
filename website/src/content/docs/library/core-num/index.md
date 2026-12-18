---
title: core.num
description: Parse integers from text in decimal or another base.
---
[Standard library](/docs/api/) / Integer parsing

Use `core.num` to convert text to an integer without allocating a string.
Choose the output type at the call site. For example, `u8` accepts values from 0 through 255.

```nylon
import core.num
```

## Functions

| Function | Use it for | Example input |
| --- | --- | --- |
| [`parse<T>`](/library/core-num/parse/) | Decimal numbers | `"255"` |
| [`parse_radix<T>`](/library/core-num/parse-radix/) | Numbers in bases 2 through 36 | `"ff"` in base 16 |

## Types

[`FromText`](https://github.com/niteshdangi/mettle/blob/main/library/core/num.ny#L3188) defines how the destination type reads digits in a given base. Both functions call its `from_text_radix` method.

## ParseIntError

Inspect the error’s `kind` field to find out why a built-in integer conversion failed.

| IntErrorKind | Example | Reason |
| --- | --- | --- |
| `Empty` | `""` | No input |
| `InvalidDigit` | `"12px"` | A character is outside the base |
| `PosOverflow` | `"256"` as `u8` | Above the maximum |
| `NegOverflow` | `"-129"` as `i8` | Below the minimum |

[Validate a port number](/docs/examples/port/) · [Module source](https://github.com/niteshdangi/mettle/blob/main/library/core/num.ny)
