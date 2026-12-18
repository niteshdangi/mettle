// expect-error: constant 4:15 division by zero in constant expression
const fn fallback(): i32 {
    let value: i32? = none
    value ?? (1i32 / 0i32)
}
const VALUE: i32 = fallback()
fn main(): i32 { VALUE }
