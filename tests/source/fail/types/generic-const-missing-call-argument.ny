// expect-error: type 4:12 cannot infer generic const argument
fn missing<const N: usize>(): usize { N }
fn main(): i32 {
    missing()
    0
}
