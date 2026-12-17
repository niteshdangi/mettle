// expect-exit-debug: trap
fn negate(value: i8): i8 { -value }

fn main(): i32 { if negate(-128i8) == -128i8 { 0 } else { 1 } }
