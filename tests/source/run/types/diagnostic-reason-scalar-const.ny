fn number<const N: i32>(): i32 { N }
fn main(): i32 { if number<const { 42 }>() == 42 { 0 } else { 1 } }
