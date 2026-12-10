fn add(mut x: i32, by: i32): Unit { x += by }
fn main(): i32 { var x = 40; add(mut x, { return 42; x }); x }
