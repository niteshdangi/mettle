// expect-error: type 4:22 operator is not available for this scalar type
fn main(): i32 {
    let value = 0
    let result: u8 = -value
    result as i32
}
