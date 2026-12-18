---
title: parse
description: Read a decimal integer from borrowed text.
---
[Standard library](/docs/api/) / [core.num](/library/core-num/) / Function

```nylon
pub const fn parse<T: FromText>(read text: Text): T throws ParseIntError
```

Reads decimal text as `T`. The function borrows `text` for the call.
For hexadecimal or binary input, use [`parse_radix`](/library/core-num/parse-radix/).

## Example

```nylon
import core.num

fn main(): i32 {
    match capture num.parse<i32>("42") {
        success(value) => { if value != 42 { return 1 } },
        failure(_) => { return 2 }
    }
    0
}
```

## Errors

Built-in integers accept a leading `+` and signed integers also accept `-`.
Whitespace and separators cause an [`InvalidDigit` error](/library/core-num/#parseinterror).
The destination type determines the allowed range.

[View source](https://github.com/niteshdangi/mettle/blob/main/library/core/num.ny#L3192-L3194)
