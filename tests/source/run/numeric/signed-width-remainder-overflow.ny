// expect-exit: trap
fn remainder(left: i64, right: i64): i64 { left % right }

fn main(): i32 { remainder(-9223372036854775808i64, -1i64) as i32 }
