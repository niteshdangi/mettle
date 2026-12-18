// expect-error: feature 3:14 text iteration is not supported in required constant evaluation
const fn count(): i32 {
    for n in "abc" { let _ = n }
    0
}
const VALUE: i32 = count()
fn main(): i32 { VALUE }
