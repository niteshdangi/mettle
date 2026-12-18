copy type Record { value: i32 }

const fn array_pattern(): i32 {
    match [1i32, 2i32, 3i32] {
        [first, middle @ .., last] => first + middle[0usize] + last,
        _ => 0i32
    }
}
const fn optional(flag: bool): i32 {
    let value: Record? = if flag { present(Record(41i32)) } else { none }
    value?.value ?? 7i32
}
const fn lazy(): i32 {
    let value: i32? = present(42i32)
    value ?? (1i32 / 0i32)
}
const ARRAY: i32 = array_pattern()
const PRESENT: i32 = optional(true)
const ABSENT: i32 = optional(false)
const LAZY: i32 = lazy()
fn main(): i32 {
    if ARRAY == 6i32 && PRESENT == 41i32 && ABSENT == 7i32 && LAZY == 42i32 { 0 } else { 1 }
}
