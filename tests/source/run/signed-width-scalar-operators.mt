fn narrow(value: i8): i64 { (value >> 2u8) as i64 }
fn negate(value: i16): i16 { -value }
fn scale(value: i16): i16 { value * 2i16 + -1i16 }
fn div(value: i64): i64 { value / 2i64 }
fn rem(value: isize): isize { value % 3isize }

fn main(): i32 {
    let small: i8 = -128
    let middle = -((32768i16))
    let wide: i64 = -(9223372036854775808)
    let pointer = -9223372036854775808isize
    let zero: u32 = -(0)
    if narrow(small) == -32i64 && middle < 0i16 && negate(-42i16) == 42i16 && scale(-7i16) == -15i16 &&
        div(wide) == -4611686018427387904i64 && rem(pointer) == -2isize && zero == 0u32 {
        0
    } else { 1 }
}
