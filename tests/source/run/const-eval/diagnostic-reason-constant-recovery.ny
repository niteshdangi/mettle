// expect-exit: 0
const fn value(): i32 { 42 }
const VALUE: i32 = value()
fn main(): i32 { if VALUE == 42 { 0 } else { 1 } }
