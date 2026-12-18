// expect-error: constant 3:20 requires a validated constant expression
fn value(): i32 { 42 }
const VALUE: i32 = value()
fn main(): i32 { VALUE }
