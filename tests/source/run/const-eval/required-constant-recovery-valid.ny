const fn divide(a: i32, b: i32): i32 { a / b }
const A: i32 = divide(4, 2)
const B: i32 = divide(8, 2)
const C: i32 = A
fn main(): i32 { if B == 4 && C == 2 { 0 } else { 1 } }
