// expect-error: type 3:32 cannot infer generic const argument
fn missing<const N: usize>(): usize { N }
fn caller<T>(): usize { missing() }
fn main(): i32 { 0 }
