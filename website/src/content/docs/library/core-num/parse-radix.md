---
title: parse_radix
description: Read an integer from borrowed text in a specified base.
---
[Standard library](/docs/api/) / [core.num](/library/core-num/) / Function

```nylon
pub const fn parse_radix<T: FromText>(
    read text: Text, radix: u32
): T throws ParseIntError
```

Reads `text` as a number in base `radix` and returns a value of type `T`.
For decimal input, [`parse`](/library/core-num/parse/) supplies the base for you.

:::caution[Invalid base]
Built-in integer types panic if the base is outside 2 through 36.
Check a user-supplied base before calling this function.
:::

## Example

The two hexadecimal digits `ff` represent 255, the largest value a byte can hold.

```nylon
import core.num

fn main(): i32 {
    match capture num.parse_radix<u8>("ff", 16u32) {
        success(value) => { if value != 255u8 { return 1 } },
        failure(_) => { return 2 }
    }
    0
}
```

## Errors

An empty input, a digit outside the base, or a value outside the destination
type’s range throws [`ParseIntError`](/library/core-num/#parseinterror).
Pass `"ff"` directly. The `x` in `"0xff"` is not a hexadecimal digit.

[View source](https://github.com/niteshdangi/mettle/blob/main/library/core/num.ny#L3195-L3197)
