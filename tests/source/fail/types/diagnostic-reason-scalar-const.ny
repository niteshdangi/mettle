// expect-error: type 3:18 const argument does not match its declared type
fn number<const N: i32>(): i32 { N }
fn main(): i32 { number<const { true }>() }
