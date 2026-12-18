// expect-error: constant 4:46 division by zero in constant expression
const fn unwrap(): i32 {
    let input: i32? = none
    let present(value) = input else { return 1 / 0 }
    value
}
const VALUE: i32 = unwrap()
fn main(): i32 { VALUE }
