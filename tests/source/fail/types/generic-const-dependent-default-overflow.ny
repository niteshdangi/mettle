// expect-error: type 2:41 required integer constant overflows
fn dependent<const N: u8, const M: u8 = N + 1u8>(): u8 { M }
fn main(): i32 { dependent<255u8>(); 0 }
