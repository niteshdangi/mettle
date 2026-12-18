// expect-error: type 4:12 cannot infer generic type argument
fn missing<T>(): T? { none }
fn main(): i32 {
    missing()
    0
}
