// expect-exit: trap
fn divide(left: i16, right: i16): i16 { left / right }

fn main(): i32 { divide(-32768i16, -1i16) as i32 }
