// expect-error: type 3:5 for requires a concrete range or array
const fn count(): i32 {
    for n in true { let _ = n }
    0
}
const VALUE: i32 = count()
fn main(): i32 { VALUE }
