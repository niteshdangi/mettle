// expect-error: constant 4:16 division by zero in constant expression
// expect-error: constant 5:16 division by zero in constant expression
// expect-error-count: 2
const A: i32 = 1 / 0
const B: i32 = 2 / 0
const C: i32 = A
fn main(): i32 { B + C }
